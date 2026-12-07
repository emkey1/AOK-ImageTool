import CoreImage
import Foundation

/// What's brighter than white in a picture: an HDR photo's bright parts, or anything Exposure has pushed past
/// white. Two of Core Image's filters know only black to white. Its tone curve (Brightness, and Highlights
/// turned up) cuts everything above white to white, which took an HDR photo's bright parts away at the first
/// touch of Brightness; its highlight filter (Highlights turned down, Shadows, the Dramatic filter), asked to
/// darken highlights, makes what's above white brighter the further above it is: at -30 a highlight three times
/// white came out six times white. `kept` runs such a filter on the picture with nothing in it above white
/// and puts back what was. `under` keeps an HDR picture's colors under its own headroom, which is all its file
/// holds. The kernels are in ColorMix.metal.
nonisolated enum OverWhite {
    private static let kernels: (lowered: CIColorKernel, raised: CIColorKernel, under: CIColorKernel)? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"), let data = try? Data(contentsOf: url) else {
            NSLog("OverWhite: no Metal library in the app")
            return nil
        }
        do {
            return (try CIColorKernel(functionName: "overWhiteLowered", fromMetalLibraryData: data),
                    try CIColorKernel(functionName: "overWhiteRaised", fromMetalLibraryData: data),
                    try CIColorKernel(functionName: "keptUnder", fromMetalLibraryData: data))
        } catch {
            NSLog("OverWhite: the kernels could not be made: \(error)")
            return nil
        }
    }()

    /// Whether the kernels are there (the self-test checks; without them the filters run as Core Image has them).
    static var isAvailable: Bool { kernels != nil }

    /// `image` through `filter`, which is given nothing brighter than white: a pixel whose strongest part (in
    /// `gamut`, the picture's own color space) is above white is brought down to white for it, its color kept,
    /// and what the filter makes of it is taken back up. `keep` is how much of what was above white stays above
    /// it: 1 for all of it, less to bring it down toward white. A pixel at or under white is the filter's own
    /// result, so a picture with nothing above white renders as it always did.
    static func kept(_ image: CIImage, gamut: CGColorSpace, keep: Double = 1, through filter: (CIImage) -> CIImage) -> CIImage {
        let rows = ColorMix.rows(into: gamut)
        guard let kernels, let lowered = kernels.lowered.apply(extent: image.extent, arguments: [image, rows[0], rows[1], rows[2]]) else { return filter(image) }
        let filtered = filter(lowered)
        return kernels.raised.apply(extent: filtered.extent, arguments: [filtered, image, rows[0], rows[1], rows[2], min(max(keep, 0), 1)]) ?? filter(image)
    }

    /// How much of what's above white Highlights at `highlights` (-1…1) leaves above it: all of it at zero and
    /// up, a quarter at -100.
    static func keep(highlights: Double) -> Double { 1 + 0.75 * min(0, max(highlights, -1)) }

    /// `image` with each color's parts (in `gamut`) no more than `ceiling` times white.
    static func under(_ image: CIImage, ceiling: Double, gamut: CGColorSpace) -> CIImage {
        let rows = ColorMix.rows(into: gamut)
        guard let kernels, ceiling >= 1 else { return image }
        return kernels.under.apply(extent: image.extent, arguments: [image, rows[0], rows[1], rows[2], ceiling]) ?? image
    }

    /// An HDR picture's own headroom, if it says: how bright its file can hold a color. nil for an ordinary
    /// picture and for one that doesn't say (which is left as light changes make it).
    static func ceiling(of decoded: DecodedImage) -> Double? {
        guard decoded.isHDR else { return nil }
        let own = Double(decoded.cgImage.contentHeadroom)
        return own > 1 ? own : nil
    }
}
