import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

private struct Observation: Encodable {
    let label: String
    let score: Float
}

private struct Frame: Encodable {
    let time: Double
    let labels: [Observation]
    var jpeg: String? = nil
    var vision: String? = nil
    var window: Int? = nil
}

private struct Analysis: Encodable {
    var duration: Double? = nil
    var frames: [Frame] = []
    var missed = 0
    var error: String? = nil
}

private final class BufferedTagMedia: NSObject, AVAssetResourceLoaderDelegate {
    private static let limit = 16 * 1024 * 1024
    private static let queue = DispatchQueue(label: "local.videolibrary.tag-media", qos: .utility)
    private let bytes: Data
    private let type: UTType
    let asset: AVURLAsset

    init?(url: URL) {
        let ext = url.pathExtension.lowercased()
        guard url.path.hasPrefix("/Volumes/"), ["mp4", "m4v", "mov"].contains(ext),
              let type = UTType(filenameExtension: ext) else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...off_t(Self.limit)).contains(info.st_size),
              let bytes = try? file.read(upToCount: Int(info.st_size)), bytes.count == info.st_size,
              let address = URL(string: "videolocator-tag-buffer://video/input.\(ext)") else { return nil }
        self.bytes = bytes
        self.type = type
        self.asset = AVURLAsset(url: address)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: Self.queue)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let information = request.contentInformationRequest {
            information.contentType = type.identifier
            information.contentLength = Int64(bytes.count)
            information.isByteRangeAccessSupported = true
        }
        if let data = request.dataRequest {
            let offset = max(data.currentOffset, data.requestedOffset)
            guard let begin = Int(exactly: offset), let requested = Int(exactly: data.requestedOffset),
                  (0...bytes.count).contains(begin), (0...begin).contains(requested),
                  data.requestedLength >= 0 else {
                request.finishLoading(with: CocoaError(.fileReadCorruptFile))
                return true
            }
            let remaining = max(0, data.requestedLength - (begin - requested))
            let length = data.requestsAllDataToEndOfResource ? bytes.count - begin
                : min(remaining, bytes.count - begin)
            if length > 0 { data.respond(with: bytes[begin..<(begin + length)]) }
        }
        request.finishLoading()
        return true
    }
}

private func write<T: Encodable>(_ value: T, using encoder: JSONEncoder) {
    guard var data = try? encoder.encode(value) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

@main
struct VisualWorker {
    private struct TagSampleRequest: Decodable {
        let path: String
        let times: [Double]?
        var dense: Bool? = nil
        var vision: Bool? = nil
    }

    static func main() async {
        let encoder = JSONEncoder()
        let actions = CommandLine.arguments.contains("--action-frames")
        let embeddings = actions || CommandLine.arguments.contains("--embedding-frames")
        let streamFrames = embeddings && CommandLine.arguments.contains("--stream-frames")
        let tagSamples = CommandLine.arguments.contains("--tag-sample-frames")
        let shotSampling = embeddings && !actions && !tagSamples && CommandLine.arguments.contains("--shot-sampling")
        let sceneLabels = !actions && (!embeddings || CommandLine.arguments.contains("--scene-labels"))
        if CommandLine.arguments.contains("--identifiers") {
            let request = VNClassifyImageRequest()
            print((try? request.supportedIdentifiers())?.joined(separator: "\n") ?? "")
            return
        }
        while let line = readLine() {
            let result: Analysis
            do {
                let data = Data(line.utf8)
                let request = tagSamples ? try JSONDecoder().decode(TagSampleRequest.self, from: data) : nil
                let path = try request?.path ?? JSONDecoder().decode(String.self, from: data)
                result = try await analyze(URL(fileURLWithPath: path), embeddings: embeddings, sceneLabels: sceneLabels, actions: actions,
                                           sampleTimes: request?.times, denseSamples: request?.dense == true,
                                           includeVision: request?.vision == true,
                                           batchGeneration: tagSamples, shotSampling: shotSampling,
                                           emitFrame: streamFrames ? { write($0, using: encoder) } : nil)
            } catch {
                result = Analysis(error: error.localizedDescription)
            }
            write(result, using: encoder)
        }
    }

    private static func analyze(_ url: URL, embeddings: Bool, sceneLabels: Bool, actions: Bool, sampleTimes: [Double]?,
                                denseSamples: Bool, includeVision: Bool,
                                batchGeneration: Bool, shotSampling: Bool,
                                emitFrame: ((Frame) -> Void)?) async throws -> Analysis {
        if batchGeneration, let buffered = BufferedTagMedia(url: url) {
            let result = try? await analyzeAsset(buffered.asset, embeddings: embeddings, sceneLabels: sceneLabels,
                                                 actions: actions, sampleTimes: sampleTimes, denseSamples: denseSamples,
                                                 includeVision: includeVision,
                                                 batchGeneration: true, shotSampling: false,
                                                 emitFrame: emitFrame)
            withExtendedLifetime(buffered) {}
            if let result, result.error == nil { return result }
        }
        return try await analyzeAsset(AVURLAsset(url: url), embeddings: embeddings, sceneLabels: sceneLabels,
                                      actions: actions, sampleTimes: sampleTimes, denseSamples: denseSamples,
                                      includeVision: includeVision,
                                      batchGeneration: batchGeneration, shotSampling: shotSampling,
                                      emitFrame: emitFrame)
    }

    private static func analyzeAsset(_ asset: AVURLAsset, embeddings: Bool, sceneLabels: Bool, actions: Bool, sampleTimes: [Double]?,
                                     denseSamples: Bool, includeVision: Bool,
                                     batchGeneration: Bool, shotSampling: Bool,
                                     emitFrame: ((Frame) -> Void)?) async throws -> Analysis {
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return Analysis(error: "无法读取视频时长") }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 384, height: 384)
        generator.requestedTimeToleranceBefore = sampleTimes == nil ? CMTime(seconds: 0.18, preferredTimescale: 600) : .zero
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let count = actions ? max(1, Int(ceil(min(duration, 1200) / 5))) :
                    max(1, min(240, Int(ceil(min(duration, 480) / 2))))
        var result = Analysis(duration: duration)
        var captured = 0
        var failure: String?
        let centers: [Double]
        if let sampleTimes {
            centers = sampleTimes.filter { $0.isFinite && $0 >= 0 && $0 < duration }
        } else if denseSamples {
            // Keep the original centers and read between them, including
            // the two edges. A shifted grid alone would lose prior hits.
            let step = duration / Double(count)
            centers = (0...(2 * count)).map {
                step * min(Double(count) - 0.25, max(0.25, Double($0) / 2))
            }
        } else {
            centers = (0..<count).map { duration * (Double($0) + 0.5) / Double(count) }
        }
        if shotSampling, let emitFrame, duration > LongVideoSampling.minimumDuration {
            let classifier = sceneLabels ? SceneClassifier() : nil
            var lastScene: (sample: LongVideoSampling.Sample, labels: [Observation])?
            for begin in stride(from: 0, to: centers.count, by: LongVideoSampling.batchSize) {
                let end = min(begin + LongVideoSampling.batchSize, centers.count)
                let window = Array(centers[begin..<end])
                let sampled = await LongVideoSampling.frames(in: window, with: generator)
                result.missed += window.count - sampled.lazy.filter(\.isAnchor).count
                for frame in sampled {
                    let output: Frame? = autoreleasepool {
                        let image = trimLetterbox(frame.image)
                        guard let jpeg = encode(image) else { return nil }
                        var labels: [Observation] = []
                        if frame.isAnchor, let classifier {
                            if let lastScene, frame.time - lastScene.sample.time <= 4,
                               frame.distance(to: lastScene.sample) < 0.025 {
                                labels = lastScene.labels
                            } else if let observed = try? classifier.describe(image) {
                                labels = observed
                                lastScene = (frame, observed)
                            }
                        }
                        return Frame(time: frame.time, labels: labels, jpeg: jpeg)
                    }
                    if let output {
                        emitFrame(output)
                        captured += 1
                    } else {
                        result.missed += 1
                    }
                }
            }
            if captured == 0 { result.error = "没有可以分析的视频画面" }
            return result
        }
        if batchGeneration, let emitFrame {
            let featurePrint = includeVision ? VNGenerateImageFeaturePrintRequest() : nil
            featurePrint?.revision = VNGenerateImageFeaturePrintRequestRevision2
            let times = centers.map { CMTime(seconds: $0, preferredTimescale: 60_000) }
            for await frame in generator.images(for: times) {
                switch frame {
                case .success(_, let image, let actual):
                    let output: Frame? = autoreleasepool {
                        guard actual.seconds.isFinite, actual.seconds >= 0, let jpeg = encode(trimLetterbox(image))
                        else { return nil }
                        return Frame(time: actual.seconds, labels: [], jpeg: jpeg,
                                     vision: printFeatures(featurePrint, jpeg: jpeg))
                    }
                    if let output {
                        emitFrame(output)
                        captured += 1
                    } else { result.missed += 1 }
                case .failure(_, let error):
                    if failure == nil { failure = error.localizedDescription }
                    result.missed += 1
                }
            }
            if captured == 0 { result.error = failure ?? "没有可以分析的视频画面" }
            return result
        }
        for (index, center) in centers.enumerated() {
            for offset in (actions ? [-2.0, 0.0, 2.0] : [0.0]) {
            let seconds = max(0, min(max(0, duration - 0.01), center + offset))
            do {
                let (image, actual) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
                if actual.seconds.isFinite, actual.seconds >= 0 {
                    let frame: Frame = try autoreleasepool {
                        let content = trimLetterbox(image)
                        let jpeg = embeddings ? encode(content) : nil
                        if embeddings && jpeg == nil {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        // Classifier failure must not discard a usable model input.
                        let labels = sceneLabels ? (embeddings ? (try? SceneClassifier().describe(content)) ?? []
                                                               : try SceneClassifier().describe(content)) : []
                        return Frame(time: actual.seconds, labels: labels, jpeg: jpeg, window: actions ? index : nil)
                    }
                    captured += 1
                    if let emitFrame { emitFrame(frame) } else { result.frames.append(frame) }
                } else {
                    result.missed += 1
                }
            } catch {
                if failure == nil { failure = error.localizedDescription }
                result.missed += 1
            }
            }
        }
        if captured == 0 { result.error = failure ?? "没有可以分析的视频画面" }
        return result
    }

    private static func printFeatures(_ request: VNGenerateImageFeaturePrintRequest?, jpeg: String) -> String? {
        guard let request, let data = Data(base64Encoded: jpeg),
              (try? VNImageRequestHandler(data: data).perform([request])) != nil,
              let result = request.results?.first, result.elementType == .float, result.elementCount == 768
        else { return nil }
        return result.data.base64EncodedString()
    }

    private static func encode(_ image: CGImage) -> String? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.86
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data).base64EncodedString()
    }

    private final class SceneClassifier {
        private let scene = VNClassifyImageRequest()
        private let people = VNDetectHumanRectanglesRequest()
        private let faces = VNDetectFaceRectanglesRequest()

        func describe(_ image: CGImage) throws -> [Observation] {
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([scene])
            var labels = (scene.results ?? []).filter { $0.confidence >= 0.13 }
                .prefix(20).map { Observation(label: $0.identifier, score: $0.confidence) }
            guard (try? handler.perform([people, faces])) != nil else { return labels }
            if let person = people.results?.map(\.confidence).max(), person >= 0.55 {
                labels.append(Observation(label: "local_person", score: min(0.92, person)))
                if (people.results?.filter { $0.confidence >= 0.55 }.count ?? 0) >= 2 {
                    labels.append(Observation(label: "local_group", score: 0.88))
                }
            }
            if let face = faces.results?.map(\.confidence).max(), face >= 0.65 {
                labels.append(Observation(label: "local_face", score: min(0.92, face)))
            }
            if let closeUp = faces.results?.filter({
                $0.confidence >= 0.55 && $0.boundingBox.height >= 0.30
            }).map({ $0.boundingBox.height }).max() {
                labels.append(Observation(label: "local_face_close_up", score: Float(min(0.99, 0.54 + closeUp * 0.45))))
            }
            return labels
        }
    }

    private static func trimLetterbox(_ image: CGImage) -> CGImage {
        let size = 48
        var pixels = [UInt8](repeating: 0, count: size * size)
        let cuts: (Int, Int)? = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size,
                                          bitsPerComponent: 8, bytesPerRow: size,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            func dark(_ row: Int) -> Bool {
                bytes[(row * size)..<((row + 1) * size)].filter { $0 <= 12 }.count >= 46
            }
            let first = (0..<10).prefix(while: dark).count
            let last = (0..<10).prefix { dark(size - 1 - $0) }.count
            return (first, last)
        }
        guard let (first, last) = cuts, first >= 2, last >= 2,
              first < 10, last < 10, abs(first - last) <= 2 else { return image }
        let crop = Int(Double(min(first, last) - 1) / Double(size) * Double(image.height))
        return image.cropping(to: CGRect(x: 0, y: crop, width: image.width,
                                         height: image.height - 2 * crop)) ?? image
    }
}
