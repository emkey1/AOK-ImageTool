import CoreGraphics
import CoreImage
import Foundation

/// The Adjust panel's eight colors, each changed on its own (`EditState.colorMix`): the picture's reds, oranges,
/// yellows, greens, aquas, blues, purples and magentas made more or less saturated, lighter or darker, or shifted
/// in hue, the rest left as it is. A sky is deepened without touching the faces under it; a lawn made less
/// yellow; one loud jacket calmed down.
///
/// A color is one of the eight by its hue alone, and a hue between two of them is partly each, so a change
/// fades from one color into the next with no edge (see `Band.center`, and ColorMix.metal, which does the work
/// on every pixel). Grays have no hue and never change.
nonisolated struct ColorMix: Codable, Equatable, Hashable, Sendable {
    enum Band: Int, CaseIterable, Identifiable, Sendable {
        case red, orange, yellow, green, aqua, blue, purple, magenta

        var id: Int { rawValue }

        /// "Red Saturation"
        var title: String {
            switch self {
            case .red: "Red"
            case .orange: "Orange"
            case .yellow: "Yellow"
            case .green: "Green"
            case .aqua: "Aqua"
            case .blue: "Blue"
            case .purple: "Purple"
            case .magenta: "Magenta"
            }
        }

        /// The picture's…
        var plural: String { title + "s" }

        /// What's usually this color in a photo, for the swatch's help.
        var examples: String {
            switch self {
            case .red: "lips, rosy skin, bricks, red flowers"
            case .orange: "skin, wood, sunsets"
            case .yellow: "sand, dry grass, lamplight"
            case .green: "leaves and lawns"
            case .aqua: "tropical water, a sky near the horizon"
            case .blue: "skies, the sea, denim"
            case .purple: "violets, dusk shadows"
            case .magenta: "pinks, fuchsia flowers"
            }
        }

        /// Where the color is at its fullest: its hue in OKLab, in degrees. Placed by where things of that name
        /// fall, not evenly: the hues from green to blue take up more of the circle than those from red to
        /// yellow. Measured on sample colors: lips 22°, skin from 29° (rosy) through 45° (a color chart's light
        /// and dark skin) to 72° (tan), so skin is red and orange both and no one color is "the skin"; foliage
        /// 135° to 141°; the sea 226°; a clear sky 257° to 262°. ColorMix.metal has the same numbers
        /// (`centers`); change them together.
        var center: Double {
            switch self {
            case .red: 25
            case .orange: 62
            case .yellow: 103
            case .green: 140
            case .aqua: 192
            case .blue: 253
            case .purple: 300
            case .magenta: 335
            }
        }

        /// The swatch in the panel: sRGB, 0…1, a color at about the band's center.
        var swatch: (red: Double, green: Double, blue: Double) {
            switch self {
            case .red: (0.886, 0.239, 0.204)
            case .orange: (0.925, 0.557, 0.196)
            case .yellow: (0.878, 0.792, 0.196)
            case .green: (0.282, 0.675, 0.298)
            case .aqua: (0.133, 0.722, 0.698)
            case .blue: (0.227, 0.494, 0.886)
            case .purple: (0.588, 0.376, 0.886)
            case .magenta: (0.839, 0.298, 0.698)
            }
        }

        var next: Band { Band(rawValue: (rawValue + 1) % 8)! }
        var previous: Band { Band(rawValue: (rawValue + 7) % 8)! }

        /// Degrees of hue from this color's center on to `other`'s (going up the circle).
        func gap(to other: Band) -> Double {
            (other.center - center + 360).truncatingRemainder(dividingBy: 360)
        }
    }

    /// What can be changed about a color.
    enum Part: Sendable {
        case saturation, brightness, hue
    }

    /// Each color's settings, in `Band` order, -1…1 (the panel's -100…+100); 0 leaves it as it is.
    ///
    /// - saturation: -1 takes the color out (gray, as light as it was); +1 is two and a half times as colorful
    ///   where the picture's gamut has room, less where it hasn't. More colorful is also deeper: a color is
    ///   never left stronger in its strongest component than it was, so a light one (a bright sky) gets richer
    ///   and a little darker instead of clipping at white.
    /// - brightness: a stop darker or lighter at the ends. A color already as strong as it can be (a sky at full
    ///   blue) can only get lighter by getting paler, and does.
    /// - hue: three tenths of the way to the next color (+) or the one before (-) at the ends (`hueReach`).
    private(set) var saturation = [Double](repeating: 0, count: 8)
    private(set) var brightness = [Double](repeating: 0, count: 8)
    private(set) var hue = [Double](repeating: 0, count: 8)

    /// How far Hue goes at its ends, as a part of the way to the neighboring color. Under a third: at a third,
    /// two neighbors pulled all the way toward each other bring the hues halfway between them to one hue (every
    /// shade there the same), and past it they swap places and tear a gradient.
    static let hueReach = 0.3

    init() {}

    subscript(band: Band, part: Part) -> Double {
        get {
            switch part {
            case .saturation: saturation[band.rawValue]
            case .brightness: brightness[band.rawValue]
            case .hue: hue[band.rawValue]
            }
        }
        set {
            // (A number that isn't one would pass through both comparisons.)
            let v = newValue.isFinite ? min(max(newValue, -1), 1) : 0
            switch part {
            case .saturation: saturation[band.rawValue] = v
            case .brightness: brightness[band.rawValue] = v
            case .hue: hue[band.rawValue] = v
            }
        }
    }

    /// `band` is changed in some way.
    func isChanged(_ band: Band) -> Bool {
        saturation[band.rawValue] != 0 || brightness[band.rawValue] != 0 || hue[band.rawValue] != 0
    }

    /// No color is changed.
    var isEmpty: Bool { !Band.allCases.contains(where: isChanged) }

    /// Without what can't show (a slider within a hair of zero), as `EditState.shown`.
    var shown: ColorMix {
        var m = self
        func cleared(_ values: [Double]) -> [Double] { values.map { abs($0) < 0.005 ? 0 : $0 } }
        m.saturation = cleared(saturation)
        m.brightness = cleared(brightness)
        m.hue = cleared(hue)
        return m
    }

    mutating func reset(_ band: Band) {
        saturation[band.rawValue] = 0
        brightness[band.rawValue] = 0
        hue[band.rawValue] = 0
    }

    // Read leniently (a list that's missing, short or long, a value out of range), so edits saved by another
    // version still open.
    private enum CodingKeys: String, CodingKey {
        case saturation, brightness, hue
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func values(_ key: CodingKeys) throws -> [Double] {
            let read = try c.decodeIfPresent([Double].self, forKey: key) ?? []
            return (0..<8).map { $0 < read.count && read[$0].isFinite ? min(max(read[$0], -1), 1) : 0 }
        }
        saturation = try values(.saturation)
        brightness = try values(.brightness)
        hue = try values(.hue)
    }
}

// MARK: - Rendering

nonisolated extension ColorMix {
    /// `image` with the colors changed. `gamut` is the color space the picture is kept in (its colors stay inside
    /// it), `headroom` how many times brighter than white its brightest allowed color is (1 for an ordinary
    /// picture; an HDR one's own).
    func applied(to image: CIImage, gamut: CGColorSpace, headroom: Double) -> CIImage {
        let mix = shown
        guard !mix.isEmpty else { return image }
        // What the kernel multiplies chroma by, the stops, and the degrees of hue.
        let scale = mix.saturation.map { $0 < 0 ? 1 + $0 : 1 + 1.5 * $0 }
        let stops = mix.brightness
        let turn = Band.allCases.map { band -> Double in
            let v = mix.hue[band.rawValue]
            return v * (v >= 0 ? band.gap(to: band.next) : band.previous.gap(to: band)) * Self.hueReach
        }
        return Self.run(image, scale: scale, stops: stops, turn: turn, gamut: gamut, headroom: headroom)
    }

    /// `image` as the kernel takes it before it changes anything: each color the one the picture can hold (a
    /// part that Warmth or Tint left below zero is zero, as on the screen). What the eyedropper reads.
    static func taken(_ image: CIImage, gamut: CGColorSpace) -> CIImage {
        run(image, scale: [Double](repeating: 1, count: 8), stops: [Double](repeating: 0, count: 8), turn: [Double](repeating: 0, count: 8),
            gamut: gamut, headroom: 1, only: true)
    }

    /// The kernel over `image`. `only`: nothing changed, each pixel as the color the picture can hold.
    private static func run(_ image: CIImage, scale: [Double], stops: [Double], turn: [Double], gamut: CGColorSpace, headroom: Double,
                            only: Bool = false) -> CIImage {
        guard let kernel else { return image }
        func vector(_ v: [Double], _ from: Int) -> CIVector { CIVector(x: v[from], y: v[from + 1], z: v[from + 2], w: v[from + 3]) }
        let rows = rows(into: gamut)
        // The gamut a pixel is brought into first: the picture's own. A picture kept in an extended-range space
        // (extended sRGB or Display P3, as an EXR or a float TIFF may be: components below zero and above one
        // are its colors too) has colors beyond its own primaries: those stay, out to Rec. 2020's, which holds
        // only colors there are. An HDR photo isn't of that kind: its space (PQ or HLG, named or not) holds
        // nothing beyond its primaries, so it's kept inside them and under its headroom.
        let floor = CGColorSpaceUsesExtendedRange(gamut) ? Self.rows(into: CGColorSpace(name: CGColorSpace.itur_2020) ?? gamut) : rows
        let arguments: [Any] = [image, vector(scale, 0), vector(scale, 4), vector(stops, 0), vector(stops, 4), vector(turn, 0), vector(turn, 4),
                                rows[0], rows[1], rows[2], floor[0], floor[1], floor[2], only ? -1 : max(headroom, 1)]
        return kernel.apply(extent: image.extent, arguments: arguments) ?? image
    }

    /// How many times brighter than white a picture's colors may be: 1 for an ordinary picture, an HDR one's
    /// own headroom (four times, when the picture doesn't say).
    static func headroom(of decoded: DecodedImage) -> Double {
        guard decoded.isHDR else { return 1 }
        let own = Double(decoded.cgImage.contentHeadroom)
        return own > 1 ? own : 4
    }

    /// The kernel, from the app's Metal library (nil if it can't be made, which leaves pictures unchanged
    /// rather than wrong; the self-test checks that it's there).
    static let kernel: CIColorKernel? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"), let data = try? Data(contentsOf: url) else {
            NSLog("ColorMix: no Metal library in the app")
            return nil
        }
        do {
            return try CIColorKernel(functionName: "colorMix", fromMetalLibraryData: data)
        } catch {
            NSLog("ColorMix: the kernel could not be made: \(error)")
            return nil
        }
    }()

    /// Core Image's working space: linear sRGB, extended.
    static let working = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private static let rowsLock = NSLock()
    nonisolated(unsafe) private static var rowsBySpace: [String: [CIVector]] = [:]
    /// The last few spaces that have no name (each HDR photo's is its own: see `rows(byPrimariesOf:)`).
    nonisolated(unsafe) private static var rowsOfUnnamed: [(space: CGColorSpace, rows: [CIVector])] = []

    /// The rows of the matrix that takes a working-space color into `space` in linear light (white stays white),
    /// for the kernel to tell where `space`'s gamut ends. sRGB's own for a space that can't say.
    static func rows(into space: CGColorSpace) -> [CIVector] {
        let identity = [CIVector(x: 1, y: 0, z: 0), CIVector(x: 0, y: 1, z: 0), CIVector(x: 0, y: 0, z: 1)]
        guard space.model == .rgb else { return identity }
        let name = space.name as String?
        let hit = rowsLock.withLock { () -> [CIVector]? in
            if let name { return rowsBySpace[name] }
            return rowsOfUnnamed.first { CFEqual($0.space, space) }?.rows
        }
        if let hit { return hit }
        let rows = rows(byLinearized: space) ?? rows(byPrimariesOf: space) ?? identity
        rowsLock.withLock {
            if let name {
                rowsBySpace[name] = rows
            } else {
                rowsOfUnnamed.insert((space, rows), at: 0)
                if rowsOfUnnamed.count > 8 { rowsOfUnnamed.removeLast() }
            }
        }
        return rows
    }

    /// Those rows by way of the space's linear twin, which most spaces have.
    static func rows(byLinearized space: CGColorSpace) -> [CIVector]? {
        guard let linear = CGColorSpaceCreateExtendedLinearized(space) else { return nil }
        var columns: [[CGFloat]] = []
        for primary: [CGFloat] in [[1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1]] {
            guard let color = CGColor(colorSpace: working, components: primary)?.converted(to: linear, intent: .relativeColorimetric, options: nil),
                  let c = color.components, c.count >= 3, c.prefix(3).allSatisfy(\.isFinite) else { return nil }
            columns.append(Array(c.prefix(3)))
        }
        return (0..<3).map { CIVector(x: columns[0][$0], y: columns[1][$0], z: columns[2][$0]) }
    }

    /// The same rows for a space that has no linear twin, from where its primaries and its white are.
    ///
    /// A phone's HDR photo (a standard picture with a gain map) decodes as HDR into such a space: no name,
    /// Display P3's or Rec. 2020's primaries with the PQ curve, and that photo's own HDR metadata; macOS can't
    /// make it linear (27.2: `CGColorSpaceCreateExtendedLinearized` and `CGColorSpaceCreateLinearized` both
    /// give nil). With sRGB's rows in their place, any color's slider cut such a photo's colors to sRGB's
    /// gamut, and a boost stopped at sRGB's edge. So: the space's red, green, blue and white, each converted
    /// into the working space; how much of each primary it takes to make that white (which is all the curve
    /// leaves to find: where a primary points doesn't depend on it, and HLG's is not the same for a lone
    /// primary as for white); and the inverse of that. The same rows, to four places, as the linear twin gives
    /// for every space that has one (the self-test checks nine).
    static func rows(byPrimariesOf space: CGColorSpace) -> [CIVector]? {
        var into: [[Double]] = []   // red, green, blue and white at half the encoded range, in the working space
        for part: [CGFloat] in [[0.5, 0, 0, 1], [0, 0.5, 0, 1], [0, 0, 0.5, 1], [0.5, 0.5, 0.5, 1]] {
            guard let color = CGColor(colorSpace: space, components: part)?.converted(to: working, intent: .relativeColorimetric, options: nil),
                  let c = color.components, c.count >= 3, c.prefix(3).allSatisfy(\.isFinite) else { return nil }
            into.append(c.prefix(3).map { Double($0) })
        }
        let level = into[3].reduce(0, +) / 3
        guard level > 1e-6 else { return nil }
        let white = into[3].map { $0 / level }
        let primaries = (0..<3).map { row in (0..<3).map { into[$0][row] } }   // a column each
        guard let amounts = inverse(primaries)?.map({ $0[0] * white[0] + $0[1] * white[1] + $0[2] * white[2] }), amounts.allSatisfy({ $0 > 0 }),
              let rows = inverse(primaries.map { row in (0..<3).map { row[$0] * amounts[$0] } }),
              rows.allSatisfy({ $0.allSatisfy(\.isFinite) && abs($0.reduce(0, +) - 1) < 0.01 }) else { return nil }
        return rows.map { CIVector(x: $0[0], y: $0[1], z: $0[2]) }
    }

    /// The inverse of a 3 by 3 matrix given by its rows; nil for one that has none.
    private static func inverse(_ m: [[Double]]) -> [[Double]]? {
        let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
            + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        guard abs(det) > 1e-9 else { return nil }
        return (0..<3).map { i in
            (0..<3).map { j in
                let a = (j + 1) % 3, b = (j + 2) % 3, c = (i + 1) % 3, d = (i + 2) % 3
                return (m[a][c] * m[b][d] - m[a][d] * m[b][c]) / det
            }
        }
    }
}

// MARK: - Which color something is

nonisolated extension ColorMix {
    /// What a color in the picture is: mostly `band`, and partly `also` when it lies well between two.
    struct Found: Equatable, Sendable {
        let band: Band
        let also: Band?
    }

    /// Which of the eight a color (linear sRGB) is, as the kernel has it; nil for one too gray to say.
    static func band(of rgb: (red: Double, green: Double, blue: Double)) -> Found? {
        let l = cbrt(0.4122214708 * rgb.red + 0.5363325363 * rgb.green + 0.0514459929 * rgb.blue)
        let m = cbrt(0.2119034982 * rgb.red + 0.6806995451 * rgb.green + 0.1073969566 * rgb.blue)
        let s = cbrt(0.0883024619 * rgb.red + 0.2817188376 * rgb.green + 0.6299787005 * rgb.blue)
        let lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        // (Under 0.03, a hue is mostly noise and Brightness hardly reaches it.)
        guard lightness > 0.05, hypot(a, b) / lightness >= 0.03 else { return nil }
        var hue = atan2(b, a) * 180 / .pi
        if hue < Band.red.center { hue += 360 }
        let from = Band.allCases.last { hue >= $0.center } ?? .red
        let t = min(max((hue - from.center) / from.gap(to: from.next), 0), 1)
        let share = t * t * (3 - 2 * t)   // of the next color
        let (band, other, lesser) = share > 0.5 ? (from.next, from, 1 - share) : (from, from.next, share)
        return Found(band: band, also: lesser >= 0.25 ? other : nil)
    }

    /// What the eyedropper came up with.
    enum Picked: Equatable, Sendable {
        /// One of the eight.
        case color(Found)
        /// Too gray to be any of them.
        case gray
        /// No picture there: see-through, or off its edge.
        case nothing

        var found: Found? {
            if case .color(let found) = self { found } else { nil }
        }
    }

    /// Which color is at `point` in the picture as it's shown (normalized, Core Image's y up), as the color
    /// changes see it: after its light and white balance, and before Contrast, Saturation, Vibrance and a
    /// filter, which come after them (see `EditRenderer.applyAdjustments`).
    @concurrent
    static func band(in decoded: DecodedImage, edits e: EditState, at point: CGPoint) async -> Picked {
        let renderer = EditRenderer.shared
        var probe = e
        probe.colorMix = nil
        probe.localAdjustments = nil
        probe.filter = .none
        probe.vignette = 0
        probe.sharpness = 0
        probe.noiseReduction = 0
        probe.contrast = 0
        probe.saturation = 0
        probe.vibrance = 0
        // (As the kernel takes it: the colors the picture can hold, not what Warmth or Tint left below zero.)
        let image = taken(renderer.makeImage(decoded, edits: probe, maxDimension: 1600, stage: .full), gamut: renderer.outputColorSpace(for: decoded))
        let ext = image.extent
        guard ext.width >= 1, ext.height >= 1 else { return .nothing }
        // A patch a little bigger than a fingertip, so one odd pixel doesn't decide.
        let reach = max(2, 0.006 * min(ext.width, ext.height))
        let patch = CGRect(x: ext.minX + point.x * ext.width - reach, y: ext.minY + point.y * ext.height - reach, width: 2 * reach, height: 2 * reach)
            .intersection(ext)
        guard patch.width >= 1, patch.height >= 1 else { return .nothing }
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: patch)])
        var pixel = [Float](repeating: 0, count: 4)
        renderer.context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                format: .RGBAf, colorSpace: working)
        guard pixel[3] > 0.5, pixel.allSatisfy(\.isFinite) else { return .nothing }
        let alpha = Double(pixel[3])
        return band(of: (Double(pixel[0]) / alpha, Double(pixel[1]) / alpha, Double(pixel[2]) / alpha)).map { .color($0) } ?? .gray
    }
}
