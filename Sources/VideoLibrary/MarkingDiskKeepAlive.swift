import Darwin
import Foundation
import IOKit.pwr_mgt

@MainActor
final class MarkingDiskKeepAlive {
    private let clock = ContinuousClock()
    private let interval: Duration
    private let idleLimit: Duration
    private let pulse: @Sendable (Video) -> Bool
    private var task: Task<Void, Never>?
    private var file: Video?
    private var activeUntil: ContinuousClock.Instant?
    private var diskAssertion: IOPMAssertionID = 0

    init(interval: Duration = .seconds(25), idleLimit: Duration = .seconds(180),
         pulse: @escaping @Sendable (Video) -> Bool = { MarkingDiskKeepAlive.readPage(of: $0) }) {
        self.interval = interval
        self.idleLimit = idleLimit
        self.pulse = pulse
    }

    func renew(for video: Video) {
        guard video.mountedVolumeDevice != nil else { stop(); return }
        activeUntil = clock.now.advanced(by: idleLimit)
        if task != nil, file?.url == video.url, file?.fileRevision == video.fileRevision { return }

        task?.cancel()
        file = video
        task = Task { [weak self, clock, interval, pulse] in
            defer { if !Task.isCancelled { self?.stop() } }
            var nextRead = clock.now.advanced(by: interval)
            while !Task.isCancelled {
                guard let deadline = self?.activeUntil, clock.now < deadline else { return }
                self?.holdDiskIdle()
                do { try await clock.sleep(until: min(nextRead, deadline)) }
                catch { return }
                guard !Task.isCancelled, let deadline = self?.activeUntil, clock.now < deadline else { return }
                guard clock.now >= nextRead else { continue }
                let read = Task.detached(priority: .utility) { pulse(video) }
                let ok = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
                if !ok { return }
                nextRead = clock.now.advanced(by: interval)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        file = nil
        activeUntil = nil
        if diskAssertion != 0 {
            IOPMAssertionRelease(diskAssertion)
            diskAssertion = 0
        }
    }

    private func holdDiskIdle() {
        // A timeout also clears the request if the app is suspended between reads.
        let lifetime = 55.0
        if diskAssertion != 0 {
            if IOPMAssertionSetProperty(diskAssertion, "TimeoutSeconds" as CFString, NSNumber(value: lifetime))
                == kIOReturnSuccess { return }
            IOPMAssertionRelease(diskAssertion)
            diskAssertion = 0
        }
        IOPMAssertionCreateWithDescription("PreventDiskIdle" as CFString, "Video Locator external marking" as CFString,
                                           nil, nil, nil, lifetime, "TimeoutActionRelease" as CFString, &diskAssertion)
    }

    deinit {
        task?.cancel()
        if diskAssertion != 0 { IOPMAssertionRelease(diskAssertion) }
    }

    // The descriptor and buffer live for the duration of one read.
    nonisolated static func readPage(of video: Video) -> Bool {
        guard !Task.isCancelled, video.sizeBytes > 0, let url = try? video.checkedURL() else { return false }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var statInfo = stat()
        guard fstat(fd, &statInfo) == 0, statInfo.st_mode & S_IFMT == S_IFREG else { return false }
        let stamp = VideoFileStamp(statInfo)
        guard stamp.device == video.device, statInfo.st_ino == video.inode,
              stamp.size == video.sizeBytes, stamp.modified == video.modifiedNs, stamp.changed == video.changedNs,
              !Task.isCancelled else { return false }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 0)
        let size = 4 * 1024
        let lastPage = (stamp.size - 1) / Int64(size)
        let offset = Int64.random(in: 0...lastPage) * Int64(size)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: size) { buffer in
            pread(fd, buffer.baseAddress, size, offset) > 0
        }
    }
}
