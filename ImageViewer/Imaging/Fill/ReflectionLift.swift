import Accelerate
import CoreImage

extension ObjectRemover {
    /// Remove Reflections' other way, for a reflection the model takes for the scene (one brighter than what's
    /// behind the glass): what's selected is the reflection itself (white, soft-edged; the image's own pixels),
    /// and the light it adds is taken off it.
    ///
    /// A reflection only adds light, and mostly soft light. Round the selection is the scene alone; how bright it
    /// is, smoothed, is carried in across the selection (filled from its edges inward), and what the photo has
    /// under the selection above that is the reflection. It's taken off, smoothed, so the photo's own fine detail
    /// stays, and never more than the darkest light near each pixel, which a reflection can't have added more
    /// than (without that, a bright house under the selection would leave a black hole).
    /// It keeps the reflection's own sharp detail (folds of a reflected shirt show faintly), and the scene under
    /// it comes back from the photo's own detail, not from what's beside it.
    @concurrent
    static func liftReflection(_ decoded: DecodedImage, after earlier: [Removal], mask: CIImage) async throws -> Removal {
        let renderer = EditRenderer.shared
        var e = EditState()
        e.removals = earlier.isEmpty ? nil : earlier
        let source = renderer.makeImage(decoded, edits: e, maxDimension: nil, stage: .source)
        let full = source.extent
        guard let marked = VisionServices.maskBounds(mask, imageSize: full.size) else { throw RemovalError.nothingMarked }

        // Worked out where the reflection's light is smooth enough: about 0.3% of the picture across (4 pixels
        // here), so a 48 MP photo's is worked out at about 1,350 pixels across.
        let fullSigma = max(2, 0.003 * max(full.width, full.height))
        let k = min(1, 4 / fullSigma)
        let sigma = Float(fullSigma * k)
        let margin = max(0.2 * max(marked.width, marked.height), 24 / k)
        let rect = marked.insetBy(dx: -margin, dy: -margin).intersection(full).integral
        let sw = max(1, Int((rect.width * k).rounded())), sh = max(1, Int((rect.height * k).rounded()))
        let n = sw * sh
        let fit = { (image: CIImage) in
            image.cropped(to: rect)
                .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / rect.width, y: CGFloat(sh) / rect.height))
        }

        // The photo's light (linear, as floats: an HDR photo's highlights stay as they are) and the selection.
        var rgba = [Float](repeating: 0, count: n * 4)
        renderer.context.render(fit(source), toBitmap: &rgba, rowBytes: sw * 16, bounds: CGRect(x: 0, y: 0, width: sw, height: sh),
                                format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        let selected = renderer.context.renderGray(fit(mask.clampedToExtent()), bounds: CGRect(x: 0, y: 0, width: sw, height: sh)).map { Float($0) / 255 }
        try Task.checkCancellation()
        #if DEBUG
        let t0 = Date()
        var light = 0.0
        defer {
            if ProcessInfo.processInfo.environment["AOK_REFLECTION_TRACE"] != nil {
                print(String(format: "lift: %d×%d worked at %d×%d; light %.2f s, all after %.2f s", Int(rect.width), Int(rect.height), sw, sh, light, Date().timeIntervalSince(t0)))
            }
        }
        #endif
        let layer = reflectionLight(rgba, selected: selected, width: sw, height: sh, sigma: sigma)
        #if DEBUG
        light = Date().timeIntervalSince(t0)
        #endif
        guard let layer else { throw RemovalError.noSceneAround }
        try Task.checkCancellation()

        // Shown where it's selected and a little past its soft edge (what's taken off fades out there).
        let soft = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(0.75 * sigma) / k).cropped(to: full)
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 2, y: 0, z: 0, w: 0),
                                                          "inputGVector": CIVector(x: 0, y: 2, z: 0, w: 0),
                                                          "inputBVector": CIVector(x: 0, y: 0, z: 2, w: 0)])
        return try takingOff(layer, width: sw, height: sh, from: source, rect: rect, cover: soft, decoded: decoded)
    }

    /// The light a selected reflection added (see `liftReflection`): `rgba`, linear RGBA floats, and `selected`,
    /// 0…1, both `width` × `height`, rows top-down; the layer comes back as opaque linear RGBA floats. Nil if
    /// there's too little of the scene round the selection to go by.
    nonisolated static func reflectionLight(_ rgba: [Float], selected: [Float], width w: Int, height h: Int, sigma: Float) -> [Float]? {
        let n = w * h
        let soft = Planes.blur(selected, w, h, sigma: 0.75 * sigma).map { min(max($0, 0), 1) }
        let near = Planes.blur(selected, w, h, sigma: 0.5 * sigma)
        let outside = near.map { $0 < 0.02 ? Float(1) : 0 }
        let inside = selected.map { max($0, 1e-3) }
        guard outside.reduce(0, +) > Float(max(16, n / 50)) else { return nil }
        let r = max(2, Int(1.5 * sigma))
        var out = [Float](repeating: 0, count: n * 4)
        for c in 0..<3 {
            var plane = [Float](repeating: 0, count: n)
            for i in 0..<n { plane[i] = rgba[i * 4 + c] }
            let insideMean = Planes.weightedBlur(plane, weight: inside, w, h, sigma: sigma)
            let sceneMean = Planes.pushPull(Planes.weightedBlur(plane, weight: outside, w, h, sigma: sigma), weight: outside, w, h)
            let floor = Planes.blur(Planes.localMin(plane, w, h, reach: r), w, h, sigma: sigma)
            for i in 0..<n {
                out[i * 4 + c] = min(max(0, insideMean[i] - sceneMean[i]), max(0, floor[i])) * soft[i]
            }
        }
        for i in 0..<n { out[i * 4 + 3] = 1 }
        return out
    }
}

/// Single-channel float pictures (rows top-down), as `liftReflection` works them.
nonisolated enum Planes {
    /// `body` with `v` and `out` as vImage buffers `w` × `h`.
    private static func withBuffers(_ v: [Float], _ w: Int, _ h: Int,
                                    _ body: (UnsafePointer<vImage_Buffer>, UnsafePointer<vImage_Buffer>) -> Void) -> [Float] {
        var src = v, out = [Float](repeating: 0, count: v.count)
        src.withUnsafeMutableBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                var a = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var b = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                body(&a, &b)
            }
        }
        return out
    }

    /// A Gaussian blur of `sigma`, the edges extended.
    static func blur(_ v: [Float], _ w: Int, _ h: Int, sigma: Float) -> [Float] {
        let r = max(1, Int((3 * sigma).rounded(.up)))
        var kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        return withBuffers(v, w, h) { a, b in
            _ = vImageSepConvolve_PlanarF(a, b, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0, vImage_Flags(kvImageEdgeExtend))
        }
    }

    /// The blur of `v` where `weight` is, only (divided by the blurred weight).
    static func weightedBlur(_ v: [Float], weight: [Float], _ w: Int, _ h: Int, sigma: Float) -> [Float] {
        var product = v
        vDSP.multiply(v, weight, result: &product)
        let top = blur(product, w, h, sigma: sigma), bottom = blur(weight, w, h, sigma: sigma)
        return vDSP.divide(top, vDSP.clip(bottom, to: 1e-6...Float.greatestFiniteMagnitude))
    }

    /// The least of each pixel's square neighborhood, `reach` each way.
    static func localMin(_ v: [Float], _ w: Int, _ h: Int, reach r: Int) -> [Float] {
        withBuffers(v, w, h) { a, b in
            _ = vImageMin_PlanarF(a, b, nil, 0, 0, vImagePixelCount(2 * r + 1), vImagePixelCount(2 * r + 1), vImage_Flags(kvImageNoFlags))
        }
    }

    /// `v` where `weight` is 1; where it's 0, filled smoothly from round it (a push-pull pyramid: each level half
    /// the size, averaging what's there, and the gaps filled from the level below).
    static func pushPull(_ v: [Float], weight: [Float], _ w: Int, _ h: Int) -> [Float] {
        guard weight.contains(where: { $0 < 0.999 }) else { return v }
        guard min(w, h) > 2 else {
            // The coarsest level: what's still unknown here (a selection running off the picture's edge can leave
            // a whole cell of it) takes the mean of what's known, not 0.
            let total = weight.reduce(0, +)
            guard total > 0 else { return v }
            let mean = zip(v, weight).reduce(Float(0)) { $0 + $1.0 * $1.1 } / total
            return zip(v, weight).map { $1 > 0 ? $0 : mean }
        }
        let w2 = (w + 1) / 2, h2 = (h + 1) / 2
        var sum = [Float](repeating: 0, count: w2 * h2), wsum = sum
        v.withUnsafeBufferPointer { v in
            weight.withUnsafeBufferPointer { wt in
                for y in 0..<h {
                    for x in 0..<w {
                        let i = y * w + x, j = (y / 2) * w2 + x / 2
                        sum[j] += v[i] * wt[i]
                        wsum[j] += wt[i]
                    }
                }
            }
        }
        let coarse = zip(sum, wsum).map { $1 > 0 ? $0 / $1 : 0 }
        let filled = pushPull(coarse, weight: wsum.map { min($0, 1) }, w2, h2)
        var out = v
        filled.withUnsafeBufferPointer { f in
            weight.withUnsafeBufferPointer { wt in
                out.withUnsafeMutableBufferPointer { o in
                    for y in 0..<h {
                        let fy = min(max((Float(y) + 0.5) / 2 - 0.5, 0), Float(h2 - 1))
                        let y0 = Int(fy), y1 = min(y0 + 1, h2 - 1), ty = fy - Float(y0)
                        for x in 0..<w {
                            let fx = min(max((Float(x) + 0.5) / 2 - 0.5, 0), Float(w2 - 1))
                            let x0 = Int(fx), x1 = min(x0 + 1, w2 - 1), tx = fx - Float(x0)
                            let up = (f[y0 * w2 + x0] * (1 - tx) + f[y0 * w2 + x1] * tx) * (1 - ty)
                                + (f[y1 * w2 + x0] * (1 - tx) + f[y1 * w2 + x1] * tx) * ty
                            let i = y * w + x
                            o[i] = wt[i] * o[i] + (1 - wt[i]) * up
                        }
                    }
                }
            }
        }
        return out
    }
}
