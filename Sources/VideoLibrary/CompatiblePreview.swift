import AppKit
import Foundation
import SwiftUI

enum CompatibleOpeningFrames {
    struct Frame {
        let image: NSImage
        let duration: Double?
    }

    private final class Entry {
        let frame: Frame
        init(_ frame: Frame) { self.frame = frame }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 12
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private static func key(_ file: Video, _ time: Double?) -> NSString {
        "\(file.url.path):\(file.fileRevision):\((time ?? 0).bitPattern)" as NSString
    }

    static func image(for file: Video, at time: Double?) -> Frame? {
        cache.object(forKey: key(file, time))?.frame
    }

    static func store(_ image: NSImage, duration: Double?, for file: Video, at time: Double?) {
        let cost = Int(image.size.width * image.size.height) * 4
        cache.setObject(Entry(Frame(image: image, duration: duration)), forKey: key(file, time), cost: cost)
    }

    static func removeAll() { cache.removeAllObjects() }
}

enum CompatiblePreview {
    private static let scrubRate = 5.0
    private static let scrubWidth = 384
    private static let prefetchLimit = 120.0
    private static let ffmpegInput = ["-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe", "-filter_threads", "1"]

    private struct MediaInfo: Decodable {
        struct Item: Decodable {
            let duration: String?
            let tags: [String: String]?
        }
        let streams: [Item]
        let format: Item?
    }

    static var isAvailable: Bool { executable("ffmpeg") != nil }

    static func duration(for url: URL) async -> Double? {
        if hasMatroskaExtension(url), let duration = await probeDuration(for: url, headerOnly: true) {
            return duration
        }
        return await probeDuration(for: url)
    }

    private static func probeDuration(for url: URL, headerOnly: Bool = false) async -> Double? {
        let probe = headerOnly ? ["-nofind_stream_info"] : []
        guard let data = await run("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file,pipe"
        ] + probe + ["-select_streams", "V:0",
            "-show_entries", "stream=index,duration:stream_tags=DURATION:format=duration", "-of", "json", url.path
        ]), let info = try? JSONDecoder().decode(MediaInfo.self, from: data), let stream = info.streams.first else { return nil }
        // Many Matroska/WebM streams carry the video duration in a per-track
        // tag. The whole container can be longer when only audio remains.
        let taggedVideoDuration = hasMatroskaExtension(url) ? timestampSeconds(stream.tags?["DURATION"]) : nil
        return [stream.duration.flatMap(Double.init), taggedVideoDuration, info.format?.duration.flatMap(Double.init)].compactMap { $0 }
            .first { $0.isFinite && $0 > 0 }
    }

    private static func timestampSeconds(_ text: String?) -> Double? {
        guard let text else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hours = UInt(parts[0]), let minutes = UInt(parts[1]), minutes < 60,
              let seconds = Double(parts[2]), (0..<60).contains(seconds) else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }

    static func frame(for url: URL, at time: Double, width: Int = 340) async -> NSImage? {
        guard time.isFinite, time >= 0 else { return nil }
        if let image = await decodeFrame(for: url, start: time, width: width, decoderThreads: 1, priority: .utility) {
            return image
        }
        // Near the end of a sparse video, there may be only a preceding frame.
        guard time > 0 else { return nil }
        return await decodeFrame(for: url, start: time, width: width, decoderThreads: 1, priority: .utility,
                                 accurate: false)
    }

    static func scrubSlot(at time: Double, duration: Double) -> Int {
        guard time.isFinite, time >= 0, duration.isFinite, duration > 0 else { return 0 }
        let last = min(Double(Int32.max), max(0, ceil(duration * scrubRate) - 1))
        return Int(min(last, max(0, (time * scrubRate).rounded())))
    }

    static func scrubFrame(for url: URL, slot: Int, duration: Double) async -> NSImage? {
        await timelineFrame(for: url, at: scrubPosition(for: slot), duration: duration,
                            width: scrubWidth, decoderThreads: 4)
    }

    static func scrubPosition(for slot: Int) -> Double { Double(slot) / scrubRate }

    static func timelineFrame(for url: URL, at time: Double, duration: Double?, width: Int = 960,
                              decoderThreads: Int = 2, priority: TaskPriority = .userInitiated) async -> NSImage? {
        guard time.isFinite, time >= 0 else { return nil }
        let end = duration.flatMap { $0.isFinite && $0 > 0 && time > 0 && time >= $0 - 0.015 ? $0 : nil }
        if end == nil, let image = await decodeFrame(for: url, start: time, width: width,
                                                    decoderThreads: decoderThreads, priority: priority) {
            return image
        }
        let cutoff = end ?? time
        guard cutoff > 0, !Task.isCancelled else { return nil }
        // An accurate forward seek has no output between the last frame and EOF.
        // Decode a bounded window and keep its newest frame instead of seeking to a keyframe.
        for window in [0.5, 2, 8] {
            if let image = await decodeFrame(for: url, start: max(0, cutoff - window), through: cutoff,
                                             width: width, decoderThreads: decoderThreads, priority: priority) {
                return image
            }
            if cutoff <= window || Task.isCancelled { break }
        }
        return nil
    }

    private static func scale(to width: Int) -> String {
        "scale='min(iw,\(width))':'min(ih,\(width))':force_original_aspect_ratio=decrease:force_divisible_by=2:flags=fast_bilinear"
    }

    private static func hasMatroskaExtension(_ url: URL) -> Bool {
        ["mkv", "webm"].contains(url.pathExtension.lowercased())
    }

    private static func decodeFrame(for url: URL, start: Double, through end: Double? = nil,
                                    width: Int, decoderThreads: Int, priority: TaskPriority,
                                    accurate: Bool = true) async -> NSImage? {
        var input = ffmpegInput + ["-ss", String(start)]
        if let end { input += ["-t", String(end - start + 0.001)] }
        if !accurate { input += ["-noaccurate_seek"] }
        let filter = scale(to: width) + (end == nil ? "" : ",reverse")
        let output = ["-map", "0:V:0", "-frames:v", "1", "-vf", filter,
                      "-c:v", "mjpeg", "-q:v", "3", "-threads", "1", "-f", "image2pipe", "pipe:1"]
        let media = ["-threads", String(decoderThreads), "-i", url.path] + output
        // Seeking beyond the opening frame still uses full stream timing.
        if start == 0, end == nil, hasMatroskaExtension(url),
           let data = await run("ffmpeg", input + ["-nofind_stream_info"] + media, priority: priority),
           let image = NSImage(data: data) {
            return image
        }
        return await run("ffmpeg", input + media, priority: priority).flatMap(NSImage.init(data:))
    }

    static func scrubFrames(for url: URL, duration: Double) -> AsyncStream<(Int, Data)>? {
        guard duration > 0, duration <= prefetchLimit, let path = executable("ffmpeg") else { return nil }
        let filter = "fps=\(Int(scrubRate)):start_time=0:round=near," + scale(to: scrubWidth)
        let arguments = ffmpegInput + ["-threads", "3", "-i", url.path, "-map", "0:V:0",
            "-vf", filter, "-frames:v", String(Int(ceil(duration * scrubRate))), "-c:v", "mjpeg",
            "-q:v", "5", "-threads", "1", "-f", "mpjpeg", "pipe:1"]
        return AsyncStream { stream in
            let command = CatalogCommand()
            let task = Task.detached(priority: .utility) {
                var parser = MultipartPreviewFrames()
                defer { stream.finish() }
                _ = try? command.run(path, arguments: arguments, timeout: 15, onOutput: { chunk in
                    parser.read(chunk) { stream.yield(($0, $1)) }
                })
            }
            stream.onTermination = { _ in
                command.cancel()
                task.cancel()
            }
        }
    }

    private static func executable(_ tool: String) -> String? {
        ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].lazy
            .map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func run(_ tool: String, _ arguments: [String], priority: TaskPriority = .utility) async -> Data? {
        guard !Task.isCancelled, let path = executable(tool) else { return nil }
        let command = CatalogCommand()
        return await withTaskCancellationHandler {
            await Task.detached(priority: priority) {
                try? command.run(path, arguments: arguments, timeout: 10, progress: nil)
            }.value
        } onCancel: {
            command.cancel()
        }
    }
}

private struct MultipartPreviewFrames {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private var buffer = Data()
    private var length: Int?
    private var index = 0
    private var invalid = false

    mutating func read(_ data: Data, frame: (Int, Data) -> Void) {
        guard !invalid else { return }
        buffer.append(data)
        while true {
            if let length {
                guard buffer.count >= length else { return }
                frame(index, Data(buffer.prefix(length)))
                buffer.removeFirst(length)
                index += 1
                self.length = nil
            } else {
                guard let end = buffer.range(of: Self.headerEnd) else {
                    if buffer.count > 1024 { invalid = true; buffer = Data() }
                    return
                }
                let header = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let field = "content-length: "
                guard let line = header.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix(field) }),
                      let count = Int(line.dropFirst(field.count)), (1...256_000).contains(count) else {
                    invalid = true
                    buffer = Data()
                    return
                }
                buffer.removeSubrange(..<end.upperBound)
                length = count
            }
        }
    }
}

/// Give the frame strip precedence under the pointer. At an edge, the outer
/// preview can handle scrolls that cannot move the strip any further.
struct PreviewStripWheel: NSViewRepresentable {
    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) {}

    final class WheelView: NSView {
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.scrollStrip(event) == true ? nil : event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        private func scrollStrip(_ event: NSEvent) -> Bool {
            guard let window, event.window == nil || event.window === window,
                  let scroll = enclosingScrollView,
                  let document = scroll.documentView else { return false }
            let clip = scroll.contentView
            let location = event.window == nil ? window.convertPoint(fromScreen: NSEvent.mouseLocation) : event.locationInWindow
            guard clip.bounds.contains(clip.convert(location, from: nil)),
                  document.bounds.width > clip.bounds.width + 1 else { return false }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let delta = abs(dx) >= abs(dy) ? dx : dy
            let origin = clip.bounds.origin
            let minX = document.bounds.minX
            let maxX = document.bounds.maxX - clip.bounds.width
            let x = min(maxX, max(minX, origin.x - delta * (event.hasPreciseScrollingDeltas ? 1 : 24)))
            guard abs(origin.x - x) > 0.01 else { return false }
            clip.scroll(to: NSPoint(x: x, y: origin.y))
            scroll.reflectScrolledClipView(clip)
            return true
        }
    }
}
