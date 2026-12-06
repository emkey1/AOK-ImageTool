import CoreGraphics
import Foundation
import Vision

/// Smart Crop: what's worth keeping of a picture, and the crop that keeps it.
///
/// What's worth keeping is where the eye goes (Vision's attention, boxed as Vision boxes it: where it's about a
/// twentieth of its peak or more, which is loose already) and each thing that stands out from its background (a
/// person, an animal, an object) whole, with room around it. The crop is the smallest that holds all of that:
/// each side comes in to it on its own, so the picture's shape changes, unless a shape is asked for. A picture
/// that would lose less than a tenth is well framed as it is.
///
/// Until December 2026 this was the attention's box with 18% added on every side and then grown to the picture's
/// own shape, taken if it came to less than 85% of the picture. Vision's box nearly always has a side of two
/// thirds of the picture or more, so that came to the whole picture: 24 of 26 photos tried were "already well
/// framed" (the user: "the answer far too often"), a small bird low in a pen among them. The box also cuts
/// through what it's drawn round (that bird's legs, a fox's flank), which is what the subjects are for.
///
/// This file stands by itself (the lab, scripts/smart-crop-lab.swift, is built with it).
enum SmartCrop {
    /// What Vision makes of a picture. Rectangles are normalized, with the origin at the top left.
    struct Seen: Sendable, Equatable {
        /// Where the eye goes.
        var attention: [CGRect] = []
        /// The things that stand out from their background, each one's box.
        var subjects: [CGRect] = []
    }

    enum Answer: Sendable, Equatable {
        /// Normalized, origin at the top left (as `EditState.crop`).
        case crop(CGRect)
        /// Less than a tenth of the picture would come off.
        case wellFramed
        /// Vision found nothing to go by.
        case nothingToFrame
    }

    static let wellFramedMessage = "This image is already well framed", nothingToFrameMessage = "Nothing stands out to frame"

    /// Room left round a thing: half its longer side, and between these parts of the picture's shorter side.
    static let leastRoom: CGFloat = 0.06, mostRoom: CGFloat = 0.15
    /// A crop keeps this much of the picture at least (a narrow box of attention is grown to it; in a shape asked
    /// for, as much of it as that shape allows), and is one only when it keeps less than this.
    static let leastKept: CGFloat = 0.4, wellFramedFrom: CGFloat = 0.9

    /// The crop for what was seen in a picture of `size` pixels. `aspect` (width over height, in pixels) asks
    /// for a shape: the smallest crop of that shape that holds what's kept, or, where that doesn't fit in the
    /// picture, the largest of that shape that does, centered on it.
    nonisolated static func answer(_ seen: Seen, size: CGSize, aspect: CGFloat? = nil) -> Answer {
        let W = size.width, H = size.height
        guard W >= 1, H >= 1 else { return .nothingToFrame }
        let full = CGRect(x: 0, y: 0, width: W, height: H)
        func pixels(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX * W, y: r.minY * H, width: r.width * W, height: r.height * H).standardized.intersection(full)
        }
        var keep: CGRect?
        for r in seen.attention {
            let p = pixels(r)
            if !p.isEmpty { keep = keep?.union(p) ?? p }
        }
        let short = min(W, H)
        for r in seen.subjects {
            let p = pixels(r)
            guard !p.isEmpty else { continue }
            let room = min(max(0.5 * max(p.width, p.height), leastRoom * short), mostRoom * short)
            let grown = p.insetBy(dx: -room, dy: -room).intersection(full)
            keep = keep?.union(grown) ?? grown
        }
        guard var box = keep, box.width >= 1, box.height >= 1 else { return .nothingToFrame }
        // A narrow box is grown about its middle, in its own shape, until it keeps enough of the picture; where
        // one side meets the picture's first (a long thin box), the other makes up the rest.
        if box.width * box.height < leastKept * W * H {
            let s = (leastKept * W * H / (box.width * box.height)).squareRoot()
            var w = min(box.width * s, W), h = min(box.height * s, H)
            if w >= W { h = min(leastKept * H, H) } else if h >= H { w = min(leastKept * W, W) }
            box = CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
        }
        if let aspect, aspect > 0 {
            if box.width / box.height < aspect {
                let w = box.height * aspect
                box = CGRect(x: box.midX - w / 2, y: box.minY, width: w, height: box.height)
            } else {
                let h = box.width / aspect
                box = CGRect(x: box.minX, y: box.midY - h / 2, width: box.width, height: h)
            }
            if box.width > W || box.height > H {
                let s = min(W / box.width, H / box.height)
                box = CGRect(x: box.midX - box.width * s / 2, y: box.midY - box.height * s / 2, width: box.width * s, height: box.height * s)
            }
        }
        box.origin.x = min(max(box.minX, 0), W - box.width)
        box.origin.y = min(max(box.minY, 0), H - box.height)
        guard box.width * box.height < wellFramedFrom * W * H else { return .wellFramed }
        return .crop(CGRect(x: box.minX / W, y: box.minY / H, width: box.width / W, height: box.height / H))
    }

    /// What Vision makes of `image` (looked at in sRGB, 1024 pixels on its longer side at most). The subjects are
    /// the foreground's instances; where there are none (scenery, an Intel Mac), whatever Vision is at least half
    /// sure is an object.
    @concurrent
    static func see(_ image: CGImage) async -> Seen {
        var seen = Seen()
        guard let plain = plainCopy(image, longest: 1024) else { return seen }
        func topLeft(_ b: NormalizedRect) -> CGRect { CGRect(x: b.origin.x, y: 1 - b.origin.y - b.height, width: b.width, height: b.height) }
        if let o = try? await GenerateAttentionBasedSaliencyImageRequest().perform(on: plain, orientation: nil) {
            seen.attention = o.salientObjects.map { topLeft($0.boundingBox) }
        }
        if let o = try? await GenerateForegroundInstanceMaskRequest().perform(on: plain, orientation: nil) {
            for index in o.allInstances {
                if let mask = try? o.generateMask(for: IndexSet(integer: index)), let box = extent(of: mask) { seen.subjects.append(box) }
            }
        }
        if seen.subjects.isEmpty, let o = try? await GenerateObjectnessBasedSaliencyImageRequest().perform(on: plain, orientation: nil) {
            seen.subjects = o.salientObjects.filter { $0.confidence >= 0.5 }.map { topLeft($0.boundingBox) }
        }
        return seen
    }

    /// `image` in sRGB, 8 bits, scaled down to `longest` on its longer side.
    nonisolated static func plainCopy(_ image: CGImage, longest: Int) -> CGImage? {
        let scale = min(1, Double(longest) / Double(max(image.width, image.height, 1)))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// The box round what a mask covers (more than half), normalized, origin at the top left. A pixel buffer's
    /// rows run from the top.
    nonisolated static func extent(of mask: CVPixelBuffer) -> CGRect? {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask), row = CVPixelBufferGetBytesPerRow(mask)
        let format = CVPixelBufferGetPixelFormatType(mask)
        guard w > 0, h > 0, format == kCVPixelFormatType_OneComponent32Float || format == kCVPixelFormatType_OneComponent8 else { return nil }
        var x0 = w, x1 = -1, y0 = h, y1 = -1
        for y in 0..<h {
            for x in 0..<w {
                let on = format == kCVPixelFormatType_OneComponent8 ? base.load(fromByteOffset: y * row + x, as: UInt8.self) > 127
                                                                    : base.load(fromByteOffset: y * row + x * 4, as: Float32.self) > 0.5
                if on { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        return CGRect(x: CGFloat(x0) / CGFloat(w), y: CGFloat(y0) / CGFloat(h), width: CGFloat(x1 - x0 + 1) / CGFloat(w), height: CGFloat(y1 - y0 + 1) / CGFloat(h))
    }
}
