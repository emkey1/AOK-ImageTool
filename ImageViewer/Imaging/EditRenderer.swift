import CoreImage
import Foundation
import ImageIO

/// Segmentation masks (single-channel images in source pixel space) kept outside `EditState`
/// so the edit recipe stays a small value type.
nonisolated final class MaskStore: @unchecked Sendable {
    static let shared = MaskStore()

    private let lock = NSLock()
    private var subjectMasks: [URL: CIImage] = [:]
    private var objectMasks: [UUID: CIImage] = [:]

    func subjectMask(for url: URL) -> CIImage? {
        lock.withLock { subjectMasks[url] }
    }

    func setSubjectMask(_ mask: CIImage, for url: URL) {
        lock.withLock { subjectMasks[url] = mask }
    }

    func addObjectMask(_ mask: CIImage) -> UUID {
        let id = UUID()
        lock.withLock { objectMasks[id] = mask }
        return id
    }

    /// A selection cut out (`mask`, on the image's own pixels, `size` big), kept in Application Support as
    /// well, so the picture is still cut out after a relaunch (when the file couldn't be written, until then).
    func keepObjectMask(_ mask: CIImage, size: CGSize) -> UUID {
        let id = addObjectMask(mask)
        // (Finer than an adjusted object's selection: a cutout's edge is the picture's.)
        try? SelectionStore.write(mask, size: size, to: SelectionStore.cutoutURL(id), maxSide: SelectionStore.maxCutoutSide)
        return id
    }

    func mask(for cutout: Cutout, url: URL) -> CIImage? {
        switch cutout {
        case .subject:
            return subjectMask(for: url)
        case .object(let id):
            if let mask = lock.withLock({ objectMasks[id] }) { return mask }
            // (From before the relaunch: read once, then kept.)
            guard let kept = SelectionStore.load(SelectionStore.cutoutURL(id).path) else { return nil }
            lock.withLock { objectMasks[id] = kept }
            return kept
        }
    }

    func forget(_ url: URL) {
        lock.withLock { subjectMasks = subjectMasks.filter { $0.key.path != url.path } }
    }

    /// What a subject mask is kept under: the file, or with a Live Photo's key photo, the file at that moment
    /// (the subject's found on the key photo, which isn't where it is in the camera's still).
    static func subjectKey(_ url: URL, keyPhoto: Double?) -> URL {
        guard let keyPhoto, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.fragment = "key-photo-\(Int((keyPhoto * 1000).rounded()))"
        return parts.url ?? url
    }
}

/// Renders an `EditState` over a decoded image with Core Image.
nonisolated final class EditRenderer: @unchecked Sendable {
    static let shared = EditRenderer()

    enum Stage: Sendable {
        /// Everything.
        case full
        /// Everything except Extend, the crop and vignette (what the crop tool shows).
        case beforeCrop
        /// Cutout, background, perspective and rotation/straightening, without adjustments: what Extend
        /// continues (adjustments apply to the original and the fill alike afterwards).
        case geometry
        /// The source with cutout only, no adjustments or geometry (what object selection works on).
        case source
    }

    struct Output: @unchecked Sendable {
        let image: CGImage
        let fullSize: CGSize
    }

    let context = CIContext(options: [.cacheIntermediates: false, .name: "EditRenderer"])

    private let lock = NSLock()
    private var autoRecipes: [URL: [(String, [String: Any])]] = [:]
    private var proxies: [(key: String, image: CGImage)] = []
    private var backdrops: [String: CIImage] = [:]
    private var patches: [String: CIImage] = [:]
    private var selections: [String: CIImage] = [:]
    private var lightingCache: [String: (subject: [CGFloat], background: [CGFloat])] = [:]

    // MARK: - Public API

    /// With `fold`, an HDR picture comes folded into an ordinary one (eight bits, `HighlightFold.space`), for
    /// the tools that work on such. A Live Photo's key photo is taken from its motion first if its frame isn't at hand
    /// (`KeyPhotos` keeps ten), so no tool, copy or print makes do with the still; with `asReady` it isn't waited for
    /// (the canvas shows the still meanwhile). Only a frame that can't be had leaves the still.
    func render(_ decoded: DecodedImage, edits: EditState, maxDimension: CGFloat?, stage: Stage = .full, fold: HighlightFold? = nil, asReady: Bool = false) async -> Output? {
        if let time = edits.keyPhoto, !asReady {
            try? await KeyPhotos.shared.prepare(decoded, time: time)
            if Task.isCancelled { return nil }
        }
        return await Task.detached(priority: .userInitiated) {
            self.renderSync(decoded, edits: edits, maxDimension: maxDimension, stage: stage, fold: fold)
        }.value
    }

    func renderSync(_ decoded: DecodedImage, edits: EditState, maxDimension: CGFloat?, stage: Stage = .full, fold: HighlightFold? = nil) -> Output? {
        let image = makeImage(decoded, edits: edits, maxDimension: maxDimension, stage: stage)
        let fullSize = maxDimension == nil
            ? image.extent.size
            : makeImage(decoded, edits: edits, maxDimension: nil, stage: stage, sizeOnly: true).extent.size
        let made = fold.map { $0.picture(of: image, context: context) } ?? createCGImage(image, like: decoded)
        guard let cg = made else { return nil }
        return Output(image: cg, fullSize: fullSize)
    }

    /// Output size of a full-resolution render, without rendering pixels.
    func outputSize(_ decoded: DecodedImage, edits: EditState) -> CGSize {
        makeImage(decoded, edits: edits, maxDimension: nil, stage: .full, sizeOnly: true).extent.size
    }

    /// The picture edits start from, whole: the still, or a Live Photo's key photo in its place (once it's ready).
    func picture(_ decoded: DecodedImage, keyPhoto: Double?) -> CGImage? {
        guard let keyPhoto else { return decoded.cgImage }
        guard KeyPhotos.shared.frame(for: decoded.url, at: keyPhoto, hdr: decoded.isHDR) != nil else { return nil }
        return createCGImage(baseImage(decoded, maxDimension: nil, keyPhoto: keyPhoto), like: decoded)
    }

    func createCGImage(_ image: CIImage, like decoded: DecodedImage) -> CGImage? {
        let deep = decoded.isHDR || decoded.cgImage.bitsPerComponent > 8
        return context.createCGImage(image, from: image.extent, format: deep ? .RGBAh : .RGBA8,
                                     colorSpace: outputColorSpace(for: decoded), deferred: false)
    }

    func outputColorSpace(for decoded: DecodedImage) -> CGColorSpace {
        if let cs = decoded.cgImage.colorSpace, cs.model == .rgb { return cs }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    /// `work` away from the main thread, for a view's `.task`: cancelled with it (a detached task on its own isn't),
    /// so that while a slider is dragged the previews of where it was aren't all made as well.
    static func inBackground<T: Sendable>(priority: TaskPriority, _ work: @escaping @Sendable () -> T) async -> T {
        let task = Task.detached(priority: priority) { work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Small previews of every filter preset applied on top of the current edits. (What there is of them, when the
    /// task they're for is cancelled.)
    func presetPreviews(_ decoded: DecodedImage, edits: EditState, size: CGFloat) -> [FilterPreset: CGImage] {
        var result: [FilterPreset: CGImage] = [:]
        for preset in FilterPreset.allCases {
            if Task.isCancelled { break }
            var e = edits
            e.filter = preset
            e.filterIntensity = 1
            // (A drawing made at a tile's size has no room for strokes: it's made larger and shrunk to fit.)
            let img = makeImage(decoded, edits: e, maxDimension: preset.isArtistic ? PencilSketch.tileSide : size, stage: .full)
            if let cg = context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) {
                result[preset] = cg
            }
        }
        return result
    }

    /// Small previews of each saved preset on the picture: its adjustments in place of the picture's own, which
    /// keeps its turn, retouching and so on (`edits`), as clicking it would.
    func adjustmentPresetPreviews(_ decoded: DecodedImage, edits: EditState, presets: [AdjustmentPreset], size: CGFloat) -> [UUID: CGImage] {
        var result: [UUID: CGImage] = [:]
        for preset in presets {
            if Task.isCancelled { break }
            var e = edits
            e.takeAdjustments(from: preset.edits)
            let img = makeImage(decoded, edits: e, maxDimension: size, stage: .full)
            if let cg = context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) {
                result[preset.id] = cg
            }
        }
        return result
    }

    func forget(_ url: URL) {
        lock.withLock {
            autoRecipes[url] = nil
            proxies.removeAll { $0.key.hasPrefix(url.path + "|") }
        }
    }

    // MARK: - Pipeline

    /// `sizeOnly`: only its extent is wanted, and an artistic filter needn't draw anything.
    func makeImage(_ decoded: DecodedImage, edits e: EditState, maxDimension: CGFloat?, stage: Stage, sizeOnly: Bool = false) -> CIImage {
        makeImage(decoded, edits: e, maxDimension: maxDimension, stage: stage, sizeOnly: sizeOnly, forDrawing: false)
    }

    /// `forDrawing`: the picture as an artistic filter draws it: everything up to the filter, whole (not cropped).
    private func makeImage(_ decoded: DecodedImage, edits: EditState, maxDimension: CGFloat?, stage: Stage, sizeOnly: Bool, forDrawing: Bool) -> CIImage {
        var e = edits
        if forDrawing { e.filter = .none }
        // 0. Objects painted out (Remove Objects), part of the picture from here on.
        let base = withRemovals(baseImage(decoded, maxDimension: maxDimension, keyPhoto: e.keyPhoto), e.removals, hdr: decoded.isHDR)
        var img = base
        let scale = img.extent.width / max(decoded.pixelSize.width, 1)

        // 1. Cutout (mask lives in source space; scale it onto the base image).
        var subjectMask: CIImage?
        if let cutout = e.cutout, let mask = MaskStore.shared.mask(for: cutout, url: MaskStore.subjectKey(decoded.url, keyPhoto: e.keyPhoto)) {
            let ext = img.extent
            let m = mask
                .transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: ext.width / mask.extent.width, y: ext.height / mask.extent.height))
            subjectMask = m
            img = img.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: ext),
                kCIInputMaskImageKey: m,
            ])
        }
        if stage == .source { return normalized(img) }

        // 2. What shows through: behind a cutout, or behind transparency already in the file (a saved cutout,
        //    an upscaled copy of one, a logo…). Optionally with the subject's light matched to a picture.
        if let backdrop = e.background {
            var layer: (subject: CIImage, mask: CIImage)?
            if e.cutout != nil, let m = subjectMask {
                layer = (base, m)
            } else if e.cutout == nil, decoded.hasTransparentPixels {
                layer = (base.unpremultiplyingAlpha().settingAlphaOne(in: base.extent), Self.alphaMask(of: base))
            }
            if let layer, let behind = backdropImage(backdrop, base: base) {
                if case .image(let path, let frame) = backdrop, let strength = e.matchLighting, strength > 0 {
                    let source = e.cutout.map { "\($0)" } ?? "alpha"
                    let key = "\(decoded.url.path)|\(ObjectIdentifier(decoded).hashValue)|\(source)|\(path)|\(frame.map { "\($0)" } ?? "")"
                    img = lightMatched(layer.subject, mask: layer.mask, behind: behind, strength: strength, key: key)
                } else {
                    img = img.composited(over: behind)
                }
            }
        }

        // 3–4. Perspective (document) correction, then the turns, flips and straightening. Before the adjustments
        //    (which are per-pixel, so the order doesn't change them) so that Extend's fill, made from this stage,
        //    gets the same adjustments as the original pixels.
        img = shaped(img, e)
        if stage == .geometry { return img }
        let frame = img.extent   // `crop` is relative to this
        let locals = localLayers(e, onto: base.extent)

        // 5. Extend: when the crop reaches past the image, the fill shows there (transparent until it's made).
        if stage == .full, let c = e.crop, e.cropExtendsBeyondImage {
            // Whole pixels, as the crop below rounds outward; the fill's edge pixels cover the last sliver.
            let canvas = Self.pixelRect(c, in: frame).integral
            var under = CIImage(color: .clear).cropped(to: canvas)
            if let fill = e.extendFill, fill.covers(c), let picture = backdropPicture(fill.path, whole: true) {
                let target = Self.pixelRect(fill.canvas, in: frame)
                // An HDR picture's fill is unfolded first, so it's enlarged as light, not as the fold of it. Under
                // the same picture opened in standard range (HDR turned off, or as Stitch and Combine take it) it
                // stays folded: unfolded it goes far above white beside a picture that ends there, and is cut off
                // to plain white where the picture's own highlights are rolled off.
                let picture = (decoded.isHDR ? fill.headroom : nil).map { HighlightFold(headroom: $0).unfolded(picture) } ?? picture
                // Clamped before scaling, so resampling at the edges never blends in transparency.
                under = picture.clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: target.width / picture.extent.width, y: target.height / picture.extent.height))
                    .transformed(by: CGAffineTransform(translationX: target.minX, y: target.minY))
                    .cropped(to: canvas)
                let band = (fill.feather ?? 0) * min(frame.width, frame.height)
                if band > 0 || fill.content != nil {
                    img = img.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: under,
                        kCIInputMaskImageKey: Self.pictureMask(frame, content: fill.content, band: band, crop: c),
                    ]).cropped(to: canvas)
                } else {
                    img = img.composited(over: under)
                }
            } else {
                img = img.composited(over: under)
            }
        }

        // 6–9. Auto enhance, light & color (the selected objects' own too), detail, look.
        //      A drawing (Pencil Sketch, Colored Pencil) is made from the picture at one size of its own whatever
        //      size is wanted here, so the window, the crop tool and the saved copy all have the same strokes.
        var model: PencilSketch.Model?
        if e.filter.isArtistic {
            let side = PencilSketch.side(for: decoded.pixelSize, shownAt: maxDimension)
            model = PencilSketch.Model(picture: makeImage(decoded, edits: e, maxDimension: side, stage: stage, sizeOnly: false, forDrawing: true),
                                       unit: PencilSketch.unit(side: side, of: decoded.pixelSize), keeps: !PencilSketch.isTile(maxDimension), findsFaces: !PencilSketch.isTile(maxDimension))
        }
        img = applyAdjustments(img, e, decoded: decoded, scale: scale, locals: locals, model: model, sizeOnly: sizeOnly)
        if stage == .beforeCrop || forDrawing { return normalized(img) }

        // 10. Crop (possibly beyond the original frame, onto the Extend fill).
        if let c = e.crop {
            let rect = Self.pixelRect(c, in: frame).integral.intersection(img.extent)
            if rect.width >= 1, rect.height >= 1 { img = img.cropped(to: rect) }
        }
        img = normalized(img)

        // 11. Vignette (relative to the final frame).
        return vignetted(img, e.vignette)
    }

    // MARK: From the picture as shown back to the image

    /// How the picture as `e` shows it in full (`makeImage`'s `.full` stage, `shown` big at full size) maps back
    /// onto the image's own pixels (`size` big): `affine` undoes the crop, the straightening and the turns and
    /// flips, onto the image as its document correction leaves it (`corrected` big), and `quad` (when there's
    /// one) is where that correction took it from. A tilted picture (Vertical, Horizontal) goes in three steps
    /// instead: `affine` undoes the crop, onto what the tilt keeps; `tilt` undoes the tilt and the straightening;
    /// and `turned` the turns and flips.
    struct ShownGeometry {
        let shown: CGSize
        let affine: CGAffineTransform
        var tilt: Tilt?
        var turned = CGAffineTransform.identity
        let corrected: CGSize
        let quad: Quad?
        let size: CGSize
    }

    /// (Step for step as `makeImage` changes the picture's shape, on a stand-in the image's size.)
    func shownGeometry(_ e: EditState, size: CGSize) -> ShownGeometry {
        var standIn = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        if let q = e.perspective { standIn = perspectiveCorrected(standIn, q) }
        let corrected = standIn.extent.size
        var rect = CGRect(origin: .zero, size: corrected)
        var forward = CGAffineTransform.identity
        func orient(_ o: CGImagePropertyOrientation) {
            let t = CIImage(color: .black).cropped(to: rect).orientationTransform(for: o)
            let moved = rect.applying(t)
            forward = forward.concatenating(t).concatenating(CGAffineTransform(translationX: -moved.minX, y: -moved.minY))
            rect = CGRect(origin: .zero, size: moved.size)
        }
        if e.flipHorizontal { orient(.upMirrored) }
        if e.flipVertical { orient(.downMirrored) }
        switch ((e.quarterTurns % 4) + 4) % 4 {
        case 1: orient(.right)
        case 2: orient(.down)
        case 3: orient(.left)
        default: break
        }
        let tilt = e.tilt(of: rect.size)
        var turned = CGAffineTransform.identity
        if let tilt {
            // (Not a step an affine transform can hold: what follows starts again from what the tilt keeps.)
            turned = forward.inverted()
            forward = .identity
            rect = CGRect(origin: .zero, size: tilt.keptSize)
        } else if e.straighten != 0 {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let rotation = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: -e.straighten * .pi / 180)
                .translatedBy(x: -center.x, y: -center.y)
            let scale = Self.inscribedScale(size: rect.size, degrees: e.straighten)
            let w = rect.width * scale, h = rect.height * scale
            let kept = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h).integral
            forward = forward.concatenating(rotation).concatenating(CGAffineTransform(translationX: -kept.minX, y: -kept.minY))
            rect = CGRect(origin: .zero, size: kept.size)
        }
        if let c = e.crop {
            // (Past the image's edges onto an Extend fill, or within them.)
            var kept = Self.pixelRect(c, in: rect).integral
            if !e.cropExtendsBeyondImage { kept = kept.intersection(rect) }
            if kept.width >= 1, kept.height >= 1 {
                forward = forward.concatenating(CGAffineTransform(translationX: -kept.minX, y: -kept.minY))
                rect = CGRect(origin: .zero, size: kept.size)
            }
        }
        return ShownGeometry(shown: rect.size, affine: forward.inverted(), tilt: tilt, turned: turned, corrected: corrected,
                             quad: e.perspective, size: size)
    }

    /// `mask`, drawn over the picture as `e` shows it in full (at any scale), on the image's own pixels (`size`
    /// big), where removals and cutouts live. What has none of the image under it (an Extend fill) is dropped.
    /// Where the picture as shown doesn't reach (outside its crop, or what straightening or a tilt left out),
    /// nothing is marked, or what `outside` marks there (a mask on the image's own pixels, any size): the
    /// selection a touched-up one started from, which it keeps where it couldn't be seen.
    func sourceMask(_ mask: CIImage, shownWith e: EditState, size: CGSize, outside: CIImage? = nil) -> CIImage {
        let g = shownGeometry(e, size: size)
        let ext = mask.extent
        guard ext.width > 0, ext.height > 0, g.shown.width > 0, g.shown.height > 0 else { return mask }
        let shown = mask.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: g.shown.width / ext.width, y: g.shown.height / ext.height))
        // (Exactly the image's size: a mask is stretched over the picture by its extent.)
        guard let outside, outside.extent.width > 0, outside.extent.height > 0, !outside.extent.isInfinite else {
            return carriedToSource(shown, g, under: CIImage(color: .black))
        }
        let source = CGRect(origin: .zero, size: size)
        let o = outside.extent
        let rest = outside
            .transformed(by: CGAffineTransform(translationX: -o.minX, y: -o.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / o.width, y: size.height / o.height))
            .cropped(to: source)
            .composited(over: CIImage(color: .black).cropped(to: source))
        // (Carried back with nothing under it, it's see-through wherever the picture as shown doesn't reach.)
        return carriedToSource(shown, g, under: nil).composited(over: rest).cropped(to: source)
    }

    /// A mask on the image's own pixels (any size: stretched over it), over the picture as `e` shows it in full
    /// (`shownGeometry`'s `shown` big, at the origin): `sourceMask` the other way, for starting Select Object
    /// from what's cut out or adjusted already. Nothing is selected where there's none of the image (an Extend
    /// fill).
    func shownMask(_ mask: CIImage, shownWith e: EditState, size: CGSize) -> CIImage {
        let ext = CGRect(origin: .zero, size: size)
        let m = mask.extent
        guard m.width > 0, m.height > 0, ext.width > 0, ext.height > 0 else { return mask }
        let fitted = mask
            .transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
            .transformed(by: CGAffineTransform(scaleX: ext.width / m.width, y: ext.height / m.height))
            .cropped(to: ext)
        return cropped(shaped(fitted, e), as: e)
    }

    /// A mask shaped as the picture is (`shaped`), cropped as it is too: black where the crop reaches past it.
    private func cropped(_ shapedMask: CIImage, as e: EditState) -> CIImage {
        let frame = shapedMask.extent
        var m = shapedMask.composited(over: CIImage(color: .black))
        if let c = e.crop {
            var rect = Self.pixelRect(c, in: frame).integral
            if !e.cropExtendsBeyondImage { rect = rect.intersection(frame) }
            m = rect.width >= 1 && rect.height >= 1 ? m.cropped(to: rect) : m.cropped(to: frame)
        } else {
            m = m.cropped(to: frame)
        }
        return normalized(m)
    }

    /// A background picture filling the picture as `frame` showed it (scaled to fill, centered, upright), on the
    /// image's own pixels (`size` big), so that after the frame's turns and crop it's upright and fills what was
    /// shown. Past what was shown its edges are drawn out (seen only if the crop is widened later).
    func framedBackdrop(_ picture: CIImage, frame: BackdropFrame, size: CGSize) -> CIImage {
        let g = shownGeometry(frame.edits, size: size)
        let p = picture.extent
        guard p.width > 0, p.height > 0, g.shown.width > 0, g.shown.height > 0 else { return picture }
        let fill = max(g.shown.width / p.width, g.shown.height / p.height)
        // Clamped before scaling, so resampling at the edges never blends in transparency.
        let shown = picture.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -p.minX, y: -p.minY))
            .transformed(by: CGAffineTransform(scaleX: fill, y: fill))
            .transformed(by: CGAffineTransform(translationX: (g.shown.width - p.width * fill) / 2, y: (g.shown.height - p.height * fill) / 2))
        return carriedToSource(shown, g, under: nil)
    }

    /// `image`, over the picture as shown (`g.shown` big at the origin), on the image's own pixels: the crop, the
    /// straightening (and tilt) and the turns and flips undone, then the document correction. `under` fills what
    /// it doesn't cover, so the result is exactly the image's size.
    private func carriedToSource(_ image: CIImage, _ g: ShownGeometry, under: CIImage?) -> CIImage {
        let corrected = CGRect(origin: .zero, size: g.corrected)
        // (Exactly the corrected image's size: the perspective below maps its corners.)
        var m = image.transformed(by: g.affine)
        if let tilt = g.tilt { m = untilted(m, tilt).transformed(by: g.turned) }
        m = m.cropped(to: corrected)
        if let under { m = m.composited(over: under.cropped(to: corrected)) }
        if let q = g.quad {
            func p(_ n: CGPoint) -> CIVector { CIVector(x: n.x * g.size.width, y: n.y * g.size.height) }
            m = m.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": p(q.topLeft), "inputTopRight": p(q.topRight),
                "inputBottomRight": p(q.bottomRight), "inputBottomLeft": p(q.bottomLeft),
            ])
        }
        let source = CGRect(origin: .zero, size: g.size)
        m = m.cropped(to: source)
        if let under { m = m.composited(over: under.cropped(to: source)) }
        return m
    }

    /// A point on the picture as `e` shows it in full (`p` in pixels of a picture `shown` big, Core Image's y
    /// up), on the image's own pixels (`size` big), as `sourceMask` maps masks.
    func sourcePoint(_ p: CGPoint, shownWith e: EditState, shown: CGSize, size: CGSize) -> CGPoint {
        let g = shownGeometry(e, size: size)
        guard shown.width > 0, shown.height > 0 else { return p }
        var q = CGPoint(x: p.x * g.shown.width / shown.width, y: p.y * g.shown.height / shown.height).applying(g.affine)
        if let tilt = g.tilt { q = tilt.picture(q).applying(g.turned) }
        guard let quad = g.quad, g.corrected.width > 0, g.corrected.height > 0 else { return q }
        // The document correction undone: the unit square onto the quad (Heckbert's projective mapping), with
        // its corners (0, 0), (1, 0), (1, 1) and (0, 1) at the bottom left, bottom right, top right and top left.
        let u = Double(q.x / g.corrected.width), v = Double(q.y / g.corrected.height)
        let c = [quad.bottomLeft, quad.bottomRight, quad.topRight, quad.topLeft].map { (Double($0.x * size.width), Double($0.y * size.height)) }
        let dx1 = c[1].0 - c[2].0, dx2 = c[3].0 - c[2].0, dx3 = c[0].0 - c[1].0 + c[2].0 - c[3].0
        let dy1 = c[1].1 - c[2].1, dy2 = c[3].1 - c[2].1, dy3 = c[0].1 - c[1].1 + c[2].1 - c[3].1
        let det = dx1 * dy2 - dx2 * dy1
        let g1 = det == 0 ? 0 : (dx3 * dy2 - dx2 * dy3) / det, h1 = det == 0 ? 0 : (dx1 * dy3 - dx3 * dy1) / det
        let a = c[1].0 - c[0].0 + g1 * c[1].0, b = c[3].0 - c[0].0 + h1 * c[3].0
        let d = c[1].1 - c[0].1 + g1 * c[1].1, f = c[3].1 - c[0].1 + h1 * c[3].1
        let w = g1 * u + h1 * v + 1
        return CGPoint(x: (a * u + b * v + c[0].0) / w, y: (d * u + f * v + c[0].1) / w)
    }

    /// The picture as white balance sees it: turned, straightened and tilted, with Auto enhance, before light and color
    /// (and uncropped, so a spot is found by where it is before the crop). For the eyedropper and Auto.
    func whiteBalanceInput(_ decoded: DecodedImage, edits e: EditState, maxDimension: CGFloat?) -> CIImage {
        var img = makeImage(decoded, edits: e, maxDimension: maxDimension, stage: .geometry)
        if e.autoEnhance { img = applyAuto(img, decoded) }
        return img
    }

    /// The edits that hold for every frame of a Live Photo (perspective, turns, straightening, tilt, light and
    /// color, filters, crop, vignette) on one frame, upright. `still` is the photo they were made on (Auto's
    /// recipe comes from it); `renderScale` is the frame's size relative to it. A cutout, a background and
    /// Extend are for the still only.
    func applyToFrame(_ frame: CIImage, edits e: EditState, still: DecodedImage, renderScale: CGFloat) -> CIImage {
        var img = normalized(frame)
        // What Sharpness and Noise Reduction are sized by is how large this frame is beside the still, whatever
        // `renderScale` says: a Live Photo's video frames are a quarter to a half of the still's size at a
        // `renderScale` of 1, and sized as the still they'd get two to four times the reach.
        let stillLongest = max(still.pixelSize.width, still.pixelSize.height), frameLongest = max(img.extent.width, img.extent.height)
        let scale = stillLongest >= 1 && frameLongest >= 1 && frameLongest.isFinite ? frameLongest / stillLongest : renderScale
        if let q = e.perspective { img = perspectiveCorrected(img, q) }
        img = straightenedAndTilted(applyOrientation(img, e), e)
        let frameRect = img.extent
        img = applyAdjustments(img, e, decoded: still, scale: scale)
        if let c = e.crop, !e.cropExtendsBeyondImage {
            let rect = Self.pixelRect(c, in: frameRect).integral.intersection(img.extent)
            if rect.width >= 1, rect.height >= 1 { img = img.cropped(to: rect) }
        }
        return vignetted(normalized(img), e.vignette)
    }

    /// `img` (the image's own pixels, or anything over them, such as a selection) through the edits' changes of
    /// shape before the crop: the document correction, then the turns, flips, straightening and tilt.
    private func shaped(_ img: CIImage, _ e: EditState) -> CIImage {
        var img = img
        if let q = e.perspective { img = perspectiveCorrected(img, q) }
        return straightenedAndTilted(applyOrientation(img, e), e)
    }

    /// `img` (turned and flipped already) straightened, and tilted in depth when the edits tilt it, at the origin.
    private func straightenedAndTilted(_ img: CIImage, _ e: EditState) -> CIImage {
        let img = normalized(img)
        if let tilt = e.tilt(of: img.extent.size) { return tilted(img, tilt) }
        return e.straighten != 0 ? straightened(img, degrees: e.straighten) : img
    }

    /// `img` (at the origin) tilted and straightened in one go, and cut to what the tilt keeps.
    private func tilted(_ img: CIImage, _ tilt: Tilt) -> CIImage {
        // Its edge drawn out a little first: what's kept touches the tilted picture's edge, and nothing
        // see-through should be blended in there.
        let drawn = img.extent.insetBy(dx: -2, dy: -2)
        func p(_ x: CGFloat, _ y: CGFloat) -> CIVector { CIVector(cgPoint: tilt.kept(CGPoint(x: x, y: y))) }
        return img.clampedToExtent().cropped(to: drawn).applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": p(drawn.minX, drawn.maxY), "inputTopRight": p(drawn.maxX, drawn.maxY),
            "inputBottomRight": p(drawn.maxX, drawn.minY), "inputBottomLeft": p(drawn.minX, drawn.minY),
        ]).cropped(to: CGRect(origin: .zero, size: tilt.keptSize))
    }

    /// The other way: `image`, over what the tilt keeps (and around it, for a picture drawn out past its edges),
    /// on the picture before it was tilted. What `image` doesn't cover stays see-through.
    private func untilted(_ image: CIImage, _ tilt: Tilt) -> CIImage {
        // All of the picture, as the tilt shows it, comes from within this (cut back toward what's kept in the
        // unlikely case that a corner of it has no place in the picture).
        let c = tilt.corners
        let xs = [c.topLeft.x, c.topRight.x, c.bottomRight.x, c.bottomLeft.x], ys = [c.topLeft.y, c.topRight.y, c.bottomRight.y, c.bottomLeft.y]
        let kept = CGRect(origin: .zero, size: tilt.keptSize)
        var region = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            .union(kept).insetBy(dx: -2, dy: -2)
        for _ in 0..<12 where !tilt.reaches(region) {
            region = CGRect(x: (region.minX + kept.minX) / 2, y: (region.minY + kept.minY) / 2,
                            width: (region.width + kept.width) / 2, height: (region.height + kept.height) / 2)
        }
        if !tilt.reaches(region) { region = kept }
        // (Exactly the region's size, see-through where the image isn't: the transform maps its corners.)
        func p(_ x: CGFloat, _ y: CGFloat) -> CIVector { CIVector(cgPoint: tilt.picture(CGPoint(x: x, y: y))) }
        return image.cropped(to: region).composited(over: CIImage(color: .clear).cropped(to: region))
            .applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": p(region.minX, region.maxY), "inputTopRight": p(region.maxX, region.maxY),
                "inputBottomRight": p(region.maxX, region.minY), "inputBottomLeft": p(region.minX, region.minY),
            ]).cropped(to: CGRect(origin: .zero, size: tilt.size))
    }

    /// The selected objects' adjustments that change something, each with its selection stretched over the image
    /// (`extent`, as `makeImage` has it at its size) and shaped as the picture is, to lay over it after its shape
    /// changes.
    private func localLayers(_ e: EditState, onto extent: CGRect) -> [(adjustment: LocalAdjustment, mask: CIImage)] {
        guard let locals = e.localAdjustments, !locals.isEmpty, extent.width > 0, extent.height > 0 else { return [] }
        return locals.compactMap { local in
            let a = local.shown
            guard !a.isEmpty, let mask = selectionMask(a.mask) else { return nil }
            let m = mask.extent
            let fitted = mask
                .transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
                .transformed(by: CGAffineTransform(scaleX: extent.width / m.width, y: extent.height / m.height))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .cropped(to: extent)
            return (a, shaped(fitted, e))
        }
    }

    /// The picture as `e` shows it in full, `maxDimension` big, darkened outside the selection kept at `path` (a
    /// `LocalAdjustment.mask`): which object the Adjust panel is adjusting.
    func selectionPreview(_ decoded: DecodedImage, edits e: EditState, mask path: String, maxDimension: CGFloat) -> CGImage? {
        if Task.isCancelled { return nil }
        let picture = makeImage(decoded, edits: e, maxDimension: maxDimension, stage: .full)
        let ext = baseImage(decoded, maxDimension: maxDimension, keyPhoto: e.keyPhoto).extent
        var probe = e
        var selected = LocalAdjustment(mask: path)
        selected.exposure = 1   // (so it isn't left out as changing nothing)
        probe.localAdjustments = [selected]
        guard let layer = localLayers(probe, onto: ext).first?.mask else { return nil }
        // Cropped as the picture is (onto an Extend fill, nothing is selected).
        let m = cropped(layer, as: e)
        let shown = picture.extent
        let shade = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.62)).cropped(to: shown).composited(over: picture)
        let out = picture.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: shade,
            kCIInputMaskImageKey: m,
        ]).cropped(to: shown)
        return createCGImage(out, like: decoded)
    }

    /// Kept selections, decoded once and kept for later renders.
    private func selectionMask(_ path: String) -> CIImage? {
        if let hit = lock.withLock({ selections[path] }) { return hit }
        guard let mask = SelectionStore.load(path) else { return nil }
        lock.withLock {
            if selections.count > 32 { selections.removeAll() }
            selections[path] = mask
        }
        return mask
    }

    private func perspectiveCorrected(_ img: CIImage, _ q: Quad) -> CIImage {
        let ext = img.extent
        func p(_ n: CGPoint) -> CIVector { CIVector(x: ext.minX + n.x * ext.width, y: ext.minY + n.y * ext.height) }
        // Squared up from the picture with its edge drawn out (a corner on the picture's edge doesn't fade into
        // nothing). The filter's own outermost pixels can be part see-through all the same (a top row at a quarter
        // opaque, measured), so they're replaced by the ones next in: the same size, and opaque to the edge.
        let made = img.clampedToExtent().applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": p(q.topLeft), "inputTopRight": p(q.topRight),
            "inputBottomRight": p(q.bottomRight), "inputBottomLeft": p(q.bottomLeft), "inputCrop": true,
        ])
        let r = img.applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": p(q.topLeft), "inputTopRight": p(q.topRight),
            "inputBottomRight": p(q.bottomRight), "inputBottomLeft": p(q.bottomLeft), "inputCrop": true,
        ]).extent.integral
        let squared = normalized(!r.isInfinite && r.width > 2 && r.height > 2
            ? made.cropped(to: r.insetBy(dx: 1, dy: 1)).clampedToExtent().cropped(to: r)
            : made.cropped(to: r))
        // Given the shape of what it's a picture of, as many pixels as Core Image gave it. (Everything that maps
        // through the quad goes by the corrected picture's corners, whatever its size: see `carriedToSource`.)
        let e = squared.extent
        guard let a = q.aspect, a.isFinite, a > 0, e.width >= 1, e.height >= 1 else { return squared }
        let area = Double(e.width * e.height)
        let w = max(1, ((area * a).squareRoot()).rounded()), h = max(1, ((area / a).squareRoot()).rounded())
        // (Its edge drawn out first, so the enlarged edge pixels aren't blended with nothing.)
        return normalized(squared.clampedToExtent().transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
            .cropped(to: CGRect(x: e.minX * CGFloat(w) / e.width, y: e.minY * CGFloat(h) / e.height, width: CGFloat(w), height: CGFloat(h))))
    }

    private func vignetted(_ img: CIImage, _ amount: Double) -> CIImage {
        guard amount > 0 else { return img }
        let ext = img.extent
        return img.applyingFilter("CIVignetteEffect", parameters: [
            kCIInputCenterKey: CIVector(x: ext.midX, y: ext.midY),
            kCIInputRadiusKey: 0.62 * max(ext.width, ext.height),
            kCIInputIntensityKey: amount,
            "inputFalloff": 0.6,
        ]).cropped(to: ext)
    }

    /// The per-pixel adjustments, in pipeline order. `scale` is the image's size relative to the source. `locals`
    /// are the selected objects' own adjustments, with their selections over `input` (see `localLayers`). `model`:
    /// what an artistic filter draws from (the picture as it's here, made smaller, when there's none).
    private func applyAdjustments(_ input: CIImage, _ e: EditState, decoded: DecodedImage, scale: CGFloat,
                                  locals: [(adjustment: LocalAdjustment, mask: CIImage)] = [], model: PencilSketch.Model? = nil, sizeOnly: Bool = false) -> CIImage {
        var img = input
        let gamut = outputColorSpace(for: decoded), longest = max(decoded.pixelSize.width, decoded.pixelSize.height)
        // 6. Auto enhance.
        if e.autoEnhance { img = applyAuto(img, decoded) }

        // 7. Light and white balance; the colors changed on their own (the whole picture's: an object has none);
        //    then Contrast, Saturation and Vibrance. The colors go before those three because Contrast and
        //    Saturation work in linear light with nothing clamped, and leave dark and strong colors with a part
        //    below zero: numbers the picture can't hold, which what comes after them (Sharpness, Noise Reduction,
        //    a filter) still works from. The kernel takes each pixel as the color the picture can hold, so placed
        //    after them it changed, for every pixel and once any color's slider was off zero, what those later
        //    stages got: the whole picture shifted with the first touch of a slider. Placed here it is given the
        //    picture's own colors, and Contrast and Saturation do to its result what they do to any picture.
        img = applyLight(img, e, gamut: gamut)
        if let mix = e.colorMix {
            img = mix.applied(to: img, gamut: gamut, headroom: ColorMix.headroom(of: decoded))
        }
        img = applyContrastAndColor(img, e)

        // 7a. Selected objects' own light, color and detail, on top, through their selections (soft-edged, so
        //     they fade into the rest).
        for (local, mask) in locals {
            let ext = img.extent
            let changed = detailed(applyLightAndColor(img, local.edits, gamut: gamut), local.edits, scale: scale, longest: longest)
            img = changed.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: img,
                kCIInputMaskImageKey: mask,
            ]).cropped(to: ext)
        }

        // 8. Detail.
        img = detailed(img, e, scale: scale, longest: longest)

        // 9. Look.
        if e.filter != .none {
            let filtered = applyPreset(e.filter, to: img, gamut: gamut, model: model ?? PencilSketch.Model(frame: img, side: longest * scale), sizeOnly: sizeOnly)
            img = e.filterIntensity >= 0.999 ? filtered : img.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: filtered, kCIInputTimeKey: e.filterIntensity,
            ])
        }

        // 9a. An HDR picture stays under its own headroom, which is all its file holds: Exposure, Contrast or
        //     Warmth can take a highlight past it, and the file, when it's saved, cuts it off there. So what's
        //     shown is cut off there too (and before the vignette, which only darkens: a tool's copy of a cropped
        //     picture is saved without its vignette and shown with it, and must show as the picture did).
        if let ceiling = OverWhite.ceiling(of: decoded) { img = OverWhite.under(img, ceiling: ceiling, gamut: gamut) }
        return img
    }

    /// The picture's long side as it's looked at fitted to a window, in pixels (the size the picture is made
    /// while a slider is dragged): what Sharpness and Noise Reduction are sized by, so that they show the same
    /// in a 12 and a 48 megapixel photo, and while dragging as afterwards.
    static let seenSide: CGFloat = 2048

    /// Noise reduction and sharpening. `scale`: the image's size relative to the source, whose long side is
    /// `longest` pixels.
    ///
    /// Both go by the picture as it's seen, not by its pixels. Sharpness had a radius of 1.7 pixels whatever the
    /// picture's size: in a 48 megapixel photo fitted to a window that is under half a pixel of the screen, and
    /// nothing showed. Its radius now grows with pictures more than 4032 pixels long (a 12 megapixel photo), up
    /// to which it is as it was. Noise Reduction was Core Image's filter with its own sharpening on: with a noise
    /// that's known it left more of it than there was (it sharpened what it didn't take for noise), and on a
    /// large picture its few pixels' reach showed only while dragging. It's now done size by size (`denoised`),
    /// in the screen's tones rather than in light (where a threshold is too coarse for shadows and too fine for
    /// highlights): from this render's size down to an eighth of the size the picture is seen at, so that grain
    /// that shows with the picture fitted goes, and so does the finer grain that shows zoomed in.
    private func detailed(_ input: CIImage, _ e: EditState, scale: CGFloat, longest: CGFloat) -> CIImage {
        var img = input
        // How many times finer than the picture as seen this render is (1 while dragging, 4 for a 48 megapixel
        // photo in full; under 1 for a small export).
        let seen = min(Self.seenSide, max(longest, 1))
        let finer = max(longest * scale, 1) / seen
        if e.noiseReduction > 0 {
            let level = 0.1 * pow(e.noiseReduction, 1.4)
            let ext = img.extent
            let tones = img.applyingFilter("CILinearToSRGBToneCurve")
            // The sizes it's run at, as factors of this render: its own, halves of that down to the size it's seen
            // at, and halves of that down to an eighth of it (noise isn't only in the finest grain). A render smaller
            // than the picture as seen stops at the same size, so it has fewer; one an eighth of it has none.
            var factors: [CGFloat] = [1]
            if finer > 1.25 {
                let last = 1 / finer
                while factors[factors.count - 1] / 2 > last * 1.4 { factors.append(factors[factors.count - 1] / 2) }
                factors.append(last)
            }
            let least = 0.9 / (8 * finer)
            while factors[factors.count - 1] / 2 >= least, max(ext.width, ext.height) * factors[factors.count - 1] > 64 { factors.append(factors[factors.count - 1] / 2) }
            img = denoised(tones, factors: factors[...], level: level, finer: finer).applyingFilter("CISRGBToneCurveToLinear").cropped(to: ext)
        }
        if e.sharpness > 0 {
            img = img.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: e.sharpness * 1.2, kCIInputRadiusKey: max(0.5, 1.7 * max(1, longest / 4032) * scale),
            ])
        }
        return img
    }

    /// `image` (in the screen's tones) with its noise reduced. `factors` are the sizes it's done at, relative to
    /// `image`'s own: the last is the size the picture is seen at, where the whole of the reduction that shows
    /// in a window is done, the same for the small picture drawn while a slider is dragged and for this one.
    /// The sizes before it each add only the grain a smaller picture can't show: the detail between a size and
    /// the next is kept where it's stronger than noise would make it and taken out where it isn't.
    /// `level` is the threshold for the picture as seen. Finer sizes have more noise to a pixel (it averages out
    /// as a picture is made smaller), so their grain is measured against more; a small export gets less.
    private func denoised(_ image: CIImage, factors: ArraySlice<CGFloat>, level: Double, finer: CGFloat) -> CIImage {
        guard let own = factors.first else { return image }
        let ext = image.extent
        guard let next = factors.dropFirst().first, let kernels = Self.bandKernels else { return image }
        let s = next / own
        let small = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
            .cropped(to: CGRect(x: ext.minX * s, y: ext.minY * s, width: ext.width * s, height: ext.height * s))
        let cleaned = denoised(small, factors: factors.dropFirst().map { $0 / next }[...], level: level, finer: finer * s)
        func enlarged(_ part: CIImage) -> CIImage {
            part.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 1 / s, kCIInputAspectRatioKey: 1])
        }
        let before = enlarged(small), after = enlarged(cleaned)
        let grain = 0.6 * level * Double(min(finer, 4))
        guard let energy = kernels.energy.apply(extent: ext, arguments: [image, before, grain]) else { return image }
        let around = energy.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5]).cropped(to: ext)
        return kernels.shrunk.apply(extent: ext, arguments: [image, after, before, around]) ?? image
    }

    private static let bandKernels: (energy: CIColorKernel, shrunk: CIColorKernel)? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"), let data = try? Data(contentsOf: url),
              let energy = try? CIColorKernel(functionName: "bandEnergy", fromMetalLibraryData: data),
              let shrunk = try? CIColorKernel(functionName: "bandsShrunk", fromMetalLibraryData: data) else {
            NSLog("Noise Reduction: the kernels could not be made")
            return nil
        }
        return (energy, shrunk)
    }()

    /// Whether Noise Reduction's kernels are there (the self-test checks; without them it leaves pictures as they are).
    static var canReduceNoise: Bool { bandKernels != nil }


    /// A black and white version of `picture` (a rendered image; Black & White makes a copy).
    func blackAndWhite(_ picture: CGImage, _ bw: BlackAndWhite) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        return context.createCGImage(blackAndWhite(CIImage(cgImage: picture), bw), from: rect,
                                     format: picture.bitsPerComponent > 8 ? .RGBAh : .RGBA8,
                                     colorSpace: picture.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// Colors to grays through the chosen camera filter (in linear light, like a filter on a lens), then
    /// toned.
    private func blackAndWhite(_ input: CIImage, _ bw: BlackAndWhite) -> CIImage {
        let w = bw.filter.weights
        let gray = CIVector(x: w.red, y: w.green, z: w.blue, w: 0)
        var img = input.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": gray, "inputGVector": gray, "inputBVector": gray,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ])
        if bw.toning != .none {
            let t = bw.toning.tint, a = min(max(bw.toningAmount, 0), 1)
            func toned(_ c: Double) -> Double { 1 + a * (c - 1) }
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: toned(t.red), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: toned(t.green), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: toned(t.blue), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        return img
    }

    /// Another picture with the edits' adjustments, e.g. a preview of Extend's fill (which is made from the
    /// unadjusted geometry stage). `scale` is its size relative to the source image. With `fold`, the picture
    /// is a folded one: it's unfolded first and comes back as `decoded` itself would, HDR.
    func adjusted(_ picture: CGImage, like decoded: DecodedImage, edits: EditState, scale: CGFloat, fold: HighlightFold? = nil) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        let source = CIImage(cgImage: picture)
        let img = applyAdjustments(fold?.unfolded(source) ?? source, edits, decoded: decoded, scale: scale)
        if fold != nil { return createCGImage(img.cropped(to: rect), like: decoded) }
        return context.createCGImage(img, from: rect, format: .RGBA8,
                                     colorSpace: picture.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// The image's alpha channel as an opaque grayscale mask (white = keep), like a cutout mask.
    static func alphaMask(of image: CIImage) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
    }

    /// A backdrop filling `base`'s extent: a color, `base` blurred, or a picture scaled to fill (the picture as its
    /// frame showed it, when it has one).
    private func backdropImage(_ backdrop: Backdrop, base: CIImage) -> CIImage? {
        let ext = base.extent
        switch backdrop {
        case .color(let red, let green, let blue, let alpha):
            guard let color = CIColor(red: red, green: green, blue: blue, alpha: alpha,
                                      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
            return CIImage(color: color).cropped(to: ext)
        case .blur(let amount):
            // Relative to the image size, so proxies and full renders match.
            let sigma = max(1, amount * 0.04 * max(ext.width, ext.height))
            return base.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: ext)
        case .image(let path, let frame):
            guard let picture = backdropPicture(path) else { return nil }
            if let frame {
                return framedBackdrop(picture, frame: frame, size: ext.size)
                    .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            }
            let size = picture.extent.size
            let fill = max(ext.width / size.width, ext.height / size.height)
            return picture
                .transformed(by: CGAffineTransform(scaleX: fill, y: fill))
                .transformed(by: CGAffineTransform(translationX: ext.midX - size.width * fill / 2, y: ext.midY - size.height * fill / 2))
                .cropped(to: ext)
        }
    }

    /// The subject of `base` composited over `behind` with its light moved toward the picture's. Light multiplies
    /// what it falls on, so the subject is scaled per channel (blacks stay black): its exposure moves halfway (in
    /// stops) toward the background's, and it takes on part of the background's color cast. The background's
    /// light also wraps softly around the subject's edges.
    func lightMatched(_ base: CIImage, mask m: CIImage, behind: CIImage, strength: Double, key: String) -> CIImage {
        let ext = base.extent
        let s = CGFloat(strength)
        var subject = base
        if let means = lightingMeans(base, mask: m, behind: behind, key: key) {
            func luma(_ c: [CGFloat]) -> CGFloat { max(0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2], 0.0001) }
            let (ls, lb) = (luma(means.subject), luma(means.background))
            let exposure = min(max(pow(lb / ls, 0.5 * s), 0.4), 2.5)
            // Color of the light: each channel relative to brightness, moved a third of the way, then
            // normalized so it doesn't change brightness.
            var tint = (0..<3).map { c in
                min(max(pow((means.background[c] / lb) / max(means.subject[c] / ls, 0.0001), 0.35 * s), 0.6), 1.6)
            }
            let norm = luma(zip(tint, means.subject).map { $0 * $1 }) / ls
            tint = tint.map { $0 / norm }
            subject = base.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: exposure * tint[0], y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: exposure * tint[1], z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: exposure * tint[2], w: 0),
            ])
        }
        let composite = subject.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: behind, kCIInputMaskImageKey: m,
        ])

        // Light wrap: the background, blurred, mixed into the subject just inside its edge.
        let radius = 0.02 * max(ext.width, ext.height)
        let glow = behind.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: ext)
        let outside = m.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: ext).applyingFilter("CIColorInvert")
        let amount = 0.6 * s
        let edge = m.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: outside])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: amount, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: amount, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: amount, w: 0),
            ])
        return glow.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: composite, kCIInputMaskImageKey: edge,
        ]).cropped(to: ext)
    }

    /// Average color (linear) of the subject, weighted by the mask, and of the background around it. Measured on
    /// small copies and kept: they don't depend on the strength or the render size.
    private func lightingMeans(_ base: CIImage, mask m: CIImage, behind: CIImage, key: String) -> (subject: [CGFloat], background: [CGFloat])? {
        if let hit = lock.withLock({ lightingCache[key] }) { return hit }
        let ext = base.extent
        let f = min(1, 256 / max(ext.width, ext.height))
        let rect = CGRect(x: 0, y: 0, width: max(1, (ext.width * f).rounded(.down)), height: max(1, (ext.height * f).rounded(.down)))
        func small(_ image: CIImage) -> CIImage { image.transformed(by: CGAffineTransform(scaleX: f, y: f)) }
        func average(_ image: CIImage) -> [CGFloat] {
            let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
            var px = [Float](repeating: 0, count: 4)
            context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return px.prefix(3).map { CGFloat($0) }
        }
        func mean(_ image: CIImage, weight: CIImage) -> [CGFloat]? {
            let total = average(weight)[0]
            guard total > 0.02 else { return nil }
            let weighted = image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight])
            return average(weighted).map { $0 / total }
        }
        let weight = small(m)
        guard let subject = mean(small(base), weight: weight),
              let background = mean(small(behind), weight: weight.applyingFilter("CIColorInvert")) else { return nil }
        lock.withLock {
            if lightingCache.count > 16 { lightingCache.removeAll() }
            lightingCache[key] = (subject, background)
        }
        return (subject, background)
    }

    /// Remove Objects' patches laid over `image` in order (they're placed by normalized rects, so they fit a
    /// proxy as well as the full image).
    private func withRemovals(_ image: CIImage, _ removals: [Removal]?, hdr: Bool) -> CIImage {
        guard let removals, !removals.isEmpty else { return image }
        let ext = image.extent
        var img = image
        for removal in removals {
            guard var patch = removalPatch(removal.path) else { continue }
            // (As Extend's fill: a folded patch is unfolded over the HDR picture it was made for, and stays folded over
            // the same picture opened in standard range.)
            if hdr, let headroom = removal.headroom { patch = HighlightFold(headroom: headroom).unfolded(patch) }
            if let opacity = removal.opacity, opacity < 1 {
                patch = patch.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(opacity, 0))])
            }
            let target = Self.pixelRect(removal.rect, in: ext)
            img = patch
                .transformed(by: CGAffineTransform(scaleX: target.width / patch.extent.width, y: target.height / patch.extent.height))
                .transformed(by: CGAffineTransform(translationX: target.minX, y: target.minY))
                .composited(over: img)
        }
        return img.cropped(to: ext)
    }

    /// Patches, decoded once at full size and kept for later renders.
    private func removalPatch(_ path: String) -> CIImage? {
        if let hit = lock.withLock({ patches[path] }) { return hit }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let patch = CIImage(cgImage: cg)
        lock.withLock {
            if patches.count > 32 { patches.removeAll() }
            patches[path] = patch
        }
        return patch
    }

    /// Backdrop pictures, decoded once (upright, at most 4096 px) and kept for later renders. `whole`: at their own
    /// size instead, for Extend's fills, which are made as big as the photo (up to 40 MP) to carry its fine texture;
    /// at 4096 px a 6,000 px fill was shrunk and enlarged again (on a lawn, a tenth of its fine contrast lost).
    private func backdropPicture(_ path: String, whole: Bool = false) -> CIImage? {
        let key = whole ? path + "|whole" : path
        if let hit = lock.withLock({ backdrops[key] }) { return hit }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = whole ? CGImageSourceCreateImageAtIndex(src, 0, nil) : CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096,
              ] as CFDictionary)
        else { return nil }
        let picture = CIImage(cgImage: cg)
        lock.withLock {
            if backdrops.count > 8 { backdrops.removeAll() }
            // (Whole ones, Extend's fills, are up to 40 megapixels.)
            if whole, backdrops.keys.filter({ $0.hasSuffix("|whole") }).count >= 3 { backdrops = backdrops.filter { !$0.key.hasSuffix("|whole") } }
            backdrops[key] = picture
        }
        return picture
    }

    /// A normalized, top-left-origin rect (like `EditState.crop`) in Core Image pixel coordinates of `frame`.
    /// Where the photo is drawn over Extend's fill: white over its picture (all of it, or the part inside a
    /// print's border), ramping to black over `band` at the edges the fill continues past (the crop's
    /// extended sides, and a removed border's). Core Image coordinates: the crop's top is the frame's maxY.
    static func pictureMask(_ frame: CGRect, content: CGRect?, band: CGFloat, crop c: CGRect) -> CIImage {
        let n = content ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let r = CGRect(x: frame.minX + n.minX * frame.width, y: frame.minY + (1 - n.maxY) * frame.height,
                       width: n.width * frame.width, height: n.height * frame.height)
        var mask = CIImage(color: .white).cropped(to: r)
        guard band > 0 else { return mask }
        func ramp(from: CGPoint, to: CGPoint) -> CIImage {
            CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(cgPoint: from), "inputPoint1": CIVector(cgPoint: to),
                "inputColor0": CIColor.black, "inputColor1": CIColor.white,
            ])!.outputImage!
        }
        var edges: [CIImage] = []
        if c.minX < -0.001 || n.minX > 0.0005 { edges.append(ramp(from: CGPoint(x: r.minX, y: 0), to: CGPoint(x: r.minX + band, y: 0))) }
        if c.maxX > 1.001 || n.maxX < 0.9995 { edges.append(ramp(from: CGPoint(x: r.maxX, y: 0), to: CGPoint(x: r.maxX - band, y: 0))) }
        if c.minY < -0.001 || n.minY > 0.0005 { edges.append(ramp(from: CGPoint(x: 0, y: r.maxY), to: CGPoint(x: 0, y: r.maxY - band))) }
        if c.maxY > 1.001 || n.maxY < 0.9995 { edges.append(ramp(from: CGPoint(x: 0, y: r.minY), to: CGPoint(x: 0, y: r.minY + band))) }
        for edge in edges { mask = edge.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: mask]) }
        return mask.cropped(to: r)
    }

    static func pixelRect(_ r: CGRect, in frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + r.minX * frame.width,
               y: frame.minY + (1 - r.maxY) * frame.height,
               width: r.width * frame.width,
               height: r.height * frame.height)
    }

    private func normalized(_ img: CIImage) -> CIImage {
        let ext = img.extent
        guard ext.minX != 0 || ext.minY != 0 else { return img }
        return img.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
    }

    /// The decoded image, downscaled once and cached when a proxy size is requested (keeps slider drags fast).
    /// With `keyPhoto`, a Live Photo's frame chosen as its key photo, as big as the still, in its place (the still
    /// itself until that frame is ready: see `KeyPhotos.prepare`).
    private func baseImage(_ decoded: DecodedImage, maxDimension: CGFloat?, keyPhoto: Double? = nil) -> CIImage {
        let longest = max(decoded.pixelSize.width, decoded.pixelSize.height)
        if let keyPhoto, let frame = KeyPhotos.shared.frame(for: decoded.url, at: keyPhoto, hdr: decoded.isHDR) {
            let size = maxDimension.map { longest > $0 ? CGSize(width: (decoded.pixelSize.width * $0 / longest).rounded(),
                                                                height: (decoded.pixelSize.height * $0 / longest).rounded()) : decoded.pixelSize }
                ?? decoded.pixelSize
            let picture = CIImage(cgImage: frame)
            return picture.clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: size.height / picture.extent.height,
                                                                       kCIInputAspectRatioKey: (size.width / picture.extent.width) / (size.height / picture.extent.height)])
                .cropped(to: CGRect(origin: .zero, size: size))
        }
        guard let maxDimension, longest > maxDimension else { return CIImage(cgImage: decoded.cgImage) }
        let key = "\(decoded.url.path)|\(decoded.pageIndex)|\(ObjectIdentifier(decoded).hashValue)|\(Int(maxDimension))"
        if let hit = lock.withLock({ proxies.first { $0.key == key }?.image }) {
            return CIImage(cgImage: hit)
        }
        let s = maxDimension / longest
        // Clamped first, so the edges don't fade to transparent (Extend would continue a darkened edge).
        let scaled = CIImage(cgImage: decoded.cgImage).clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: s, kCIInputAspectRatioKey: 1,
        ])
        let size = CGRect(x: 0, y: 0, width: (decoded.pixelSize.width * s).rounded(), height: (decoded.pixelSize.height * s).rounded())
        guard let cg = createCGImage(normalized(scaled.cropped(to: size)), like: decoded) else {
            return scaled.cropped(to: size)
        }
        lock.withLock {
            proxies.insert((key, cg), at: 0)
            if proxies.count > 6 { proxies.removeLast() }
        }
        return CIImage(cgImage: cg)
    }

    /// Auto enhance: Core Image's own recipe for the picture. Its tone curve and highlight filter, when it has
    /// them, are given nothing brighter than white (see `OverWhite`).
    private func applyAuto(_ input: CIImage, _ decoded: DecodedImage) -> CIImage {
        var img = input
        let gamut = outputColorSpace(for: decoded)
        for (name, params) in autoRecipe(for: decoded) {
            switch name {
            case "CIToneCurve":
                img = OverWhite.kept(img, gamut: gamut) { $0.applyingFilter(name, parameters: params) }
            case "CIHighlightShadowAdjust":
                let amount = (params["inputHighlightAmount"] as? NSNumber)?.doubleValue ?? 1
                img = OverWhite.kept(img, gamut: gamut, keep: OverWhite.keep(highlights: amount - 1)) { $0.applyingFilter(name, parameters: params) }
            default:
                img = img.applyingFilter(name, parameters: params)
            }
        }
        return img
    }

    private func autoRecipe(for decoded: DecodedImage) -> [(String, [String: Any])] {
        if let hit = lock.withLock({ autoRecipes[decoded.url] }) { return hit }
        let base = baseImage(decoded, maxDimension: 1024)
        let filters = base.autoAdjustmentFilters(options: [.redEye: false])
        let recipe: [(String, [String: Any])] = filters.map { f in
            var params: [String: Any] = [:]
            for key in f.inputKeys where key != kCIInputImageKey {
                if let v = f.value(forKey: key) { params[key] = v }
            }
            return (f.name, params)
        }
        lock.withLock { autoRecipes[decoded.url] = recipe }
        return recipe
    }

    /// Light and color, in order: `applyLight`, then `applyContrastAndColor`. (The whole picture's own colors,
    /// changed one at a time, go between the two: see `applyAdjustments`.)
    private func applyLightAndColor(_ input: CIImage, _ e: EditState, gamut: CGColorSpace) -> CIImage {
        applyContrastAndColor(applyLight(input, e, gamut: gamut), e)
    }

    /// Exposure, white balance, Brightness, Highlights and Shadows. `gamut`: the picture's own color space.
    /// What's brighter than white (an HDR photo's highlights, or what Exposure pushed there) is left as bright
    /// by Brightness and by Highlights turned up, and brought down by Highlights turned down: see `OverWhite`.
    private func applyLight(_ input: CIImage, _ e: EditState, gamut: CGColorSpace) -> CIImage {
        var img = input
        if e.exposure != 0 {
            img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: e.exposure])
        }
        img = WhiteBalance.apply(img, temperature: e.temperature, tint: e.tint)
        if e.brightness != 0 || e.highlights > 0 {
            let b = e.brightness * 0.12
            let h = max(0, e.highlights) * 0.1
            func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
            img = OverWhite.kept(img, gamut: gamut) {
                $0.applyingFilter("CIToneCurve", parameters: [
                    "inputPoint0": CIVector(x: 0, y: 0),
                    "inputPoint1": CIVector(x: 0.25, y: clamp(0.25 + b * 0.8)),
                    "inputPoint2": CIVector(x: 0.5, y: clamp(0.5 + b)),
                    "inputPoint3": CIVector(x: 0.75, y: clamp(0.75 + b * 0.7 + h)),
                    "inputPoint4": CIVector(x: 1, y: 1),
                ])
            }
        }
        if e.highlights < 0 || e.shadows != 0 {
            img = OverWhite.kept(img, gamut: gamut, keep: OverWhite.keep(highlights: e.highlights)) {
                $0.applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 1 + min(0, e.highlights),
                    "inputShadowAmount": e.shadows,
                ])
            }
        }
        return img
    }

    /// Contrast, Saturation and Vibrance.
    private func applyContrastAndColor(_ input: CIImage, _ e: EditState) -> CIImage {
        var img = input
        if e.contrast != 0 || e.saturation != 0 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + e.contrast * 0.4,
                kCIInputSaturationKey: 1 + e.saturation,
                kCIInputBrightnessKey: 0,
            ])
        }
        if e.vibrance != 0 {
            img = img.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: e.vibrance])
        }
        return img
    }

    /// `model`: what the artistic filters draw from.
    private func applyPreset(_ preset: FilterPreset, to img: CIImage, gamut: CGColorSpace, model: PencilSketch.Model, sizeOnly: Bool) -> CIImage {
        switch preset {
        case .none:
            return img
        case .vivid:
            return img
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.3, kCIInputContrastKey: 1.08, kCIInputBrightnessKey: 0])
                .applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: 0.35])
        case .warm:
            return img.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 8200, y: 6), "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        case .cool:
            return img.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 5200, y: -4), "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        case .dramatic:
            return OverWhite.kept(img, gamut: gamut, keep: OverWhite.keep(highlights: -0.3)) {
                $0.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.7, "inputShadowAmount": 0.25])
            }
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.85, kCIInputContrastKey: 1.22, kCIInputBrightnessKey: -0.02])
        case .mono: return img.applyingFilter("CIPhotoEffectMono")
        case .noir: return img.applyingFilter("CIPhotoEffectNoir")
        case .silvertone: return img.applyingFilter("CIPhotoEffectTonal")
        case .chrome: return img.applyingFilter("CIPhotoEffectChrome")
        case .fade: return img.applyingFilter("CIPhotoEffectFade")
        case .instant: return img.applyingFilter("CIPhotoEffectInstant")
        case .process: return img.applyingFilter("CIPhotoEffectProcess")
        case .transfer: return img.applyingFilter("CIPhotoEffectTransfer")
        case .sepia: return img.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.85])
        case .pencil: return PencilSketch.apply(img, from: model, colored: false, sizeOnly: sizeOnly)
        case .coloredPencil: return PencilSketch.apply(img, from: model, colored: true, sizeOnly: sizeOnly)
        }
    }

    private func applyOrientation(_ input: CIImage, _ e: EditState) -> CIImage {
        var img = input
        if e.flipHorizontal { img = img.oriented(.upMirrored) }
        if e.flipVertical { img = img.oriented(.downMirrored) }
        switch ((e.quarterTurns % 4) + 4) % 4 {
        case 1: img = img.oriented(.right)
        case 2: img = img.oriented(.down)
        case 3: img = img.oriented(.left)
        default: break
        }
        return normalized(img)
    }

    /// Rotates by `degrees` (clockwise) and crops to the largest centered rectangle of the
    /// original aspect ratio that contains no empty corners.
    private func straightened(_ input: CIImage, degrees: Double) -> CIImage {
        let ext = input.extent
        let theta = degrees * .pi / 180
        let center = CGPoint(x: ext.midX, y: ext.midY)
        let rotation = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: -theta)
            .translatedBy(x: -center.x, y: -center.y)
        let rotated = input.clampedToExtent().transformed(by: rotation)
        let scale = Self.inscribedScale(size: ext.size, degrees: degrees)
        let w = ext.width * scale
        let h = ext.height * scale
        let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h).integral
        return normalized(rotated.cropped(to: rect))
    }

    static func inscribedScale(size: CGSize, degrees: Double) -> CGFloat {
        let t = abs(degrees) * .pi / 180
        let w = size.width / 2
        let h = size.height / 2
        let s1 = w / (w * cos(t) + h * sin(t))
        let s2 = h / (w * sin(t) + h * cos(t))
        return min(s1, s2, 1)
    }
}
