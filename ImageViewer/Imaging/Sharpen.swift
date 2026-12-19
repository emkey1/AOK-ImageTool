import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Image ▸ Fix Blur, on this Mac: camera shake or soft focus taken out by Restormer (MIT,
/// github.com/swz30/Restormer), and faces restored by GFPGAN v1.4 (Apache-2.0, github.com/TencentARC/GFPGAN).
/// They're converted to Core ML by scripts/convert-sharpen-models.sh and installed per user like the other
/// models. (NAFNet was tried first: on some pictures it gave colored noise, and it roughened sharp photos.)
nonisolated enum BlurFixer {
    /// What kind of blur to take out of the whole picture.
    enum Blur: String, CaseIterable, Identifiable, Codable, Sendable {
        case focus, shake, none

        var id: String { rawValue }

        var title: String {
            switch self {
            case .focus: "Out of Focus"
            case .shake: "Camera Shake"
            case .none: "None"
            }
        }

        var model: ImageModel? {
            switch self {
            case .focus: BlurFixer.focusModel
            case .shake: BlurFixer.shakeModel
            case .none: nil
            }
        }
    }

    struct Options: Codable, Equatable, Sendable {
        var blur = Blur.focus
        /// 0...1: how much of the sharpened picture replaces the original.
        var blurStrength = 1.0
        var faces = true
        var faceStrength = 0.6

        /// What can run: what's chosen and installed.
        var available: Options {
            var o = self
            if blur.model?.isInstalled != true { o.blur = .none }
            o.faces = faces && BlurFixer.faceModel.isInstalled
            return o
        }

        var doesSomething: Bool { (blur != .none && blurStrength > 0) || (faces && faceStrength > 0) }

        /// The choice used last (Fix Blur starts from it).
        static var last: Options {
            get {
                UserDefaults.standard.data(forKey: PrefKey.fixBlur).flatMap { try? JSONDecoder().decode(Options.self, from: $0) } ?? Options()
            }
            set { Prefs.set(try? JSONEncoder().encode(newValue), PrefKey.fixBlur) }
        }
    }

    enum Failure: LocalizedError {
        case nothingToDo, cancelled, failed

        var errorDescription: String? {
            switch self {
            case .nothingToDo: "Choose a kind of blur or Faces (and get its model) first."
            case .cancelled: "Fixing the blur was cancelled."
            case .failed: "The blur couldn't be fixed."
            }
        }
    }

    static let shakeModel = ImageModel(purpose: "camera shake", folder: "Shake", modelName: "Shake.mlmodelc", side: 384, fix: .shake)
    static let focusModel = ImageModel(purpose: "focus", folder: "Focus", modelName: "Focus.mlmodelc", side: 384, fix: .focus)
    static let faceModel = ImageModel(purpose: "face restoration", folder: "Faces", modelName: "Faces.mlmodelc", side: 512)
    static let blurModelName = "Restormer"
    static let facesModelName = "GFPGAN"
    /// Both blur models are one download (see `DownloadableModel.fixBlur`).
    static var blurModelsInstalled: Bool { shakeModel.isInstalled && focusModel.isInstalled }

    /// Installs the blur models from a folder holding Shake.mlmodelc and Focus.mlmodelc (the converter's
    /// output folder, or the download's).
    static func installBlurModels(from folder: URL) throws {
        try shakeModel.install(from: folder)
        try focusModel.install(from: folder)
    }

    static func removeBlurModels() throws {
        try shakeModel.remove()
        try focusModel.remove()
    }
    /// How much neighboring tiles overlap; they're blended across it (a tile's edges see less around them).
    static let tileOverlap = 48
    #if DEBUG
    /// What the last run did (for `-fixBlur`): tiles kept as they were, the share of pixels faded back, the share
    /// taken from the brightness run, and the tiles run a second time.
    nonisolated(unsafe) static var lastStats = (tiles: 0, keptTiles: 0, partlyBack: 0.0, allBack: 0.0, moved: 0.0, brightness: 0.0, secondTiles: 0)
    nonisolated(unsafe) static var lastRaw: CGImage?
    #endif
    /// GFPGAN's face template (FFHQ, 512 × 512, top-left origin): the eyes, the nose and the mouth's corners.
    static let template: [CGPoint] = [CGPoint(x: 192.98, y: 239.95), CGPoint(x: 318.90, y: 240.19), CGPoint(x: 256.63, y: 314.02),
                                      CGPoint(x: 201.26, y: 371.41), CGPoint(x: 313.09, y: 371.15)]

    /// `picture` with its camera shake taken out and its faces restored, as `options` say. `progress` gets
    /// 0...1 and returns true to cancel.
    @concurrent
    static func fix(_ picture: CGImage, _ options: Options, progress: (@Sendable (Double) -> Bool)? = nil) async throws -> CGImage {
        let options = options.available
        guard options.doesSomething else { throw Failure.nothingToDo }
        let size = CGSize(width: picture.width, height: picture.height)
        let rect = CGRect(origin: .zero, size: size)
        // (8-bit buffers can't use an extended-range space, such as an HDR photo's.)
        let pictureSpace = picture.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let space = CGColorSpaceCreateCopyWithStandardRange(pictureSpace)
        let original = CIImage(cgImage: picture)
        var result = original
        let blurShare = options.blur != .none && options.faces ? 0.85 : 1.0
        if let model = options.blur.model, options.blurStrength > 0 {
            let sharp = try await deblur(picture, with: model, space: space) { progress?(blurShare * $0) ?? false }
            result = blend(CIImage(cgImage: sharp), over: original, amount: options.blurStrength)
        }
        if options.faces, options.faceStrength > 0 {
            if progress?(blurShare) == true { throw Failure.cancelled }
            result = try await restoreFaces(result, size: size, space: space, strength: options.faceStrength)
        }
        // (The models make every pixel opaque: a see-through picture keeps its own transparency.)
        if ![.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo) {
            result = result.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: rect), kCIInputMaskImageKey: original,
            ])
        }
        let deep = picture.bitsPerComponent > 8
        guard let made = EditRenderer.shared.context.createCGImage(result.cropped(to: rect), from: rect, format: deep ? .RGBAh : .RGBA8,
                                                                   colorSpace: pictureSpace)
        else { throw Failure.failed }
        return made
    }

    private static func blend(_ top: CIImage, over bottom: CIImage, amount: Double) -> CIImage {
        amount >= 0.999 ? top : top.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: bottom, kCIInputTimeKey: 1 - amount])
    }

    // MARK: Blur

    /// A blur model over the whole picture in overlapping tiles, each blended into the ones before it.
    ///
    /// Given colors, Restormer sometimes makes things up: Out of Focus painted dark blotches into the smooth
    /// lavenders of an album cover (out of the faint grain any picture has, in fp32 as in fp16), and on the test
    /// photos it roughened a fox's orange fur and a hummingbird's flowers; given the brightness alone, it didn't.
    /// But it sharpens best seeing the colors (about 1 dB closer on photos blurred by hand). So each tile runs on
    /// the colors, and a tile the model changed far beyond its own detail (`needsSecondOpinion`) runs again on its
    /// brightness alone; where the colors' run changed the brightness far more than that run did, that run's
    /// result is taken (`secondOpinion`), added to the picture's own colors. Other tiles run once: on a detailed
    /// photo the model's real sharpening is large too, but in step with the detail it sharpens.
    private static func deblur(_ picture: CGImage, with model: ImageModel, space: CGColorSpace,
                               progress: (@Sendable (Double) -> Bool)?) async throws -> CGImage {
        enum Runs { case colors, brightness, both }
        #if DEBUG
        // (To compare: AOK_BLUR_COLOR=1 runs only on the colors, as before 1.16; AOK_BLUR_BRIGHTNESS=1 only on the
        // brightness; AOK_BLUR_EVERY_TILE=1 runs every tile twice.)
        let env = ProcessInfo.processInfo.environment
        let runs: Runs = env["AOK_BLUR_COLOR"] != nil ? .colors : env["AOK_BLUR_BRIGHTNESS"] != nil ? .brightness : .both
        let everyTile = env["AOK_BLUR_EVERY_TILE"] != nil
        #else
        let runs = Runs.both, everyTile = false
        #endif
        let gray = runs == .colors ? nil : brightness(of: picture, space: space)
        let grayImage = gray?.makeImage()
        guard let first = runs == .brightness ? grayImage : picture, runs == .colors || grayImage != nil else { throw Failure.failed }
        let n = model.side, w = picture.width, h = picture.height
        func starts(_ length: Int) -> [Int] {
            guard length > n else { return [0] }
            var s = Array(stride(from: 0, to: length - n, by: n - tileOverlap))
            s.append(length - n)
            return s
        }
        let xs = starts(w), ys = starts(h)
        func canvas() throws -> CGContext {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.failed }
            ctx.interpolationQuality = .none
            return ctx
        }
        let main = try canvas(), second = runs == .both ? try canvas() : nil
        let tw = min(n, w), th = min(n, h)
        /// The tile of `source` at (x, y), and the model's result for it.
        func run(_ source: CGImage, _ x: Int, _ y: Int, again: Bool = false) async throws -> (tile: CGImage, sharp: CGImage) {
            guard let tile = source.cropping(to: CGRect(x: x, y: y, width: tw, height: th)) else { throw Failure.failed }
            var input = tile
            if tw < n || th < n {
                // A picture smaller than a tile: the rest of the tile is its mirror image.
                var square = RGBABitmap(width: n, height: n)
                square.draw(tile, topLeftRect: CGRect(x: 0, y: 0, width: tw, height: th), space: space, quality: .none)
                square.mirror(beyondWidth: tw, height: th)
                guard let made = square.makeImage(space: space) else { throw Failure.failed }
                input = made
            }
            let output = try await model.predict(input, space: space)
            guard var sharp = output.cropping(to: CGRect(x: 0, y: 0, width: tw, height: th)) else { throw Failure.failed }
            // (A tile the model got wrong, black or noise, keeps the picture as it was.)
            if Self.differ(sharp, tile) {
                sharp = tile
                #if DEBUG
                if !again { lastStats.keptTiles += 1 }
                #endif
            }
            #if DEBUG
            if !again { lastStats.tiles += 1 }
            #endif
            return (tile, sharp)
        }
        var masks: [String: CGImage] = [:]
        /// Draws a tile's result into `ctx`, fading in over the tiles already drawn (left and above).
        func place(_ sharp: CGImage, in ctx: CGContext, _ xi: Int, _ yi: Int) {
            let x = xs[xi], y = ys[yi]
            let left = xi > 0 ? xs[xi - 1] + n - x : 0
            let top = yi > 0 ? ys[yi - 1] + n - y : 0
            let place = CGRect(x: x, y: h - y - th, width: tw, height: th)
            if left == 0 && top == 0 {
                ctx.draw(sharp, in: place)
            } else {
                let key = "\(tw)x\(th)|\(left)|\(top)"
                let mask = masks[key] ?? fadeMask(width: tw, height: th, left: left, top: top)
                masks[key] = mask
                ctx.saveGState()
                if let mask { ctx.clip(to: place, mask: mask) }
                ctx.draw(sharp, in: place)
                ctx.restoreGState()
            }
        }
        let total = Double(xs.count * ys.count)
        var done = 0.0, seconds = 0
        // Rows top-down (in the picture's own top-left coordinates); the contexts are y-up.
        for yi in ys.indices {
            for xi in xs.indices {
                if progress?(done / total) == true { throw Failure.cancelled }
                let (tile, sharp) = try await run(first, xs[xi], ys[yi])
                place(sharp, in: main, xi, yi)
                if let second, let grayImage {
                    let needed = needsSecondOpinion(before: tile, after: sharp)
                    #if DEBUG
                    if recordTiles { tileChanges.append("\(xs[xi]) \(ys[yi]) " + lastTileChange.map { String(format: "%.5f", $0) }.joined(separator: " ")) }
                    #endif
                    if everyTile || needed {
                        if progress?((done + 0.5) / total) == true { throw Failure.cancelled }
                        place(try await run(grayImage, xs[xi], ys[yi], again: true).sharp, in: second, xi, yi)
                        seconds += 1
                    } else {
                        // (Not run again: the second picture is the first there, so the two agree.)
                        place(sharp, in: second, xi, yi)
                    }
                }
                done += 1
            }
        }
        #if DEBUG
        lastRaw = main.makeImage()
        lastStats.secondTiles = seconds
        #endif
        if let second, let gray, let grayImage, seconds > 0 {
            grayed(second)
            keepColors(of: grayImage, in: second, space: space)
            // (The colors' run last, so that its figures are the ones `-fixBlur` prints.)
            keepColors(of: picture, in: main, space: space)
            // The brightness run's change, onto the picture's own colors; then taken where the two disagree.
            guard addBrightness(from: second, gray: gray, to: picture) else { throw Failure.failed }
            secondOpinion(color: main, brightness: second, gray: gray)
        } else {
            keepColors(of: first, in: main, space: space)
            if runs == .brightness, let gray, !addBrightness(from: main, gray: gray, to: picture) { throw Failure.failed }
        }
        guard let made = main.makeImage() else { throw Failure.failed }
        return made
    }

    /// When the model has changed a tile enough to run it again on the brightness alone: where its change (local
    /// RMS, about 9 px across) is past `change` levels and past `overDetail` × (the picture's own detail there + 1), on more than `share` of the tile. Made-up blotches are a change far beyond what's there to
    /// sharpen; a detailed photo's real sharpening is large too, but no larger than its detail, so it runs once.
    /// Measured (DEVELOPMENT.md).
    static let secondOpinionTest = (change: Float(4), overDetail: Float(2), share: Float(0.005))

    /// Whether the model changed this tile enough (`after` from `before`, the same size) to be worth a second run.
    static func needsSecondOpinion(before: CGImage, after: CGImage) -> Bool {
        let w = before.width, h = before.height
        guard after.width == w, after.height == h else { return true }
        func lumas(_ image: CGImage) -> [Float]? {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            // (In sRGB, whatever the picture's own space, as the limit was measured: an HDR photo reaches here as
            // 8-bit PQ, where the same change is two to four times fewer levels, and an extended-range space has no
            // 8-bit context at all.)
            guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return px.withUnsafeMutableBufferPointer { p in (0..<(w * h)).map { brightness(p.baseAddress! + $0 * 4) } }
        }
        guard let a = lumas(before), let b = lumas(after) else { return true }
        // (Less its local average, which `keepColors` puts back: Out of Focus shifts whole tiles' level a little.)
        var change = (0..<(w * h)).map { b[$0] - a[$0] }, level = change
        for _ in 0..<3 { boxBlur1(&level, width: w, height: h, reach: 7) }
        for i in change.indices { change[i] = (change[i] - level[i]) * (change[i] - level[i]) }
        boxBlur1(&change, width: w, height: h, reach: 4)
        // The picture's own detail: how far it strays from its local mean (two box blurs of reach 7), local RMS.
        var mean = a
        for _ in 0..<2 { boxBlur1(&mean, width: w, height: h, reach: 7) }
        var detail = (0..<(w * h)).map { (a[$0] - mean[$0]) * (a[$0] - mean[$0]) }
        boxBlur1(&detail, width: w, height: h, reach: 4)
        let t = secondOpinionTest
        var past = 0
        for i in change.indices {
            let c = max(change[i], 0).squareRoot()
            if c > t.change && c > t.overDetail * (max(detail[i], 0).squareRoot() + 1) { past += 1 }
        }
        #if DEBUG
        // (For `-fixBlur`'s tile list: the share past the test, then past each of several plain limits.)
        if recordTiles { lastTileChange = [Float(past) / Float(w * h)]
            + [6, 8, 10, 12, 14, 16, 20, 24].map { (l: Float) in Float(change.lazy.filter { $0 > l * l }.count) / Float(w * h) } }
        #endif
        return Float(past) > t.share * Float(w * h)
    }

    #if DEBUG
    /// The last tile's share past each limit (`needsSecondOpinion`), and each tile's with its place, kept only while
    /// `-fixBlur` asks (`recordTiles`), so the app's own previews and saves never touch them.
    nonisolated(unsafe) static var recordTiles = false
    nonisolated(unsafe) static var lastTileChange: [Float] = []
    nonisolated(unsafe) static var tileChanges: [String] = []
    #endif

    /// Puts each pixel's brightness in all three of its colors.
    private static func grayed(_ ctx: CGContext) {
        guard let base = ctx.data else { return }
        for y in 0..<ctx.height {
            let row = base.assumingMemoryBound(to: UInt8.self) + y * ctx.bytesPerRow
            for x in 0..<ctx.width {
                let p = row + x * 4, v = UInt8(min(max(brightness(p), 0), 255).rounded())
                p[0] = v; p[1] = v; p[2] = v
            }
        }
    }

    /// Brightness from red, green and blue as stored (Rec. 709's weights), out of 255.
    @inline(__always) private static func brightness(_ p: UnsafeMutablePointer<UInt8>) -> Float {
        0.2126 * Float(p[0]) + 0.7152 * Float(p[1]) + 0.0722 * Float(p[2])
    }

    /// `picture` in gray: its brightness in all three colors, eight bits a color in `space`, opaque (as the model
    /// sees a picture: a see-through one's colors darkened by their alpha, which `fix` puts back afterwards).
    static func brightness(of picture: CGImage, space: CGColorSpace) -> CGContext? {
        let w = picture.width, h = picture.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let base = ctx.data else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rowBytes = ctx.bytesPerRow
        for y in 0..<h {
            let row = base.assumingMemoryBound(to: UInt8.self) + y * rowBytes
            for x in 0..<w {
                let p = row + x * 4, v = UInt8(min(max(brightness(p), 0), 255).rounded())
                p[0] = v; p[1] = v; p[2] = v; p[3] = 255
            }
        }
        return ctx
    }

    /// Turns `ctx`, the model's picture of `gray` (`brightness(of: picture)`), into `picture` with the change the
    /// model made to its brightness added to each of its colors alike. All three the same size, eight bits a color.
    static func addBrightness(from ctx: CGContext, gray: CGContext, to picture: CGImage) -> Bool {
        let w = picture.width, h = picture.height
        guard ctx.width == w, ctx.height == h, gray.width == w, gray.height == h, let sharpBase = ctx.data, let grayBase = gray.data,
              let space = ctx.colorSpace,
              let colors = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let colorBase = colors.data else { return false }
        colors.interpolationQuality = .none
        colors.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        for y in 0..<h {
            let s = sharpBase.assumingMemoryBound(to: UInt8.self) + y * ctx.bytesPerRow
            let g = grayBase.assumingMemoryBound(to: UInt8.self) + y * gray.bytesPerRow
            let o = colorBase.assumingMemoryBound(to: UInt8.self) + y * colors.bytesPerRow
            for x in 0..<w {
                let i = x * 4, change = brightness(s + i) - Float(g[i])
                for c in 0..<3 { s[i + c] = UInt8(min(max(Float(o[i + c]) + change, 0), 255).rounded()) }
                s[i + 3] = 255
            }
        }
        return true
    }

    /// Where the two runs disagree: how much more the colors' run may change the brightness (its local RMS change,
    /// less `extra` levels, over the brightness run's, plus one) before the brightness run's result is faded in,
    /// from `keepsUpTo` (none of it) to `givesWayAt` (all of it). Measured on the album cover and on six test
    /// photos blurred by hand and sharp (DEVELOPMENT.md): the cover's blotches go (7.6 levels from the brightness
    /// run's result there, 1.2 after), the photos come closer to their sharp originals in 15 of 18, by up to 4
    /// dB, and go further in three, by at most 0.35.
    static let secondOpinionLimits = (keepsUpTo: Float(1.2), givesWayAt: Float(2.0), extra: Float(1))

    /// Fades `color` (the colors' run) to `brightness` (the brightness run, as `addBrightness` left it) where
    /// the colors' changed the brightness much more than the other did (see `secondOpinionLimits`). `gray` holds the
    /// picture's own brightness. All the same size, eight bits a color.
    static func secondOpinion(color: CGContext, brightness bright: CGContext, gray: CGContext) {
        let w = color.width, h = color.height, n = w * h
        guard bright.width == w, bright.height == h, gray.width == w, gray.height == h,
              let cBase = color.data, let bBase = bright.data, let gBase = gray.data else { return }
        func row(_ base: UnsafeMutableRawPointer, _ ctx: CGContext, _ y: Int) -> UnsafeMutablePointer<UInt8> {
            base.assumingMemoryBound(to: UInt8.self) + y * ctx.bytesPerRow
        }
        // Each run's change to the brightness, squared, then its local RMS (about 9 px across).
        var byColor = [Float](repeating: 0, count: n), byBrightness = [Float](repeating: 0, count: n)
        for y in 0..<h {
            let c = row(cBase, color, y), b = row(bBase, bright, y), g = row(gBase, gray, y)
            for x in 0..<w {
                let own = Float(g[x * 4]), dc = brightness(c + x * 4) - own, db = brightness(b + x * 4) - own
                byColor[y * w + x] = dc * dc; byBrightness[y * w + x] = db * db
            }
        }
        boxBlur1(&byColor, width: w, height: h, reach: 4)
        boxBlur1(&byBrightness, width: w, height: h, reach: 4)
        let o = secondOpinionLimits
        var share = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let more = (max(byColor[i], 0).squareRoot() - o.extra) / (max(byBrightness[i], 0).squareRoot() + 1)
            share[i] = min(max((more - o.keepsUpTo) / (o.givesWayAt - o.keepsUpTo), 0), 1)
        }
        // (Softened, so the change from one to the other doesn't show.)
        boxBlur1(&share, width: w, height: h, reach: 3)
        boxBlur1(&share, width: w, height: h, reach: 3)
        #if DEBUG
        var faded = 0.0
        defer { lastStats.brightness = faded / Double(n) }
        #endif
        for y in 0..<h {
            let c = row(cBase, color, y), b = row(bBase, bright, y)
            for x in 0..<w {
                let s = min(max(share[y * w + x], 0), 1)
                guard s > 0 else { continue }
                #if DEBUG
                faded += Double(s)
                #endif
                let i = x * 4
                for k in 0..<3 { c[i + k] = UInt8(min(max(Float(c[i + k]) * (1 - s) + Float(b[i + k]) * s, 0), 255).rounded()) }
            }
        }
    }

    /// A box blur of one value a pixel, `reach` each side, edges repeated.
    private static func boxBlur1(_ v: inout [Float], width w: Int, height h: Int, reach r: Int) {
        var t = v
        let n = Float(2 * r + 1)
        for y in 0..<h {
            var s: Float = 0
            for d in -r...r { s += v[y * w + min(max(d, 0), w - 1)] }
            for x in 0..<w {
                t[y * w + x] = s / n
                s += v[y * w + min(x + r + 1, w - 1)] - v[y * w + max(x - r, 0)]
            }
        }
        for x in 0..<w {
            var s: Float = 0
            for d in -r...r { s += t[min(max(d, 0), h - 1) * w + x] }
            for y in 0..<h {
                v[y * w + x] = s / n
                s += t[min(y + r + 1, h - 1) * w + x] - t[max(y - r, 0) * w + x]
            }
        }
    }

    /// How far the model may move a part's average color (in steps of 255, the most of red, green and blue) before
    /// the original is faded back in; it's all back at twice that.
    static let colorDrift: Float = 12

    /// The model is to sharpen, not to change colors, but it does: Camera Shake turned a saturated magenta flower
    /// red with a grid over it, and Out of Focus shifts a whole picture's level a little. So each part's average
    /// color (taken over about fourteen pixels each side) is put back to the original's, leaving the model's detail
    /// on it; and where the model had moved that average far, its detail is wrong too, and the original is kept.
    /// On pictures blurred by hand from sharp ones, Out of Focus came closer to the sharp original in all 20 tries
    /// and Camera Shake in 13, further in 4 by at most 0.07 dB (DEVELOPMENT.md). `ctx` holds the model's picture,
    /// the same size as `picture`, eight bits a color in `space`.
    static func keepColors(of picture: CGImage, in ctx: CGContext, space: CGColorSpace) {
        let w = ctx.width, h = ctx.height, rowBytes = ctx.bytesPerRow
        guard let sharpBase = ctx.data, w == picture.width, h == picture.height,
              let originalCtx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: rowBytes, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let originalBase = originalCtx.data else { return }
        originalCtx.interpolationQuality = .none
        originalCtx.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sharp = sharpBase.assumingMemoryBound(to: UInt8.self), original = originalBase.assumingMemoryBound(to: UInt8.self)
        // The averages, made small: 4 × 4 blocks, then three box blurs 7 blocks wide (as one about 14 pixels each side).
        let f = 4, lw = (w + f - 1) / f, lh = (h + f - 1) / f
        func averages(_ px: UnsafeMutablePointer<UInt8>) -> [Float] {
            var sums = [Float](repeating: 0, count: lw * lh * 3), counts = [Float](repeating: 0, count: lw * lh)
            for y in 0..<h {
                let row = px + y * rowBytes, ly = y / f
                for x in 0..<w {
                    let i = ly * lw + x / f
                    sums[i * 3] += Float(row[x * 4]); sums[i * 3 + 1] += Float(row[x * 4 + 1]); sums[i * 3 + 2] += Float(row[x * 4 + 2])
                    counts[i] += 1
                }
            }
            for i in 0..<(lw * lh) { for c in 0..<3 { sums[i * 3 + c] /= max(counts[i], 1) } }
            for _ in 0..<3 { boxBlur(&sums, width: lw, height: lh, reach: 3) }
            return sums
        }
        let low = (sharp: averages(sharp), original: averages(original))
        let drift = colorDrift
        #if DEBUG
        var partly = 0, all = 0, movedSum = 0.0
        defer {
            lastStats.partlyBack = Double(partly) / Double(w * h); lastStats.allBack = Double(all) / Double(w * h)
            lastStats.moved = movedSum / Double(w * h)
        }
        #endif
        for y in 0..<h {
            let sy = min(max((Float(y) + 0.5) / Float(f) - 0.5, 0), Float(lh - 1))
            let y0 = Int(sy), y1 = min(y0 + 1, lh - 1), ty = sy - Float(y0)
            let srow = sharp + y * rowBytes, orow = original + y * rowBytes
            for x in 0..<w {
                let sx = min(max((Float(x) + 0.5) / Float(f) - 0.5, 0), Float(lw - 1))
                let x0 = Int(sx), x1 = min(x0 + 1, lw - 1), tx = sx - Float(x0)
                func at(_ v: [Float], _ c: Int) -> Float {
                    let top = v[(y0 * lw + x0) * 3 + c] * (1 - tx) + v[(y0 * lw + x1) * 3 + c] * tx
                    let bottom = v[(y1 * lw + x0) * 3 + c] * (1 - tx) + v[(y1 * lw + x1) * 3 + c] * tx
                    return top * (1 - ty) + bottom * ty
                }
                let s0 = at(low.sharp, 0), s1 = at(low.sharp, 1), s2 = at(low.sharp, 2)
                let o0 = at(low.original, 0), o1 = at(low.original, 1), o2 = at(low.original, 2)
                let moved = max(abs(s0 - o0), abs(s1 - o1), abs(s2 - o2))
                let back = min(max((moved - drift) / drift, 0), 1)
                #if DEBUG
                if back > 0 { partly += 1 }; if back >= 1 { all += 1 }; movedSum += Double(moved)
                #endif
                let i = x * 4, top = Float(srow[i + 3])
                func keep(_ c: Int, _ s: Float, _ o: Float) {
                    let kept = (Float(srow[i + c]) - s + o) * (1 - back) + Float(orow[i + c]) * back
                    srow[i + c] = UInt8(min(max(kept, 0), top).rounded())
                }
                keep(0, s0, o0); keep(1, s1, o1); keep(2, s2, o2)
            }
        }
    }

    /// A box blur, `reach` each side, edges repeated; `v` is RGB.
    private static func boxBlur(_ v: inout [Float], width w: Int, height h: Int, reach r: Int) {
        var t = v
        let n = Float(2 * r + 1)
        for y in 0..<h {
            for c in 0..<3 {
                var s: Float = 0
                for d in -r...r { s += v[(y * w + min(max(d, 0), w - 1)) * 3 + c] }
                for x in 0..<w {
                    t[(y * w + x) * 3 + c] = s / n
                    s += v[(y * w + min(x + r + 1, w - 1)) * 3 + c] - v[(y * w + max(x - r, 0)) * 3 + c]
                }
            }
        }
        for x in 0..<w {
            for c in 0..<3 {
                var s: Float = 0
                for d in -r...r { s += t[(min(max(d, 0), h - 1) * w + x) * 3 + c] }
                for y in 0..<h {
                    v[(y * w + x) * 3 + c] = s / n
                    s += t[(min(y + r + 1, h - 1) * w + x) * 3 + c] - t[(max(y - r, 0) * w + x) * 3 + c]
                }
            }
        }
    }

    /// Below this `sharpening`, the sheet says there was little blur to take out. (Measured: see DEVELOPMENT.md.)
    static let littleSharpening = 1.05

    /// How much sharper `after` is than `before` (the same place, the same size): their mean edge strength (the
    /// brightness's Laplacian), as a ratio; 1 is no sharper, less is softer.
    static func sharpening(from before: CGImage, to after: CGImage) -> Double {
        func edges(_ image: CGImage) -> Double {
            let w = image.width, h = image.height
            guard w > 2, h > 2 else { return 0 }
            var px = [UInt8](repeating: 0, count: w * h * 4)
            px.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
                ctx.interpolationQuality = .none
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var l = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { l[i] = 0.299 * Float(px[i * 4]) + 0.587 * Float(px[i * 4 + 1]) + 0.114 * Float(px[i * 4 + 2]) }
            var sum: Double = 0
            for y in 1..<(h - 1) {
                var row: Float = 0
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    row += abs(4 * l[i] - l[i - 1] - l[i + 1] - l[i - w] - l[i + w])
                }
                sum += Double(row)
            }
            return sum / Double((w - 2) * (h - 2))
        }
        let b = edges(before)
        return b > 0.01 ? edges(after) / b : 1
    }

    /// Whether two pictures of the same place differ by far more than sharpening changes (compared small).
    static func differ(_ a: CGImage, _ b: CGImage) -> Bool {
        let n = 16
        func small(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: n * n * 4)
            px.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
                ctx.interpolationQuality = .medium
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            }
            return px
        }
        let pa = small(a), pb = small(b)
        var total = 0
        for i in 0..<(n * n) { for c in 0..<3 { total += abs(Int(pa[i * 4 + c]) - Int(pb[i * 4 + c])) } }
        return Double(total) / Double(n * n * 3) > 24
    }

    /// White, ramping up from black over `left` pixels at the left and `top` at the top (rows top-down).
    private static func fadeMask(width w: Int, height h: Int, left: Int, top: Int) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: w * h)
        for y in 0..<h {
            let fy = top > 0 ? min(1, Double(y) / Double(top)) : 1
            for x in 0..<w {
                let fx = left > 0 ? min(1, Double(x) / Double(left)) : 1
                bytes[y * w + x] = UInt8((fx * fy * 255).rounded())
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        // (A grayscale image, which clip(to:mask:) reads as coverage: white draws.)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Faces

    /// Each face Vision finds, aligned to GFPGAN's template, restored, and laid back where it was with soft edges.
    private static func restoreFaces(_ image: CIImage, size: CGSize, space: CGColorSpace, strength: Double) async throws -> CIImage {
        let renderer = EditRenderer.shared
        // Found on a smaller copy (the landmarks are relative to the picture).
        let scale = min(1, 2048 / max(size.width, size.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let smallRect = CGRect(x: 0, y: 0, width: (size.width * scale).rounded(.down), height: (size.height * scale).rounded(.down))
        guard let probe = renderer.context.createCGImage(small, from: smallRect, format: .RGBA8, colorSpace: space) else { throw Failure.failed }
        let faces = (try? await DetectFaceLandmarksRequest().perform(on: probe)) ?? []
        var result = image
        let crop = CGRect(x: 0, y: 0, width: 512, height: 512)
        for face in faces {
            guard let points = Self.anchors(face, imageSize: size) else { continue }
            // Too small to have anything to restore from.
            guard hypot(points[1].x - points[0].x, points[1].y - points[0].y) >= 10 else { continue }
            // The picture → the face crop (Core Image coordinates, y up, in both).
            let target = template.map { CGPoint(x: $0.x, y: 512 - $0.y) }
            guard let toCrop = similarity(from: points, to: target) else { continue }
            let aligned = result.clampedToExtent().transformed(by: toCrop).cropped(to: crop)
            guard let input = renderer.context.createCGImage(aligned, from: crop, format: .RGBA8, colorSpace: space) else { continue }
            let restored = try await faceModel.predict(input, space: space)
            let back = toCrop.inverted()
            // Laid back over the face with soft edges, as much as `strength`.
            let edge = CIImage(color: .white).cropped(to: crop.insetBy(dx: 40, dy: 40))
                .applyingGaussianBlur(sigma: 14).cropped(to: crop)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: strength, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: strength, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: strength, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ])
            let face = CIImage(cgImage: restored).transformed(by: back)
            let mask = edge.transformed(by: back)
            result = face.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: mask])
                .cropped(to: CGRect(origin: .zero, size: size))
        }
        return result
    }

    /// A face's eyes, nose and mouth corners in the picture's pixels (y up), in the template's order (the
    /// eye and mouth corner on the left of the picture first).
    static func anchors(_ face: FaceObservation, imageSize size: CGSize) -> [CGPoint]? {
        guard let marks = face.landmarks else { return nil }
        func center(_ region: FaceObservation.Landmarks2D.Region) -> CGPoint? {
            let p = region.pointsInImageCoordinates(size, origin: .lowerLeft)
            guard !p.isEmpty else { return nil }
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        guard let a = center(marks.leftPupil) ?? center(marks.leftEye), let b = center(marks.rightPupil) ?? center(marks.rightEye),
              let nose = center(marks.nose) else { return nil }
        let lips = marks.outerLips.pointsInImageCoordinates(size, origin: .lowerLeft)
        guard let mouthLeft = lips.min(by: { $0.x < $1.x }), let mouthRight = lips.max(by: { $0.x < $1.x }) else { return nil }
        let eyes = a.x <= b.x ? [a, b] : [b, a]
        return [eyes[0], eyes[1], nose, mouthLeft, mouthRight]
    }

    /// The rotation, uniform scale and shift that best take `from` onto `to` (least squares).
    static func similarity(from: [CGPoint], to: [CGPoint]) -> CGAffineTransform? {
        let n = CGFloat(from.count)
        guard from.count == to.count, n >= 2 else { return nil }
        let fc = CGPoint(x: from.map(\.x).reduce(0, +) / n, y: from.map(\.y).reduce(0, +) / n)
        let tc = CGPoint(x: to.map(\.x).reduce(0, +) / n, y: to.map(\.y).reduce(0, +) / n)
        var a: CGFloat = 0, b: CGFloat = 0, norm: CGFloat = 0
        for (p, q) in zip(from, to) {
            let px = p.x - fc.x, py = p.y - fc.y, qx = q.x - tc.x, qy = q.y - tc.y
            a += px * qx + py * qy
            b += px * qy - py * qx
            norm += px * px + py * py
        }
        guard norm > 0 else { return nil }
        a /= norm
        b /= norm
        // x' = a x - b y + tx, y' = b x + a y + ty
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tc.x - (a * fc.x - b * fc.y), ty: tc.y - (b * fc.x + a * fc.y))
    }
}
