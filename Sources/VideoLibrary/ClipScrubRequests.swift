import Foundation

/// One preview decode at a time. While it runs, replace the pending time with
/// the newest pointer position so fast gestures do not build up a backlog.
@MainActor
final class ClipScrubRequests {
    private let clock = ContinuousClock()
    private var nextFrame: ContinuousClock.Instant?
    private var pending: Double?
    private var job: Task<Void, Never>?

    func offer(_ time: Double, interval: Duration, render: @escaping @MainActor (Double) async -> Void) {
        pending = time
        guard job == nil else { return }
        job = Task {
            defer { if !Task.isCancelled { job = nil } }
            while pending != nil && !Task.isCancelled {
                if let nextFrame, nextFrame > clock.now {
                    try? await clock.sleep(until: nextFrame)
                }
                guard !Task.isCancelled, let time = pending else { return }
                pending = nil
                nextFrame = clock.now.advanced(by: interval)
                await render(time)
            }
        }
    }

    func cancel() {
        job?.cancel()
        job = nil
        pending = nil
        nextFrame = nil
    }
}
