import CoreImage
import Foundation
import Vision

nonisolated enum VisionError: LocalizedError {
    case noSubject
    case noSelection
    case noDocument
    case modelUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noSubject: "No subject was found in this image."
        case .noSelection: "Nothing was found at that point. Try clicking closer to the object."
        case .noDocument: "No document or rectangle was found in this image."
        case .modelUnavailable(let s): s
        }
    }
}

/// Results of the one-pass analysis used for folder search, quality ranking and duplicate detection.
nonisolated struct ImageAnalysisResult: Sendable {
    var labels: [String] = []
    var text: String = ""
    var score: Float?
    var isUtility: Bool?
    var featurePrint: Data?
}

nonisolated enum VisionServices {
    // MARK: - Helpers

    @concurrent
    static func downscaled(_ image: CGImage, maxDimension: Int) async -> CGImage {
        downscaledSync(image, maxDimension: maxDimension)
    }

    static func downscaledSync(_ image: CGImage, maxDimension: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxDimension else { return image }
        let scale = Double(maxDimension) / Double(longest)
        // (Clamped first, so the edges don't fade to transparent.)
        let ci = CIImage(cgImage: image).clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1,
        ])
        let rect = CGRect(x: 0, y: 0, width: (Double(image.width) * scale).rounded(), height: (Double(image.height) * scale).rounded())
        return ImageDecoder.ciContext.createCGImage(ci, from: rect, format: .RGBA8,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) ?? image
    }

    /// An ordinary 8-bit sRGB copy of `image` in memory of its own (at most `maxDimension` on a side), for
    /// handing to the system's analyzers. They draw the picture to convert it, and a decoded HDR photo (floating
    /// point, in ImageIO's memory) read that way while Core Image reads it too has crashed Live Text, reading
    /// past the end of the picture.
    @concurrent
    static func plainCopy(_ image: CGImage, maxDimension: Int? = nil) async -> CGImage {
        plainCopySync(image, maxDimension: maxDimension)
    }

    static func plainCopySync(_ image: CGImage, maxDimension: Int? = nil) -> CGImage {
        let longest = max(image.width, image.height)
        let scale = maxDimension.map { min(1, Double($0) / Double(longest)) } ?? 1
        var ci = CIImage(cgImage: image)
        if scale < 1 {
            ci = ci.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        }
        let rect = CGRect(x: 0, y: 0, width: (Double(image.width) * scale).rounded(), height: (Double(image.height) * scale).rounded())
        return ImageDecoder.ciContext.createCGImage(ci.cropped(to: rect), from: rect, format: .RGBA8,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false) ?? image
    }

    // MARK: - Subjects & objects

    /// Mask (white = keep) of all foreground subjects, at the image's pixel size.
    @concurrent
    static func subjectMask(for image: CGImage) async throws -> CIImage {
        let handler = ImageRequestHandler(plainCopySync(image))
        guard let observation = try await handler.perform(GenerateForegroundInstanceMaskRequest()),
              !observation.allInstances.isEmpty
        else { throw VisionError.noSubject }
        let buffer = try observation.generateScaledMask(for: observation.allInstances, scaledToImageFrom: handler)
        return CIImage(cvPixelBuffer: buffer)
    }

    /// Mask of the subject instance under `point` (normalized, lower-left origin). Fallback for click-to-select.
    @concurrent
    static func instanceMask(for image: CGImage, at point: CGPoint) async throws -> CIImage {
        let handler = ImageRequestHandler(plainCopySync(image))
        guard let observation = try await handler.perform(GenerateForegroundInstanceMaskRequest()) else {
            throw VisionError.noSelection
        }
        var value = observation.allInstancesMask.pixel(at: NormalizedPoint(x: point.x, y: point.y))
        if value > 0, value < 1 { value *= 255 }
        let index = Int(value.rounded())
        guard index > 0, observation.allInstances.contains(index) else { throw VisionError.noSelection }
        let buffer = try observation.generateScaledMask(for: IndexSet(integer: index), scaledToImageFrom: handler)
        return CIImage(cvPixelBuffer: buffer)
    }

    /// A rough mask of each of the people Vision finds (the most prominent few), small and lower-left origin.
    @concurrent
    static func peopleMasks(for image: CGImage) async throws -> [CIImage] {
        guard let found = try await ImageRequestHandler(plainCopySync(image)).perform(GeneratePersonInstanceMaskRequest()) else { return [] }
        return try found.allInstances.map { CIImage(cvPixelBuffer: try found.generateMask(for: IndexSet(integer: $0))) }
    }

    /// Click-to-select segmentation (macOS 27): include/exclude points refine the selection. The request is
    /// iterative: it's run on the first point, then again after each point added (adding them all before the
    /// first run fails).
    @available(macOS 27, *)
    @concurrent
    static func objectMask(for image: CGImage, included: [CGPoint], excluded: [CGPoint]) async throws -> CIImage {
        guard let first = included.first else { throw VisionError.noSelection }
        let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: first.x, y: first.y))
        request.qualityLevel = .accurate
        switch await request.assetStatus {
        case .ready:
            break
        case .error(let error):
            throw error
        default:
            let progress = ProgressManager(totalCount: 1)
            try await request.downloadAssets(progress: progress.subprogress(assigningCount: 1))
        }
        let handler = ImageRequestHandler(plainCopySync(image))
        var observation = try await handler.perform(request)
        for p in included.dropFirst() {
            try request.addIncludedPoint(NormalizedPoint(x: p.x, y: p.y))
            observation = try await handler.perform(request)
        }
        for p in excluded {
            try request.addExcludedPoint(NormalizedPoint(x: p.x, y: p.y))
            observation = try await handler.perform(request)
        }
        guard let observation else { throw VisionError.noSelection }
        return CIImage(cgImage: try observation.cgImage)
    }

    /// Bounding box (pixel coordinates, lower-left origin) of the opaque part of a mask.
    static func maskBounds(_ mask: CIImage, imageSize: CGSize) -> CGRect? {
        let sample = 512.0
        let ext = mask.extent
        guard ext.width > 0, ext.height > 0 else { return nil }
        let scale = min(1, sample / max(ext.width, ext.height))
        // (Widened first by about a sample's size, so a thin mark on a big image isn't missed between samples.)
        let widened = scale < 0.5 ? mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: (0.5 / scale).rounded(.up)]) : mask
        let small = widened.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(ceil(ext.width * scale))
        let h = Int(ceil(ext.height * scale))
        let buffer = ImageDecoder.ciContext.renderGray(small, bounds: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where buffer[y * w + x] > 25 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // Bitmap rows are top-down; convert to lower-left origin and to the image's pixel size.
        let sx = imageSize.width / Double(w)
        let sy = imageSize.height / Double(h)
        let rect = CGRect(x: Double(minX) * sx, y: Double(h - 1 - maxY) * sy,
                          width: Double(maxX - minX + 1) * sx, height: Double(maxY - minY + 1) * sy)
        return rect.insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: imageSize)).integral
    }

    // MARK: - Understanding

    /// The faces in `image`: their boxes, normalized, Core Image's y up.
    @concurrent
    static func faceBoxes(_ image: CGImage) async -> [CGRect] {
        ((try? await DetectFaceRectanglesRequest().perform(on: image, orientation: nil)) ?? [])
            .map { $0.boundingBox.toImageCoordinates(CGSize(width: 1, height: 1), origin: .lowerLeft) }
    }

    /// The faces in `image`, each with its two eyes if they're found: 0...1 from the picture's top left.
    @concurrent
    static func facesWithEyes(_ image: CGImage) async -> [(box: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint])] {
        let unit = CGSize(width: 1, height: 1)
        func points(_ region: FaceObservation.Landmarks2D.Region) -> [CGPoint] {
            region.pointsInImageCoordinates(unit, origin: .lowerLeft).map { CGPoint(x: $0.x, y: 1 - $0.y) }
        }
        func center(_ region: FaceObservation.Landmarks2D.Region) -> CGPoint? {
            let p = points(region)
            guard !p.isEmpty else { return nil }
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        return ((try? await DetectFaceLandmarksRequest().perform(on: image, orientation: nil)) ?? []).map { face in
            let b = face.boundingBox.toImageCoordinates(unit, origin: .lowerLeft)
            let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            var eyes: [CGPoint]?
            var mouth: CGPoint?
            var outline: [CGPoint] = []
            if let marks = face.landmarks {
                if let a = center(marks.leftPupil) ?? center(marks.leftEye), let c = center(marks.rightPupil) ?? center(marks.rightEye) { eyes = [a, c] }
                mouth = center(marks.outerLips)
                outline = points(marks.faceContour)
            }
            return (box, eyes, mouth, outline)
        }
    }

    @concurrent
    static func hasFaces(_ image: CGImage) async -> Bool {
        !((try? await DetectFaceRectanglesRequest().perform(on: image, orientation: nil)) ?? []).isEmpty
    }

    @concurrent
    static func classify(_ image: CGImage) async -> [String] {
        guard let observations = try? await ClassifyImageRequest().perform(on: image, orientation: nil) else { return [] }
        return labels(from: observations)
    }

    static func labels(from observations: [ClassificationObservation]) -> [String] {
        observations
            .filter { $0.confidence >= 0.15 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(20)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
    }

    @concurrent
    static func recognizeText(_ image: CGImage, fast: Bool) async -> String {
        var request = RecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        request.automaticallyDetectsLanguage = true
        guard let observations = try? await request.perform(on: image, orientation: nil) else { return "" }
        return text(from: observations)
    }

    static func text(from observations: [RecognizedTextObservation]) -> String {
        observations
            .sorted { a, b in
                let ay = a.boundingBox.origin.y + a.boundingBox.height / 2
                let by = b.boundingBox.origin.y + b.boundingBox.height / 2
                if abs(ay - by) > 0.012 { return ay > by }
                return a.boundingBox.origin.x < b.boundingBox.origin.x
            }
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }

    @concurrent
    static func aesthetics(_ image: CGImage) async -> (score: Float, isUtility: Bool)? {
        guard let o = try? await CalculateImageAestheticsScoresRequest().perform(on: image, orientation: nil) else { return nil }
        return (o.overallScore, o.isUtility)
    }

    /// One pass of everything the folder index needs.
    @concurrent
    static func analyzeForIndex(_ image: CGImage) async -> ImageAnalysisResult {
        let handler = ImageRequestHandler(image)
        var ocr = RecognizeTextRequest()
        ocr.recognitionLevel = .fast
        ocr.usesLanguageCorrection = false
        var result = ImageAnalysisResult()
        if let (classes, text, aesthetic, print) = try? await handler.perform(
            ClassifyImageRequest(), ocr, CalculateImageAestheticsScoresRequest(), GenerateImageFeaturePrintRequest()
        ) {
            result.labels = labels(from: classes)
            result.text = self.text(from: text)
            result.score = aesthetic.overallScore
            result.isUtility = aesthetic.isUtility
            result.featurePrint = try? JSONEncoder().encode(print)
            return result
        }
        // A single failing request shouldn't sink the others.
        if let classes = try? await handler.perform(ClassifyImageRequest()) { result.labels = labels(from: classes) }
        if let text = try? await handler.perform(ocr) { result.text = self.text(from: text) }
        if let a = try? await handler.perform(CalculateImageAestheticsScoresRequest()) {
            result.score = a.overallScore
            result.isUtility = a.isUtility
        }
        if let p = try? await handler.perform(GenerateImageFeaturePrintRequest()) {
            result.featurePrint = try? JSONEncoder().encode(p)
        }
        return result
    }

    // MARK: - Geometry helpers

    /// How far to turn `image` clockwise to level it (degrees), or nil when there's nothing clear to go by. From all
    /// its straight lines together, as a camera would see them, and the horizon (Imaging/Straighten): a railing or a
    /// roof that slants because it recedes doesn't tilt it, and a horizon counts with people and palms in front.
    /// `focal`: the lens's focal length in the image's pixels, when it's known.
    ///
    /// (Vision's own horizon isn't asked. On 169 photos with the phone's motion sensor to check it by, it had an
    /// answer for fewer than half, and followed the longest roof, tram or railing: half its answers were off by
    /// more than 2.6°.)
    @concurrent
    static func straightenAngle(_ image: CGImage, focal: Double? = nil) async -> Double? {
        guard let planes = LevelPlanes(image) else { return nil }
        var level = IVLevel()
        guard iv_level(planes.gray, planes.warm, Int32(planes.width), Int32(planes.height), (focal ?? 0) * planes.scale, &level) == 1,
              level.margin >= surety(for: level.degrees) else { return nil }
        return level.degrees
    }

    /// The lens's focal length in the pixels of `proxy`, a small render of `d` with `edits`, uncropped; nil when the photo doesn't
    /// say, or when the picture has been squared up or tilted and isn't as the lens drew it any more.
    nonisolated static func focal(of d: DecodedImage, edits: EditState, in proxy: CGImage) -> Double? {
        guard edits.perspective == nil, edits.verticalTilt == nil, edits.horizontalTilt == nil,
              let focal = Quad.focal(from: d.properties, pixels: d.pixelSize) else { return nil }
        return focal * Double(max(proxy.width, proxy.height)) / Double(max(d.pixelSize.width, d.pixelSize.height))
    }

    /// How sure a turn has to be (`IVLevel.margin`): the more the further, since turning a picture that was fine is
    /// worse than leaving one a little off.
    nonisolated static func surety(for degrees: Double) -> Double { 0.2 + 0.03 * abs(degrees) }

    /// A small copy as the line finder takes it: how bright each pixel is, and how yellow against blue.
    private struct LevelPlanes {
        var gray: [UInt8], warm: [UInt8]
        let width: Int, height: Int, scale: Double

        init?(_ image: CGImage) {
            scale = min(1, 1024 / Double(max(image.width, image.height)))
            let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
            var pixels = [UInt8](repeating: 255, count: w * h * 4)
            let drew = pixels.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drew else { return nil }
            (width, height) = (w, h)
            gray = [UInt8](repeating: 0, count: w * h)
            warm = gray
            for i in 0..<(w * h) {
                let r = Int(pixels[i * 4]), g = Int(pixels[i * 4 + 1]), b = Int(pixels[i * 4 + 2])
                gray[i] = UInt8((r * 299 + g * 587 + b * 114 + 500) / 1000)
                warm[i] = UInt8(min(255, max(0, 128 + (r + g - 2 * b) / 4)))
            }
        }
    }

    @concurrent
    static func documentQuad(_ image: CGImage) async -> Quad? {
        guard let o = try? await DetectDocumentSegmentationRequest().perform(on: image, orientation: nil) else { return nil }
        func p(_ n: NormalizedPoint) -> CGPoint { CGPoint(x: n.x, y: n.y) }
        return Quad(topLeft: p(o.topLeft), topRight: p(o.topRight), bottomRight: p(o.bottomRight), bottomLeft: p(o.bottomLeft))
    }

    // MARK: - Similarity

    private static func decodePrints(_ prints: [(URL, Data)]) -> [(URL, FeaturePrintObservation)] {
        let decoder = JSONDecoder()
        return prints.compactMap { url, data in
            (try? decoder.decode(FeaturePrintObservation.self, from: data)).map { (url, $0) }
        }
    }

    static func distances(from reference: Data, to prints: [(URL, Data)]) -> [URL: Float] {
        guard let ref = try? JSONDecoder().decode(FeaturePrintObservation.self, from: reference) else { return [:] }
        var result: [URL: Float] = [:]
        for (url, print) in decodePrints(prints) {
            if let d = try? ref.distance(to: print) { result[url] = Float(d) }
        }
        return result
    }

    /// Groups images whose feature-print distance is below `threshold` (single-linkage via union-find).
    static func clusterDuplicates(_ prints: [(URL, Data)], threshold: Float) -> [[URL]] {
        let decoded = decodePrints(prints)
        let n = decoded.count
        guard n > 1 else { return [] }
        var parent = Array(0..<n)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        for i in 0..<n {
            for j in (i + 1)..<n {
                guard let d = try? decoded[i].1.distance(to: decoded[j].1), Float(d) < threshold else { continue }
                let a = find(i), b = find(j)
                if a != b { parent[b] = a }
            }
        }
        var groups: [Int: [URL]] = [:]
        for i in 0..<n { groups[find(i), default: []].append(decoded[i].0) }
        return groups.values.filter { $0.count > 1 }
    }
}
