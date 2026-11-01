import Foundation
import AppKit
import ImageIO
import Vision
import MiniCareCore

private struct PhotoBudgetReached: Error {}

enum PhotoAnalysis {
    private struct Candidate {
        let file: AnalysisFile
        let fingerprint: UInt64
        let aspect: Double

    }

    static func thumbnail(_ url: URL, maxSize: Int = 320) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    static func perceptualHash(_ image: CGImage) -> UInt64? {
        var pixels = [UInt8](repeating: 0, count: 9 * 8)
        let success = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard success else { return nil }
        var hash: UInt64 = 0
        for row in 0..<8 { for column in 0..<8 {
            if pixels[row * 9 + column] > pixels[row * 9 + column + 1] { hash |= UInt64(1) << (row * 8 + column) }
        } }
        return hash
    }

    private static func feature(_ image: CGImage) throws -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFit
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.first as? VNFeaturePrintObservation
    }

    static func scan(_ root: URL, progress: ScanProgress) throws -> AnalysisResult {
        var result = AnalysisResult(root: root)
        var candidates: [Candidate] = []
        var buckets: [UInt16: [Int]] = [:]
        var neighbors: [[Int]] = []
        let features = NSCache<NSNumber, VNFeaturePrintObservation>()
        features.countLimit = 64
        let extensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "bmp"]
        do {
            let stats = try FileAnalysis.walk(root, progress: progress) { file in
                result.visited += 1
                guard extensions.contains(file.url.pathExtension.lowercased()) else { return }
                guard candidates.count < 2000 else { result.limited = true; throw PhotoBudgetReached() }
                do { try autoreleasepool {
                    guard let image = thumbnail(file.url), let hash = perceptualHash(image) else { result.skipped += 1; return }
                    guard FileIdentity(file.url) == file.identity else { result.skipped += 1; return }
                    let aspect = Double(image.width) / Double(max(1, image.height))
                    let bands = (0..<8).map { UInt16($0 << 8) | UInt16((hash >> ($0 * 8)) & 0xff) }
                    var potential = Set<Int>()
                    for band in bands { potential.formUnion(buckets[band] ?? []) }
                    let matches = potential.sorted().filter { index in
                        let candidate = candidates[index]
                        return (candidate.fingerprint ^ hash).nonzeroBitCount <= 7 && abs(candidate.aspect - aspect) < 0.08
                    }
                    var observation: VNFeaturePrintObservation?
                    var confirmed: [Int] = []
                    // Bound expensive neural comparisons for flat-color images and large bursts.
                    if matches.count > 64 { result.limited = true }
                    for index in matches.prefix(64) {
                        try Task.checkCancellation()
                        if observation == nil { observation = try feature(image) }
                        guard FileIdentity(candidates[index].file.url) == candidates[index].file.identity else { continue }
                        var other = features.object(forKey: NSNumber(value: index))
                        if other == nil, let previous = thumbnail(candidates[index].file.url) {
                            other = try feature(previous)
                            if let other { features.setObject(other, forKey: NSNumber(value: index)) }
                        }
                        guard let observation, let other else { continue }
                        var distance: Float = 0
                        try observation.computeDistance(&distance, to: other)
                        if distance < 0.12 { confirmed.append(index) }
                    }
                    let index = candidates.count
                    candidates.append(Candidate(file: file, fingerprint: hash, aspect: aspect))
                    if let observation { features.setObject(observation, forKey: NSNumber(value: index)) }
                    neighbors.append(confirmed)
                    for other in confirmed { neighbors[other].append(index) }
                    for band in bands { buckets[band, default: []].append(index) }
                    if index % 20 == 0 { progress.set("已分析 \(index + 1) 张照片 · 最多 2,000 张/次") }
                } } catch is CancellationError { throw CancellationError() }
                catch { result.skipped += 1 }
            }
            result.visited = stats.0; result.skipped += stats.1
        } catch is PhotoBudgetReached { result.limited = true }
        catch is CancellationError { result.cancelled = true }
        // Greedy groups require a direct match to a fixed representative, avoiding
        // transitive A≈B≈C chains that might place dissimilar A and C together.
        var assigned = Set<Int>()
        for index in candidates.indices {
            if assigned.contains(index) { continue }
            let others = neighbors[index].filter { !assigned.contains($0) }
            guard !others.isEmpty else { continue }
            let group = [index] + others
            assigned.formUnion(group)
            result.groups.append(FileGroup(id: candidates[index].file.id, files: group.map { candidates[$0].file }, evidence: "感知摘要候选 + Vision 特征距离 < 0.12；请逐张核对"))
            if result.groups.count >= 150 { result.limited = true; break }
        }
        return result
    }
}
