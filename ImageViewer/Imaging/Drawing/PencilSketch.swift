import CoreGraphics
import CoreImage
import Foundation
import os
import Vision

/// The Pencil Sketch and Colored Pencil filters (`FilterPreset.pencil`, `.coloredPencil`): the picture drawn on
/// paper stroke by stroke (PencilDrawing.c), in graphite or with a set of colored pencils.
///
/// A drawing is made once, from the picture at one size of its own (`side(for:shownAt:)`), and kept (`Drawings`);
/// its strokes are then put on paper at whatever size is wanted. So the window, a closer look and the saved copy
/// show the same strokes, and only the first of them waits for the drawing.
nonisolated enum PencilSketch {
    /// What a drawing is made from.
    struct Model {
        let picture: CIImage
        /// The pencils' size: 1 for a whole picture about 2,000 pixels long.
        let unit: CGFloat
        /// Whether the drawing is worth keeping (a tile's, or a video frame's, isn't).
        let keeps: Bool
        /// Whether faces are looked for, to be drawn with a finer pencil (a tile is too small for it to show).
        let findsFaces: Bool

        init(picture: CIImage, unit: CGFloat, keeps: Bool, findsFaces: Bool = true) {
            self.picture = picture
            self.unit = unit
            self.keeps = keeps
            self.findsFaces = findsFaces
        }

        /// A video frame (or a piece of a picture): drawn from itself, smaller, since there are many of them.
        /// `side`: the whole frame's long side.
        init(frame: CIImage, side: CGFloat) {
            let s = min(1, PencilSketch.frameSide / max(side, 1))
            picture = s < 1 ? frame.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
                .cropped(to: CGRect(x: frame.extent.minX * s, y: frame.extent.minY * s, width: max(1, (frame.extent.width * s).rounded()),
                                    height: max(1, (frame.extent.height * s).rounded()))) : frame
            unit = min(1, max(PencilSketch.leastUnit, side * s / EditRenderer.seenSide))
            keeps = false
            findsFaces = true
        }
    }

    /// How large a tile's drawing is made.
    static let tileSide: CGFloat = 600
    static let frameSide: CGFloat = 1280
    /// The finest pencils that still make strokes.
    static let leastUnit: CGFloat = 0.5

    static func isTile(_ maxDimension: CGFloat?) -> Bool { maxDimension.map { $0 <= tileSide } ?? false }

    /// The long side of a picture of this shape that has a drawing's worth of paper: as much as a 4:3 picture as
    /// long as one fitted to a window has, so a panorama isn't drawn with pencils as thick as its people.
    private static func fullSide(for size: CGSize) -> CGFloat {
        let long = max(size.width, size.height), short = max(1, min(size.width, size.height)), seen = EditRenderer.seenSide
        return min(2 * seen, max(seen, (seen * seen * 0.75 * long / short).squareRoot().rounded()))
    }

    /// The long side a picture of `size` is drawn at, when it's wanted at `maxDimension` (nil: its own size).
    static func side(for size: CGSize, shownAt maxDimension: CGFloat?) -> CGFloat {
        isTile(maxDimension) ? min(maxDimension ?? tileSide, max(size.width, size.height)) : min(max(size.width, size.height), fullSide(for: size))
    }

    static func unit(side: CGFloat, of size: CGSize) -> CGFloat { min(1, max(leastUnit, side / fullSide(for: size))) }

    /// `input` drawn, from `model` (the same picture at the drawing's size). The result stays within white: a
    /// drawing on paper, so an HDR photo comes out in standard range. Where `input` is see-through there's no paper.
    ///
    /// The drawing is made here and now, not when Core Image asks for its pixels: a render holds its context's lock,
    /// and everything else that draws waits for it. (Made inside one, it waited for Vision, Vision for a thread, and
    /// every thread for that lock: the app stopped for good.) `sizeOnly`: for a picture that's asked how large it is
    /// and never rendered, nothing is drawn.
    static func apply(_ input: CIImage, from model: Model, colored: Bool, sizeOnly: Bool = false) -> CIImage {
        let ext = input.extent, from = model.picture.extent
        guard !ext.isInfinite, !from.isInfinite, ext.width >= 1, ext.height >= 1, from.width >= 8, from.height >= 8 else { return input }
        let page = Page(model, colored: colored)
        if !sizeOnly {
            page.draw()
            // (Out of memory: the picture as it is, not an empty one that a save would put in its place.)
            guard page.drawn != nil else { return input }
        }
        guard let drawn = try? DrawingProcessor.apply(withExtent: ext.integral, inputs: nil, arguments: ["page": page, "extent": CIVector(cgRect: ext.integral)]) else { return input }
        return drawn.applyingFilter("CISRGBToneCurveToLinear")
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: input]).cropped(to: ext)
    }

    /// The drawings made last, to be put on paper again.
    static let drawings = Drawings()

    /// A finished drawing.
    final class Drawing: @unchecked Sendable {
        let strokes: OpaquePointer
        init(_ strokes: OpaquePointer) { self.strokes = strokes }
        deinit { iv_drawing_free(strokes) }
        var count: Int { Int(iv_drawing_stroke_count(strokes)) }
    }

    final class Drawings: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [(key: [UInt64], drawing: Drawing)] = []
        /// How many have been made (the self-test's, to see that one is made once).
        private var count = 0
        var made: Int { lock.withLock { count } }

        /// The drawing of `model`, made if it isn't kept. One at a time (each uses every core), so that the window's
        /// picture and the full-size one after it don't both make it. Faces are looked for with nothing locked: it
        /// takes a free thread, and those waiting for the lock aren't.
        func drawing(of model: Model, colored: Bool) -> Drawing? {
            let ext = model.picture.extent.integral, w = Int(ext.width), h = Int(ext.height)
            guard let pixels = PencilSketch.pixels(of: model.picture, ext) else { return nil }
            func faces() -> [Float]? { model.findsFaces ? PencilSketch.faces(in: pixels, w, h) : [] }
            guard model.keeps else { return PencilSketch.draw(pixels, w, h, unit: model.unit, faces: faces() ?? [], colored: colored) }
            let key = [UInt64(w), UInt64(h), colored ? 1 : 0, UInt64(model.unit * 4096), PencilSketch.hash(pixels)]
            if let hit = lock.withLock({ keptDrawing(key) }) { return hit }
            let found = faces()
            return lock.withLock {
                if let hit = keptDrawing(key) { return hit }
                guard let made = PencilSketch.draw(pixels, w, h, unit: model.unit, faces: found ?? [], colored: colored) else { return nil }
                count += 1
                // (Not kept when Vision didn't answer in time: the next one has its faces.)
                guard found != nil else { return made }
                kept.insert((key, made), at: 0)
                if kept.count > 2 { kept.removeLast() }
                return made
            }
        }

        /// (With `lock` held.)
        private func keptDrawing(_ key: [UInt64]) -> Drawing? {
            guard let i = kept.firstIndex(where: { $0.key == key }) else { return nil }
            let hit = kept.remove(at: i)
            kept.insert(hit, at: 0)
            return hit.drawing
        }
    }

    /// (Its own: it's used from within another's render.)
    private static let context = CIContext(options: [.cacheIntermediates: false, .name: "PencilSketch"])

    /// The picture in sRGB, on white where it's see-through, top row first.
    private static func pixels(of picture: CIImage, _ ext: CGRect) -> [UInt8]? {
        let w = Int(ext.width), h = Int(ext.height)
        guard w >= 8, h >= 8 else { return nil }
        // (Cut off at white before the color space is changed: Core Image darkens an HDR picture to fit otherwise.)
        let flat = picture.applyingFilter("CIColorClamp").composited(over: CIImage(color: .white).cropped(to: ext))
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        pixels.withUnsafeMutableBytes {
            context.render(flat, toBitmap: $0.baseAddress!, rowBytes: w * 4, bounds: ext, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        return pixels
    }

    private static func hash(_ pixels: [UInt8]) -> UInt64 {
        pixels.withUnsafeBytes { raw in
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            for word in raw.bindMemory(to: UInt64.self) { h = (h ^ word) &* 0x9E37_79B9_7F4A_7C15; h ^= h >> 29 }
            return h
        }
    }

    private static func draw(_ pixels: [UInt8], _ w: Int, _ h: Int, unit: CGFloat, faces: [Float], colored: Bool) -> Drawing? {
        pixels.withUnsafeBufferPointer { p in
            iv_drawing_make(p.baseAddress!, Int32(w), Int32(h), Int32(w * 4), Float(unit), faces, Int32(faces.count / 4), colored ? 1 : 0)
        }.map(Drawing.init)
    }

    /// How many times Vision didn't answer in time (the self-test's).
    static let unanswered = OSAllocatedUnfairLock(initialState: 0)

    /// How long a drawing waits for Vision to find the faces, in seconds (it takes about 0.05).
    private static let facesWait = 3.0

    /// Each face's center, width and height in pixels, y down, one after the other; nil when Vision doesn't answer
    /// in time. It works on Swift's own threads, of which there are as many as cores, and when every one of them is
    /// busy with a render it can't start: so it's asked from a thread apart, and not waited for without end.
    private static func faces(in pixels: [UInt8], _ w: Int, _ h: Int) -> [Float]? {
        let answer = OSAllocatedUnfairLock<[Float]?>(initialState: nil), answered = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let found = findFaces(in: pixels, w, h)
            answer.withLock { $0 = found }
            answered.signal()
        }
        guard answered.wait(timeout: .now() + facesWait) == .success else {
            unanswered.withLock { $0 += 1 }
            return nil
        }
        return answer.withLock { $0 }
    }

    private static func findFaces(in pixels: [UInt8], _ w: Int, _ h: Int) -> [Float] {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else { return [] }
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).flatMap { f -> [Float] in
            let b = f.boundingBox
            return [Float(b.midX) * Float(w), Float(1 - b.midY) * Float(h), Float(b.width) * Float(w), Float(b.height) * Float(h)]
        }
    }

    /// A drawing for one render.
    private final class Page: NSObject, @unchecked Sendable {
        private let model: Model, colored: Bool, lock = NSLock()
        private var drawing: Drawing?
        init(_ model: Model, colored: Bool) {
            self.model = model
            self.colored = colored
        }
        func draw() {
            let made = PencilSketch.drawings.drawing(of: model, colored: colored)
            lock.withLock { drawing = made }
        }
        /// nil when it wasn't drawn before the render (never made here, inside one).
        var drawn: Drawing? { lock.withLock { drawing } }
    }

    private final class DrawingProcessor: CIImageProcessorKernel {
        override class var outputFormat: CIFormat { .BGRA8 }

        override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
            guard let page = arguments?["page"] as? Page, let whole = (arguments?["extent"] as? CIVector)?.cgRectValue, let drawing = page.drawn else {
                throw CocoaError(.coderInvalidValue)
            }
            let r = output.region, w = Int(r.width), h = Int(r.height), out = output.baseAddress.assumingMemoryBound(to: UInt8.self)
            guard iv_drawing_render(drawing.strokes, Int32(whole.width), Int32(whole.height), Int32(r.minX - whole.minX), Int32(whole.maxY - r.maxY),
                                    Int32(w), Int32(h), out, Int32(output.bytesPerRow)) != 0 else { throw CocoaError(.coderInvalidValue) }
            for y in 0..<h {
                let row = out + y * output.bytesPerRow
                for x in 0..<w { let t = row[x * 4]; row[x * 4] = row[x * 4 + 2]; row[x * 4 + 2] = t }
            }
        }
    }
}
