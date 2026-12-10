import Foundation

/// Background sequential reads yield at chunk boundaries while the player
/// opens or seeks, or a mark is saved, on the same mounted volume.
final class DiskReadPriority: @unchecked Sendable {
    static let shared = DiskReadPriority()

    struct PreviewLease {
        fileprivate let device: Int32
        fileprivate let id: UUID
    }

    private struct Volume {
        var operations = 0
        var previews: [UUID: TimeInterval] = [:]
        var resumeAt: TimeInterval = 0
    }

    private let condition = NSCondition()
    private var volumes: [Int32: Volume] = [:]
    private var discoveryDevices: [Int32: Int] = [:]
    private let previewBudget: TimeInterval

    init(previewBudget: TimeInterval = 0.75) {
        self.previewBudget = previewBudget
    }

    func beginPreview(on device: Int32?) -> PreviewLease? {
        guard let device else { return nil }
        let lease = PreviewLease(device: device, id: UUID())
        condition.lock()
        volumes[device, default: Volume()].previews[lease.id] = ProcessInfo.processInfo.systemUptime + previewBudget
        condition.unlock()
        return lease
    }

    func endPreview(_ lease: PreviewLease?, cooldown: TimeInterval = 0.10) {
        guard let lease else { return }
        condition.lock()
        defer { condition.unlock() }
        guard var volume = volumes[lease.device], let deadline = volume.previews.removeValue(forKey: lease.id)
        else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now < deadline { volume.resumeAt = max(volume.resumeAt, min(now + cooldown, deadline)) }
        volumes[lease.device] = volume
        condition.broadcast()
    }

    func begin(on device: Int32) {
        condition.lock()
        volumes[device, default: Volume()].operations += 1
        condition.unlock()
    }

    func end(on device: Int32) {
        condition.lock()
        defer { condition.unlock() }
        guard var volume = volumes[device], volume.operations > 0 else { return }
        volume.operations -= 1
        volumes[device] = volume
        condition.broadcast()
    }

    func allowsBackgroundWork(on device: Int32) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return !isForegroundActive(on: device)
    }

    func discovering<T>(on device: Int32, _ perform: () throws -> T) rethrows -> T {
        condition.lock()
        discoveryDevices[device, default: 0] += 1
        condition.unlock()
        defer {
            condition.lock()
            if let count = discoveryDevices[device], count > 1 { discoveryDevices[device] = count - 1 }
            else { discoveryDevices.removeValue(forKey: device) }
            condition.broadcast()
            condition.unlock()
        }
        return try perform()
    }

    private func isForegroundActive(on device: Int32) -> Bool {
        guard var volume = volumes[device] else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        // An AVPlayer readiness or seek callback can remain pending. A
        // preview may delay disk reads briefly, then both operations proceed.
        volume.previews = volume.previews.filter { $0.value > now }
        if volume.operations > 0 || !volume.previews.isEmpty || volume.resumeAt > now {
            volumes[device] = volume
            return true
        }
        volumes.removeValue(forKey: device)
        return false
    }

    func wait(on device: Int32, yieldToDiscovery: Bool = false, checking check: () throws -> Void) throws {
        while true {
            try check()
            condition.lock()
            if (yieldToDiscovery && discoveryDevices[device] != nil) || isForegroundActive(on: device) {
                // A scan may be paused or cancelled while a preview is open.
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.025))
                condition.unlock()
            } else {
                condition.unlock()
                return
            }
        }
    }
}
