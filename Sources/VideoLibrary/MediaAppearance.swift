import AppKit
import AVFoundation
import Darwin
import SwiftUI

struct Tabler: View {
    let name: String
    var size: CGFloat = 16

    var body: some View {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Tabler/tabler-\(name).svg"),
           let icon = NSImage(contentsOf: url) {
            Image(nsImage: icon)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

struct LibraryActionLabel: View {
    let title: String
    let icon: String

    var body: some View {
        Label { Text(title) } icon: { Tabler(name: icon, size: 14) }
    }
}

/// Shared treatment for action buttons; navigation, thumbnails and links keep
/// their own lightweight styles so their hit areas and semantics stay intact.
struct LibraryButtonStyle: ButtonStyle {
    enum Emphasis { case primary, secondary }
    var emphasis: Emphasis = .secondary
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let destructive = configuration.role == .destructive
        let primary = emphasis == .primary
        let foreground: Color = primary ? .white : destructive ? .red : .primary
        let fill: Color = primary ? LibraryPalette.primaryAction : LibraryPalette.surface
        let height: CGFloat = controlSize == .small || controlSize == .mini ? 27 : 32
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return configuration.label
            .font(.system(size: controlSize == .small || controlSize == .mini ? 12 : 13, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(minHeight: height)
            .foregroundStyle(foreground)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(primary ? Color.clear : (destructive ? Color.red.opacity(0.35) : LibraryPalette.rule)))
            .opacity(!isEnabled ? 0.48 : configuration.isPressed ? 0.72 : 1)
            .contentShape(shape)
    }
}

struct LibraryInput: View {
    let placeholder: String
    @Binding var text: String
    let icon: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Tabler(name: icon, size: 14).foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityLabel(placeholder)
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focused ? LibraryPalette.accent : LibraryPalette.rule, lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

func videoTime(_ time: Double?) -> String {
    guard let time, time.isFinite, time >= 0 else { return "—" }
    let seconds = Int(time)
    return seconds >= 3600
        ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        : String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

extension Video {
    var fileRevision: String { "\(device):\(inode):\(sizeBytes):\(modifiedNs):\(changedNs)" }
    // Only native device numbers can participate in macOS disk scheduling.
    var mountedVolumeDevice: Int32? { folder.hasPrefix("/Volumes/") ? Int32(exactly: device) : nil }

    mutating func updateFileRevision(from other: Video) {
        device = other.device
        inode = other.inode
        sizeBytes = other.sizeBytes
        modifiedNs = other.modifiedNs
        changedNs = other.changedNs
    }

    func checkedURL() throws -> URL {
        guard try fileForPreview().fileRevision == fileRevision else { throw Self.previewUnavailable }
        return url
    }

    private static var previewUnavailable: CatalogError {
        CatalogError(text: "视频已移动、变更，或素材磁盘不可用。请重新扫描文件夹。")
    }

    func fileForPreview() throws -> Video {
        let url = self.url
        let path = url.path
        // Foundation canonicalizes some legitimate macOS aliases (for example
        // /private/tmp to /tmp) when standardizing URLs. Compare both paths in
        // that same representation, then still reject any real symlink.
        let standardizedPath = url.standardizedFileURL.path
        let root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.path
        guard standardizedPath.hasPrefix(root + "/") else { throw Self.previewUnavailable }
        let stamp: VideoFileStamp
        do {
            stamp = try VideoFileStamp.read(path, rejectPathSymlinks: true)
        } catch let error as POSIXError where error.code == .ELOOP || error.code == .ENOTSUP || error.code == .EINVAL {
            // Preserve Foundation's handling of system aliases such as /tmp.
            guard url.resolvingSymlinksInPath().path == standardizedPath,
                  let resolvedStamp = try? VideoFileStamp.read(path) else { throw Self.previewUnavailable }
            stamp = resolvedStamp
        } catch {
            throw Self.previewUnavailable
        }
        var observed = self
        observed.device = stamp.device
        observed.inode = UInt64(bitPattern: stamp.inode)
        observed.sizeBytes = stamp.size
        observed.modifiedNs = stamp.modified
        observed.changedNs = stamp.changed
        return observed
    }
}

actor BackgroundPreviewSlots {
    static let shared = BackgroundPreviewSlots()

    private struct Request {
        let id: UUID
        let device: Int32?
        let coverKey: String?
        let interactive: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var active = 0
    private var occupiedVolumes: Set<Int32> = []
    private var occupiedCovers: Set<String> = []
    private var waiting: [Request] = []

    func acquire(on device: Int32?, coverKey: String? = nil, interactive: Bool = false) async -> Bool {
        while !Task.isCancelled {
            if let device, !DiskReadPriority.shared.allowsBackgroundWork(on: device) {
                // A drive yielding to its player must not use a slot needed by
                // thumbnails on other drives or the internal disk.
                try? await Task.sleep(for: .milliseconds(25))
                continue
            }
            guard await acquireSlot(on: device, coverKey: coverKey, interactive: interactive) else { return false }
            if !Task.isCancelled && (device.map { DiskReadPriority.shared.allowsBackgroundWork(on: $0) } ?? true) {
                return true
            }
            release(on: device, coverKey: coverKey)
        }
        return false
    }

    private func acquireSlot(on device: Int32?, coverKey: String?, interactive: Bool) async -> Bool {
        let request = UUID()
        return await withTaskCancellationHandler {
            if Task.isCancelled { return false }
            if active < 3 && available(device, coverKey: coverKey) {
                reserve(device, coverKey: coverKey)
                return true
            }
            return await withCheckedContinuation {
                let next = Request(id: request, device: device, coverKey: coverKey, interactive: interactive, continuation: $0)
                if interactive, let index = waiting.firstIndex(where: { !$0.interactive }) {
                    waiting.insert(next, at: index)
                } else {
                    waiting.append(next)
                }
            }
        } onCancel: {
            Task { await self.cancel(request) }
        }
    }

    func release(on device: Int32?, coverKey: String? = nil) {
        active -= 1
        if let device { occupiedVolumes.remove(device) }
        if let coverKey { occupiedCovers.remove(coverKey) }
        if let index = waiting.firstIndex(where: { available($0.device, coverKey: $0.coverKey) }) {
            let request = waiting.remove(at: index)
            reserve(request.device, coverKey: request.coverKey)
            request.continuation.resume(returning: true)
        }
    }

    private func available(_ device: Int32?, coverKey: String?) -> Bool {
        (device.map { !occupiedVolumes.contains($0) } ?? true)
            && (coverKey.map { !occupiedCovers.contains($0) } ?? true)
    }

    private func reserve(_ device: Int32?, coverKey: String?) {
        active += 1
        if let device { occupiedVolumes.insert(device) }
        if let coverKey { occupiedCovers.insert(coverKey) }
    }

    private func cancel(_ request: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == request }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }
}

enum ThumbnailCache {
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 240
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    private static let chosenCovers: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private static let covers: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private static let unavailableCovers: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 256
        return cache
    }()
    private static let slots = BackgroundPreviewSlots.shared
    private static let timescale: CMTimeScale = 600

    static func removeAll() {
        images.removeAllObjects()
        covers.removeAllObjects()
        chosenCovers.removeAllObjects()
        unavailableCovers.removeAllObjects()
        CompatibleOpeningFrames.removeAll()
    }

    static func cached(_ video: Video, at time: Double?, cover: Bool = false) -> NSImage? {
        if cover, let time, time == video.customCoverTime {
            return cachedSelectedCover(video, at: time)
        }
        let exact = images.object(forKey: key(video, time) as NSString)
        guard cover, exact == nil else { return exact }
        return covers.object(forKey: key(video, time, cover: true) as NSString)
    }

    private static func key(_ video: Video, _ time: Double?, cover: Bool = false) -> String {
        let position = time.map { String(CMTime(seconds: $0, preferredTimescale: timescale).value) } ?? "auto"
        let kind = cover ? "cover" : "frame"
        return "\(video.url.path):\(video.fileRevision):\(kind):\(position)"
    }

    private static func selectedCoverKey(_ video: Video, _ time: Double) -> String {
        "\(video.url.path):\(video.fileRevision):\(time.bitPattern)"
    }

    static func cachedSelectedCover(_ video: Video, at time: Double) -> NSImage? {
        chosenCovers.object(forKey: selectedCoverKey(video, time) as NSString)
    }

    static func loadSelectedCover(_ video: Video, at time: Double) async -> NSImage? {
        guard time.isFinite, time >= 0 else { return nil }
        let identity = selectedCoverKey(video, time)
        let key = identity as NSString
        if let image = chosenCovers.object(forKey: key) { return image }
        if let until = unavailableCovers.object(forKey: key), until.timeIntervalSinceNow > 0 { return nil }
        let device = video.mountedVolumeDevice
        guard !Task.isCancelled, await slots.acquire(on: device, coverKey: identity) else { return nil }
        let result = await decodeSelectedCover(video, at: time, key: key)
        await slots.release(on: device, coverKey: identity)
        return result
    }

    private static func decodeSelectedCover(_ video: Video, at time: Double, key: NSString) async -> NSImage? {
        if let image = chosenCovers.object(forKey: key) { return image }
        if let until = unavailableCovers.object(forKey: key), until.timeIntervalSinceNow > 0 { return nil }
        guard !Task.isCancelled, let url = try? video.checkedURL() else { return nil }
        let generator = generator(for: AVURLAsset(url: url))
        defer { generator.cancelAllCGImageGeneration() }
        generator.maximumSize = CGSize(width: 256, height: 160)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame: NSImage?
        if let native = await image(generator, at: CMTime(seconds: time, preferredTimescale: 60_000)) {
            frame = NSImage(cgImage: native, size: .zero)
        } else {
            frame = await CompatiblePreview.timelineFrame(for: url, at: time, duration: video.duration,
                                                           width: 256, priority: .utility)
        }
        guard !Task.isCancelled else { return nil }
        if let frame {
            chosenCovers.setObject(frame, forKey: key, cost: Int(frame.size.width * frame.size.height) * 4)
        } else {
            unavailableCovers.setObject(NSDate(timeIntervalSinceNow: 15), forKey: key)
        }
        return frame
    }

    private static func generator(for asset: AVAsset) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 340, height: 200)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        return generator
    }

    private static func cache(_ frame: CGImage, for keys: [String], cover: Bool = false) -> NSImage {
        let image = NSImage(cgImage: frame, size: .zero)
        let storage = cover ? covers : images
        for key in keys {
            storage.setObject(image, forKey: key as NSString, cost: frame.bytesPerRow * frame.height)
        }
        return image
    }

    private static func image(_ generator: AVAssetImageGenerator, at time: CMTime) async -> CGImage? {
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return try? await generator.image(at: time).image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    static func load(_ video: Video, at seconds: Double?, cover: Bool = false,
                     interactive: Bool = false) async -> NSImage? {
        if cover, let seconds, seconds == video.customCoverTime {
            let frame = await loadSelectedCover(video, at: seconds)
            if frame != nil || Task.isCancelled { return frame }
            return await load(video, at: nil, cover: true)
        }
        if let image = cached(video, at: seconds, cover: cover) { return image }
        let device = video.mountedVolumeDevice
        guard !Task.isCancelled, await slots.acquire(on: device, interactive: interactive) else { return nil }
        let result = await decode(video, at: seconds, cover: cover)
        await slots.release(on: device)
        return result
    }

    private static func decode(_ video: Video, at seconds: Double?, cover: Bool) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cached(video, at: seconds, cover: cover) { return image }
        guard let file = try? video.fileForPreview(), file.sizeBytes == video.sizeBytes else { return nil }
        let revisionMatches = file.fileRevision == video.fileRevision
        // A safe file on a remounted disk can show a generic cover while its
        // recorded timestamps are stale. Marked times still require a match.
        guard cover || revisionMatches else { return nil }
        let requestedTime = revisionMatches ? seconds : nil
        if let image = cached(file, at: requestedTime, cover: cover) { return image }

        let generator = generator(for: AVURLAsset(url: file.url))
        if cover { generator.maximumSize = CGSize(width: 256, height: 160) }
        defer { generator.cancelAllCGImageGeneration() }
        if let requestedTime {
            let exactKey = key(file, requestedTime)
            if let frame = await image(generator, at: CMTime(seconds: requestedTime, preferredTimescale: timescale)),
               !Task.isCancelled { return cache(frame, for: [exactKey]) }
            if !Task.isCancelled, let frame = await fallbackFrame(file.url, at: requestedTime, keys: [exactKey]) { return frame }
        }
        guard cover, !Task.isCancelled else { return nil }
        let coverKey = key(file, requestedTime, cover: true)
        if let existing = covers.object(forKey: coverKey as NSString) { return existing }
        let start = file.duration.flatMap { $0.isFinite && $0 > 0 ? min($0 * 0.20, 3) : nil } ?? 0.8
        for position in [start, 0] {
            guard !Task.isCancelled else { return nil }
            if let frame = await image(generator, at: CMTime(seconds: position, preferredTimescale: timescale)),
               !Task.isCancelled { return cache(frame, for: [coverKey], cover: true) }
        }
        for position in [start, 0] {
            guard !Task.isCancelled else { return nil }
            if let frame = await fallbackFrame(file.url, at: position, keys: [coverKey], cover: true) { return frame }
        }
        return nil
    }

    /// Reopen and validate the file once per visible group, then emit images as they decode.
    static func loadStrip(_ video: Video, at times: [Double], nativeAsset: AVAsset?, allowDiskReads: Bool,
                          receive: @MainActor (Double, NSImage) -> Void) async {
        var requests: [CMTimeValue: [Double]] = [:]
        for seconds in times {
            if Task.isCancelled { return }
            if let image = images.object(forKey: key(video, seconds) as NSString) {
                await receive(seconds, image)
            } else {
                let tick = CMTime(seconds: seconds, preferredTimescale: timescale).value
                requests[tick, default: []].append(seconds)
            }
        }
        guard allowDiskReads, !requests.isEmpty else { return }
        let device = video.mountedVolumeDevice
        guard !Task.isCancelled, await slots.acquire(on: device, interactive: true) else { return }
        let priority = DiskReadPriority.shared
        let lease = priority.beginPreview(on: device)
        await decodeStrip(video, requests: requests, nativeAsset: nativeAsset, receive: receive)
        priority.endPreview(lease, cooldown: 0)
        await slots.release(on: device)
    }

    private static func decodeStrip(_ video: Video, requests pending: [CMTimeValue: [Double]], nativeAsset: AVAsset?,
                                    receive: @MainActor (Double, NSImage) -> Void) async {
        guard !Task.isCancelled, let url = try? video.checkedURL() else { return }
        var requests = pending
        let positions = requests.keys.sorted().map { CMTime(value: $0, timescale: timescale) }
        if let nativeAsset {
            let generator = generator(for: nativeAsset)
            generator.maximumSize = CGSize(width: 224, height: 126)
            defer { generator.cancelAllCGImageGeneration() }
            for await result in generator.images(for: positions) {
                if Task.isCancelled { return }
                guard case let .success(requested, frame, _) = result else { continue }
                let tick = CMTimeConvertScale(requested, timescale: timescale, method: .default).value
                guard let seconds = requests.removeValue(forKey: tick) else { continue }
                let image = cache(frame, for: seconds.map { key(video, $0) })
                for position in seconds { await receive(position, image) }
            }
            if !requests.isEmpty {
                let tolerance = CMTime(seconds: 2, preferredTimescale: timescale)
                generator.requestedTimeToleranceBefore = tolerance
                generator.requestedTimeToleranceAfter = tolerance
                for tick in requests.keys.sorted() {
                    if Task.isCancelled { return }
                    guard let frame = await image(generator, at: CMTime(value: tick, timescale: timescale)),
                          !Task.isCancelled, let seconds = requests.removeValue(forKey: tick) else { continue }
                    let image = cache(frame, for: seconds.map { key(video, $0) })
                    for position in seconds { await receive(position, image) }
                }
            }
        }
        guard CompatiblePreview.isAvailable else { return }
        for (_, seconds) in requests.sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { return }
            guard let time = seconds.first,
                  let image = await fallbackFrame(url, at: time, keys: seconds.map { key(video, $0) }),
                  !Task.isCancelled else { continue }
            for position in seconds { await receive(position, image) }
        }
    }

    private static func fallbackFrame(_ url: URL, at time: Double, keys: [String], cover: Bool = false) async -> NSImage? {
        guard let image = await CompatiblePreview.frame(for: url, at: time, width: cover ? 256 : 340),
              !Task.isCancelled else { return nil }
        return cache(image, for: keys, cover: cover)
    }

    private static func cache(_ image: NSImage, for keys: [String], cover: Bool = false) -> NSImage {
        let storage = cover ? covers : images
        let cost = Int(image.size.width * image.size.height) * 4
        for key in keys { storage.setObject(image, forKey: key as NSString, cost: cost) }
        return image
    }
}

private struct DeferredThumbnailReads: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var defersThumbnailReads: Bool {
        get { self[DeferredThumbnailReads.self] }
        set { self[DeferredThumbnailReads.self] = newValue }
    }
}

struct MediaThumbnail: View {
    let video: Video
    var time: Double? = nil
    var allowDiskReads = true
    var interactive = false
    @Environment(\.defersThumbnailReads) private var defersReads
    @State private var image: NSImage?
    @State private var imageFile: String?
    @State private var loadedIdentity: String?

    var body: some View {
        let requestedTime = time ?? video.coverTime
        let cover = time == nil
        let file = "\(video.id)-\(video.fileRevision)"
        let hasSelectedCover = cover && video.customCoverTime != nil
        let identity = "\(file)-\(requestedTime ?? -1)-\(cover)-\(hasSelectedCover)"
        ThumbnailImage(image: imageFile == file ? image : nil)
            .task(id: "\(identity)-\(defersReads)-\(allowDiskReads)", priority: .utility) {
                guard !Task.isCancelled, loadedIdentity != identity else { return }
                if let cached = ThumbnailCache.cached(video, at: requestedTime, cover: cover) {
                    imageFile = file
                    image = cached
                    loadedIdentity = identity
                    return
                }
                if imageFile != file {
                    imageFile = file
                    image = cover ? ThumbnailCache.cached(video, at: nil, cover: true) : nil
                    loadedIdentity = nil
                }
                guard allowDiskReads, !defersReads else { return }
                let generated = await ThumbnailCache.load(video, at: requestedTime, cover: cover, interactive: interactive)
                if !Task.isCancelled, let generated {
                    image = generated
                    loadedIdentity = identity
                }
            }
    }
}

struct ThumbnailImage: View {
    let image: NSImage?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                LibraryPalette.canvas
                if let image {
                    Image(nsImage: image).resizable()
                        .scaledToFit()
                } else {
                    Tabler(name: "movie", size: min(18, proxy.size.height * 0.52))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .accessibilityHidden(true)
    }
}
