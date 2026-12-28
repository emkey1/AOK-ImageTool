import CoreGraphics
import Foundation

nonisolated enum FilterPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case none, vivid, warm, cool, dramatic, mono, noir, silvertone, chrome, fade, instant, process, transfer, sepia
    /// Artistic: the picture drawn rather than toned (`PencilSketch`).
    case pencil, coloredPencil

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "Original"
        case .vivid: "Vivid"
        case .warm: "Warm"
        case .cool: "Cool"
        case .dramatic: "Dramatic"
        case .mono: "Mono"
        case .noir: "Noir"
        case .silvertone: "Silvertone"
        case .chrome: "Chrome"
        case .fade: "Fade"
        case .instant: "Instant"
        case .process: "Process"
        case .transfer: "Transfer"
        case .sepia: "Sepia"
        case .pencil: "Pencil Sketch"
        case .coloredPencil: "Colored Pencil"
        }
    }

    /// Shown under Artistic in Adjust, apart from the looks that tone the photo.
    var isArtistic: Bool { self == .pencil || self == .coloredPencil }
}

/// What part of the image to keep when cutting out.
nonisolated enum Cutout: Codable, Equatable, Hashable, Sendable {
    /// Foreground subjects detected by Vision.
    case subject
    /// A user-selected object (click-to-select); mask lives in `MaskStore`.
    case object(UUID)
}

/// What shows where a cutout removed the background.
nonisolated enum Backdrop: Codable, Equatable, Hashable, Sendable {
    /// A solid sRGB color, components 0...1.
    case color(red: Double, green: Double, blue: Double, alpha: Double)
    /// The image's own original pixels, blurred; `amount` 0...1.
    case blur(amount: Double)
    /// A picture kept by `BackdropStore`, drawn to fill the picture as `frame` showed it (see `BackdropFrame`).
    case image(path: String, frame: BackdropFrame? = nil)

    var isOpaque: Bool {
        if case .color(_, _, _, let alpha) = self { return alpha >= 1 }
        return true
    }

    /// A transplanted picture (chosen or generated), whose light the subject can be matched to.
    var isPicture: Bool {
        if case .image = self { return true }
        return false
    }
}

/// Where a background picture goes: the picture as it was shown when the background was put behind it (turned,
/// flipped, straightened, cropped, corrected). The background fills that upright, so a picture chosen or painted
/// for a turned or cropped photo fits what was on screen; from then on it's part of the photo, and turns and crops
/// with it. A background put behind a photo shown as it was taken has none, and fills the image itself, as do
/// backgrounds from before frames were kept.
nonisolated struct BackdropFrame: Codable, Equatable, Hashable, Sendable {
    var quarterTurns = 0
    var flipHorizontal = false
    var flipVertical = false
    var straighten: Double = 0
    var crop: CGRect?
    var perspective: Quad?
    var verticalTilt: Double?
    var horizontalTilt: Double?

    /// Edits that change the picture's shape this way, and nothing else.
    var edits: EditState {
        var e = EditState()
        e.quarterTurns = quarterTurns
        e.flipHorizontal = flipHorizontal
        e.flipVertical = flipVertical
        e.straighten = straighten
        e.verticalTilt = verticalTilt
        e.horizontalTilt = horizontalTilt
        e.crop = crop
        e.perspective = perspective
        return e
    }
}

/// Content synthesized beyond the image's edges by Extend.
nonisolated struct ExtendFill: Codable, Equatable, Hashable, Sendable {
    /// A picture kept by `ExtendFillStore`, covering `canvas` (original pixels included, drawn underneath).
    var path: String
    /// The frame it was made for: normalized, top-left origin, same space as `EditState.crop` (exceeds 0...1).
    var canvas: CGRect
    /// Generated fills: the photo cross-fades into the fill over this band just inside its extended edges
    /// (a fraction of the photo's shorter side), where the fill holds a generated version of the photo's
    /// edge. nil: the photo sits on the fill with a hard edge.
    var feather: Double?
    /// A generated fill's quick first version, shown while the final one is made.
    var isDraft: Bool?
    /// For a scanned print, the picture inside its border (normalized, in the image): only that part of the
    /// photo is drawn over the fill, which replaces the border. nil: all of it.
    var content: CGRect?
    /// For an HDR picture: the fill is a folded picture (`HighlightFold`), whose highlights, up to this many
    /// times white, are under white in it, and it's unfolded where it's drawn. nil: drawn as it is (an
    /// ordinary picture's fill, and an HDR picture's from before December 2026, which is in the picture's own space).
    var headroom: Double?

    /// Whether a crop can use this fill (it lies within the canvas the fill covers).
    func covers(_ crop: CGRect) -> Bool {
        canvas.insetBy(dx: -0.002, dy: -0.002).contains(crop)
    }
}

/// An area painted out by Remove Objects: a patch over the original pixels, before any other edit.
nonisolated struct Removal: Codable, Equatable, Hashable, Sendable {
    /// A picture kept by `RemovalStore`, see-through around what it replaces so it blends in.
    var path: String
    /// Where it goes: normalized, top-left origin, in the image as decoded (upright, before other edits).
    var rect: CGRect
    /// How much of it shows (Change Objects' strength); nil is all of it.
    var opacity: Double?
    /// For an HDR picture: the patch is a folded picture, as Extend's fill is (`ExtendFill.headroom`). nil: drawn as it is.
    var headroom: Double?
}

/// How Extend fills the new area.
nonisolated enum ExtendMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Content-aware: texture copied from the photo itself (fast, always available).
    case match
    /// New content drawn by the on-device generative model (needs the model installed).
    case generate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .match: "Match Photo"
        case .generate: "Generate"
        }
    }
}

/// Black and white, the darkroom way: a camera filter decides how colors become grays (a red filter turns
/// blue skies dark), and the print can be toned. Image ▸ Black & White makes a copy with it.
nonisolated struct BlackAndWhite: Codable, Equatable, Hashable, Sendable {
    enum Filter: String, Codable, CaseIterable, Identifiable, Sendable {
        case neutral, red, orange, yellow, green, blue

        var id: String { rawValue }

        var title: String {
            switch self {
            case .neutral: "Neutral"
            case .red: "Red Filter"
            case .orange: "Orange Filter"
            case .yellow: "Yellow Filter"
            case .green: "Green Filter"
            case .blue: "Blue Filter"
            }
        }

        var help: String {
            switch self {
            case .neutral: "Grays as the eye sees brightness"
            case .red: "Dark, dramatic skies; smooth skin"
            case .orange: "Darker skies, warm skin tones lifted"
            case .yellow: "A little more contrast in skies"
            case .green: "Lighter foliage, more defined skin"
            case .blue: "Brighter skies and haze, darker skin and reds"
            }
        }

        /// How much each of red, green and blue (linear light) counts toward the gray; they add up to 1.
        var weights: (red: Double, green: Double, blue: Double) {
            switch self {
            case .neutral: (0.2126, 0.7152, 0.0722)
            case .red: (0.75, 0.25, 0)
            case .orange: (0.55, 0.40, 0.05)
            case .yellow: (0.40, 0.55, 0.05)
            case .green: (0.15, 0.80, 0.05)
            case .blue: (0.10, 0.30, 0.60)
            }
        }
    }

    enum Toning: String, Codable, CaseIterable, Identifiable, Sendable {
        case none, sepia, warm, cool

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: "None"
            case .sepia: "Sepia"
            case .warm: "Warm"
            case .cool: "Cool"
            }
        }

        /// What the gray is multiplied by, per channel, at full strength.
        var tint: (red: Double, green: Double, blue: Double) {
            switch self {
            case .none: (1, 1, 1)
            case .sepia: (1.12, 0.98, 0.76)
            case .warm: (1.06, 1, 0.9)
            case .cool: (0.9, 0.98, 1.1)
            }
        }
    }

    var filter = Filter.neutral
    var toning = Toning.none
    var toningAmount = 0.6

    /// The choice used last (Black & White starts from it).
    static var last: BlackAndWhite {
        get {
            UserDefaults.standard.data(forKey: PrefKey.blackAndWhite).flatMap { try? JSONDecoder().decode(BlackAndWhite.self, from: $0) }
                ?? BlackAndWhite()
        }
        set { Prefs.set(try? JSONEncoder().encode(newValue), PrefKey.blackAndWhite) }
    }
}

/// Four corners in normalized, lower-left-origin coordinates (Vision / Core Image convention).
nonisolated struct Quad: Codable, Equatable, Hashable, Sendable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint
    /// Width over height of what the quad is a picture of, when it was worked out (see `trueAspect`); squared up,
    /// it's given that shape. Nil: as long as its sides look (Core Image's own guess), as before it was kept.
    var aspect: Double? = nil
}

/// Non-destructive edit recipe. Rendering it over the original produces the edited image.
nonisolated struct EditState: Codable, Equatable, Sendable {
    // Geometry
    var quarterTurns = 0
    var flipHorizontal = false
    var flipVertical = false
    var straighten: Double = 0 {        // degrees, clockwise positive
        didSet { if straighten != oldValue { extendFill = nil } }
    }
    /// Crop's Vertical and Horizontal, in degrees: the picture tilted in depth, as Photos has it, after the turns
    /// and flips and together with the straightening (see `Tilt`). Positive pushes the top back (brings the right
    /// side forward), as Photos' sliders do. nil is none. (Optional, like everything added later, so saved edits
    /// still decode.)
    var verticalTilt: Double? {
        didSet { if verticalTilt != oldValue { extendFill = nil } }
    }
    var horizontalTilt: Double? {
        didSet { if horizontalTilt != oldValue { extendFill = nil } }
    }
    var crop: CGRect?                   // normalized, top-left origin, in post-rotation space; past 0...1 = Extend
    var perspective: Quad? {            // document/keystone correction, applied first
        didSet { if perspective != oldValue { extendFill = nil } }
    }
    /// What fills a crop that reaches past the image (made from the image at the current geometry).
    var extendFill: ExtendFill?
    /// Seed for the fill, so redoing an edit reproduces the same fill; "Try Again" picks a new one.
    var extendSeed: UInt64?
    /// nil means `.match`. (Optional, like everything added later, so saved edits still decode.)
    var extendMethod: ExtendMethod? {
        didSet { if extendMethod != oldValue { extendFill = nil } }
    }
    /// What to generate in the new area; nil or empty lets the model continue the scene on its own.
    var extendPrompt: String? {
        didSet { if extendPrompt != oldValue { extendFill = nil } }
    }
    /// The part of the photo the new area is made of (normalized, like `crop`, inside 0...1): Match Photo copies
    /// only from it, and Generate starts from it and takes its texture. nil: the whole photo, as before this
    /// existed. (Optional, like everything added later, so saved edits still decode.)
    var extendSample: CGRect? {
        didSet { if extendSample != oldValue { extendFill = nil } }
    }

    var effectiveExtendMethod: ExtendMethod { extendMethod ?? .match }

    /// The tilts as plain numbers, for sliders: 0 is none.
    var vertical: Double {
        get { verticalTilt ?? 0 }
        set { verticalTilt = newValue == 0 ? nil : newValue }
    }
    var horizontal: Double {
        get { horizontalTilt ?? 0 }
        set { horizontalTilt = newValue == 0 ? nil : newValue }
    }

    var isTilted: Bool { vertical != 0 || horizontal != 0 }

    /// How a picture `size` big (turned and flipped) is tilted and straightened; nil when it isn't tilted (it's
    /// then straightened on its own, as it always was).
    func tilt(of size: CGSize) -> Tilt? {
        isTilted ? Tilt(size: size, vertical: vertical, horizontal: horizontal, straighten: straighten) : nil
    }

    /// A Live Photo's key photo chosen from its motion: the frame shown this many seconds into the motion is the
    /// picture, in place of the still the camera took (see `KeyPhotos`). Nil: the camera's still. (Optional, like
    /// everything added later, so saved edits still decode.)
    var keyPhoto: Double? {
        didSet { if keyPhoto != oldValue { extendFill = nil } }
    }

    /// Objects painted out (Remove Objects), in the order they were removed. Extend continues the result.
    var removals: [Removal]? {
        didSet { if removals != oldValue { extendFill = nil } }
    }

    // Light
    var autoEnhance = false
    var exposure: Double = 0            // EV, -2...2
    var brightness: Double = 0          // -1...1
    var contrast: Double = 0            // -1...1
    var highlights: Double = 0          // -1...1
    var shadows: Double = 0             // -1...1

    // Color
    var saturation: Double = 0          // -1...1
    var vibrance: Double = 0            // -1...1
    var temperature: Double = 0         // -1...1 (warm positive)
    var tint: Double = 0                // -1...1 (magenta positive)
    /// The picture's reds, oranges … magentas, each changed on its own (see `ColorMix`); nil is none. (Optional,
    /// like everything added later, so saved edits still decode.)
    var colorMix: ColorMix?

    /// One color's saturation, brightness or hue as a plain number, for sliders: 0 is unchanged.
    subscript(mix band: ColorMix.Band, part: ColorMix.Part) -> Double {
        get { colorMix?[band, part] ?? 0 }
        set {
            var mix = colorMix ?? ColorMix()
            mix[band, part] = newValue
            colorMix = mix.isEmpty ? nil : mix
        }
    }

    /// One color put back as it was (and no color settings left at all, if that was the last: an empty set
    /// would count as an edit).
    mutating func resetColor(_ band: ColorMix.Band) {
        guard var mix = colorMix else { return }
        mix.reset(band)
        colorMix = mix.isEmpty ? nil : mix
    }

    // Detail & effects
    var sharpness: Double = 0           // 0...1
    var noiseReduction: Double = 0      // 0...1
    var vignette: Double = 0            // 0...1

    var filter: FilterPreset = .none
    var filterIntensity: Double = 1

    var cutout: Cutout?
    /// Drawn behind a cutout; nil leaves the removed area transparent.
    var background: Backdrop?
    /// 0...1: how far the subject's light and color move toward a picture background (nil: off).
    var matchLighting: Double?

    /// Selected objects' own light, color and detail, on top of the whole picture's (see `LocalAdjustment`).
    var localAdjustments: [LocalAdjustment]?

    static let identity = EditState()

    /// No edits that show: also when what's left can't change the picture (a slider within a hair of zero, a
    /// color mix that changes no color, an empty list of removals, a crop of the whole picture, Extend's settings with nothing extended, a filter's
    /// strength with no filter), so an image isn't "edited" with nothing to see or undo.
    var isIdentity: Bool { shown == .identity }

    /// These edits without what can't show (see `isIdentity`).
    var shown: EditState {
        var e = self
        for key in [\EditState.exposure, \.brightness, \.contrast, \.highlights, \.shadows, \.saturation, \.vibrance,
                    \.temperature, \.tint, \.sharpness, \.noiseReduction, \.vignette] where abs(e[keyPath: key]) < 0.005 {
            e[keyPath: key] = 0
        }
        if abs(e.straighten) < 0.05 { e.straighten = 0 }
        if abs(e.vertical) < 0.05 { e.verticalTilt = nil }
        if abs(e.horizontal) < 0.05 { e.horizontalTilt = nil }
        e.quarterTurns = ((e.quarterTurns % 4) + 4) % 4
        if let c = e.crop, abs(c.minX) < 0.0005, abs(c.minY) < 0.0005, abs(c.width - 1) < 0.0005, abs(c.height - 1) < 0.0005 { e.crop = nil }
        if e.removals?.isEmpty == true { e.removals = nil }
        if let mix = e.colorMix?.shown { e.colorMix = mix.isEmpty ? nil : mix }
        if let locals = e.localAdjustments {
            let kept = locals.map(\.shown).filter { !$0.isEmpty }
            e.localAdjustments = kept.isEmpty ? nil : kept
        }
        if !e.cropExtendsBeyondImage {
            e.extendFill = nil
            e.extendSeed = nil
            e.extendMethod = nil
            e.extendPrompt = nil
            e.extendSample = nil
        }
        if e.filter == .none { e.filterIntensity = 1 }
        return e
    }

    /// True when the result has see-through areas that the edits introduced.
    var hasTransparency: Bool {
        cutout != nil && background?.isOpaque != true
    }

    /// Removes the cutout along with whatever was drawn behind it.
    mutating func removeCutout() {
        cutout = nil
        background = nil
        matchLighting = nil
    }

    /// The crop reaches past the image's edges (Extend).
    var cropExtendsBeyondImage: Bool {
        guard let c = crop else { return false }
        return c.minX < -0.001 || c.minY < -0.001 || c.maxX > 1.001 || c.maxY > 1.001
    }

    /// The crop reaches past the image but no current fill covers it.
    var needsExtendFill: Bool {
        guard cropExtendsBeyondImage, let c = crop else { return false }
        guard let fill = extendFill, fill.covers(c) else { return true }
        return fill.isDraft == true
    }

    var hasGeometryChange: Bool {
        quarterTurns % 4 != 0 || flipHorizontal || flipVertical || straighten != 0 || isTilted || crop != nil || perspective != nil
    }

    /// Where a background put behind the picture now goes (see `BackdropFrame`): nil when it shows the image as
    /// it was taken.
    var backdropFrame: BackdropFrame? {
        let s = shown
        guard s.hasGeometryChange else { return nil }
        return BackdropFrame(quarterTurns: s.quarterTurns, flipHorizontal: s.flipHorizontal, flipVertical: s.flipVertical,
                             straighten: s.straighten, crop: s.crop, perspective: s.perspective,
                             verticalTilt: s.verticalTilt, horizontalTilt: s.horizontalTilt)
    }

    var hasAdjustments: Bool {
        var copy = self
        copy.quarterTurns = 0
        copy.flipHorizontal = false
        copy.flipVertical = false
        copy.straighten = 0
        copy.verticalTilt = nil
        copy.horizontalTilt = nil
        copy.crop = nil
        copy.perspective = nil
        copy.extendFill = nil
        copy.extendSeed = nil
        copy.extendMethod = nil
        copy.extendPrompt = nil
        copy.extendSample = nil
        copy.removals = nil
        copy.keyPhoto = nil
        copy.removeCutout()
        return !copy.isIdentity
    }

    /// Rotates the visible image by 90°, carrying the crop rectangle and the tilt along (what was its top, pushed
    /// back, is now its side).
    mutating func rotate(clockwise: Bool) {
        quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        (vertical, horizontal) = clockwise ? (horizontal, -vertical) : (-horizontal, vertical)
        extendFill = nil
        if let c = crop {
            crop = clockwise
                ? CGRect(x: 1 - c.maxY, y: c.minX, width: c.height, height: c.width)
                : CGRect(x: c.minY, y: 1 - c.maxX, width: c.height, height: c.width)
        }
        if let c = extendSample {
            extendSample = clockwise
                ? CGRect(x: 1 - c.maxY, y: c.minX, width: c.height, height: c.width)
                : CGRect(x: c.minY, y: 1 - c.maxX, width: c.height, height: c.width)
        }
    }

    /// Flips the visible image. Flips are applied before rotation in the pipeline, so a visual
    /// horizontal flip on a sideways image is a vertical flip of the source.
    mutating func flip(horizontal: Bool) {
        let sourceHorizontal = (quarterTurns % 2 == 0) == horizontal
        if sourceHorizontal { flipHorizontal.toggle() } else { flipVertical.toggle() }
        straighten = -straighten
        if horizontal { self.horizontal = -self.horizontal } else { vertical = -vertical }
        extendFill = nil
        if let c = crop {
            crop = horizontal
                ? CGRect(x: 1 - c.maxX, y: c.minY, width: c.width, height: c.height)
                : CGRect(x: c.minX, y: 1 - c.maxY, width: c.width, height: c.height)
        }
        if let c = extendSample {
            extendSample = horizontal
                ? CGRect(x: 1 - c.maxX, y: c.minY, width: c.width, height: c.height)
                : CGRect(x: c.minX, y: 1 - c.maxY, width: c.width, height: c.height)
        }
    }

    /// What belongs to this picture alone, as opposed to its adjustments (light, color, detail, the filter): its
    /// turn, crop, straightening and tilt, Extend, retouching, cutout and background, its selected objects'
    /// adjustments (their selections fit only this picture), and a Live Photo's key photo.
    private var ownParts: (Int, Bool, Bool, Double, Double?, Double?, CGRect?, Quad?, Cutout?, Backdrop?, Double?, [Removal]?, UInt64?,
                           ExtendMethod?, String?, CGRect?, [LocalAdjustment]?, Double?, ExtendFill?) {
        get {
            (quarterTurns, flipHorizontal, flipVertical, straighten, verticalTilt, horizontalTilt, crop, perspective, cutout, background,
             matchLighting, removals, extendSeed, extendMethod, extendPrompt, extendSample, localAdjustments, keyPhoto, extendFill)
        }
        set {
            // The fill comes last: setting straighten, a tilt, perspective or the key photo clears it.
            (quarterTurns, flipHorizontal, flipVertical, straighten, verticalTilt, horizontalTilt, crop, perspective, cutout, background,
             matchLighting, removals, extendSeed, extendMethod, extendPrompt, extendSample, localAdjustments, keyPhoto, extendFill) = newValue
        }
    }

    /// Reset Adjustments: the whole picture's and its selected objects' (its turn, crop and so on stay).
    mutating func resetAdjustments() {
        let own = ownParts
        self = EditState()
        ownParts = own
        localAdjustments = nil
    }

    /// The adjustments alone, for Copy Edits.
    var adjustments: EditState {
        var e = self
        e.ownParts = EditState().ownParts
        return e
    }

    /// Paste Edits: `other`'s adjustments, this picture keeping its own parts.
    mutating func takeAdjustments(from other: EditState) {
        let own = ownParts
        self = other
        ownParts = own
    }

    /// For the copy a tool's Done saves (a retouched or adjusted copy), when the picture has been cropped,
    /// straightened, tilted or squared up: `baked` is what goes into the copy's pixels, everything but the shape,
    /// so the copy is the whole picture; `shape` (the crop, turns, straightening, tilt and document fix, and the
    /// vignette, which is laid on the final frame) becomes the copy's own edits, still to be changed. Before
    /// December 2026 the copy was the picture as cropped just then: "I cropped an image, used clone and heal,
    /// changed my mind and cropped the image again, and the clone and heal had been reset", because the rest of
    /// the picture was only in the original, which has no heals.
    ///
    /// Nil when there's nothing to keep changeable (a turn or flip alone loses nothing, and is baked in), and
    /// for what belongs to the frame it was made in: an Extend fill, a cutout, a background.
    var copyParts: (baked: EditState, shape: EditState)? {
        let s = shown
        guard s.crop != nil || s.straighten != 0 || s.isTilted || s.perspective != nil else { return nil }
        guard !cropExtendsBeyondImage, cutout == nil, background == nil else { return nil }
        var baked = self
        baked.resetGeometry()
        baked.vignette = 0
        var shape = EditState()
        shape.perspective = perspective
        shape.quarterTurns = quarterTurns
        shape.flipHorizontal = flipHorizontal
        shape.flipVertical = flipVertical
        shape.straighten = straighten
        shape.verticalTilt = verticalTilt
        shape.horizontalTilt = horizontalTilt
        shape.crop = crop
        shape.vignette = vignette
        return (baked, shape)
    }

    mutating func resetGeometry() {
        quarterTurns = 0
        flipHorizontal = false
        flipVertical = false
        straighten = 0
        verticalTilt = nil
        horizontalTilt = nil
        crop = nil
        perspective = nil
        extendFill = nil
        extendSeed = nil
        extendMethod = nil
        extendPrompt = nil
        extendSample = nil
    }

    /// The pictures the edits use (an Extend fill, a background, removed objects' patches, the selections of
    /// adjusted objects and of one cut out) are all on this Mac.
    var referencedFilesExist: Bool {
        var paths = (removals ?? []).map(\.path) + (localAdjustments ?? []).map(\.mask)
        if let fill = extendFill { paths.append(fill.path) }
        if case .image(let path, _) = background { paths.append(path) }
        if case .object(let id) = cutout { paths.append(SelectionStore.cutoutURL(id).path) }
        return paths.allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }

    /// What an Extend fill is made from: everything up to the geometry stage, plus how it's filled. Equal
    /// keys give the same fill (for any crop the fill covers).
    var extendSourceKey: String {
        var g = self
        g.resetAdjustments()
        g.crop = nil
        g.extendFill = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(g)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

nonisolated extension EditState {
    /// The same for the same edits, different for others: to tell whether something made from them is out of date.
    /// (With its keys in order. `JSONEncoder` puts them in any order otherwise, the same value coming out one way now
    /// and another a moment later: the Adjust panel's previews then never stopped being made again.)
    var fingerprint: Data? { Self.fingerprint(of: self) }

    static func fingerprint<T: Encodable>(of value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(value)
    }
}

nonisolated extension EditState {
    /// The edits as Auto Straighten looks at the picture: whole, not turned yet, and without a filter, since a
    /// drawing's strokes (Pencil Sketch) aren't the photo's lines.
    var unleveled: EditState {
        var e = self
        e.straighten = 0
        e.crop = nil
        e.filter = .none
        return e
    }
}
