import CoreGraphics
import Foundation
import ImageIO

extension Quad {
    /// The quad's corners in pixels of a picture `size` big (Core Image's y up), in the order top left, top right,
    /// bottom left, bottom right.
    private func pixels(in size: CGSize) -> [SIMD2<Double>] {
        [topLeft, topRight, bottomLeft, bottomRight].map { SIMD2(Double($0.x * size.width), Double($0.y * size.height)) }
    }

    /// Width over height of the rectangle this quad is a picture of (a frame, a page, a sign photographed from one
    /// side), on a picture `size` big taken with a lens of `focal` pixels centered on it. Squaring the quad up
    /// alone keeps its sides as long as they look, and a rectangle seen at a slant looks narrower than it is
    /// across the slant. This is how it was (Zhang and He, "Whiteboard scanning and image enhancement", 2007):
    /// the corners' rays are where the rectangle's plane meets them, and its sides' true lengths follow. Without
    /// a focal length one is worked out from the quad itself when it can be. Nil when it can't be told (a
    /// quad seen almost square on, which needs no help) or the answer isn't sensible.
    func trueAspect(in size: CGSize, focal: Double?) -> Double? {
        guard size.width > 0, size.height > 0 else { return nil }
        let c = SIMD2(Double(size.width) / 2, Double(size.height) / 2)
        let m = pixels(in: size).map { SIMD3($0.x - c.x, $0.y - c.y, 1) }
        let (m1, m2, m3, m4) = (m[0], m[1], m[2], m[3])
        func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
        }
        func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { (a * b).sum() }
        let d2 = dot(cross(m2, m4), m3), d3 = dot(cross(m3, m4), m2)
        guard abs(d2) > 1e-9, abs(d3) > 1e-9 else { return nil }
        let k2 = dot(cross(m1, m4), m3) / d2, k3 = dot(cross(m1, m4), m2) / d3
        guard k2 > 0, k3 > 0 else { return nil }   // (corners not in the order of a convex quad)
        let n2 = k2 * m2 - m1, n3 = k3 * m3 - m1
        // Seen square on, the rays' depths don't differ and the focal length drops out.
        let flat = abs(n2.z) < 1e-6 && abs(n3.z) < 1e-6
        var f2 = focal.map { $0 * $0 }
        if f2 == nil, !flat {
            // Worked out from the corners only when both pairs of sides clearly recede: slanted one way only (a
            // page shot from below), it's 0 over 0, and a few pixels' wobble in the corners swings it anywhere.
            let diagonal = Double(size.width * size.width + size.height * size.height)
            let d = diagonal.squareRoot()
            func recedes(_ n: SIMD3<Double>) -> Bool { abs(n.z) * d > 0.15 * (n.x * n.x + n.y * n.y).squareRoot() }
            let guess = -(n2.x * n3.x + n2.y * n3.y) / (n2.z * n3.z)
            // (Somewhere between a fisheye's and a long telephoto's, or it's noise.)
            if recedes(n2), recedes(n3), guess.isFinite, guess > 0.09 * diagonal, guess < 100 * diagonal { f2 = guess }
        }
        let across: Double, down: Double
        if flat {
            across = n2.x * n2.x + n2.y * n2.y
            down = n3.x * n3.x + n3.y * n3.y
        } else {
            guard let f2 else { return nil }
            across = (n2.x * n2.x + n2.y * n2.y) / f2 + n2.z * n2.z
            down = (n3.x * n3.x + n3.y * n3.y) / f2 + n3.z * n3.z
        }
        guard across > 0, down > 0 else { return nil }
        let aspect = (across / down).squareRoot()
        // Next to how it looks (its sides' lengths as seen): a slant that changes it more than threefold is
        // a quad that wasn't of a rectangle.
        let p = pixels(in: size)
        func length(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { ((a - b) * (a - b)).sum().squareRoot() }
        let looks = (length(p[0], p[1]) + length(p[2], p[3])) / max(1e-9, length(p[0], p[2]) + length(p[1], p[3]))
        guard aspect.isFinite, aspect > looks / 3, aspect < looks * 3 else { return nil }
        return aspect
    }

    /// The quad with `aspect` worked out for a photo whose metadata is `properties`, `size` big.
    func withTrueAspect(in size: CGSize, properties: [String: Any]) -> Quad {
        var q = self
        q.aspect = trueAspect(in: size, focal: Self.focal(from: properties, pixels: size))
        return q
    }

    /// The lens's focal length in pixels of a picture `pixels` big, from the 35 mm equivalent a camera writes; only
    /// when the picture is all the camera took (the size the camera wrote has its shape): a crop saved with the
    /// photo's metadata keeps the lens, but not the picture it belonged to, and its middle isn't the lens's.
    static func focal(from properties: [String: Any], pixels: CGSize) -> Double? {
        guard let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let f35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.doubleValue, f35 > 4, f35 < 2000,
              let w = (exif[kCGImagePropertyExifPixelXDimension as String] as? NSNumber)?.doubleValue,
              let h = (exif[kCGImagePropertyExifPixelYDimension as String] as? NSNumber)?.doubleValue, w > 0, h > 0,
              pixels.width > 0, pixels.height > 0 else { return nil }
        let shape = Double(pixels.width / pixels.height)
        // (Either way round: the camera's size is before the photo's orientation turns it.)
        guard abs(w / h / shape - 1) < 0.005 || abs(h / w / shape - 1) < 0.005 else { return nil }
        return f35 / 43.27 * hypot(pixels.width, pixels.height)
    }

    /// Whether the four corners make a quad that can be squared up: each corner on its own side, the quad not
    /// folded over itself and not too small.
    var isUsable: Bool {
        let p = [topLeft, topRight, bottomRight, bottomLeft]
        var sign = 0.0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4], c = p[(i + 2) % 4]
            let z = Double((b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x))
            if abs(z) < 1e-6 { return false }
            if sign == 0 { sign = z } else if (z > 0) != (sign > 0) { return false }
        }
        var area = 0.0
        for i in 0..<4 { area += Double(p[i].x * p[(i + 1) % 4].y - p[(i + 1) % 4].x * p[i].y) }
        // (Clockwise as listed, with y up: top left, top right, bottom right, bottom left.)
        return sign < 0 && abs(area) / 2 > 0.0004
    }
}

extension EditState {
    /// These edits with only the turns and flips kept: the picture as Crop's Corners shows it, upright as it's
    /// seen but not squared up, straightened, tilted or cropped.
    var orientationOnly: EditState {
        var o = self
        o.perspective = nil
        o.straighten = 0
        o.verticalTilt = nil
        o.horizontalTilt = nil
        o.crop = nil
        o.extendFill = nil
        return o
    }
}

extension EditRenderer {
    /// For each corner of the picture as `o` shows it (top left, top right, bottom right, bottom left), which
    /// corner of the image's own pixels it is, in the same order (0 top left … 3 bottom left), and the maps
    /// between them: from the picture as shown (normalized, top-left origin) to the image's own pixels
    /// (normalized, Core Image's y up), and back.
    private func cornerMaps(_ o: EditState, size: CGSize) -> (order: [Int], toSource: (CGPoint) -> CGPoint, toShown: (CGPoint) -> CGPoint) {
        let g = shownGeometry(o.orientationOnly, size: size)
        let inverse = g.affine.inverted()
        let toSource = { (p: CGPoint) -> CGPoint in
            let s = CGPoint(x: p.x * g.shown.width, y: (1 - p.y) * g.shown.height).applying(g.affine)
            return CGPoint(x: s.x / max(size.width, 1), y: s.y / max(size.height, 1))
        }
        let toShown = { (q: CGPoint) -> CGPoint in
            let s = CGPoint(x: q.x * size.width, y: q.y * size.height).applying(inverse)
            return CGPoint(x: s.x / max(g.shown.width, 1), y: 1 - s.y / max(g.shown.height, 1))
        }
        // The image's own corners, Core Image's y up, in the quad's order.
        let own = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 0)]
        let shownCorners = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        let order = shownCorners.map { c -> Int in
            let s = toSource(c)
            return own.indices.min { hypot(own[$0].x - s.x, own[$0].y - s.y) < hypot(own[$1].x - s.x, own[$1].y - s.y) } ?? 0
        }
        return (order, toSource, toShown)
    }

    /// Four corners put on the picture as `o` shows it (normalized, top-left origin; top left, top right, bottom
    /// right, bottom left as seen) as a document correction on the image's own pixels, `size` big, its corners
    /// named as the image's own are, so that squared up and then turned it reads as it was seen.
    func sourceQuad(fromShown corners: [CGPoint], orientedBy o: EditState, size: CGSize) -> Quad? {
        guard corners.count == 4 else { return nil }
        let maps = cornerMaps(o, size: size)
        var named = [CGPoint](repeating: .zero, count: 4)
        for k in 0..<4 { named[maps.order[k]] = maps.toSource(corners[k]) }
        return Quad(topLeft: named[0], topRight: named[1], bottomRight: named[2], bottomLeft: named[3])
    }

    /// The other way: a document correction's corners where they are on the picture as `o` shows it.
    func shownCorners(of q: Quad, orientedBy o: EditState, size: CGSize) -> [CGPoint] {
        let maps = cornerMaps(o, size: size)
        let named = [q.topLeft, q.topRight, q.bottomRight, q.bottomLeft]
        return (0..<4).map { maps.toShown(named[maps.order[$0]]) }
    }
}
