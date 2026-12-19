import AVFoundation
import Foundation
import XCTest
@testable import VideoLibrary

final class PreviewReliabilityTests: XCTestCase {
    private final class PulseCount: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0

        var value: Int { lock.withLock { total } }
        func increment() { lock.withLock { total += 1 } }
    }

    @MainActor
    func testKeepAliveStopsWhenPreviewClosesAndIgnoresLocalFiles() async throws {
        let count = PulseCount()
        let keepAlive = MarkingDiskKeepAlive(interval: .milliseconds(30), idleLimit: .seconds(1)) { _ in
            count.increment()
            return true
        }
        keepAlive.renew(for: sample("/private/tmp/movie.mp4"))
        try await Task.sleep(for: .milliseconds(65))
        XCTAssertEqual(count.value, 0)

        keepAlive.renew(for: sample("/Volumes/Test/movie.mp4"))
        try await waitForPulse(count)
        keepAlive.stop()
        let stoppedAt = count.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count.value, stoppedAt)
    }

    @MainActor
    func testKeepAliveExpiresAndUserActivityCanRestartIt() async throws {
        let count = PulseCount()
        let video = sample("/Volumes/Test/movie.mp4")
        let keepAlive = MarkingDiskKeepAlive(interval: .milliseconds(30), idleLimit: .milliseconds(160)) { _ in
            count.increment()
            return true
        }
        keepAlive.renew(for: video)
        try await waitForPulse(count)
        try await Task.sleep(for: .milliseconds(190))
        let expiredAt = count.value
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(count.value, expiredAt)
        keepAlive.renew(for: video)
        try await waitForPulse(count, after: expiredAt)
        keepAlive.stop()
    }

    func testSmallUncachedReadRejectsChangedFileMetadata() throws {
        let filename = "/private/tmp/vl-disk-pulse-" + UUID().uuidString + ".mp4"
        let url = URL(fileURLWithPath: filename)
        try Data(repeating: 47, count: 8192).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var video = try sample(filename).fileForPreview()
        XCTAssertTrue(MarkingDiskKeepAlive.readPage(of: video))
        video.modifiedNs -= 1
        XCTAssertFalse(MarkingDiskKeepAlive.readPage(of: video))
    }

    func testPreviewAllowsSystemTempAliasAndRejectsMediaDirectorySymlink() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/vl-preview-path-" + UUID().uuidString, isDirectory: true)
        let real = folder.appendingPathComponent("actual", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: real.appendingPathComponent("clip.mp4"))
        let alias = "/tmp/" + folder.lastPathComponent + "/actual/clip.mp4"
        let actual = try sample(real.path + "/clip.mp4").fileForPreview()
        XCTAssertEqual(try sample(alias).fileForPreview().fileRevision, actual.fileRevision)
        let redirected = folder.appendingPathComponent("redirected", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: real)
        XCTAssertThrowsError(try sample(redirected.path + "/clip.mp4").fileForPreview())
    }

    func testStaleIndexCanShowACoverWhileExactFrameNeedsARevisionMatch() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local MP4 fixture with VL_SCRUB_TEST_VIDEO.")
        }
        var video = try sample(fixture).fileForPreview()
        video.modifiedNs -= 1
        let cover = await ThumbnailCache.load(video, at: 5, cover: true)
        let exact = await ThumbnailCache.load(video, at: 5)
        XCTAssertNotNil(cover)
        XCTAssertNil(exact)
    }

    func testUnmarkedMKVAndWebMCanGenerateCompatibleCovers() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VL_RELIABILITY_FIXTURES"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply compatible video fixtures with VL_RELIABILITY_FIXTURES and install FFmpeg.")
        }
        for name in ["02-h264.mkv", "03-vp9.webm"] {
            let video = try sample(folder + "/" + name).fileForPreview()
            let cover = await ThumbnailCache.load(video, at: nil, cover: true)
            let size = try XCTUnwrap(cover?.size, "Expected a decoded thumbnail for \(name)")
            XCTAssertLessThanOrEqual(size.width, 340)
            XCTAssertLessThanOrEqual(size.height, 340)
        }
    }

    func testCompatiblePreviewFallsBackToProbingWhenExtensionIsMisleading() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VL_RELIABILITY_FIXTURES"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply a fixture directory and FFmpeg.")
        }
        let url = URL(fileURLWithPath: folder + "/transport.mkv")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Supply an MPEG transport stream named transport.mkv to exercise the probe fallback.")
        }
        let duration = await CompatiblePreview.duration(for: url)
        XCTAssertGreaterThan(try XCTUnwrap(duration), 3)
        let first = await CompatiblePreview.timelineFrame(for: url, at: 0, duration: duration)
        XCTAssertNotNil(first)
        let later = await CompatiblePreview.timelineFrame(for: url, at: 2.5, duration: duration)
        XCTAssertNotNil(later)
    }

    @MainActor
    func testQuickBrowseStreamsFirstBatchAndCanReuseItWithoutDiskReads() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VL_RELIABILITY_FIXTURES"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply MP4, MKV and WebM fixtures and install FFmpeg.")
        }
        let clock = ContinuousClock()
        for (name, native) in [("sample.mp4", true), ("02-h264.mkv", false), ("03-vp9.webm", false)] {
            ThumbnailCache.removeAll()
            let video = try sample(folder + "/" + name).fileForPreview()
            let asset = native ? AVURLAsset(url: video.url) : nil
            let detected = await CompatiblePreview.duration(for: video.url)
            let duration = try XCTUnwrap(detected)
            let times = (0..<6).map { duration * (Double($0) + 0.5) / 12 }
            var displayed: Set<Double> = []
            let start = clock.now
            var first: Duration?
            await ThumbnailCache.loadStrip(video, at: times, nativeAsset: asset, allowDiskReads: true) { time, _ in
                if first == nil { first = start.duration(to: clock.now) }
                displayed.insert(time)
            }
            XCTAssertEqual(displayed, Set(times), name)
            let elapsed = start.duration(to: clock.now)
            print("QUICK_BROWSE \(name) first=\(first ?? .zero) batch=\(elapsed)")
            displayed.removeAll()
            await ThumbnailCache.loadStrip(video, at: times, nativeAsset: asset, allowDiskReads: false) { time, _ in
                displayed.insert(time)
            }
            XCTAssertEqual(displayed, Set(times), name)
        }
    }

    func testForegroundReadsOnThreeDrivesDoNotBlockInternalThumbnails() async throws {
        let slots = BackgroundPreviewSlots()
        let priority = DiskReadPriority.shared
        let busyDevices = [Int32.max, Int32.max - 1, Int32.max - 2]
        for device in busyDevices { priority.begin(on: device) }
        defer { for device in busyDevices { priority.end(on: device) } }

        let started = expectation(description: "Readers submitted for the three busy drives")
        started.expectedFulfillmentCount = busyDevices.count
        let waiting = busyDevices.map { device in
            Task {
                started.fulfill()
                let acquired = await slots.acquire(on: device)
                if acquired { await slots.release(on: device) }
                return acquired
            }
        }
        defer { for task in waiting { task.cancel() } }
        await fulfillment(of: [started], timeout: 1)
        try await Task.sleep(for: .milliseconds(80))

        let completed = expectation(description: "The internal disk can use an available slot")
        let local = Task {
            guard await slots.acquire(on: nil) else { return }
            await slots.release(on: nil)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 1)
        local.cancel()
        for task in waiting {
            task.cancel()
            let acquired = await task.value
            XCTAssertFalse(acquired)
        }
        await local.value
    }

    private func waitForPulse(_ count: PulseCount, after previous: Int = 0) async throws {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(1))
        while count.value <= previous && clock.now < limit {
            try await clock.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(count.value, previous)
    }

    private func sample(_ filename: String) -> Video {
        let file = URL(fileURLWithPath: filename)
        return Video(assetId: 1, sourceId: 1, folder: file.deletingLastPathComponent().path,
                     relativePath: file.lastPathComponent, sizeBytes: 1, modifiedNs: 1, changedNs: 1,
                     inode: 1, device: 1, frameId: nil, hitTime: nil, hitTimes: nil, reviewTimes: nil,
                     actionUncertain: nil, duration: nil, isIndexed: true, manualMarks: nil)
    }
}
