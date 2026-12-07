import CoreImage
import Foundation

/// An HDR picture as an ordinary one, and back: what the tools that work on eight bits a color are given.
///
/// A phone's HDR photo decodes into a space of its own with Rec. 2020's primaries and the PQ curve, made to
/// hold everything up to 10,000 nits. In eight bits that space has 43 steps between middle gray and white,
/// each about 4% brighter than the last, and its primaries are so far apart that one step of one of them is a
/// visible tint. Extend made its fill there, and kept it there in a lossy file: a generated cloud came out in
/// pastel blotches. The image model, for its part, knows black to white only; it was shown the photo as
/// CoreGraphics tone-maps it, and what it painted came back no brighter than white beside clouds three times
/// that, for the seam blend to make up: in streaks, since what it makes up differs from column to column.
///
/// So the photo is folded: everything up to `knee` as it is, and what's brighter, up to the picture's
/// headroom, on a shoulder under white, in Display P3 with the ordinary curve, where eight bits are enough.
/// The fill is made of that, kept like that, and unfolded where it's drawn (`ExtendFill.headroom`), in
/// floating point. The kernels are in ColorMix.metal.
nonisolated struct HighlightFold: Equatable, Sendable {
    /// How many times white the brightest color the picture holds is. At 1 nothing is folded; the picture is
    /// still brought into `space`.
    let headroom: Double

    /// Up to here (in linear light, 1 = white) a color stays as it is.
    static let knee = 0.5
    /// The folded picture's color space.
    static let space = CGColorSpace(name: CGColorSpace.displayP3)!
    /// No picture is taken to hold more than this (PQ itself goes to 49 times white, which would leave the
    /// shoulder too few steps).
    static let most = 16.0

    init(headroom: Double) {
        self.headroom = min(max(headroom, 1), Self.most)
    }

    /// The fold for an HDR picture: by the headroom it declares, else by its brightest color. nil for an
    /// ordinary picture, which the tools take as it is.
    init?(_ decoded: DecodedImage) {
        guard decoded.isHDR else { return nil }
        let declared = Double(decoded.cgImage.contentHeadroom)
        self.init(headroom: declared > 1 ? declared : Self.brightest(in: decoded.cgImage))
    }

    /// The strongest part of any color in `image` (in `space`, 1 = white), on a small copy.
    static func brightest(in image: CGImage) -> Double {
        var small = CIImage(cgImage: image)
        let longest = max(small.extent.width, small.extent.height)
        if longest > 512 {
            small = small.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 512 / longest, kCIInputAspectRatioKey: 1])
        }
        let most = small.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: small.extent)])
        var px = [Float](repeating: 0, count: 4)
        ImageDecoder.ciContext.render(most, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
                                      colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let value = Double(max(px[0], px[1], px[2]))
        return value.isFinite ? value : 1
    }

    /// The shoulder's `a` and `l` (see ColorMix.metal): `a` is where a / log(1 + a (headroom - knee)) is
    /// 1 / (1 - knee), so the shoulder leaves the knee without a bend. There is one such `a` for any headroom
    /// over 1 (the left side grows with `a`, from 1 / (headroom - knee)).
    var shoulder: (a: Double, l: Double) {
        let k = Self.knee, span = headroom - k
        var low = 1e-6, high = 1.0
        func slope(_ a: Double) -> Double { a / log(1 + a * span) }
        while slope(high) < 1 / (1 - k) { high *= 2 }
        for _ in 0..<60 {
            let mid = (low + high) / 2
            if slope(mid) < 1 / (1 - k) { low = mid } else { high = mid }
        }
        let a = (low + high) / 2
        return (a, log(1 + a * span))
    }

    private static let kernels: (folded: CIColorKernel, unfolded: CIColorKernel)? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"), let data = try? Data(contentsOf: url) else {
            NSLog("HighlightFold: no Metal library in the app")
            return nil
        }
        do {
            return (try CIColorKernel(functionName: "highlightsFolded", fromMetalLibraryData: data),
                    try CIColorKernel(functionName: "highlightsUnfolded", fromMetalLibraryData: data))
        } catch {
            NSLog("HighlightFold: the kernels could not be made: \(error)")
            return nil
        }
    }()

    /// Whether the kernels are there (the self-test checks; without them a picture is neither folded nor unfolded).
    static var isAvailable: Bool { kernels != nil }

    /// `image` with what's brighter than the knee folded under white.
    func folded(_ image: CIImage) -> CIImage { apply(Self.kernels?.folded, to: image) }

    /// A folded picture as it was (to the step its eight bits allow).
    func unfolded(_ image: CIImage) -> CIImage { apply(Self.kernels?.unfolded, to: image) }

    /// `image` folded, as a picture of eight bits a color in `space`.
    ///
    /// In two steps, the picture's light as floating point first. Core Image tone-maps a phone's HDR photo by
    /// itself when it's drawn straight into an ordinary color space (the photo's own space carries its HDR
    /// metadata, and the conversion out of it goes by where it's headed: macOS 27.2, eight bits or sixteen,
    /// `createCGImage` or `render(toBitmap:)`, whatever filters are in between and whatever headroom the image
    /// is said to have). The fold was then of a picture already brought under white, and the fill made of it
    /// came back at about half the photo's light. Drawn into an extended linear space the photo comes as it is,
    /// and a picture made of those numbers has no such metadata.
    func picture(of image: CIImage, context: CIContext) -> CGImage? {
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let light = context.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: linear, deferred: false) else { return nil }
        let plain = CIImage(cgImage: light)
        return context.createCGImage(folded(plain), from: plain.extent, format: .RGBA8, colorSpace: Self.space, deferred: false)
    }

    private func apply(_ kernel: CIColorKernel?, to image: CIImage) -> CIImage {
        guard headroom > 1.001, let kernel else { return image }
        let rows = ColorMix.rows(into: Self.space)
        let (a, l) = shoulder
        return kernel.apply(extent: image.extent, arguments: [image, rows[0], rows[1], rows[2], Self.knee, a, l]) ?? image
    }
}
