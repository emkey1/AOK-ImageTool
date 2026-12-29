#if DEBUG
import AppKit

/// `-extendTest <image> <out folder> <x> <y> <width> <height> [match|generate|both] [seed]` (Debug builds):
/// extends one image to that crop (normalized, past 0...1) through the app's own pipeline and writes the
/// fill and the final render, for judging fill quality. Uses temporary storage, like the self-test.
/// `HDR=1` reads the photo as HDR (as the app does with HDR on), `FILL=1` writes the fill as it's kept, and
/// `PROBE="x,y,w,h;…"` prints the light of areas of the result.
enum ExtendLab {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-extendTest") }

    /// Mean chroma (max − min of R, G, B), luma and luma gradient of `image` more than 12 pixels from `known`
    /// (1 = the subject), i.e. of the painted background alone.
    static func backgroundMeasures(_ image: CGImage, known: [UInt8]) -> (chroma: Double, luma: Double, gradient: Double) {
        let w = image.width, h = image.height
        guard known.count == w * h else { return (0, 0, 0) }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Near the subject: within 12 pixels of it (a box, rows then columns).
        let r = 12
        var rows = [UInt8](repeating: 0, count: w * h), near = rows
        for y in 0..<h { for x in 0..<w where known[y * w + x] != 0 { for xx in max(0, x - r)...min(w - 1, x + r) { rows[y * w + xx] = 1 } } }
        for y in 0..<h { for x in 0..<w where rows[y * w + x] != 0 { for yy in max(0, y - r)...min(h - 1, y + r) { near[yy * w + x] = 1 } } }
        func luma(_ i: Int) -> Double { 0.299 * Double(px[i * 4]) + 0.587 * Double(px[i * 4 + 1]) + 0.114 * Double(px[i * 4 + 2]) }
        var n = 0.0, chroma = 0.0, light = 0.0, gradient = 0.0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) where near[y * w + x] == 0 {
                let i = y * w + x
                let c = [px[i * 4], px[i * 4 + 1], px[i * 4 + 2]]
                chroma += Double(c.max()! - c.min()!)
                light += luma(i)
                gradient += abs(luma(i + 1) - luma(i)) + abs(luma(i + w) - luma(i))
                n += 1
            }
        }
        return n > 0 ? (chroma / n, light / n, gradient / n) : (0, 0, 0)
    }

    /// `KEY=<seconds>`: Remove Objects, Change Objects, Clone & Heal, Remove Shadows and Remove Reflections work on a Live
    /// Photo with that moment of its motion chosen as its key photo.
    static let labKeyPhoto = ProcessInfo.processInfo.environment["KEY"].flatMap { Double($0) }

    private static func labEdits(_ d: DecodedImage) async -> EditState {
        var e = EditState()
        e.keyPhoto = labKeyPhoto
        do { try await MaskStore.shared.prepare(e, for: d) } catch { print("key photo:", error.localizedDescription) }
        return e
    }

    static func run() async {
        let args = ProcessInfo.processInfo.arguments
        // `-extendTest -bgLab <image> <out folder> "<scene>"`: backgrounds painted the app's way (twoPass: the
        // scene alone first, REDRAW of it redrawn around the subject) or straight around the subject (onePass),
        // WAYS=onePass,twoPass, for several seeds (SEEDS=1,2,3), with how colorful (chroma), bright and busy
        // (gradient) each is away from the subject. CROP=x,y,w,h (normalized, top left) crops
        // the photo first; POINT=x,y (normalized, top left, on the crop) picks the subject there; SUBJECT names it.
        if let i = args.firstIndex(of: "-bgLab"), i + 3 < args.count {
            let env = ProcessInfo.processInfo.environment
            func numbers(_ key: String) -> [Double]? { env[key].map { $0.split(separator: ",").compactMap { Double($0) } } }
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2]), scene = args[i + 3]
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            var picture = CIImage(cgImage: d.cgImage)
            if let c = numbers("CROP"), c.count == 4 {
                let e = picture.extent
                picture = picture.cropped(to: CGRect(x: c[0] * e.width, y: (1 - c[1] - c[3]) * e.height, width: c[2] * e.width, height: c[3] * e.height).integral)
                picture = picture.transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY))
            }
            guard let cropped = ImageDecoder.ciContext.createCGImage(picture, from: picture.extent) else { exit(1) }
            let photo = await VisionServices.downscaled(cropped, maxDimension: 1536)
            do {
                let mask: CIImage
                if let p = numbers("POINT"), p.count == 2 {
                    mask = try await VisionServices.instanceMask(for: photo, at: CGPoint(x: p[0], y: 1 - p[1]))
                } else {
                    mask = try await VisionServices.subjectMask(for: photo)
                }
                let subject = env["SUBJECT"]
                print("prompt:", GenerativeImage.backgroundPrompt(scene: scene, subject: subject))
                let ways = (env["WAYS"] ?? "twoPass").split(separator: ",").map(String.init).filter { ["onePass", "twoPass"].contains($0) }
                let seeds = (env["SEEDS"] ?? "1").split(separator: ",").compactMap { UInt64($0) }
                let redraw = env["REDRAW"].flatMap(Float.init) ?? GenerativeImage.sceneRedraw
                let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
                for way in ways {
                    for seed in seeds {
                        let t0 = Date()
                        let painted = try await GenerativeImage.paintBackground(photo, subject: mask, scene: scene, subjectDescription: subject,
                                                                                seed: seed, sceneFirst: way == "twoPass", redraw: redraw)
                        let tag = way == "twoPass" ? String(format: "-%.0f", redraw * 100) : ""
                        let name = "\(way)\(tag)-\(seed).png"
                        if let alone = painted.scene?.makeImage(space: sRGB) {
                            try ImageWriter.write(alone, to: out.appendingPathComponent("scene-\(seed).png"), format: .png, quality: 1,
                                                  sourceProperties: [:], metadata: .removeAll)
                        }
                        guard let made = painted.canvas.makeImage(space: sRGB) else { continue }
                        try ImageWriter.write(made, to: out.appendingPathComponent(name), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                        let m = backgroundMeasures(made, known: painted.known)
                        print(String(format: "%-11@ seed %2d  chroma %5.1f  luma %5.1f  gradient %5.2f  %.0f s  %@", way as NSString,
                                     seed, m.chroma, m.luma, m.gradient, Date().timeIntervalSince(t0), name as NSString))
                    }
                }
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -background <image> <out.png> "<scene>"`: a background painted around the subject.
        if let i = args.firstIndex(of: "-background"), i + 3 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            let photo = await VisionServices.downscaled(d.cgImage, maxDimension: 1536)
            let t0 = Date()
            do {
                // (A file's own transparency is the subject, as in the app.)
                let base = CIImage(cgImage: photo)
                let mask = d.hasTransparentPixels ? EditRenderer.alphaMask(of: base).cropped(to: base.extent) : try await VisionServices.subjectMask(for: photo)
                let cutout = base.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: photo.width, height: photo.height)),
                    kCIInputMaskImageKey: mask.transformed(by: CGAffineTransform(scaleX: CGFloat(photo.width) / mask.extent.width,
                                                                                 y: CGFloat(photo.height) / mask.extent.height)),
                ])
                let cut = ImageDecoder.ciContext.createCGImage(cutout, from: CGRect(x: 0, y: 0, width: photo.width, height: photo.height))!
                let labels = ImageDescriber.support == .vision ? [] : await VisionServices.classify(cut)
                let subject = ProcessInfo.processInfo.environment["NO_SUBJECT"] != nil ? nil : await ImageDescriber.describeSubject(cut, labels: labels)
                print("subject:", subject ?? "(none)")
                print("prompt:", GenerativeImage.backgroundPrompt(scene: args[i + 3], subject: subject))
                let made = try await GenerativeImage.background(photo, subject: mask, scene: args[i + 3], subjectDescription: subject, seed: 7)
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d in %.1f s", made.width, made.height, Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -colorize <image> <out.png>`: a black and white version of the photo, colorized (so the
        // result can be compared with the real colors).
        if let i = args.firstIndex(of: "-colorize"), i + 2 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            let photo = d.cgImage
            guard let bw = EditRenderer.shared.blackAndWhite(photo, BlackAndWhite()) else { exit(1) }
            let t0 = Date()
            do {
                let made = try await Colorizer.colorize(ProcessInfo.processInfo.environment["AS_IS"] != nil ? photo : bw)
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d in %.1f s", made.width, made.height, Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -fixBlur <image> <out.png> [focus|shake|none] [faces]`: Fix Blur on the photo. With SHAKE=<pixels>
        // (or FOCUS=<pixels>, out of focus) in the environment, the photo is first blurred that much by a simulated camera shake (written to
        // <out>-blurred.png), so the result can be compared with the sharp original.
        if let i = args.firstIndex(of: "-fixBlur"), i + 2 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            let mode = i + 3 < args.count ? args[i + 3] : "focus"
            let faces = i + 4 < args.count && args[i + 4] == "faces"
            // (HDR=1 decodes an HDR photo as the viewer does, in its own extended space.)
            let hdr = ProcessInfo.processInfo.environment["HDR"] != nil
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: hdr) else { exit(1) }
            var photo = d.cgImage
            let env = ProcessInfo.processInfo.environment
            if let shake = env["SHAKE"].flatMap(Double.init) ?? env["FOCUS"].flatMap(Double.init) {
                let rect = CGRect(x: 0, y: 0, width: photo.width, height: photo.height)
                let blurred = env["SHAKE"] != nil
                    ? CIImage(cgImage: photo).clampedToExtent()
                        .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: shake, kCIInputAngleKey: 0.35]).cropped(to: rect)
                    : CIImage(cgImage: photo).clampedToExtent().applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: shake]).cropped(to: rect)
                photo = ImageDecoder.ciContext.createCGImage(blurred, from: rect, format: .RGBA8, colorSpace: photo.colorSpace)!
                try? ImageWriter.write(photo, to: out.deletingPathExtension().appendingPathExtension("blurred.png"), format: .png, quality: 1,
                                       sourceProperties: [:], metadata: .removeAll)
            }
            var options = BlurFixer.Options()
            options.blur = BlurFixer.Blur(rawValue: mode) ?? .none
            options.faces = faces
            if let s = ProcessInfo.processInfo.environment["FACE_STRENGTH"].flatMap(Double.init) { options.faceStrength = s }
            let t0 = Date()
            do {
                BlurFixer.lastStats = (0, 0, 0, 0, 0, 0, 0)
                BlurFixer.tileChanges = []
                BlurFixer.recordTiles = true
                let made = try await BlurFixer.fix(photo, options)
                let st = BlurFixer.lastStats, seconds = Date().timeIntervalSince(t0)
                BlurFixer.recordTiles = false
                // (Each tile's place, its share past the test, then past 6, 8, 10, 12, 14, 16, 20 and 24 levels, beside the output.)
                try? (BlurFixer.tileChanges.joined(separator: "\n") + "\n").write(to: out.deletingPathExtension().appendingPathExtension("tiles.txt"), atomically: true, encoding: .utf8)
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                if let raw = BlurFixer.lastRaw {
                    try? ImageWriter.write(raw, to: out.deletingPathExtension().appendingPathExtension("raw.png"), format: .png, quality: 1,
                                           sourceProperties: [:], metadata: .removeAll)
                }
                // (As the sheet measures it: on a spot in the middle, 448 pixels each side, and on the whole picture.)
                let side = min(448, made.width, made.height)
                let spot = CGRect(x: (made.width - side) / 2, y: (made.height - side) / 2, width: side, height: side)
                let spotBefore = photo.cropping(to: spot)!
                let spotAfter = try await BlurFixer.fix(spotBefore, options)
                print(String(format: "sharper: %.3f the whole picture, %.3f a spot in the middle",
                             BlurFixer.sharpening(from: photo, to: made), BlurFixer.sharpening(from: spotBefore, to: spotAfter)))
                print(String(format: "%d×%d in %.1f s; tiles %d, kept as they were %d; colors: moved %.1f on average, faded back partly %.1f%%, wholly %.1f%%; tiles run twice %d, from the brightness run %.1f%%",
                             made.width, made.height, seconds, st.tiles, st.keptTiles, st.moved, st.partlyBack * 100, st.allBack * 100,
                             st.secondTiles, st.brightness * 100))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -castShadow <image> <out> [depth]`: the photo with a shadow laid across its lower left, as a
        // building beside it would cast (soft-edged, bluish, `depth` times darker: 9 if not given), to try Remove
        // Shadows on and for the Guide's picture of it.
        if let i = args.firstIndex(of: "-castShadow"), i + 2 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            let depth = i + 3 < args.count ? Double(args[i + 3]) ?? 9 : 9
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            let image = CIImage(cgImage: d.cgImage)
            let ext = image.extent
            // (Core Image's y runs up: the shadow lies below a line falling to the right.)
            let middle = CGPoint(x: ext.midX, y: ext.midY), across = CGVector(dx: 0.41, dy: 0.912), soft = 0.004 * ext.width
            let ramp = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: middle.x + across.dx * soft, y: middle.y + across.dy * soft), "inputColor0": CIColor.black,
                "inputPoint1": CIVector(x: middle.x - across.dx * soft, y: middle.y - across.dy * soft), "inputColor1": CIColor.white,
            ])!.outputImage!.cropped(to: ext)
            let shade = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 / depth, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1 / (depth * 1.1), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 / (depth * 0.55), w: 0),
            ])
            let made = shade.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: ramp])
            guard let cg = ImageDecoder.ciContext.createCGImage(made, from: ext, format: .RGBA8, colorSpace: d.cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!),
                  let format = ExportFormat.allCases.first(where: { $0.fileExtension == out.pathExtension.lowercased() }) ?? Optional(.png),
                  (try? ImageWriter.write(cg, to: out, format: format, quality: 0.9, sourceProperties: [:], metadata: .removeAll)) != nil
            else { exit(1) }
            print("\(cg.width)×\(cg.height), in shade \(depth) times darker")
            exit(0)
        }
        // `-extendTest -liftShadow <image> <out.png> <x> <y> [hdr] [work=<file>] [paint=<r>]`: Remove Shadows clicks
        // the photo there (normalized, top-left origin) and the result is written, with how sure it was of the
        // shadow (the pairs across its edge that agreed, and how much of its edge was the light's own). `hdr` opens
        // an HDR photo as the app does; `work=` writes the small copy the engine planned on; `paint=` paints a disc
        // there instead of clicking (its radius, as a part of the picture's width), and `mask=<image>` what's white in
        // that image, of the photo's size. `first=<x>,<y>` clicks there before (any number of these), as in the
        // editor: this one works on what those left, with what the last of them learned.
        if let i = args.firstIndex(of: "-liftShadow"), i + 4 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            let hdr = args.dropFirst(i + 5).contains("hdr")
            guard let x = Double(args[i + 3]), let y = Double(args[i + 4]), let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: hdr) else { exit(1) }
            if let work = args.dropFirst(i + 5).first(where: { $0.hasPrefix("work=") }) {
                ObjectRemover.shadowWorkDump = URL(fileURLWithPath: String(work.dropFirst(5)))
            }
            let t0 = Date()
            do {
                var painted: CIImage?
                if let paint = args.dropFirst(i + 5).first(where: { $0.hasPrefix("paint=") }), let r = Double(paint.dropFirst(6)) {
                    let w = Int(d.pixelSize.width), h = Int(d.pixelSize.height)
                    var bytes = [UInt8](repeating: 0, count: w * h)
                    let cx = x * Double(w), cy = y * Double(h), rr = r * Double(w)
                    for py in max(0, Int(cy - rr))..<min(h, Int(cy + rr) + 1) {
                        for px in max(0, Int(cx - rr))..<min(w, Int(cx + rr) + 1) where (Double(px) - cx) * (Double(px) - cx) + (Double(py) - cy) * (Double(py) - cy) <= rr * rr {
                            bytes[py * w + px] = 255
                        }
                    }
                    painted = ObjectSelection.image(bytes, width: w, height: h)
                }
                if let mask = args.dropFirst(i + 5).first(where: { $0.hasPrefix("mask=") }) {
                    guard let m = CIImage(contentsOf: URL(fileURLWithPath: String(mask.dropFirst(5)))) else { exit(1) }
                    painted = m
                }
                var before: [Removal] = [], learned: [Float]?
                for first in args.dropFirst(i + 5) where first.hasPrefix("first=") {
                    let at = first.dropFirst(6).split(separator: ",").compactMap { Double($0) }
                    guard at.count == 2 else { exit(1) }
                    let one = try await ObjectRemover.liftShadow(d, after: before, keyPhoto: labKeyPhoto, at: CGPoint(x: at[0], y: at[1]), learned: learned)
                    before.append(one.removal)
                    learned = one.learned ?? learned
                }
                let lifted = try await ObjectRemover.liftShadow(d, after: before, keyPhoto: labKeyPhoto, at: CGPoint(x: x, y: y), painted: painted, learned: learned)
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = before + [lifted.removal]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                let r = lifted.removal.rect
                let k = Int(IV_SHADOW_TRANSFER)
                let about = String(format: "%d×%d (%@, HDR %@) in %.1f s; the patch covers %.2f %.2f %.2f %.2f", made.width, made.height,
                                   (d.cgImage.colorSpace?.name as String?) ?? "?", d.isHDR ? "yes" : "no", Date().timeIntervalSince(t0), r.minX, r.minY, r.width, r.height)
                if let learned = lifted.learned {
                    print(about + String(format: "; pairs agreeing %.2f, edge the light's own %.2f; depth x%.1f x%.1f x%.1f",
                                         learned[k - 5], learned[k - 4], exp(learned[k - 9]), exp(learned[k - 8]), exp(learned[k - 7])))
                } else {
                    print(about + (lifted.face ? "; a face" : ""))
                }
            } catch {
                print("declined:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -reflections <image> <out.png> [x y w h] [hdr]`: Remove Reflections on the whole picture, or
        // on a rectangle (normalized, top-left origin) painted with a soft edge; the result is written, with how
        // long it took. `hdr` opens an HDR photo as the app does.
        if let i = args.firstIndex(of: "-reflections"), i + 2 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            let rest = Array(args.dropFirst(i + 3))
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: rest.contains("hdr")) else { exit(1) }
            let size = d.pixelSize
            var area = CGRect(origin: .zero, size: size)
            let numbers = rest.compactMap(Double.init)
            if numbers.count == 4 {
                area = CGRect(x: numbers[0] * size.width, y: (1 - numbers[1] - numbers[3]) * size.height,
                              width: numbers[2] * size.width, height: numbers[3] * size.height)
            }
            let mask = CIImage(color: .white).cropped(to: area)
                .applyingGaussianBlur(sigma: numbers.count == 4 ? 0.01 * max(size.width, size.height) : 0)
                .cropped(to: CGRect(origin: .zero, size: size))
            let t0 = Date()
            do {
                let removal = try await ObjectRemover.removeReflections(d, after: [], keyPhoto: labKeyPhoto, mask: mask)
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = [removal]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d (HDR %@) in %.1f s", made.width, made.height, d.isHDR ? "yes" : "no", Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
                exit(1)
            }
            exit(0)
        }
        // `-extendTest -corners <image> <out.png> <8 numbers: top left, top right, bottom right, bottom left x y,
        // normalized, top-left origin> [plain] [find]`: Crop's Corners, the picture squared up to them (with the shape
        // worked out from the lens; `plain` as Core Image alone has it). `find` puts them on what Vision finds and
        // prints them. Prints the size and the shape it was given.
        if let i = args.firstIndex(of: "-corners"), i + 2 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            var v = args.dropFirst(i + 3).prefix(8).compactMap { Double($0) }.map { CGFloat($0) }
            if args.contains("find") {
                guard let proxy = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 1536, stage: .beforeCrop)?.image,
                      let q = await VisionServices.documentQuad(proxy) else { print("nothing found"); exit(1) }
                v = [q.topLeft, q.topRight, q.bottomRight, q.bottomLeft].flatMap { [$0.x, 1 - $0.y] }
                print("found:", v.map { String(format: "%.4f", Double($0)) }.joined(separator: " "))
            }
            guard v.count == 8 else { exit(1) }
            let shown = stride(from: 0, to: 8, by: 2).map { CGPoint(x: v[$0], y: v[$0 + 1]) }
            var e = EditState()
            guard var q = EditRenderer.shared.sourceQuad(fromShown: shown, orientedBy: e, size: d.pixelSize), q.isUsable else { print("not usable"); exit(1) }
            if !args.contains("plain") { q = q.withTrueAspect(in: d.pixelSize, properties: d.properties) }
            e.perspective = q
            guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
            try? ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
            print(String(format: "%d×%d, shape %@ (focal %@ px)", made.width, made.height, q.aspect.map { String(format: "%.4f", $0) } ?? "as it looks",
                         Quad.focal(from: d.properties, pixels: d.pixelSize).map { String(format: "%.0f", $0) } ?? "unknown"))
            exit(0)
        }
        // `-extendTest -liftReflection <image> <mask.png> <out.png> [hdr]`: Remove Reflections' other way, the
        // reflection selected (white in the mask, any size: it's scaled to the picture) and its light taken off.
        if let i = args.firstIndex(of: "-liftReflection"), i + 3 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 3])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: args.contains("hdr")),
                  let drawn = CIImage(contentsOf: URL(fileURLWithPath: args[i + 2]), options: [.colorSpace: NSNull()]) else { exit(1) }
            let size = d.pixelSize
            let mask = drawn.transformed(by: CGAffineTransform(scaleX: size.width / drawn.extent.width, y: size.height / drawn.extent.height))
                .cropped(to: CGRect(origin: .zero, size: size))
            let t0 = Date()
            do {
                let removal = try await ObjectRemover.liftReflection(d, after: [], keyPhoto: labKeyPhoto, mask: mask)
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = [removal]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d (HDR %@) in %.1f s", made.width, made.height, d.isHDR ? "yes" : "no", Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
                exit(1)
            }
            exit(0)
        }
        // `-extendTest -clone <image> <out.png> <from x> <from y> <to x> <to y> <radius> [copy] [hdr]`: Clone & Heal
        // paints a square dab with a soft edge (normalized, top-left origin; half its side in fractions of the width)
        // with what's at "from".
        // `hdr` opens an HDR photo as the app does (the patch is then made in its PQ color space).
        if let i = args.firstIndex(of: "-clone"), i + 7 < args.count {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            let v = args[(i + 3)...(i + 7)].compactMap { Double($0) }
            let hdr = args.dropFirst(i + 8).contains("hdr")
            guard v.count == 5, let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: hdr) else { exit(1) }
            let W = d.pixelSize.width, H = d.pixelSize.height, r = v[4] * W
            let to = CGPoint(x: v[2] * W, y: (1 - v[3]) * H)
            let mask = CIImage(color: .white).cropped(to: CGRect(x: to.x - r, y: to.y - r, width: 2 * r, height: 2 * r))
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: r * 0.15])
                .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: d.pixelSize)))
                .cropped(to: CGRect(origin: .zero, size: d.pixelSize))
            let offset = CGVector(dx: (v[0] - v[2]) * W, dy: -(v[1] - v[3]) * H)
            let t0 = Date()
            do {
                let patch = try await ObjectRemover.clone(d, after: [], keyPhoto: labKeyPhoto, mask: mask, offset: offset, heal: !args.dropFirst(i + 8).contains("copy"))
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = [patch]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d in %.2f s", made.width, made.height, Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -stitch <out folder> <automatic|flat|cylinder|sphere> <crop|match|generate|none> <image> <image>…`:
        // Stitch Pictures as the sheet and Save do it: the pictures lined up at the sheet's size, the stitched
        // picture at that size (preview.png) and full size (stitched.png, see-through where nothing covers), and
        // finished (final.png) unless `none`. LOOK=level,tilt,turn (degrees) turns the view; SIDE=n holds the full
        // size down to n pixels; TEXTURE=0 leaves the filling without the pictures' fine texture (to compare);
        // FILLING=<an earlier run's filling.png> uses that generated filling again, to try what's done with it.
        if let i = args.firstIndex(of: "-stitch"), i + 5 < args.count, let shape = Stitch.Shape(rawValue: args[i + 2]) {
            let out = URL(fileURLWithPath: args[i + 1]), ending = args[i + 3]
            let urls = args[(i + 4)...].map { URL(fileURLWithPath: $0) }
            let env = ProcessInfo.processInfo.environment
            let turns = env["LOOK"].map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
            var look = Stitch.Look(shape: shape)
            if turns.count == 3 { (look.level, look.tilt, look.turn) = (turns[0], turns[1], turns[2]) }
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            func write(_ image: CGImage?, _ name: String) {
                guard let image else { return print("  nothing to write for", name) }
                try? ImageWriter.write(image, to: out.appendingPathComponent(name), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
            }
            do {
                var t0 = Date()
                var small: [Stitch.Picture] = [], space: CGColorSpace?
                for url in urls {
                    let p = try await Stitch.open(url, edits: .identity, maxSide: Stitch.workingSide, space: space).picture
                    space = space ?? p.space
                    small.append(p)
                }
                print(String(format: "opened %d pictures in %.2f s", small.count, Date().timeIntervalSince(t0)))
                t0 = Date()
                let layout = try Stitch.layout(of: small)
                print(String(format: "lined up in %.2f s: joined %@ of %d, the middle one is %d, focal %.0f px (lens %@), level %@, gains %@",
                             Date().timeIntervalSince(t0), "\(layout.joined)", small.count, layout.reference, layout.focal,
                             layout.knowsLens ? "known" : "unknown", layout.isLevel ? "yes" : "no",
                             layout.gains.map { String(format: "%.2f", $0) }.joined(separator: " ")))
                if let owners = layout.seams?.owners {
                    // Which picture each place is given to: a gray for each (seams.png).
                    let step = 255 / max(1, layout.joined.count)
                    let gray = owners.cells.map { $0 == 255 ? UInt8(0) : UInt8(min(255, 40 + Int($0) * step)) }
                    let provider = CGDataProvider(data: Data(gray) as CFData)
                    write(provider.flatMap { CGImage(width: owners.width, height: owners.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: owners.width,
                                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: $0, decode: nil,
                                                     shouldInterpolate: false, intent: .defaultIntent) }, "seams.png")
                    print("seams on a grid of \(owners.width)×\(owners.height)")
                }
                t0 = Date()
                let preview = try Stitch.render(small, layout: layout, look: look, maxSide: 1800)
                print(String(format: "preview %d×%d (%@%@) in %.2f s, covered %.0f%%, the covered rectangle %@", preview.image.width, preview.image.height,
                             preview.shape.rawValue, preview.trimmed ? ", trimmed" : "", Date().timeIntervalSince(t0), preview.coverage * 100,
                             preview.covered.map { "\(Int($0.width))×\(Int($0.height)) at \(Int($0.minX)),\(Int($0.minY))" } ?? "none"))
                write(preview.image, "preview.png")
                var filling: Stitch.Filling?
                if let path = env["FILLING"], let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                   let saved = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    t0 = Date()
                    let canvas = try Stitch.render(small, layout: layout, look: look, maxSide: Stitch.fillSide)
                    let rw = saved.width, rh = saved.height, fine = CGRect(x: 0, y: 0, width: rw, height: rh)
                    let own = canvas.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
                    var made = RGBABitmap(width: rw, height: rh), pictures = RGBABitmap(width: rw, height: rh)
                    made.draw(saved, topLeftRect: fine, space: own, quality: .none)
                    pictures.draw(canvas.image, topLeftRect: fine, space: own, quality: .high)
                    let band = max(3, Int((Stitch.bandFraction * CGFloat(min(rw, rh))).rounded()))
                    filling = Stitch.Filling(image: saved, scale: canvas.scale * Double(rw) / Double(canvas.image.width), origin: canvas.origin,
                                             band: Double(band), method: .generate, detail: Stitch.Detail(filling: made, pictures: pictures, band: band))
                    print(String(format: "took the filling %d×%d from %@; its texture worked out in %.2f s", rw, rh, path, Date().timeIntervalSince(t0)))
                    if let counts = filling?.detail?.counts { print("  texture: \(counts.moved) points take it from elsewhere, \(counts.none) found nowhere") }
                } else if let method = ExtendMethod(rawValue: ending) {
                    t0 = Date()
                    let canvas = try Stitch.render(small, layout: layout, look: look, maxSide: Stitch.fillSide)
                    filling = try await Stitch.fill(canvas, method: method, prompt: GenerativeExtend.prompt(env["PROMPT"]), seed: UInt64(env["SEED"] ?? "") ?? 1)
                    print(String(format: "filled (%@) at %d×%d in %.1f s", method.rawValue, filling!.image.width, filling!.image.height, Date().timeIntervalSince(t0)))
                    if let counts = filling?.detail?.counts { print("  texture: \(counts.moved) points take it from elsewhere, \(counts.none) found nowhere") }
                    write(filling?.image, "filling.png")
                }
                t0 = Date()
                let fit = Stitch.size(for: small, layout: layout, look: look)?.fit ?? 1
                var full: [Stitch.Picture] = []
                for url in urls { full.append(try await Stitch.open(url, edits: .identity, maxSide: env["SIDE"].flatMap { Int($0) }, fit: fit, space: space).picture) }
                let stitched = try Stitch.render(full, layout: layout, look: look, maxSide: env["SIDE"].flatMap { Int($0) }, sharp: true)
                print(String(format: "full size %d×%d in %.2f s (fit %.2f)", stitched.image.width, stitched.image.height, Date().timeIntervalSince(t0), fit))
                write(stitched.image, "stitched.png")
                if ending != "none" {
                    t0 = Date()
                    let made = Stitch.finished(stitched, edges: ending == "crop" ? .crop : .fill, filling: filling, texture: env["TEXTURE"] != "0")
                    print(String(format: "finished %d×%d in %.2f s", made?.width ?? 0, made?.height ?? 0, Date().timeIntervalSince(t0)))
                    write(made, "final.png")
                }
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -create "<description>" <square|landscape|portrait|wide> <out-prefix> [seed]`: New Image from
        // Description's preview (<out-prefix>-preview.png) and the finished picture (<out-prefix>.png).
        if let i = args.firstIndex(of: "-create"), i + 3 < args.count, let shape = GenerativeImage.Shape(rawValue: args[i + 2]) {
            let description = args[i + 1], out = args[i + 3]
            let seed = UInt64(args.count > i + 4 ? args[i + 4] : "") ?? 7
            do {
                var t0 = Date()
                // (PREVIEWS=<n>: more previews first, timed, as the sheet makes them one after another.)
                for extra in 1..<max(1, Int(ProcessInfo.processInfo.environment["PREVIEWS"] ?? "") ?? 1) {
                    let more = try await GenerativeImage.picture(description, shape: shape, seed: seed &+ UInt64(extra))
                    print(String(format: "extra preview %d×%d in %.1f s", more.width, more.height, Date().timeIntervalSince(t0)))
                    t0 = Date()
                }
                let preview = try await GenerativeImage.picture(description, shape: shape, seed: seed)
                try ImageWriter.write(preview, to: URL(fileURLWithPath: out + "-preview.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "preview %d×%d in %.1f s", preview.width, preview.height, Date().timeIntervalSince(t0)))
                t0 = Date()
                let made = try await GenerativeImage.finished(preview, description: description, seed: seed)
                try ImageWriter.write(made, to: URL(fileURLWithPath: out + ".png"), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "finished %d×%d in %.1f s; prompt “%@”; title “%@”", made.width, made.height, Date().timeIntervalSince(t0),
                             GenerativeImage.picturePrompt(description), GenerativeImage.title(for: description)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -pickWhiteBalance <image> <x> <y> <out.jpg>`: White Balance's eyedropper at (x, y) (normalized,
        // top-left origin); saves the photo before and after, side by side.
        // (CAST="<warmth>,<tint>": with that cast put in first.)
        if let i = args.firstIndex(of: "-pickWhiteBalance"), i + 4 < args.count,
           var d = try? ImageDecoder.decode(url: URL(fileURLWithPath: args[i + 1]), page: 0, allowHDR: false),
           let x = Double(args[i + 2]), let y = Double(args[i + 3]) {
            if let cast = ProcessInfo.processInfo.environment["CAST"]?.split(separator: ",").compactMap({ Double($0) }), cast.count == 2 {
                var c = EditState()
                c.temperature = cast[0]
                c.tint = cast[1]
                if let made = EditRenderer.shared.renderSync(d, edits: c, maxDimension: nil)?.image {
                    d = DecodedImage(url: d.url.appendingPathExtension("cast"), cgImage: made, isHDR: false, isAnimated: false, pageCount: 1,
                                     pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
                }
            }
            guard let pick = await WhiteBalance.neutral(d, edits: EditState(), at: CGPoint(x: x, y: 1 - y)) else {
                print("no pick")
                exit(0)
            }
            print(String(format: "Warmth %+.2f, Tint %+.2f, ", pick.temperature, pick.tint) + "\(pick.target)" + (pick.colorful ? ", colorful" : ""))
            var f = EditState()
            f.temperature = pick.temperature
            f.tint = pick.tint
            if let a = EditRenderer.shared.renderSync(d, edits: EditState(), maxDimension: 600)?.image,
               let b = EditRenderer.shared.renderSync(d, edits: f, maxDimension: 600)?.image,
               let ctx = CGContext(data: nil, width: a.width * 2 + 8, height: a.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.draw(a, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
                ctx.draw(b, in: CGRect(x: a.width + 8, y: 0, width: b.width, height: b.height))
                if let both = ctx.makeImage() {
                    try? ImageWriter.write(both, to: URL(fileURLWithPath: args[i + 4]), format: .jpeg, quality: 0.85, sourceProperties: [:], metadata: .removeAll)
                }
            }
            exit(0)
        }
        // `-extendTest -whiteBalance <image>...`: Auto white balance on each image as it is, and with a warm or cool
        // cast put in (its average color before and after, as log ratios to green).
        if let i = args.firstIndex(of: "-whiteBalance"), i + 1 < args.count {
            func ratios(_ image: CGImage) -> String {
                let ci = CIImage(cgImage: image)
                let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
                var px = [Float](repeating: 0, count: 4)
                EditRenderer.shared.context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                return String(format: "r/g %+.2f b/g %+.2f", log(px[0] / px[1]), log(px[2] / px[1]))
            }
            for path in args.dropFirst(i + 1) {
                guard let d = try? ImageDecoder.decode(url: URL(fileURLWithPath: path), page: 0, allowHDR: false) else { continue }
                let plain = await WhiteBalance.auto(d, edits: EditState())
                // (WB_OUT: also save each image before and after Auto, side by side.)
                if let folder = ProcessInfo.processInfo.environment["WB_OUT"], let plain {
                    var f = EditState()
                    f.temperature = plain.temperature
                    f.tint = plain.tint
                    if let a = EditRenderer.shared.renderSync(d, edits: EditState(), maxDimension: 600)?.image,
                       let b = EditRenderer.shared.renderSync(d, edits: f, maxDimension: 600)?.image,
                       let ctx = CGContext(data: nil, width: a.width * 2 + 8, height: a.height, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        ctx.draw(a, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
                        ctx.draw(b, in: CGRect(x: a.width + 8, y: 0, width: b.width, height: b.height))
                        if let both = ctx.makeImage() {
                            try? ImageWriter.write(both, to: URL(fileURLWithPath: folder).appendingPathComponent(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent + ".jpg"),
                                                   format: .jpeg, quality: 0.85, sourceProperties: [:], metadata: .removeAll)
                        }
                    }
                }
                var line = URL(fileURLWithPath: path).lastPathComponent + ": as is → " + (plain.map { String(format: "%+.2f %+.2f", $0.temperature, $0.tint) } ?? "nil")
                for cast in [0.6, -0.5] {
                    var e = EditState()
                    e.temperature = cast
                    guard let castImage = EditRenderer.shared.renderSync(d, edits: e, maxDimension: 1024)?.image,
                          let original = EditRenderer.shared.renderSync(d, edits: EditState(), maxDimension: 1024)?.image else { continue }
                    let cd = DecodedImage(url: d.url.appendingPathExtension("cast\(cast)"), cgImage: castImage, isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0,
                                          typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
                    let fix = await WhiteBalance.auto(cd, edits: EditState())
                    var f = EditState()
                    f.temperature = fix?.temperature ?? 0
                    f.tint = fix?.tint ?? 0
                    let fixed = EditRenderer.shared.renderSync(cd, edits: f, maxDimension: 1024)?.image
                    line += String(format: " | cast %+.1f → ", cast) + (fix.map { String(format: "%+.2f %+.2f", $0.temperature, $0.tint) } ?? "nil")
                        + " [orig " + ratios(original) + ", cast " + ratios(castImage) + ", fixed " + (fixed.map(ratios) ?? "-") + "]"
                }
                print(line)
            }
            exit(0)
        }
        // `-extendTest -filter <preset> <out folder> <image>…`: each image with a filter (a `FilterPreset` raw value), as
        // the app shows it fitted to a window (2048 px, "-seen") and as it saves it at full size ("-full"), with its tile and
        // a video frame of it; `CROP="x y w h"`
        // crops both first (normalized, as `EditState.crop`).
        if let i = args.firstIndex(of: "-filter"), i + 2 < args.count, let preset = FilterPreset(rawValue: args[i + 1]) {
            let folder = URL(fileURLWithPath: args[i + 2])
            for path in args.dropFirst(i + 3) {
                let url = URL(fileURLWithPath: path)
                guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { print("\(url.lastPathComponent): couldn't open it"); continue }
                var e = EditState()
                e.filter = preset
                if let c = ProcessInfo.processInfo.environment["CROP"]?.split(separator: " ").compactMap({ Double($0) }), c.count == 4 {
                    e.crop = CGRect(x: c[0], y: c[1], width: c[2], height: c[3])
                }
                for (name, size) in [("seen", CGFloat?(EditRenderer.seenSide)), ("full", nil)] {
                    let start = Date()
                    guard let image = await EditRenderer.shared.render(d, edits: e, maxDimension: size)?.image else { continue }
                    let out = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(preset.rawValue)-\(name).jpg")
                    try? ImageWriter.write(image, to: out, format: .jpeg, quality: 0.9, sourceProperties: [:], metadata: .removeAll)
                    // (The brightest it gets, as the screen's tones of its own space: 1 is white.)
                    let ci = CIImage(cgImage: image)
                    var top = [Float](repeating: 0, count: 4)
                    EditRenderer.shared.context.render(ci.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)]), toBitmap: &top,
                                                       rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!)
                    print(String(format: "%@ %@: %d×%d%@ in %.2f s, brightest %.2f %.2f %.2f", url.lastPathComponent, name, image.width, image.height,
                                 d.isHDR ? " (HDR)" : "", Date().timeIntervalSince(start), top[0], top[1], top[2]))
                }
                if preset.isArtistic { print("\(url.lastPathComponent): \(PencilSketch.drawings.made) drawings made so far") }
                // (Its tile in Adjust, and a Live Photo's video frame of it.)
                var start = Date()
                if let tile = EditRenderer.shared.presetPreviews(d, edits: EditState(), size: 150)[preset] {
                    try? ImageWriter.write(tile, to: folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(preset.rawValue)-tile.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                    print(String(format: "%@ all the tiles in %.2f s", url.lastPathComponent, Date().timeIntervalSince(start)))
                }
                if let small = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 1920)?.image {
                    start = Date()
                    var last: CGImage?
                    for _ in 0..<5 {
                        let frame = EditRenderer.shared.applyToFrame(CIImage(cgImage: small), edits: e, still: d, renderScale: 1)
                        last = EditRenderer.shared.createCGImage(frame, like: d)
                    }
                    print(String(format: "%@ a video frame in %.2f s", url.lastPathComponent, Date().timeIntervalSince(start) / 5))
                    if let last { try? ImageWriter.write(last, to: folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(preset.rawValue)-frame.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll) }
                }
            }
            exit(0)
        }
        // `-extendTest -smartcrop <image>… [aspect=<w>:<h>]`: what Smart Crop sees in each picture and answers, as the
        // app does it (the picture decoded and rendered as it's shown, HDR included).
        if let i = args.firstIndex(of: "-smartcrop"), i + 1 < args.count {
            let aspect: CGFloat? = args.first { $0.hasPrefix("aspect=") }.flatMap { a in
                let p = a.dropFirst(7).split(separator: ":").compactMap { Double($0) }
                return p.count == 2 && p[1] > 0 ? CGFloat(p[0] / p[1]) : nil
            }
            func text(_ r: CGRect) -> String { String(format: "x %.3f–%.3f, y %.3f–%.3f (%.0f%% of the picture)", r.minX, r.maxX, r.minY, r.maxY, r.width * r.height * 100) }
            for path in args.dropFirst(i + 1) where !path.hasPrefix("aspect=") {
                let url = URL(fileURLWithPath: path)
                guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true),
                      let proxy = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 1024, stage: .beforeCrop)?.image else { print("\(url.lastPathComponent): couldn't open it"); continue }
                let seen = await SmartCrop.see(proxy)
                print("\(url.lastPathComponent) (\(proxy.width)×\(proxy.height)\(d.isHDR ? ", HDR" : ""))")
                for r in seen.attention { print("   attention", text(r)) }
                for r in seen.subjects { print("   subject  ", text(r)) }
                switch SmartCrop.answer(seen, size: CGSize(width: proxy.width, height: proxy.height), aspect: aspect) {
                case .crop(let r): print("   crop     ", text(r))
                case .wellFramed: print("   well framed")
                case .nothingToFrame: print("   nothing to frame")
                }
            }
            exit(0)
        }
        // `-extendTest -interpret "<instruction>"...`: how Change Objects reads each instruction.
        if let i = args.firstIndex(of: "-interpret"), i + 1 < args.count {
            for text in args.dropFirst(i + 1) {
                let r = ChangeRequest.parse(text)
                print("\(text): " + (r.color.map { "color \($0.red),\($0.green),\($0.blue)" } ?? "generate “\(r.description)”"))
            }
            exit(0)
        }
        // `-extendTest -change <image> <out.png> <x> <y> "<instruction>"`: Change Objects on what Vision finds at
        // (x, y) (normalized, top-left origin; macOS 27), as the tool does it.
        // `-extendTest -remove <image> <out.png> <x> <y> [erase|match]`: Remove Objects' click at (x, y) (0…1,
        // top-left origin) as the tool does it: the object found there, grown as the tool grows it, removed.
        // MASK_OUT=<file.png> also writes the object's mask; HDR=1 decodes HDR; KEEP_AROUND=0 fills all that's grown, as it used to.
        if let i = args.firstIndex(of: "-remove"), i + 4 < args.count, #available(macOS 27, *) {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: ProcessInfo.processInfo.environment["HDR"] == "1"),
                  let x = Double(args[i + 3]), let y = Double(args[i + 4]) else { exit(1) }
            let method = i + 5 < args.count ? RemovalMethod(rawValue: args[i + 5]) ?? .erase : .erase
            let t0 = Date()
            do {
                guard let picture = await EditRenderer.shared.render(d, edits: await labEdits(d), maxDimension: 4096, stage: .full)?.image else { exit(1) }
                let size = CGSize(width: picture.width, height: picture.height)
                // (STROKE="x y x y … width": a brush stroke along those points instead, all 0…1, the width of the picture's.)
                if let stroke = ProcessInfo.processInfo.environment["STROKE"]?.split(separator: " ").compactMap({ Double($0) }), stroke.count >= 5 {
                    let points = stride(from: 0, to: stroke.count - 2, by: 2).map { CGPoint(x: stroke[$0] * size.width, y: (1 - stroke[$0 + 1]) * size.height) }
                    guard let drawn = RemoveObjectsEditor.strokeMask(points, diameter: stroke.last! * size.width, closed: false, width: picture.width, height: picture.height)
                    else { exit(1) }
                    let grow = max(2, 0.003 * max(d.pixelSize.width, d.pixelSize.height)), painted = CIImage(cgImage: drawn)
                    let beside = ProcessInfo.processInfo.environment["INFRONT"] == "0" ? nil
                        : await ObjectRemover.besidePeople(painted, in: picture, ring: grow * max(size.width, size.height) / max(d.pixelSize.width, d.pixelSize.height))
                    print(String(format: "beside people: %@ in %.1f s", beside == nil ? "no" : "yes", Date().timeIntervalSince(t0)))
                    let place = { (m: CIImage) in ObjectRemover.sourceMask(m, shownWith: EditState(), size: d.pixelSize) }
                    for (name, m) in [("MASK_OUT", beside?.mask ?? painted), ("FRONT_OUT", beside?.people)] {
                        if let m, let path = ProcessInfo.processInfo.environment[name],
                           let cg = ImageDecoder.ciContext.createCGImage(place(m), from: CGRect(origin: .zero, size: d.pixelSize), format: .L8, colorSpace: CGColorSpaceCreateDeviceGray()) {
                            try? ImageWriter.write(cg, to: URL(fileURLWithPath: path), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                        }
                    }
                    let removal = try await ObjectRemover.remove(d, after: [], keyPhoto: labKeyPhoto, mask: place(beside?.mask ?? painted), grow: grow, method: method, seed: 7,
                                                                 inFront: beside.map { place($0.people) })
                    var e = EditState()
                    e.keyPhoto = labKeyPhoto
                    e.removals = [removal]
                    guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                    try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                    print(String(format: "%d×%d in %.1f s", made.width, made.height, Date().timeIntervalSince(t0)))
                    exit(0)
                }
                var mask = try await VisionServices.objectMask(for: picture, included: [CGPoint(x: x, y: 1 - y)], excluded: [])
                mask = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: size.width / mask.extent.width, y: size.height / mask.extent.height))
                guard let bounds = VisionServices.maskBounds(mask, imageSize: size) else { exit(1) }
                let grow = ObjectRemover.objectGrow(of: mask, bounds: bounds, shown: size, pixelSize: d.pixelSize)
                // (INFRONT=0: without looking for what's in front; FRONT_OUT: where to write what was found.)
                var inFront: CIImage?
                if ProcessInfo.processInfo.environment["INFRONT"] != "0" {
                    let t1 = Date()
                    let ring = grow * max(size.width, size.height) / max(d.pixelSize.width, d.pixelSize.height)
                    inFront = await ObjectRemover.objectsInFront(of: mask, in: picture, ring: ring)
                        .map { ObjectRemover.sourceMask($0, shownWith: EditState(), size: d.pixelSize) }
                    print(String(format: "in front: %@ in %.1f s", inFront == nil ? "nothing" : "found", Date().timeIntervalSince(t1)))
                    if let inFront, let path = ProcessInfo.processInfo.environment["FRONT_OUT"],
                       let cg = ImageDecoder.ciContext.createCGImage(inFront, from: CGRect(origin: .zero, size: d.pixelSize), format: .L8,
                                                                     colorSpace: CGColorSpaceCreateDeviceGray()) {
                        try? ImageWriter.write(cg, to: URL(fileURLWithPath: path), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                    }
                }
                mask = ObjectRemover.sourceMask(mask, shownWith: EditState(), size: d.pixelSize)
                if let path = ProcessInfo.processInfo.environment["MASK_OUT"],
                   let cg = ImageDecoder.ciContext.createCGImage(mask, from: CGRect(origin: .zero, size: d.pixelSize), format: .L8,
                                                                 colorSpace: CGColorSpaceCreateDeviceGray()) {
                    try? ImageWriter.write(cg, to: URL(fileURLWithPath: path), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                }
                let keep = ProcessInfo.processInfo.environment["KEEP_AROUND"] != "0"
                let removal = try await ObjectRemover.remove(d, after: [], keyPhoto: labKeyPhoto, mask: mask, grow: grow, method: method, seed: 7, keepAround: keep, inFront: inFront)
                print("grow:", grow, "patch:", EditRenderer.pixelRect(removal.rect, in: CGRect(origin: .zero, size: d.pixelSize)))
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = [removal]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                // (BASE_OUT: the photo as it was, rendered the same way, to compare with.)
                if let path = ProcessInfo.processInfo.environment["BASE_OUT"],
                   let base = EditRenderer.shared.renderSync(d, edits: await labEdits(d), maxDimension: nil)?.image {
                    try ImageWriter.write(base, to: URL(fileURLWithPath: path), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                }
                print(String(format: "%d×%d in %.1f s", made.width, made.height, Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        if let i = args.firstIndex(of: "-change"), i + 5 < args.count, #available(macOS 27, *) {
            let url = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false),
                  let x = Double(args[i + 3]), let y = Double(args[i + 4]) else { exit(1) }
            let instruction = args[i + 5]
            let t0 = Date()
            do {
                // As the tool shows it (up to 4096 px), selected there, then mapped onto the photo.
                guard let picture = await EditRenderer.shared.render(d, edits: await labEdits(d), maxDimension: 4096, stage: .full)?.image else { exit(1) }
                let size = CGSize(width: picture.width, height: picture.height)
                // (More points after the instruction: "x,y" to include, "-x,y" to leave out.)
                var included = [CGPoint(x: x, y: 1 - y)], excluded: [CGPoint] = []
                for arg in args.dropFirst(i + 6) {
                    let parts = arg.split(separator: ",").compactMap { Double($0) }
                    guard parts.count == 2 else { continue }
                    if parts[0] < 0 { excluded.append(CGPoint(x: -parts[0], y: 1 - parts[1])) } else { included.append(CGPoint(x: parts[0], y: 1 - parts[1])) }
                }
                var mask = try await VisionServices.objectMask(for: picture, included: included, excluded: excluded)
                mask = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: size.width / mask.extent.width, y: size.height / mask.extent.height))
                let reach = ObjectRemover.sourceMask(mask, shownWith: EditState(), size: d.pixelSize)
                mask = try ObjectRemover.selectByColor(in: CIImage(cgImage: picture), mask: mask, seed: CGPoint(x: x, y: y))
                mask = ObjectRemover.sourceMask(mask, shownWith: EditState(), size: d.pixelSize)
                if let path = ProcessInfo.processInfo.environment["MASK_OUT"],
                   let cg = ImageDecoder.ciContext.createCGImage(mask, from: CGRect(origin: .zero, size: d.pixelSize), format: .L8,
                                                                 colorSpace: CGColorSpaceCreateDeviceGray()) {
                    try? ImageWriter.write(cg, to: URL(fileURLWithPath: path), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                }
                let request = ChangeRequest.parse(instruction)
                print("request:", request.color.map { "color \($0.red),\($0.green),\($0.blue)" } ?? "generate “\(request.description)”")
                let change: Removal
                if let color = request.color {
                    change = try await ObjectRemover.recolor(d, after: [], keyPhoto: labKeyPhoto, mask: mask, reach: reach, color: color)
                } else {
                    change = try await ObjectRemover.remove(d, after: [], keyPhoto: labKeyPhoto, mask: mask, grow: 4, method: .generate, seed: 7,
                                                            prompt: request.description, keepShape: true, tint: request.tint)
                }
                print("patch:", change.path, EditRenderer.pixelRect(change.rect, in: CGRect(origin: .zero, size: d.pixelSize)))
                var e = EditState()
                e.keyPhoto = labKeyPhoto
                e.removals = [change]
                guard let made = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { exit(1) }
                try ImageWriter.write(made, to: out, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%d×%d in %.1f s", made.width, made.height, Date().timeIntervalSince(t0)))
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -download <generative-fill|colorize|remove-reflections>`: downloads and installs a model (AOK_MODELS_URL and
        // AOK_MODELS_DIR point it at another server and folder).
        if let i = args.firstIndex(of: "-download"), i + 1 < args.count,
           let model = [DownloadableModel.generativeFill, .colorize, .reflections].first(where: { $0.id == args[i + 1] }) {
            let downloads = ModelDownloads.shared
            let t0 = Date()
            downloads.start(model)
            var last = ""
            while let status = downloads.status[model.id] {
                let line = switch status {
                case .downloading(let f): "downloading \(Int(f * 10) * 10)%"
                case .installing: "installing"
                }
                if line != last { print(line); last = line }
                try? await Task.sleep(for: .milliseconds(200))
            }
            print(downloads.failure[model.id].map { "failed: \($0)" }
                  ?? String(format: "installed: %@ in %.1f s", model.isInstalled() ? "yes" : "NO", Date().timeIntervalSince(t0)))
            exit(model.isInstalled() ? 0 : 1)
        }
        // `-extendTest -upscaleAnimation <in> <out> <scale> [gif|png]`: an animation upscaled, every frame.
        if let i = args.firstIndex(of: "-upscaleAnimation"), i + 3 < args.count, let scale = Double(args[i + 3]),
           let animation = Animation(url: URL(fileURLWithPath: args[i + 1])) {
            let container = i + 4 < args.count ? Animation.Container(rawValue: args[i + 4]) ?? .gif : .gif
            let out = URL(fileURLWithPath: args[i + 2])
            print("\(animation.count) frames \(animation.width)×\(animation.height), loop \(animation.loopCount), delays \(Set(animation.delays).sorted())")
            let t0 = Date()
            do {
                let writer = try Animation.Writer(url: out, container: container, delays: animation.delays, loopCount: animation.loopCount)
                try await SuperResolution.upscaleFrames(count: animation.count, width: animation.width, height: animation.height, scale: scale,
                                                        frame: { animation.frame($0)! }, emit: { writer.add($0) }, progress: { _ in false })
                let t1 = Date()
                try writer.finish()
                let t2 = Date()
                let item = FolderScanner.item(for: out)
                let decoded = try? ImageDecoder.decode(url: out, page: 0, allowHDR: false)
                let thumb = ImageDecoder.thumbnail(url: out, maxPixelSize: 160)
                print(String(format: "timing: frames %.1f s, writing the file %.1f s, then scan + decode + thumbnail %.2f s (%@)",
                             t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), Date().timeIntervalSince(t2),
                             item != nil && decoded != nil && thumb != nil ? "ok" : "failed"))
                if let made = Animation(url: out) {
                    let a = made.frame(0)!, b = made.frame(made.count / 2)!
                    print(String(format: "made %d frames %d×%d, loop %d, delays %@ in %.1f s; frames differ: %@", made.count, made.width, made.height,
                                 made.loopCount, "\(Set(made.delays).sorted())", Date().timeIntervalSince(t0),
                                 a.dataProvider?.data as Data? != b.dataProvider?.data as Data? ? "yes" : "NO"))
                }
            } catch {
                print("failed:", error.localizedDescription)
            }
            exit(0)
        }
        // `-extendTest -seedTest <image>`: a thumbnail seeded from a picture is there to read straight away.
        if let i = args.firstIndex(of: "-seedTest"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { exit(1) }
            let probe = FileManager.default.temporaryDirectory.appendingPathComponent("probe.gif")
            ThumbnailCache.shared.seed(d.cgImage, for: probe)
            let small = ThumbnailCache.shared.cached(probe, tier: .small), large = ThumbnailCache.shared.cached(probe, tier: .large)
            print("small \(small.map { "\($0.width)×\($0.height)" } ?? "none"), large \(large.map { "\($0.width)×\($0.height)" } ?? "none")")
            exit(0)
        }
        // `-extendTest -borders <folder>`: which images have a print border, and the picture inside it.
        if let i = args.firstIndex(of: "-borders"), i + 1 < args.count {
            let folder = URL(fileURLWithPath: args[i + 1])
            let items = (try? FolderScanner.scan(folder: folder, recursive: false, showHidden: false)) ?? []
            for item in items {
                guard let d = try? ImageDecoder.decode(url: item.url, page: 0, allowHDR: false) else { continue }
                let content = await ExtendRenderer.pictureContent(d, edits: EditState())
                if let dump = ProcessInfo.processInfo.environment["BORDER_DUMP"], item.url.lastPathComponent == ProcessInfo.processInfo.environment["BORDER_FILE"],
                   let small = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 600, stage: .geometry)?.image {
                    print("render", small.width, small.height, small.bitsPerComponent, small.colorSpace?.name as Any, small.alphaInfo.rawValue)
                    try? ImageWriter.write(small, to: URL(fileURLWithPath: dump), format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                }
                print(item.url.lastPathComponent, content.map { String(format: "border → picture %.3f %.3f %.3f %.3f", $0.minX, $0.minY, $0.width, $0.height) } ?? "-")
            }
            exit(0)
        }
        guard let i = args.firstIndex(of: "-extendTest"), i + 6 < args.count,
              let x = Double(args[i + 3]), let y = Double(args[i + 4]), let w = Double(args[i + 5]), let h = Double(args[i + 6]) else {
            print("usage: -extendTest <image> <out folder> <x> <y> <width> <height> [match|generate|both] [seed]")
            exit(2)
        }
        let url = URL(fileURLWithPath: args[i + 1])
        let out = URL(fileURLWithPath: args[i + 2])
        let which = i + 7 < args.count ? args[i + 7] : "both"
        let seed = i + 8 < args.count ? UInt64(args[i + 8]) ?? 1 : 1
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let tag = ProcessInfo.processInfo.environment["TAG"].map { "-" + $0 } ?? ""
        // HDR=1 decodes the photo as the app does with HDR on, and FILL=1 writes the fill as it's kept, too.
        let env = ProcessInfo.processInfo.environment
        guard let decoded = try? ImageDecoder.decode(url: url, page: 0, allowHDR: env["HDR"] == "1") else {
            print("can't decode \(url.path)")
            exit(1)
        }
        print("decoded:", decoded.cgImage.width, decoded.cgImage.height, decoded.cgImage.bitsPerComponent, "bits, HDR", decoded.isHDR,
              "headroom", decoded.cgImage.contentHeadroom, decoded.cgImage.colorSpace?.name ?? "?" as CFString)
        let methods: [ExtendMethod] = which == "both" ? [.match, .generate] : [ExtendMethod(rawValue: which) ?? .match]
        let name = url.deletingPathExtension().lastPathComponent
        if methods.contains(.generate) {
            var plain = EditState()
            plain.crop = CGRect(x: x, y: y, width: w, height: h)
            if let numbers = env["SAMPLE"]?.split(separator: " ").compactMap({ Double($0) }), numbers.count == 4 {
                plain.extendSample = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            }
            print("setting:", await ExtendRenderer.settingDescription(decoded, edits: plain) ?? "(none)")
        }
        for method in methods {
            var e = EditState()
            e.crop = CGRect(x: x, y: y, width: w, height: h)
            e.extendSeed = seed
            e.extendMethod = method == .generate ? .generate : nil
            // PROMPT=<words>: as if typed in the sheet. DRAFT=1: the first pass alone (what the crop tool
            // previews), written at its working size, without the second pass.
            if let typed = env["PROMPT"] { e.extendPrompt = typed }
            // SAMPLE="x y w h": the sample area (normalized, as `EditState.extendSample`).
            if let numbers = env["SAMPLE"]?.split(separator: " ").compactMap({ Double($0) }), numbers.count == 4 {
                e.extendSample = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            }
            let t0 = Date()
            if method == .generate, env["DRAFT"] == "1" {
                do {
                    let entry = try await ExtendRenderer.generatedCanvas(decoded, edits: e, crop: e.crop!)
                    let file = out.appendingPathComponent("\(name)-draft-\(seed)\(tag).png")
                    try ImageWriter.writeAsIs(entry.image, to: file, format: .png, quality: 1)
                    print(String(format: "draft: %d×%d in %.1f s → %@", entry.image.width, entry.image.height, Date().timeIntervalSince(t0), file.path))
                } catch {
                    print("draft: \(error.localizedDescription)")
                }
                continue
            }
            do {
                // CANVAS=<pixels>: the fill made at most this long (else the app's own size).
                let made = try await ExtendRenderer.makeFill(decoded, edits: e, maxCanvas: env["CANVAS"].flatMap { Double($0) }.map { CGFloat($0) } ?? ExtendRenderer.finalCanvas)
                e.extendFill = made.extendFill(try ExtendFillStore.save(made.fill, folded: made.headroom != nil))
                if env["FILL"] == "1" {
                    print("fill:", made.fill.width, made.fill.height, made.fill.bitsPerComponent, "bits", made.fill.colorSpace?.name ?? "?" as CFString)
                    try ImageWriter.writeAsIs(made.fill, to: out.appendingPathComponent("\(name)-\(method.rawValue)-\(seed)\(tag)-fill.png"), format: .png, quality: 1)
                }
                guard let full = EditRenderer.shared.renderSync(decoded, edits: e, maxDimension: nil)?.image else { throw ExtendError.failed }
                // PROBE="x,y,w,h;…" (normalized, top left, of the result): each area's mean color in linear
                // Display P3 (1 = white), and its brightest part.
                for area in (env["PROBE"] ?? "").split(separator: ";") {
                    let v = area.split(separator: ",").compactMap { Double($0) }
                    guard v.count == 4 else { continue }
                    let ci = CIImage(cgImage: full), ext = ci.extent
                    let rect = CGRect(x: v[0] * ext.width, y: (1 - v[1] - v[3]) * ext.height, width: v[2] * ext.width, height: v[3] * ext.height)
                    var mean = [Float](repeating: 0, count: 4), most = mean
                    let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                    for (filter, into) in [("CIAreaAverage", 0), ("CIAreaMaximum", 1)] {
                        let one = ci.applyingFilter(filter, parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
                        var px = [Float](repeating: 0, count: 4)
                        ImageDecoder.ciContext.render(one, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
                        if into == 0 { mean = px } else { most = px }
                    }
                    print(String(format: "probe %@: mean %.3f %.3f %.3f  most %.3f %.3f %.3f", String(area), mean[0], mean[1], mean[2], most[0], most[1], most[2]))
                }
                let file = out.appendingPathComponent("\(name)-\(method.rawValue)-\(seed)\(tag).png")
                try ImageWriter.write(full, to: file, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                print(String(format: "%@: %d×%d in %.1f s → %@", method.rawValue, full.width, full.height, Date().timeIntervalSince(t0), file.path))
            } catch {
                print("\(method.rawValue): \(error.localizedDescription)")
            }
        }
        try? FileManager.default.removeItem(at: AppStorageLocation.support)
        exit(0)
    }
}
#endif
