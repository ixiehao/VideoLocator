import AVFoundation
import CoreGraphics

enum LongVideoSampling {
    // Match the storage cutoff in Index/embedding_search.py. Keep extra
    // decoding in short, ordered batches and only score selected frames.
    static let minimumDuration: Double = 480
    static let batchSize = 16

    struct Sample {
        let time: Double
        let image: CGImage
        let isAnchor: Bool
        private let colors: [UInt8]

        init(time: Double, image: CGImage, isAnchor: Bool = true) {
            self.time = time
            self.image = image
            self.isAnchor = isAnchor
            let width = 16, height = 12
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            colors = pixels.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return [] }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return (0..<bytes.count).compactMap { $0 % 4 == 3 ? nil : bytes[$0] }
            }
        }

        var hasPicture: Bool {
            // Avoid favoring fades to black over an actual insert.
            colors.filter { $0 > 24 }.count * 10 > colors.count
        }

        func distance(to other: Sample) -> Double {
            guard !colors.isEmpty, colors.count == other.colors.count else { return 0 }
            let sum = zip(colors, other.colors).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            return Double(sum) / Double(colors.count * 255)
        }
    }

    static func frames(in anchors: [Double], with generator: AVAssetImageGenerator) async -> [Sample] {
        guard !anchors.isEmpty else { return [] }
        let centers = zip(anchors, anchors.dropFirst()).flatMap { left, right in [left, (left + right) / 2] } + anchors.suffix(1)
        let times = centers.map { CMTime(seconds: $0, preferredTimescale: 600) }
        let positions = Dictionary(uniqueKeysWithValues: times.enumerated().map { ($1, $0) })
        var decoded = [Sample?](repeating: nil, count: times.count)
        for await frame in generator.images(for: times) {
            guard case .success(let requested, let image, let actual) = frame,
                  actual.seconds.isFinite, actual.seconds >= 0, let index = positions[requested] else { continue }
            decoded[index] = Sample(time: actual.seconds, image: image, isAnchor: index.isMultiple(of: 2))
        }
        // If the batch decoder declines an anchor, retry that time with the
        // single-image API before omitting it from the uniform coverage.
        for i in stride(from: 0, to: times.count, by: 2) where decoded[i] == nil {
            if let (image, actual) = try? await generator.image(at: times[i]),
               actual.seconds.isFinite, actual.seconds >= 0 {
                decoded[i] = Sample(time: actual.seconds, image: image)
            }
        }
        return select(decoded)
    }

    private static func select(_ frames: [Sample?]) -> [Sample] {
        let anchors = stride(from: 0, to: frames.count, by: 2).map { frames[$0] }
        var alternatives: [(sample: Sample, strength: Double, position: Int)] = []
        for i in anchors.indices.dropLast() {
            guard let probe = frames[i * 2 + 1], probe.hasPicture else { continue }
            let neighbours = [anchors[i], anchors[i + 1]].compactMap { $0 }
            let difference = neighbours.map { probe.distance(to: $0) }.min() ?? 1
            let crossing = neighbours.count == 2 ? neighbours[0].distance(to: neighbours[1]) : 0
            let strength = difference - 0.25 * crossing
            if strength >= 0.105 || neighbours.count < 2 {
                alternatives.append((probe, strength, i))
            }
        }
        // Keep the uniform anchors, with a fixed allowance for distinct
        // inserts to avoid dropping a whole scene in busy sections.
        let extra = alternatives.sorted { ($0.strength, -$0.position) > ($1.strength, -$1.position) }
            .prefix(5).map(\.sample)
        var seen: Set<Double> = []
        return (anchors.compactMap { $0 } + extra).filter { seen.insert($0.time).inserted }.sorted { $0.time < $1.time }
    }
}
