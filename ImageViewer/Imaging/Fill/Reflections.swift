import CoreImage
import CoreImage.CIFilterBuiltins

/// Remove Reflections' model: DSIT (dual-stream interactive transformers, Apache-2.0, from the XReflection toolbox,
/// github.com/hainuo-wang/XReflection), converted to Core ML by scripts/convert-reflection-model.sh and installed per
/// user like the other models. It looks at `side` × `side` pixels of a photo taken through glass and returns the
/// scene behind the glass without what the glass reflected.
nonisolated enum ReflectionModel {
    static let displayName = "DSIT"
    static let model = ImageModel(purpose: "reflection removal", folder: "Reflections", modelName: "Reflections.mlmodelc", side: 768)
    static var side: Int { model.side }
    static var directory: URL { model.directory }
    static var isInstalled: Bool { model.isInstalled }
    static func install(from source: URL) throws { try model.install(from: source) }
    static func remove() throws { try model.remove() }
    static var sizeOnDisk: Int64 { model.sizeOnDisk }
}

extension ObjectRemover {
    /// Remove Reflections: what the glass under `mask` (white = glass, soft-edged; in the image's own pixels)
    /// reflected, taken off it.
    ///
    /// The model sees the area round what's painted (with room around it, at least `context` pixels a side, as it
    /// learned on whole photos), scaled to fit its square, the rest of the square the area's mirror image. What it
    /// takes away there is the reflection: light the glass added, so only what it made darker is kept (it's
    /// subtracted in linear light; nothing it brightened or recolored is). That, scaled back up, is taken off the
    /// photo at its own size, so the scene behind keeps all its detail, and only where it's painted.
    @concurrent
    static func removeReflections(_ decoded: DecodedImage, after earlier: [Removal], mask: CIImage) async throws -> Removal {
        let renderer = EditRenderer.shared
        var e = EditState()
        e.removals = earlier.isEmpty ? nil : earlier
        let source = renderer.makeImage(decoded, edits: e, maxDimension: nil, stage: .source)
        let full = source.extent
        guard let marked = VisionServices.maskBounds(mask, imageSize: full.size) else { throw RemovalError.nothingMarked }
        let rect = contextRect(around: marked, in: full)
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { throw RemovalError.nothingMarked }
        let n = ReflectionModel.side
        let scale = CGFloat(n) / CGFloat(max(w, h))
        let sw = min(n, max(1, Int((CGFloat(w) * scale).rounded()))), sh = min(n, max(1, Int((CGFloat(h) * scale).rounded())))

        // What the model sees, in sRGB (as it learned). The light is taken as floats first and brought into sRGB
        // here, cut off at white: drawn straight into sRGB, Core Image would tone-map an HDR photo by its own
        // metadata, and the reflection would be measured on a dimmer picture than the one it's taken off.
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let small = source.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / rect.width, y: CGFloat(sh) / rect.height))
        var light = [Float](repeating: 0, count: sw * sh * 4)
        renderer.context.render(small, toBitmap: &light, rowBytes: sw * 16, bounds: CGRect(x: 0, y: 0, width: sw, height: sh),
                                format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        let seen = encodedSRGB(light)
        #if DEBUG
        if ProcessInfo.processInfo.environment["AOK_REFLECTION_TRACE"] != nil {
            var direct = [UInt8](repeating: 0, count: sw * sh * 4)
            renderer.context.render(small, toBitmap: &direct, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh),
                                    format: .RGBA8, colorSpace: sRGB)
            let mean = { (v: [UInt8]) in Double(v.enumerated().filter { $0.offset % 4 != 3 }.reduce(0) { $0 + Int($1.element) }) / Double(sw * sh * 3) }
            print(String(format: "seen: mean %.1f taken as light, %.1f drawn straight into sRGB", mean(seen), mean(direct)))
        }
        #endif
        var square = RGBABitmap(width: n, height: n)
        for y in 0..<sh { square.paste(Array(seen[(y * sw * 4)..<((y + 1) * sw * 4)]), x: 0, y: y, width: sw, height: 1) }
        square.mirror(beyondWidth: sw, height: sh)
        guard let input = square.makeImage(space: sRGB) else { throw RemovalError.failed }
        try Task.checkCancellation()
        let output = try await ReflectionModel.model.predict(input, space: sRGB)
        try Task.checkCancellation()
        guard let behind = output.cropping(to: CGRect(x: 0, y: 0, width: sw, height: sh)) else { throw RemovalError.failed }
        var clean = RGBABitmap(width: sw, height: sh)
        clean.draw(behind, topLeftRect: CGRect(x: 0, y: 0, width: sw, height: sh), space: sRGB, quality: .none)

        // The reflection: what the model took away, in linear light, none of it negative.
        let reflection = reflectionLayer(seen: seen, clean: clean.pixels, count: sw * sh)
        return try takingOff(reflection, width: sw, height: sh, from: source, rect: rect, cover: mask, decoded: decoded)
    }

    /// `layer` (the light a reflection added over `rect`: linear RGBA floats, opaque, rows top-down, at
    /// `width` × `height`), scaled up to `rect` and subtracted from `source` at its own size; the result is a
    /// removal showing where `cover` (white; the image's own pixels) is.
    static func takingOff(_ layer: [Float], width sw: Int, height sh: Int, from source: CIImage, rect: CGRect, cover: CIImage,
                          decoded: DecodedImage) throws -> Removal {
        let renderer = EditRenderer.shared
        let full = source.extent
        let w = Int(rect.width), h = Int(rect.height)
        let data = layer.withUnsafeBytes { Data($0) }
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let lifted = CIImage(bitmapData: data, bytesPerRow: sw * 16, size: CGSize(width: sw, height: sh), format: .RGBAf, colorSpace: linear)
            // (Core Image reads the rows top-down, as they are.)
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: rect.width / CGFloat(sw), y: rect.height / CGFloat(sh)))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .cropped(to: rect)
        let subtract = CIFilter.subtractBlendMode()
        subtract.inputImage = lifted
        subtract.backgroundImage = source
        guard let result = subtract.outputImage?.cropped(to: rect) else { throw RemovalError.failed }

        let space = CGColorSpaceCreateCopyWithStandardRange(renderer.outputColorSpace(for: decoded))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        renderer.context.render(result, toBitmap: &pixels, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: space)
        let shows = renderer.context.renderGray(cover, bounds: rect)
        guard let made = patch(pixels, cover: shows, width: w, height: h, space: space) else { throw RemovalError.failed }
        let path = try RemovalStore.save(made)
        return Removal(path: path, rect: CGRect(x: rect.minX / full.width, y: 1 - rect.maxY / full.height,
                                                width: rect.width / full.width, height: rect.height / full.height))
    }

    /// The area the model sees: what's painted, with a tenth of its size round it, at least `context` pixels a side
    /// (a small patch of glass alone tells it little; near an edge it reaches further the other way), within the
    /// picture.
    static func contextRect(around marked: CGRect, in full: CGRect, context: CGFloat = 512) -> CGRect {
        let margin = max(16, 0.1 * max(marked.width, marked.height))
        var rect = marked.insetBy(dx: -margin, dy: -margin)
        rect.size.width = min(full.width, max(rect.width, context))
        rect.size.height = min(full.height, max(rect.height, context))
        rect.origin.x = min(max(full.minX, marked.midX - rect.width / 2), full.maxX - rect.width)
        rect.origin.y = min(max(full.minY, marked.midY - rect.height / 2), full.maxY - rect.height)
        return rect.intersection(full).integral
    }

    /// Linear light (RGBA floats) as 8-bit sRGB, cut off at black and white; alpha opaque.
    static func encodedSRGB(_ light: [Float]) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: light.count)
        for i in 0..<light.count where i % 4 != 3 {
            let c = min(max(light[i], 0), 1)
            out[i] = UInt8((c <= 0.0031308 ? c * 12.92 : 1.055 * powf(c, 1 / 2.4) - 0.055) * 255 + 0.5)
        }
        return out
    }

    /// What the model took away (`seen` less `clean`, both 8-bit sRGB RGBA), in linear light as RGBA floats, none of
    /// it below zero: a reflection only ever adds light. (Opaque: Core Image's blend modes mix by the alpha of
    /// what's blended in, so a clear layer would subtract nothing.)
    static func reflectionLayer(seen: [UInt8], clean: [UInt8], count: Int) -> [Float] {
        var table = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            let c = Float(i) / 255
            table[i] = c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
        }
        var out = [Float](repeating: 0, count: count * 4)
        for i in 0..<count {
            out[i * 4 + 3] = 1
            for c in 0..<3 {
                out[i * 4 + c] = max(0, table[Int(seen[i * 4 + c])] - table[Int(clean[i * 4 + c])])
            }
        }
        return out
    }
}
