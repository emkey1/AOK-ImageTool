#if DEBUG
import AppKit
import os
import AVFoundation
import Vision
import CoreImage
import ImageIO
import Photos
import Security
import UniformTypeIdentifiers

/// Headless pipeline checks: `AOK-ImageTool -selfTest <folder>`. Debug builds only.
enum SelfTest {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-selfTest") }

    private static var failures = 0

    private static func check(_ ok: Bool, _ message: String) {
        print(ok ? "  ✓ \(message)" : "  ✗ \(message)")
        if !ok { failures += 1 }
    }

    /// For looking at a result afterwards (in the output folder).
    private static func writeJPEG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    /// Remove Objects: a dark figure walking behind a white sign, clicked (its outline grown as a click grows it,
    /// and missing a strip of its blurred edge, as Vision's masks do) and removed. The sign isn't painted over (it
    /// was, up to 1.12.2: the grown outline took its edge and corner), the figure is all gone, strip included, though
    /// a post beyond it is the strip's gray.
    private static func removeBehindSignChecks(methods: [RemovalMethod], out: URL) async {
        let w = 400, h = 300, grow: CGFloat = 20
        // (Top-down pixels.) The figure, and its other leg below the sign; the sign in front of it; the strip of
        // the figure's edge the mask misses, blurred to gray.
        let figure = (x0: 180, x1: 260, y0: 40, y1: 290), sign = (x0: 60, x1: 200, y0: 80, y1: 220), missed = 10
        let leg = (x0: 130, x1: 168)
        func inFigure(_ x: Int, _ y: Int) -> Bool {
            (x >= figure.x0 && x < figure.x1 && y >= figure.y0 && y < figure.y1) || (x >= leg.x0 && x < leg.x1 && y >= sign.y1 && y < figure.y1)
        }
        func inSign(_ x: Int, _ y: Int) -> Bool { x >= sign.x0 && x < sign.x1 && y >= sign.y0 && y < sign.y1 }
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                // Pavement: gray-green, with a little texture.
                let n = Int((UInt32(truncatingIfNeeded: x &* 73856093) ^ UInt32(truncatingIfNeeded: y &* 19349663)) % 13) - 6
                var c = (110 + n, 122 + n, 100 + n)
                if inFigure(x, y) { c = x < figure.x1 - missed ? (22, 22, 28) : (50, 52, 48) }
                // A post beside the figure, near the gray of its blurred edge.
                if x >= 274 && x < 284 && y >= 20 { c = (60, 62, 58) }
                if inSign(x, y) {
                    // White, shaded toward the bottom (so its corner between the legs matches nothing beyond what's
                    // grown round them), a blue stripe, a line of dark "text", a mark.
                    let shade = max(0, y - 160)
                    c = (236 - shade, 238 - shade, 240 - shade)
                    if y >= 180 && y < 196 { c = (20, 110, 180) }
                    // A mark in the corner between the legs, all of it nearer them than the grow.
                    if x >= 180 && x < 192 && y >= 204 && y < 214 { c = (20, 60, 120) }
                    if y >= 110 && y < 118 && (x / 5) % 3 != 0 && x < sign.x1 - 12 { c = (30, 30, 34) }
                }
                px[i] = UInt8(c.0); px[i + 1] = UInt8(c.1); px[i + 2] = UInt8(c.2)
            }
        }
        do {
            guard let provider = CGDataProvider(data: Data(px) as CFData),
                  let made = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw RemovalError.failed }
            let scene = DecodedImage(url: out.appendingPathComponent("behind-sign.png"), cgImage: made, isHDR: false, isAnimated: false, pageCount: 1,
                                     pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
            writeJPEG(made, to: out.appendingPathComponent("behind-sign.jpg"))
            // The figure as seen (less what the sign hides), less its missed strip; Core Image's y is up.
            let all = CGRect(x: 0, y: 0, width: w, height: h)
            func ci(_ x0: Int, _ x1: Int, _ y0: Int, _ y1: Int) -> CGRect { CGRect(x: x0, y: h - y1, width: x1 - x0, height: y1 - y0) }
            let seen = [ci(figure.x0, figure.x1 - missed, figure.y0, sign.y0), ci(sign.x1, figure.x1 - missed, sign.y0, sign.y1),
                        ci(figure.x0, figure.x1 - missed, sign.y1, figure.y1), ci(leg.x0, leg.x1, sign.y1, figure.y1)]
            let mask = seen.reduce(CIImage(color: .black).cropped(to: all)) { CIImage(color: .white).cropped(to: $1).composited(over: $0) }
            for method in methods {
                func removed(keepAround: Bool, inFront: CIImage? = nil) async throws -> [UInt8] {
                    let removal = try await ObjectRemover.remove(scene, after: [], mask: mask, grow: grow, method: method, seed: 7, keepAround: keepAround,
                                                                 inFront: inFront)
                    var e = EditState()
                    e.removals = [removal]
                    guard let after = EditRenderer.shared.renderSync(scene, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
                    if keepAround { writeJPEG(after, to: out.appendingPathComponent("behind-sign-\(method.rawValue)\(inFront == nil ? "" : "-found").jpg")) }
                    var result = [UInt8](repeating: 0, count: w * h * 4)
                    let ctx = CGContext(data: &result, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(after, in: all)
                    return result
                }
                /// The most any of the sign's pixels changed, short of the few beside the figure (always filled) and its
                /// corner between the legs (nothing beyond what's grown round them is near enough to match it); `whole`:
                /// all of it but its outermost 2 pixels; `corner`: its mark in that corner.
                func signChange(_ result: [UInt8], whole: Bool = false, corner: Bool = false) -> Int {
                    var worst = 0
                    func counted(_ x: Int, _ y: Int) -> Bool {
                        if corner { return x >= 180 && x < 192 && y >= 204 && y < 214 }
                        if whole { return x >= sign.x0 + 2 && x < sign.x1 - 2 && y >= sign.y0 + 2 && y < sign.y1 - 2 }
                        return x < sign.x1 - 6 && y < sign.y1 - 6 && !(x >= figure.x0 - 6 && y < sign.y0 + 6) && !(x >= 170 && y >= 198)
                    }
                    for y in sign.y0..<sign.y1 {
                        for x in sign.x0..<sign.x1 where counted(x, y) {
                            let i = (y * w + x) * 4
                            for k in 0..<3 { worst = max(worst, abs(Int(result[i + k]) - Int(px[i + k]))) }
                        }
                    }
                    return worst
                }
                /// The share of the figure (where it isn't behind the sign) still there: of its black (Match copies a few
                /// of the sign's dark letters in), or of the edge its mask missed, left as it was.
                func left(_ result: [UInt8], edge: Bool) -> Double {
                    var still = 0, count = 0
                    for y in figure.y0..<figure.y1 {
                        for x in figure.x0..<figure.x1 where !inSign(x, y) && (x >= figure.x1 - missed) == edge {
                            let i = (y * w + x) * 4
                            let near = edge ? 3 : 10
                            count += 1
                            if (0..<3).allSatisfy({ abs(Int(result[i + $0]) - Int(px[i + $0])) <= near }) { still += 1 }
                        }
                    }
                    return Double(still) / Double(max(count, 1))
                }
                let kept = try await removed(keepAround: true), before = try await removed(keepAround: false)
                let changed = signChange(kept), changedBefore = signChange(before)
                let body = left(kept, edge: false), edge = left(kept, edge: true)
                check(changed <= 3 && changedBefore > 40 && body < 0.02 && edge < 0.02,
                      String(format: "\(method.title): removing a figure from behind a sign leaves the sign as it was (changed by up to %d; all that's grown filled: %d) and takes all of the figure (%.1f%% left; %.1f%% of the edge its mask missed)",
                             changed, changedBefore, body * 100, edge * 100))
                // With the sign found as an object in front (as a click does on macOS 27), all of it is left exactly as
                // it was, its corner between the legs too.
                if #available(macOS 27, *) {
                    let front = await ObjectRemover.objectsInFront(of: mask, in: made, ring: grow)
                    let found = try await removed(keepAround: true, inFront: front)
                    let changedFound = signChange(found, whole: true), cornerBefore = signChange(kept, corner: true)
                    let bodyFound = left(found, edge: false), edgeFound = left(found, edge: true)
                    check(front != nil && changedFound <= 1 && cornerBefore > 40 && bodyFound < 0.02 && edgeFound < 0.02,
                          String(format: "\(method.title): with the sign found in front of the figure, removing the figure leaves all of the sign as it was (%@; changed by up to %d; its corner between the legs, kept only by color: %d) and takes all of the figure (%.1f%% left; %.1f%% of its edge)",
                                 front == nil ? "not found" : "found", changedFound, cornerBefore, bodyFound * 100, edgeFound * 100))
                }
            }
        } catch {
            check(false, "removing a figure from behind a sign: \(error.localizedDescription)")
        }
    }

    /// Remove Objects: a long railing taken out from behind someone (the user's report, 2026-12-27: it took her arm),
    /// by a click and by the brush. Made pictures, so what should be there is known.
    @available(macOS 27, *)
    private static func railingChecks(out: URL) async {
        guard RemovalModel.isInstalled else { return print("  • removal model not installed; skipping the railing") }
        let w = 2400, h = 1800, rail = (y0: 1000, y1: 1040), body = (x0: 1000, x1: 1280, y0: 700, y1: 1650), bag = (x0: 1230, x1: 1420, y0: 930, y1: 1260)
        let cx = 1140, cy = 590, radius = 105
        func inBag(_ x: Int, _ y: Int) -> Bool { x >= bag.x0 && x < bag.x1 && y >= bag.y0 && y < bag.y1 }
        func inThem(_ x: Int, _ y: Int) -> Bool {
            (x >= body.x0 && x < body.x1 && y >= body.y0 && y < body.y1) || inBag(x, y) || (x - cx) * (x - cx) + (y - cy) * (y - cy) < radius * radius
        }
        func inRail(_ x: Int, _ y: Int) -> Bool { y >= rail.y0 && y < rail.y1 }
        /// The picture; `inFront`: with the railing in front of them.
        func scene(inFront: Bool) -> (DecodedImage, [UInt8])? {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    // Gravel, in stones of 3 pixels.
                    let n = Int((UInt32(truncatingIfNeeded: (x / 3) &* 73856093) ^ UInt32(truncatingIfNeeded: (y / 3) &* 19349663)) % 61) - 30
                    var c = (168 + n, 126 + n, 112 + n)
                    if inThem(x, y) {
                        c = y < body.y0 ? (222, 178, 150) : y < 1150 ? (112, 58, 40) : (120, 160, 205)
                        if inBag(x, y) {
                            c = (238, 236, 228)
                            // Lettering the railing's color, right up to it.
                            if y >= 995 && y < 1045 && x >= bag.x0 + 20 && x < bag.x1 - 4 && (x / 12) % 2 == 0 { c = (26, 26, 32) }
                        }
                    }
                    if inRail(x, y), inFront || !inThem(x, y) { c = (30, 30, 38) }
                    px[i] = UInt8(c.0); px[i + 1] = UInt8(c.1); px[i + 2] = UInt8(c.2)
                }
            }
            guard let provider = CGDataProvider(data: Data(px) as CFData),
                  let made = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
            return (DecodedImage(url: out.appendingPathComponent("railing.png"), cgImage: made, isHDR: false, isAnimated: false, pageCount: 1,
                                 pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false), px)
        }
        func mask(_ inside: (Int, Int) -> Double) -> CIImage? {
            var bytes = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w { bytes[y * w + x] = UInt8(255 * inside(x, y)) } }
            return ObjectRemover.maskImage(bytes, width: w, height: h)
        }
        func removed(_ picture: DecodedImage, _ name: String, _ mark: CIImage, grow: CGFloat, keepAround: Bool, inFront: CIImage?) async throws -> [UInt8] {
            var e = EditState()
            e.removals = [try await ObjectRemover.remove(picture, after: [], mask: mark, grow: grow, method: .erase, seed: 7, keepAround: keepAround, inFront: inFront)]
            guard let after = EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
            writeJPEG(after, to: out.appendingPathComponent("railing-\(name).jpg"))
            var result = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &result, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(after, in: CGRect(x: 0, y: 0, width: w, height: h))
            return result
        }
        /// The share of them (short of their outermost 3 pixels) that changed by more than 6.
        func changed(_ result: [UInt8], _ px: [UInt8]) -> Double {
            var count = 0, all = 0
            for y in stride(from: rail.y0 - 150, to: rail.y1 + 150, by: 1) {
                for x in body.x0..<bag.x1 where inThem(x, y) && inThem(x - 3, y) && inThem(x + 3, y) && inThem(x, y - 3) && inThem(x, y + 3) {
                    let i = (y * w + x) * 4
                    all += 1
                    if (0..<3).contains(where: { abs(Int(result[i + $0]) - Int(px[i + $0])) > 6 }) { count += 1 }
                }
            }
            return Double(count) / Double(max(all, 1))
        }
        /// (`them` is as rough as Vision's masks of people are: it stops short of the bag's edge.)
        /// The share of the railing in `xs` that's still dark, away from them.
        func dark(_ result: [UInt8], _ xs: Range<Int>, them: Bool = false) -> Double {
            var count = 0, all = 0
            for y in rail.y0..<rail.y1 { for x in xs where them || !inThem(x, y) {
                all += 1
                if result[(y * w + x) * 4] < 70 { count += 1 }
            } }
            return Double(count) / Double(max(all, 1))
        }
        /// How rough the ground is, pixel to pixel, in rows `ys` right of them.
        func rough(_ result: [UInt8], _ ys: Range<Int>) -> Double {
            var sum = 0, all = 0
            for y in ys { for x in 1550..<2300 {
                let i = (y * w + x) * 4
                sum += abs(Int(result[i]) - Int(result[i + 4]))
                all += 1
            } }
            return Double(sum) / Double(all)
        }
        do {
            guard let (behind, px) = scene(inFront: false), let (before, over) = scene(inFront: true),
                  let railing = mask({ inRail($0, $1) && !inThem($0, $1) ? 1 : 0 }), let them = mask({ inThem($0, $1) && $0 < bag.x1 - 40 ? 1 : 0 }) else { throw RemovalError.failed }
            let shown = CGSize(width: w, height: h), bounds = CGRect(x: 0, y: h - rail.y1, width: w, height: rail.y1 - rail.y0)
            let grow = ObjectRemover.objectGrow(of: railing, bounds: bounds, shown: shown, pixelSize: shown)
            let square = CGRect(x: 600, y: 600, width: 600, height: 600)
            let thickGrow = ObjectRemover.objectGrow(of: CIImage(color: .white).cropped(to: square).composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: shown))),
                                                     bounds: square, shown: shown, pixelSize: shown)
            check(grow < 14 && abs(thickGrow - 19.2) < 0.5,
                  String(format: "a railing 40 pixels thick and 2,400 long is grown by its thickness (%.1f pixels), a square thing by its size (%.1f)", grow, thickGrow))
            let found = await ObjectRemover.hidingParts(of: railing, in: behind.cgImage, ring: grow, people: [them])
            let click = try await removed(behind, "click", railing, grow: grow, keepAround: true, inFront: found)
            // (By what's found alone: grown as far as it was, without what's put back for its color.)
            let held = try await removed(behind, "held", railing, grow: 55, keepAround: false, inFront: found)
            let bare = try await removed(behind, "bare", railing, grow: 55, keepAround: false, inFront: nil)
            let left = dark(click, 0..<w)
            check(found != nil && changed(click, px) < 0.001 && changed(held, px) < 0.001 && changed(bare, px) > 0.005 && left < 0.01,
                  String(format: "Erase takes a railing from behind someone without touching them or the lettering on their bag (%.2f%% of them changed; not looked for: %.2f%%; %.1f%% of it left)",
                         max(changed(click, px), changed(held, px)) * 100, changed(bare, px) * 100, left * 100))
            let filled = rough(click, rail.y0..<rail.y1), around = rough(px, 1200..<1240)
            check(filled > 0.8 * around, String(format: "the ground where it was keeps its grain (%.1f a pixel; the ground around, %.1f)", filled, around))
            // Clicked where it's in front of them, nothing's found in front of it.
            if let whole = mask({ inRail($0, $1) ? 1 : 0 }) {
                let none = await ObjectRemover.hidingParts(of: whole, in: before.cgImage, ring: grow, people: [them])
                check(none == nil, "someone behind a clicked railing isn't taken for being in front of it")
            }
            // The brush: along the railing and over their edge, then along one that's in front of them.
            func stroke(_ x0: Int, _ x1: Int) -> CIImage? { mask { $1 >= rail.y0 - 25 && $1 < rail.y1 + 25 && $0 >= x0 && $0 < x1 ? 1 : 0 } }
            guard let up = stroke(1330, w), let across = stroke(0, w) else { throw RemovalError.failed }
            let beside = await ObjectRemover.besidePeople(up, in: behind.cgImage, ring: 7, people: [them])
            let brushed = try await removed(behind, "brush", beside?.mask ?? up, grow: 7, keepAround: false, inFront: beside?.people)
            check(beside != nil && changed(brushed, px) < 0.002 && dark(brushed, 1430..<2380) < 0.01,
                  String(format: "painting along the railing and a little over someone's bag takes the railing and leaves them (%.2f%% changed; %.1f%% of it left)",
                         changed(brushed, px) * 100, dark(brushed, 1430..<2380) * 100))
            // (Try Again fills the same stroke with the Fill chosen now.)
            if let beside {
                let whole = ObjectRemover.filled(by: .generate, mask: beside.mask, inFront: beside.people, painted: up)
                let around = [RemovalMethod.erase, .match].map { ObjectRemover.filled(by: $0, mask: beside.mask, inFront: beside.people, painted: up) }
                check(whole.mask === up && whole.inFront == nil && around.allSatisfy { $0.mask === beside.mask && $0.inFront === beside.people },
                      "Generate fills all of a stroke that runs over someone; Erase and Match Photo leave them out of the same stroke")
            }
            let hides = await ObjectRemover.besidePeople(across, in: before.cgImage, ring: 7, people: [them])
            let gone = try await removed(before, "over", hides?.mask ?? across, grow: 7, keepAround: false, inFront: hides?.people)
            check(dark(over, 1010..<1220, them: true) == 1 && dark(gone, 1010..<1220, them: true) < 0.05,
                  String(format: "painted, a railing in front of someone goes all the way across (%.1f%% of it left on them)", dark(gone, 1010..<1220, them: true) * 100))
            let circled = mask { x, y in x >= 100 && x < 2300 && y >= 100 && y < 1750 ? 1 : 0 }
            if let circled {
                let kept = await ObjectRemover.besidePeople(circled, in: behind.cgImage, ring: 7, people: [them])
                check(kept == nil, "someone inside what's circled isn't left out of it")
            }
            // What Vision is little more than half sure of: a thick part goes, a thin line round something stays.
            let half = 0.38
            guard let unsure = mask({ x, y in inRail(x, y) && x >= 1500 ? (x < 1900 ? 1 : half) : (y >= 1300 && y < 1310 && x >= 1500 && x < 1900 ? half : 0) }) else { throw RemovalError.failed }
            let part = try await removed(behind, "unsure", unsure, grow: grow, keepAround: true, inFront: nil)
            func same(_ y: Int) -> Bool { (1550..<1850).allSatisfy { abs(Int(part[(y * w + $0) * 4]) - Int(px[(y * w + $0) * 4])) <= 2 } }
            check(dark(part, 1920..<2380) < 0.01 && same(1305),
                  String(format: "a part Vision is only half sure of goes with the rest where it's thick (%.1f%% left), not where it's a thin line (%@)", dark(part, 1920..<2380) * 100, same(1305) ? "kept" : "taken"))
        } catch {
            check(false, "removing a railing from behind someone: \(error.localizedDescription)")
        }
    }

    /// Remove Objects on an HDR photo (one with a gain map, as a phone makes it): a dark post in front of gravel and of
    /// a sky brighter than white. The gravel put in its place has the gravel's color and no more colored grain than it
    /// (made of the photo's own PQ values, it came out paler and full of pink specks: the user's report, 2026-12-27), and
    /// the sky is as bright there as beside it, in the photo opened as HDR and as an ordinary one.
    private static func hdrRemovalChecks(out: URL) async {
        guard RemovalModel.isInstalled else { return print("  • removal model not installed; skipping removing from an HDR photo") }
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3), let wide = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return check(false, "make Display P3 color spaces") }
        let w = 1600, h = 1200, horizon = 500, post = 770..<830
        func light(_ v: Int) -> Float { let c = Float(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        var px = [Float](repeating: 1, count: w * h * 4), mark = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let n = Int((UInt32(truncatingIfNeeded: (x / 3) &* 73856093) ^ UInt32(truncatingIfNeeded: (y / 3) &* 19349663)) % 61) - 30
                // (The sky from twice to three times white, side to side.)
                var c = y < horizon ? [2, 2.1, 2.2].map { Float($0) * (1 + 0.4 * Float(x) / Float(w)) } : [light(178 + n), light(134 + n), light(118 + n)]
                if post.contains(x) { c = [0.01, 0.01, 0.012]; mark[i] = 255 }
                for k in 0..<3 { px[i * 4 + k] = c[k] }
            }
        }
        // (Rows top-down, as Core Image takes a bitmap.)
        let scene = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: wide)
        // (Its highlights rolled off under white in the ordinary picture, as a phone's are. Cut off at white, a patch too
        // bright for it would look right.)
        let plain = HighlightFold(headroom: 3.2).folded(scene).applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
        let url = out.appendingPathComponent("hdr-post.heic")
        guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: plain, to: url, format: .RGBA8, colorSpace: p3, options: [.hdrImage: scene])) != nil,
              let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true), photo.isHDR, photo.cgImage.width == w,
              let ordinary = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false), let mask = ObjectRemover.maskImage(mark, width: w, height: h) else {
            return print("  • an HDR photo with a gain map couldn't be made or isn't decoded as HDR here: removing from one not checked")
        }
        func floats(_ picture: DecodedImage, _ e: EditState) -> [Float] {
            var p = [Float](repeating: 0, count: w * h * 4)
            guard let image = EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image else { return p }
            ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: wide)
            return p
        }
        /// The average color over an area, and how far pixels' colors stray from gray grain (red and blue against green,
        /// as parts of the average).
        func look(_ p: [Float], _ xs: Range<Int>, _ ys: Range<Int>) -> (color: [Double], specks: Double) {
            var sum = [0.0, 0.0, 0.0], count = 0.0
            for y in ys { for x in xs { for k in 0..<3 { sum[k] += Double(p[(y * w + x) * 4 + k]) }; count += 1 } }
            let mean = sum.map { max($0 / count, 1e-6) }
            var stray = 0.0
            for y in ys { for x in xs {
                let c = (0..<3).map { Double(p[(y * w + x) * 4 + $0]) / mean[$0] }
                stray += pow(c[0] - c[1], 2) + pow(c[2] - c[1], 2)
            } }
            return (mean, sqrt(stray / count))
        }
        func apart(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 / $1 - 1) }.max()! }
        do {
            var e = EditState()
            let removal = try await ObjectRemover.remove(photo, after: [], mask: mask, grow: 8, method: .erase, seed: 7)
            e.removals = [removal]
            let was = floats(photo, EditState()), after = floats(photo, e), low = floats(ordinary, e)
            let hole = (post.lowerBound + 8)..<(post.upperBound - 8), beside = [600..<740, 860..<1000], ground = 620..<1150, sky = 60..<420
            func around(_ p: [Float], _ ys: Range<Int>) -> (color: [Double], specks: Double) {
                let a = look(p, beside[0], ys), b = look(p, beside[1], ys)
                return (zip(a.color, b.color).map { ($0 + $1) / 2 }, (a.specks + b.specks) / 2)
            }
            let gravel = look(after, hole, ground), real = around(was, ground), bright = look(after, hole, sky), above = around(was, sky)
            check(apart(gravel.color, real.color) < 0.1 && gravel.specks < 1.6 * real.specks,
                  String(format: "Erase on an HDR photo: gravel comes back in its own color (%.1f%% off) with no colored specks (%.3f; the gravel's own %.3f)",
                         apart(gravel.color, real.color) * 100, gravel.specks, real.specks))
            check(removal.headroom != nil && above.color[1] > 1.8 && apart(bright.color, above.color) < 0.12,
                  String(format: "and a sky %.2f times white is as bright where the post was (%.1f%% off)", above.color[1], apart(bright.color, above.color) * 100))
            let shown = look(low, hole, sky), next = around(low, sky)
            check(apart(shown.color, next.color) < 0.05, String(format: "in the same photo opened as an ordinary one, the patch fits too (sky %.1f%% off)", apart(shown.color, next.color) * 100))
        } catch {
            check(false, "removing from an HDR photo: \(error.localizedDescription)")
        }
    }

    /// Remove Objects: the boat taken off the lake by each fill; a patch changes only what it covers.
    /// (`AOK_SELFTEST_ONLY=remove` runs just these.)
    private static func removeObjectsChecks(_ boat: DecodedImage, out: URL) async {
        func rgbaPixels(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        let size = boat.pixelSize
        let frame = CGRect(origin: .zero, size: size)
        // The boat and its reflection (Core Image coordinates, y up).
        let marked = CGRect(x: size.width * 0.49, y: size.height * 0.25, width: size.width * 0.38, height: size.height * 0.19).integral
        let mask = CIImage(color: .white).cropped(to: marked).composited(over: CIImage(color: .black).cropped(to: frame))
        func render(_ e: EditState) -> CGImage? { EditRenderer.shared.renderSync(boat, edits: e, maxDimension: nil)?.image }
        /// Of the marked area: the share of blue pixels (the boat; the water around it is the sunset's orange).
        func whiteness(_ image: CGImage) -> Double {
            let area = CGRect(x: marked.minX, y: size.height - marked.maxY, width: marked.width, height: marked.height)
            guard let part = image.cropping(to: area) else { return 1 }
            let px = rgbaPixels(part)
            let n = px.count / 4
            let white = (0..<n).filter { i in
                let r = Int(px[i * 4]), g = Int(px[i * 4 + 1]), b = Int(px[i * 4 + 2])
                _ = g
                return b > r + 30
            }.count
            return Double(white) / Double(max(n, 1))
        }
        func corner(_ image: CGImage) -> [UInt8] { image.cropping(to: CGRect(x: 0, y: 0, width: 96, height: 96)).map(rgbaPixels) ?? [] }
        func percent(_ v: Double) -> String { String(format: "%.1f%%", v * 100) }
        if let plain = render(.identity) {
            let before = whiteness(plain)
            check(before > 0.04, "the marked area holds the boat (\(percent(before)) of it blue)")
            var methods: [RemovalMethod] = [.match]
            if RemovalModel.isInstalled { methods.insert(.erase, at: 0) } else { print("  • removal model not installed; skipping Erase") }
            for method in methods {
                let started = Date()
                do {
                    let removal = try await ObjectRemover.remove(boat, after: [], mask: mask, grow: 6, method: method, seed: 7)
                    let seconds = Date().timeIntervalSince(started)
                    var e = EditState()
                    e.removals = [removal]
                    guard let removed = render(e) else { throw RemovalError.failed }
                    let after = whiteness(removed)
                    writeJPEG(removed, to: out.appendingPathComponent("removed-\(method.rawValue).jpg"))
                    let patch = EditRenderer.pixelRect(removal.rect, in: frame)
                    check(after < 0.01 && corner(removed) == corner(plain) && patch.contains(marked) && e.referencedFilesExist,
                          "\(method.title) removes the boat (blue \(percent(before)) → \(percent(after))) in \(String(format: "%.1f", seconds)) s; the rest is untouched")
                    // A soft mark (a selected object's mask is soft) removes as completely as a hard one. The fill used
                    // to be blended by the mark itself, so 30–50% of a selected person showed through as a ghost. (85%
                    // gray: Core Image makes it about 69%, still filled, as anything over half is.)
                    let softMask = CIImage(color: CIColor(red: 0.85, green: 0.85, blue: 0.85)).cropped(to: marked)
                        .composited(over: CIImage(color: .black).cropped(to: frame))
                    var softly = EditState()
                    softly.removals = [try await ObjectRemover.remove(boat, after: [], mask: softMask, grow: 6, method: method, seed: 7)]
                    let area = CGRect(x: marked.minX, y: size.height - marked.maxY, width: marked.width, height: marked.height)
                    let soft = render(softly)?.cropping(to: area).map(rgbaPixels) ?? [], hard = removed.cropping(to: area).map(rgbaPixels) ?? []
                    let worst = soft.count == hard.count ? zip(soft, hard).map { abs(Int($0) - Int($1)) }.max() ?? 255 : 255
                    check(!soft.isEmpty && worst <= 3, "\(method.title) removes a softly marked object as completely as a hard mark (largest difference \(worst))")
                    if method == .match {
                        // A second removal builds on the first; undoing (dropping it) leaves the first.
                        let top = CGRect(x: size.width * 0.1, y: size.height * 0.8, width: size.width * 0.1, height: size.height * 0.08).integral
                        let second = try await ObjectRemover.remove(boat, after: [removal], mask: CIImage(color: .white).cropped(to: top)
                            .composited(over: CIImage(color: .black).cropped(to: frame)), grow: 4, method: .match, seed: 2)
                        var both = e
                        both.removals = [removal, second]
                        let data = try JSONEncoder().encode(both)
                        check(try JSONDecoder().decode(EditState.self, from: data) == both && render(both).map(whiteness) ?? 1 < 0.01,
                              "removals stack up, and are kept with the edits")
                        var gone = both
                        gone.removals?[1].path = out.appendingPathComponent("missing.png").path
                        check(!gone.referencedFilesExist, "edits whose patch is gone are noticed (a photo edited on another Mac)")
                    }
                } catch {
                    check(false, "\(method.title) removes the boat: \(error.localizedDescription)")
                }
            }
            await removeBehindSignChecks(methods: methods, out: out)
            if #available(macOS 27, *) { await railingChecks(out: out) }
            await hdrRemovalChecks(out: out)
            // Generate replaces: it needs to be told with what.
            do {
                _ = try await ObjectRemover.remove(boat, after: [], mask: mask, grow: 6, method: .generate, seed: 7, prompt: " ")
                check(false, "Generate without a description is refused")
            } catch RemovalError.noDescription {
                check(true, "Generate without a description is refused")
            } catch {
                check(false, "Generate without a description is refused (\(error.localizedDescription))")
            }
            if GenerativeModel.isInstalled {
                let started = Date()
                do {
                    let removal = try await ObjectRemover.remove(boat, after: [], mask: mask, grow: 6, method: .generate, seed: 7,
                                                                 prompt: "a small red wooden rowing boat")
                    var e = EditState()
                    e.removals = [removal]
                    guard let made = render(e) else { throw RemovalError.failed }
                    writeJPEG(made, to: out.appendingPathComponent("removed-generate.jpg"))
                    /// Mean difference from the original over the marked area.
                    func change(_ a: CGImage, _ b: CGImage) -> Double {
                        let area = CGRect(x: marked.minX, y: size.height - marked.maxY, width: marked.width, height: marked.height)
                        guard let pa = a.cropping(to: area).map(rgbaPixels), let pb = b.cropping(to: area).map(rgbaPixels) else { return 0 }
                        return Double(zip(pa, pb).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(max(pa.count, 1))
                    }
                    let changed = change(made, plain)
                    check(changed > 8 && corner(made) == corner(plain),
                          String(format: "Generate paints something new there (changed by %.0f) in %.0f s; the rest is untouched", changed, Date().timeIntervalSince(started)))
                } catch {
                    check(false, "Generate paints a description: \(error.localizedDescription)")
                }
            } else {
                print("  • generative model not installed; skipping Generate")
            }
        }
        // A mark drawn over the picture as it's shown (turned, flipped, straightened, cropped, document-corrected,
        // extended) lands where it was drawn on the image itself; so does a point.
        if let maskImage = ImageDecoder.ciContext.createCGImage(mask, from: frame) {
            let maskDecoded = DecodedImage(url: out.appendingPathComponent("mask.png"), cgImage: maskImage, isHDR: false, isAnimated: false,
                                           pageCount: 1, pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
            var cases: [(String, EditState)] = []
            for (turns, flip) in [(1, true), (2, false), (3, false), (0, true)] {
                var turned = EditState()
                turned.quarterTurns = turns
                turned.flipHorizontal = flip
                cases.append(("turned \(turns)\(flip ? " and flipped" : "")", turned))
            }
            var straightened = EditState()
            straightened.straighten = 4
            var cropped = EditState()
            cropped.crop = CGRect(x: 0.3, y: 0.3, width: 0.65, height: 0.6)
            var document = EditState()
            document.perspective = Quad(topLeft: CGPoint(x: 0.05, y: 0.95), topRight: CGPoint(x: 0.96, y: 0.9),
                                        bottomRight: CGPoint(x: 0.98, y: 0.04), bottomLeft: CGPoint(x: 0.02, y: 0.08))
            var extended = EditState()
            extended.crop = CGRect(x: -0.2, y: 0, width: 1.4, height: 1)
            var everything = document
            everything.quarterTurns = 1
            everything.flipVertical = true
            everything.straighten = -3
            everything.crop = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)   // (keeping all of the mark in view)
            cases += [("straightened", straightened), ("cropped", cropped), ("document-corrected", document), ("extended", extended),
                      ("all of them", everything)]
            var wrong: [String] = []
            for (name, e) in cases {
                let shown = EditRenderer.shared.makeImage(maskDecoded, edits: e, maxDimension: 1024, stage: .full)
                let back = ObjectRemover.sourceMask(shown, shownWith: e, size: size)
                let tolerance = size.width * 0.012
                guard let b = VisionServices.maskBounds(back, imageSize: size),
                      abs(b.minX - marked.minX) <= tolerance, abs(b.maxX - marked.maxX) <= tolerance,
                      abs(b.minY - marked.minY) <= tolerance, abs(b.maxY - marked.maxY) <= tolerance else {
                    wrong.append("\(name) (mark at \(VisionServices.maskBounds(back, imageSize: size).map { "\($0.integral)" } ?? "nothing"), not \(marked))")
                    continue
                }
                // The middle of the mark as shown (a document correction bends a rectangle a little, so it's near).
                guard let m = VisionServices.maskBounds(shown, imageSize: shown.extent.size) else { wrong.append("\(name) (shown)"); continue }
                let q = ObjectRemover.sourcePoint(CGPoint(x: m.midX, y: m.midY), shownWith: e, shown: shown.extent.size, size: size)
                if hypot(q.x - marked.midX, q.y - marked.midY) > size.width * 0.02 { wrong.append("\(name) (point)") }
            }
            check(wrong.isEmpty, "marks and points on the picture as shown map back onto the image" + (wrong.isEmpty ? "" : ": not \(wrong.joined(separator: ", "))"))
        }
        // Done: a copy stacked on the original, or (copies off) an edit.
        let fm = FileManager.default
        let folder = out.appendingPathComponent("retouch")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Boat.heic")
        try? fm.copyItem(at: boat.url, to: file)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: file)
        for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
        if let d = model.decoded, let removal = try? await ObjectRemover.remove(d, after: [], mask: mask, grow: 6, method: .match, seed: 7) {
            model.finishRemovingObjects([removal], url: file.standardizedFileURL, decoded: d)
            let copy = folder.appendingPathComponent("Boat (Retouched).heic")
            for _ in 0..<300 where !fm.fileExists(atPath: copy.path) || model.items.count < 1 { try? await Task.sleep(for: .milliseconds(100)) }
            check(fm.fileExists(atPath: copy.path) && ImageStacks.source(of: copy) == "Boat.heic" && model.edits[file.standardizedFileURL] == nil,
                  "Done saves “Boat (Retouched)”, stacked on the original, which stays as it was")
            Prefs.setBool(false, CopyOperation.removeObjects.key)
            model.select(file.standardizedFileURL)
            for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            model.finishRemovingObjects([removal], url: file.standardizedFileURL, decoded: d)
            check(model.edits[file.standardizedFileURL]?.removals == [removal], "with copies off, the removal is an edit of the image")
        } else {
            check(false, "a removal for Done")
        }
    }

    /// Change Objects: instructions read as a color or a description; a click selects what's that color; a color
    /// is changed keeping its shading, partly with less strength; Done saves “(Changed)”.
    /// (`AOK_SELFTEST_ONLY=change` runs just these.)
    private static func changeObjectsChecks(_ boat: DecodedImage, out: URL) async {
        func rgbaPixels(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        // Reading instructions (without Apple Intelligence).
        let blue = ChangeRequest.colors["blue"]!, green = ChangeRequest.colors["green"]!
        func brightness(_ c: ChangeRequest.Color?) -> Int { c.map { Int($0.red) + Int($0.green) + Int($0.blue) } ?? -1 }
        let colorCases: [(String, ChangeRequest.Color?)] = [
            ("Change his shirt to be blue", blue), ("Make her dress red.", ChangeRequest.colors["red"]), ("navy blue", ChangeRequest.colors["navy blue"]),
            ("change the car to light blue please", ChangeRequest.colors["light blue"]), ("Make her leather jacket black", ChangeRequest.colors["black"]),
        ]
        let colorsRead = colorCases.filter { ChangeRequest.parse($0.0).color != $0.1 }.map(\.0)
        check(colorsRead.isEmpty, "instructions that end on a color are read as that color\(colorsRead.isEmpty ? "" : ": not \(colorsRead)")")
        let describedCases = ["Change his shirt to a red plaid shirt", "make it a blue jacket", "Change it to plaid red", "make her dress red with white dots"]
        let described = describedCases.filter { ChangeRequest.parse($0).color != nil }
        check(described.isEmpty && ChangeRequest.parse(describedCases[0]).description == "a red plaid shirt",
              "anything more than a color is a description for the generative model\(described.isEmpty ? "" : ": not \(described)")")
        let dark = ChangeRequest.parse("make it dark green").color, light = ChangeRequest.parse("pale green").color
        check(brightness(dark) < brightness(green) && brightness(light) > brightness(green), "dark and pale shades")
        let plaid = ChangeRequest.parse("make it a red plaid flannel shirt")
        check(plaid.color == nil && plaid.tint == ChangeRequest.colors["red"] && ChangeRequest.parse("a navy blue blazer").tint == ChangeRequest.colors["navy blue"],
              "a description that names a color starts from it (“\(plaid.description)”)")

        // Selecting by color: of what's marked, what's the color clicked, its shading too.
        let pickSize = CGSize(width: 400, height: 200)
        let left = CGRect(x: 0, y: 0, width: 200, height: 200), all = CGRect(origin: .zero, size: pickSize)
        let shadedRed = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0, y: 200),
            "inputColor0": CIColor(red: 0.45, green: 0.06, blue: 0.06), "inputColor1": CIColor(red: 0.9, green: 0.22, blue: 0.2),
        ])!.outputImage!.cropped(to: left)
        // (With a gray band across the red, as a strand of hair over a shirt.)
        let band = CGRect(x: 120, y: 0, width: 30, height: 200)
        let picture = CIImage(color: CIColor(red: 0.55, green: 0.53, blue: 0.5)).cropped(to: band)
            .composited(over: shadedRed).composited(over: CIImage(color: CIColor(red: 0.15, green: 0.55, blue: 0.2)).cropped(to: all))
        let everything = CIImage(color: .white).cropped(to: all)
        func coverage(_ mask: CIImage, in rect: CGRect) -> Double {
            let px = ImageDecoder.ciContext.renderGray(mask, bounds: rect)
            return Double(px.filter { $0 > 127 }.count) / Double(max(px.count, 1))
        }
        do {
            let red = try ObjectRemover.selectByColor(in: picture, mask: everything, seed: CGPoint(x: 0.25, y: 0.5))
            let greenPart = try ObjectRemover.selectByColor(in: picture, mask: everything, seed: CGPoint(x: 0.75, y: 0.5))
            // A stroke mostly over the red: its color.
            let stroke = try ObjectRemover.selectByColor(in: picture, mask: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 260, height: 200)), seed: nil)
            let right = CGRect(x: 200, y: 0, width: 200, height: 200)
            let redPart = CGRect(x: 0, y: 0, width: 110, height: 200), inBand = band.insetBy(dx: 4, dy: 0)
            let r = (coverage(red, in: redPart), coverage(red, in: right)), g = (coverage(greenPart, in: left), coverage(greenPart, in: right))
            check(r.0 > 0.95 && r.1 < 0.02 && coverage(red, in: inBand) < 0.05 && g.0 < 0.02 && g.1 > 0.95
                  && coverage(stroke, in: redPart) > 0.95 && coverage(stroke, in: right) < 0.02,
                  String(format: "a click selects what's the color clicked, light and shadow (%.0f%%), not a gray strand across it (%.0f%%) or the rest (%.0f%%); a stroke, the color it mostly covers",
                         r.0 * 100, coverage(red, in: inBand) * 100, r.1 * 100))
        } catch {
            check(false, "selecting by color: \(error.localizedDescription)")
        }

        // Recoloring the (blue) sky red: red, with its gradient kept; nothing else changed; less with less strength.
        let size = boat.pixelSize
        let frame = CGRect(origin: .zero, size: size)
        let sky = CGRect(x: size.width * 0.05, y: size.height * 0.62, width: size.width * 0.3, height: size.height * 0.25).integral
        let mask = CIImage(color: .white).cropped(to: sky).composited(over: CIImage(color: .black).cropped(to: frame))
        func render(_ e: EditState) -> CGImage? { EditRenderer.shared.renderSync(boat, edits: e, maxDimension: nil)?.image }
        let area = CGRect(x: sky.minX + 8, y: size.height - sky.maxY + 8, width: sky.width - 16, height: sky.height - 16)
        func stats(_ image: CGImage) -> (red: Double, spread: Double, pixels: [UInt8]) {
            let px = image.cropping(to: area).map(rgbaPixels) ?? []
            let n = max(px.count / 4, 1)
            var reds = 0
            var lum = [Double]()
            for i in 0..<n {
                let r = Double(px[i * 4]), g = Double(px[i * 4 + 1]), b = Double(px[i * 4 + 2])
                if r > b + 30 { reds += 1 }
                lum.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            }
            let mean = lum.reduce(0, +) / Double(n)
            return (Double(reds) / Double(n), (lum.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(n)).squareRoot(), px)
        }
        func corner(_ image: CGImage) -> [UInt8] { image.cropping(to: CGRect(x: image.width - 96, y: image.height - 96, width: 96, height: 96)).map(rgbaPixels) ?? [] }
        if let plain = render(.identity) {
            do {
                let before = stats(plain)
                let change = try await ObjectRemover.recolor(boat, after: [], mask: mask, color: ChangeRequest.colors["red"]!)
                var e = EditState()
                e.removals = [change]
                guard let changed = render(e) else { throw RemovalError.failed }
                writeJPEG(changed, to: out.appendingPathComponent("changed-sky-red.jpg"))
                let after = stats(changed)
                check(before.red < 0.2 && after.red > 0.9 && after.spread > 0.4 * before.spread && corner(changed) == corner(plain),
                      String(format: "a color change turns the sky red (%.0f%% → %.0f%% red), its gradient kept (spread %.0f → %.0f); the rest untouched",
                             before.red * 100, after.red * 100, before.spread, after.spread))
                e.removals?[0].opacity = 0.5
                guard let half = render(e) else { throw RemovalError.failed }
                func difference(_ a: [UInt8], _ b: [UInt8]) -> Double { Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(max(a.count, 1)) }
                let full = difference(after.pixels, before.pixels), partly = difference(stats(half).pixels, before.pixels)
                check(partly > 0.25 * full && partly < 0.8 * full,
                      String(format: "at half strength, it changes about half as much (%.0f of %.0f)", partly, full))
                if GenerativeModel.isInstalled {
                    let started = Date()
                    let painted = try await ObjectRemover.remove(boat, after: [], mask: mask, grow: 4, method: .generate, seed: 7,
                                                                 prompt: "a stormy sky with dark grey clouds", keepShape: true,
                                                                 tint: ChangeRequest.colors["dark gray"])
                    var g = EditState()
                    g.removals = [painted]
                    guard let made = render(g) else { throw RemovalError.failed }
                    writeJPEG(made, to: out.appendingPathComponent("changed-sky-generated.jpg"))
                    let moved = difference(stats(made).pixels, before.pixels)
                    check(moved > 8 && corner(made) == corner(plain),
                          String(format: "a description is painted over what's there (changed by %.0f) in %.0f s; the rest untouched", moved, Date().timeIntervalSince(started)))
                } else {
                    print("  • generative model not installed; skipping a described change")
                }
            } catch {
                check(false, "changing the sky's color: \(error.localizedDescription)")
            }
        }

        // Around a recolored thing: skin beside a brown jacket stays skin; a strand-like mix of the jacket and gray changes.
        do {
            let w = 120, h = 60
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let c: (UInt8, UInt8, UInt8) = x < 60 ? (110, 70, 45) : x < 64 ? (150, 130, 120) : (225, 180, 150)   // jacket, a mix, skin
                    px[i] = c.0; px[i + 1] = c.1; px[i + 2] = c.2
                }
            }
            guard let provider = CGDataProvider(data: Data(px) as CFData),
                  let made = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw RemovalError.failed }
            let scene = DecodedImage(url: out.appendingPathComponent("jacket.png"), cgImage: made, isHDR: false, isAnimated: false, pageCount: 1,
                                     pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
            let all = CGRect(x: 0, y: 0, width: w, height: h)
            let jacket = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 60, height: h)).composited(over: CIImage(color: .black).cropped(to: all))
            let person = CIImage(color: .white).cropped(to: all)
            let change = try await ObjectRemover.recolor(scene, after: [], mask: jacket, reach: person, color: blue)
            var e = EditState()
            e.removals = [change]
            guard let after = EditRenderer.shared.renderSync(scene, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
            var out = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(after, in: all)
            func at(_ x: Int) -> [Int] { let i = (30 * w + x) * 4; return [Int(out[i]), Int(out[i + 1]), Int(out[i + 2])] }
            let skin = at(100), mix = at(62), coat = at(20)
            check(abs(skin[0] - 225) + abs(skin[1] - 180) + abs(skin[2] - 150) <= 6 && mix[2] > mix[0] && coat[2] > coat[0] + 40,
                  "recoloring a jacket blue leaves skin beside it alone (\(skin)) and changes a mix of it and gray (\(mix))")
        } catch {
            check(false, "recoloring beside skin: \(error.localizedDescription)")
        }

        // Done: “(Changed)”, stacked on the original, or (copies off) an edit.
        let fm = FileManager.default
        let folder = out.appendingPathComponent("change")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Boat.heic")
        try? fm.copyItem(at: boat.url, to: file)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: file)
        for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
        if let d = model.decoded, let change = try? await ObjectRemover.recolor(d, after: [], mask: mask, color: blue) {
            model.finishRemovingObjects([change], url: file.standardizedFileURL, decoded: d, operation: .changeObjects)
            let copy = folder.appendingPathComponent("Boat (Changed).heic")
            for _ in 0..<300 where !fm.fileExists(atPath: copy.path) { try? await Task.sleep(for: .milliseconds(100)) }
            check(fm.fileExists(atPath: copy.path) && ImageStacks.source(of: copy) == "Boat.heic" && model.edits[file.standardizedFileURL] == nil,
                  "Done saves “Boat (Changed)”, stacked on the original, which stays as it was")
            Prefs.setBool(true, CopyOperation.removeObjects.key)
            Prefs.setBool(false, CopyOperation.changeObjects.key)
            model.select(file.standardizedFileURL)
            for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            model.finishRemovingObjects([change], url: file.standardizedFileURL, decoded: d, operation: .changeObjects)
            check(model.edits[file.standardizedFileURL]?.removals == [change] && Prefs.makesCopy(.removeObjects),
                  "with Change Objects' copies off, the change is an edit of the image (Remove Objects' setting is its own)")
        } else {
            check(false, "a change for Done")
        }
    }

    /// Clone & Heal: a point marked on the image as shown lands where masks do; Copy copies; Heal keeps what's
    /// copied's detail in the color around where it goes. (`AOK_SELFTEST_ONLY=clone` runs just these.)
    /// See `AOK_CLONE_PHOTO` in `cloneHealChecks`. `AOK_CLONE_LOOK` chooses the edits beside the crop and
    /// straightening: `shape` (none), `light`, `vignette` or `all` (the default). Both ways of saving the copy are
    /// run, the whole picture with its shape kept beside it and (as before December 2026) the picture as cropped, so a
    /// difference can be told from what writing and reading the file back does to any copy.
    private static func replayCopyOfCroppedPhoto(_ source: URL, out: URL) async {
        let fm = FileManager.default
        let folder = out.appendingPathComponent("clone-photo")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Photo." + source.pathExtension).standardizedFileURL
        guard (try? fm.copyItem(at: source, to: file)) != nil else { return print("  (lab: couldn't copy the photo)") }
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: file)
        func open(_ url: URL) async -> DecodedImage? {
            model.select(url)
            for _ in 0..<300 where model.decoded?.url != url { try? await Task.sleep(for: .milliseconds(100)) }
            return model.decoded?.url == url ? model.decoded : nil
        }
        guard let d = await open(file) else { return print("  (lab: couldn't open the photo)") }
        let w = CGFloat(d.cgImage.width), h = CGFloat(d.cgImage.height)
        let look = ProcessInfo.processInfo.environment["AOK_CLONE_LOOK"] ?? "all"
        var e = EditState()
        e.crop = CGRect(x: 0.2, y: 0.15, width: 0.55, height: 0.7); e.straighten = 2.5
        if look == "light" || look == "all" { e.exposure = 0.3; e.highlights = -0.3 }
        if look == "vignette" || look == "all" { e.vignette = 0.3 }
        model.setEditsDictionary(file, e)
        let side = min(w, h) / 12, frame = CGRect(x: 0, y: 0, width: w, height: h)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: w * 0.45, y: h * 0.45, width: side, height: side))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: side / 10])
            .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
        guard let dab = try? await ObjectRemover.clone(d, after: [], mask: mask, offset: CGVector(dx: w / 10, dy: 0), heal: true) else { return print("  (lab: no dab)") }
        var whole = e
        whole.removals = [dab]
        let asOne = EditRenderer.shared.renderSync(d, edits: whole, maxDimension: nil)?.image
        let plain = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image
        func shownCopy(_ save: () -> Void) async -> (DecodedImage, EditState?, CGImage)? {
            let had = Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            save()
            for _ in 0..<1200 {
                let now = Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).subtracting(had)
                if let name = now.first, let c = model.decoded, c.url.lastPathComponent == name { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let c = model.decoded, c.url != file, !had.contains(c.url.lastPathComponent) else { return nil }
            let kept = model.edits[c.url]
            guard let image = EditRenderer.shared.renderSync(c, edits: kept ?? EditState(), maxDimension: nil)?.image else { return nil }
            return (c, kept, image)
        }
        let kept = await shownCopy { model.finishRemovingObjects([dab], url: file, decoded: d, operation: .cloneHeal) }
        guard let again = await open(file) else { return print("  (lab: couldn't open the photo again)") }
        let baked = await shownCopy {
            model.saveCopy(of: file, decoded: again, edits: whole, label: "As Cropped", undoName: "Clone & Heal", defaultFormat: .heic,
                           working: "Saving…", systemImage: "bandage", failure: "Couldn't save") { $0 }
        }
        func bytes(_ image: CGImage) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &p, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return p
        }
        // Cell by cell (64 pixels square), how far any channel's mean is apart: at worst, and on average.
        func apart(_ a: CGImage?, _ b: CGImage?) -> String {
            guard let a, let b, abs(a.width - b.width) <= 2, abs(a.height - b.height) <= 2 else { return "not the same size" }
            let (pa, pb) = (bytes(a), bytes(b)), cw = min(a.width, b.width), ch = min(a.height, b.height)
            var worst = 0.0, total = 0.0, cells = 0.0
            for cy in stride(from: 8, to: ch - 72, by: 64) {
                for cx in stride(from: 8, to: cw - 72, by: 64) {
                    var far = 0.0
                    for k in 0..<3 {
                        var sa = 0, sb = 0
                        for y in cy..<(cy + 64) { for x in cx..<(cx + 64) { sa += Int(pa[(y * a.width + x) * 4 + k]); sb += Int(pb[(y * b.width + x) * 4 + k]) } }
                        far = max(far, abs(Double(sa - sb)) / 4096)
                    }
                    worst = max(worst, far); total += far; cells += 1
                }
            }
            return String(format: "%.2f at worst, %.2f on average", worst, total / max(cells, 1))
        }
        // The same, in light: each picture taken to linear sRGB (extended, so highlights past white keep their
        // values) at a quarter of its size, and compared as an SDR screen would show it (white and above as white),
        // with how far the highlights past white are apart, in stops, beside it. (Drawn into an 8-bit sRGB context, as
        // `apart` does, an HDR picture is tone-mapped by CoreGraphics according to its color space.)
        func light(_ image: CGImage) -> (px: [Float], w: Int, h: Int)? {
            let small = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
            let w = Int(small.extent.width), h = Int(small.extent.height)
            guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
            var px = [Float](repeating: 0, count: w * h * 4)
            px.withUnsafeMutableBytes {
                EditRenderer.shared.context.render(small, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                                                   format: .RGBAf, colorSpace: space)
            }
            return (px, w, h)
        }
        func apartInLight(_ a: CGImage?, _ b: CGImage?) -> String {
            guard let a, let b, let la = light(a), let lb = light(b), abs(la.w - lb.w) <= 1, abs(la.h - lb.h) <= 1 else { return "not the same size" }
            let cw = min(la.w, lb.w), ch = min(la.h, lb.h)
            var worst = 0.0, total = 0.0, cells = 0.0, brightest = 0.0, stops = 0.0, at = "", over = 0.0
            for cy in stride(from: 2, to: ch - 18, by: 16) {
                for cx in stride(from: 2, to: cw - 18, by: 16) {
                    var far = 0.0, peakA = 0.0, peakB = 0.0, ma = [0.0, 0.0, 0.0], mb = [0.0, 0.0, 0.0]
                    for k in 0..<3 {
                        var sa = 0.0, sb = 0.0, ra = 0.0, rb = 0.0
                        for y in cy..<(cy + 16) {
                            for x in cx..<(cx + 16) {
                                let va = Double(la.px[(y * la.w + x) * 4 + k]), vb = Double(lb.px[(y * lb.w + x) * 4 + k])
                                sa += pow(max(0, min(va, 1)), 1 / 2.2); sb += pow(max(0, min(vb, 1)), 1 / 2.2)
                                ra += max(va, 0); rb += max(vb, 0)
                            }
                        }
                        far = max(far, abs(sa - sb) / 256 * 255)
                        peakA = max(peakA, ra / 256); peakB = max(peakB, rb / 256)
                        ma[k] = ra / 256; mb[k] = rb / 256
                    }
                    if far > worst {
                        at = String(format: "at %d,%d of %d×%d from the top left: %.2f %.2f %.2f against %.2f %.2f %.2f in linear light", cx * 4, cy * 4, cw * 4, ch * 4, ma[0], ma[1], ma[2], mb[0], mb[1], mb[2])
                    }
                    if far > 8 { over += 1 }
                    worst = max(worst, far); total += far; cells += 1
                    brightest = max(brightest, peakA, peakB)
                    if peakA > 1.1 || peakB > 1.1 { stops = max(stops, abs(log2(max(peakA, 0.01) / max(peakB, 0.01)))) }
                }
            }
            return String(format: "%.2f at worst, %.2f on average, %.0f of %.0f cells over 8 (highlights to %.1f× white, %.2f stops apart at most; the worst %@)", worst, total / max(cells, 1), over, cells, brightest, stops, at)
        }
        func kind(_ image: CGImage?) -> String {
            guard let image else { return "none" }
            return "\(image.bitsPerComponent)-bit \((image.colorSpace?.name as String?) ?? "unnamed space")"
        }
        func says(_ c: (DecodedImage, EditState?, CGImage)?) -> String {
            guard let c else { return "none" }
            return "“\(c.0.url.lastPathComponent)” \(c.0.cgImage.width)×\(c.0.cgImage.height)\(c.0.isHDR ? " HDR" : ""), shown \(c.2.width)×\(c.2.height), crop kept: \(c.1?.crop != nil), removals kept: \(c.1?.removals?.count ?? 0)"
        }
        print("  lab (\(look)): \(source.pathExtension) \(Int(w))×\(Int(h))\(d.isHDR ? " HDR" : ""); the tool showed \(asOne.map { "\($0.width)×\($0.height)" } ?? "nothing")")
        print("  lab: saved whole: \(says(kept))")
        print("  lab: saved as cropped: \(says(baked))")
        print("  lab: of 255, in 64-pixel cells: whole vs the tool \(apart(kept?.2, asOne)); as cropped vs the tool \(apart(baked?.2, asOne)); whole vs as cropped \(apart(kept?.2, baked?.2)); the heal itself \(apart(plain, asOne))")
        print("  lab: in light, as an SDR screen shows it: whole vs the tool \(apartInLight(kept?.2, asOne)); as cropped vs the tool \(apartInLight(baked?.2, asOne)); whole vs as cropped \(apartInLight(kept?.2, baked?.2))")
        print("  lab: the photo as read is \(kind(d.cgImage)); the tool's picture \(kind(asOne)); the whole copy as read \(kind(kept?.0.cgImage)), as shown \(kind(kept?.2)); the cropped copy as read \(kind(baked?.0.cgImage)), as shown \(kind(baked?.2))")
        if let keep = ProcessInfo.processInfo.environment["AOK_CLONE_OUT"] {
            let to = URL(fileURLWithPath: keep)
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for (name, image) in [("as-the-tool-showed", asOne), ("saved-whole-as-shown", kept?.2), ("saved-as-cropped", baked?.2)] {
                if let image { try? ImageWriter.writeAsIs(image, to: to.appendingPathComponent(name + ".png"), format: .png, quality: 1) }
            }
        }
        for url in [kept?.0.url, baked?.0.url, file].compactMap({ $0 }) { model.setEditsDictionary(url, nil) }
        try? fm.removeItem(at: folder)
    }

    private static func cloneHealChecks(out: URL) async {
        // Points map as masks do, however the image is turned and flipped.
        let size = CGSize(width: 400, height: 300)
        var mapped = true
        for turns in 0..<4 {
            for (flipH, flipV) in [(false, false), (true, false), (false, true)] {
                var e = EditState()
                e.quarterTurns = turns
                e.flipHorizontal = flipH
                e.flipVertical = flipV
                let shown = turns % 2 == 1 ? CGSize(width: 300, height: 400) : size
                let p = CGPoint(x: shown.width * 0.3, y: shown.height * 0.8)
                let spot = CIImage(color: .white).cropped(to: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
                    .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: shown)))
                let q = ObjectRemover.sourcePoint(p, shownWith: e, shown: shown, size: size)
                guard let b = VisionServices.maskBounds(ObjectRemover.sourceMask(spot, shownWith: e, size: size), imageSize: size),
                      hypot(b.midX - q.x, b.midY - q.y) < 3 else { mapped = false; continue }
            }
        }
        check(mapped, "where to copy from maps onto the image however it's turned and flipped")

        // A picture: textured orange on the left, smooth blue on the right.
        let w = 400, h = 300
        var px = [UInt8](repeating: 255, count: w * h * 4)
        var seed: UInt32 = 12345
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if x < 200 {
                    seed = seed &* 1664525 &+ 1013904223
                    let n = Int(seed >> 24) / 4 - 32   // ±32
                    px[i] = UInt8(clamping: 230 + n); px[i + 1] = UInt8(clamping: 130 + n); px[i + 2] = UInt8(clamping: 40 + n / 2)
                } else {
                    px[i] = 30; px[i + 1] = UInt8(60 + y / 10); px[i + 2] = 140
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let made = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            return check(false, "a picture for Clone & Heal")
        }
        let picture = DecodedImage(url: out.appendingPathComponent("clone.png"), cgImage: made, isHDR: false, isAnimated: false,
                                   pageCount: 1, pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        let frame = CGRect(x: 0, y: 0, width: w, height: h)
        // A dab on the blue (Core Image coordinates), copied from the orange 200 px to its left.
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 270, y: 120, width: 60, height: 60)).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3])
            .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
        func stats(_ image: CGImage, _ r: CGRect) -> (mean: [Double], spread: Double) {
            var p = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &p, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            var sums = [0.0, 0.0, 0.0], greens = [Double]()
            for y in Int(r.minY)..<Int(r.maxY) {
                for x in Int(r.minX)..<Int(r.maxX) {
                    let i = ((image.height - 1 - y) * image.width + x) * 4   // (rows top-down; `r` is y-up)
                    for c in 0..<3 { sums[c] += Double(p[i + c]) }
                    greens.append(Double(p[i]))
                }
            }
            let n = Double(greens.count), m = greens.reduce(0, +) / n
            return (sums.map { $0 / n }, (greens.map { ($0 - m) * ($0 - m) }.reduce(0, +) / n).squareRoot())
        }
        func render(_ removal: Removal) -> CGImage? {
            var e = EditState()
            e.removals = [removal]
            return EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image
        }
        let inside = CGRect(x: 285, y: 135, width: 30, height: 30), around = CGRect(x: 250, y: 100, width: 100, height: 12)
        do {
            guard let copied = try await render(ObjectRemover.clone(picture, after: [], mask: mask, offset: CGVector(dx: -200, dy: 0), heal: false)),
                  let healed = try await render(ObjectRemover.clone(picture, after: [], mask: mask, offset: CGVector(dx: -200, dy: 0), heal: true)),
                  let plain = EditRenderer.shared.renderSync(picture, edits: EditState(), maxDimension: nil)?.image else { throw RemovalError.failed }
            writeJPEG(healed, to: out.appendingPathComponent("healed.jpg"))
            let c = stats(copied, inside), hl = stats(healed, inside), ring = stats(plain, around), orange = stats(plain, CGRect(x: 85, y: 135, width: 30, height: 30))
            func distance(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }
            check(distance(c.mean, orange.mean) < 6 && c.spread > 10,
                  String(format: "Copy copies what's there (%.0f from the orange it copied, texture %.0f)", distance(c.mean, orange.mean), c.spread))
            check(distance(hl.mean, ring.mean) < 16 && hl.spread > 8 && stats(healed, CGRect(x: 0, y: 0, width: 40, height: 40)).mean == stats(plain, CGRect(x: 0, y: 0, width: 40, height: 40)).mean,
                  String(format: "Heal keeps its texture (%.0f) in the color around it (%.0f from the blue around; copied, %.0f); the rest untouched",
                         hl.spread, distance(hl.mean, ring.mean), distance(c.mean, ring.mean)))
        } catch {
            check(false, "Clone & Heal: \(error.localizedDescription)")
        }

        // December 2026: "Clone & Heal seems to use the non fixed shadow portion of an image chosen as the sample
        // position", then "recropping resets heals". What was copied was the picture as Remove Shadows had left
        // it (the first check here holds that); what looked like the shadow back was Heal taking the dark of a
        // jacket under part of the stroke's rim for the light of the shirt it was painting (the third); what was
        // copied came from between the pixels, at half its grain (the second); and the toolbar's Crop opened over
        // the open tool and put thirteen strokes away (the fourth).
        do {
            func dab(_ r: CGRect) -> CIImage {
                CIImage(color: .white).cropped(to: r).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3])
                    .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
            }
            func distance(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }
            guard let plain = EditRenderer.shared.renderSync(picture, edits: EditState(), maxDimension: nil)?.image else { throw RemovalError.failed }
            let orange = stats(plain, CGRect(x: 85, y: 135, width: 30, height: 30))
            // Orange painted onto the blue, then copied from there to lower down: it's the orange that's copied.
            let first = try await ObjectRemover.clone(picture, after: [], mask: mask, offset: CGVector(dx: -200, dy: 0), heal: false)
            let second = try await ObjectRemover.clone(picture, after: [first], mask: dab(CGRect(x: 270, y: 20, width: 60, height: 60)), offset: CGVector(dx: 0, dy: 100), heal: false)
            var e = EditState()
            e.removals = [first, second]
            guard let both = EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
            let again = stats(both, CGRect(x: 285, y: 35, width: 30, height: 30))
            check(distance(again.mean, orange.mean) < 6,
                  String(format: "what an earlier stroke painted is what the next one copies (%.0f from the orange put there)", distance(again.mean, orange.mean)))
            // From half a pixel off in both directions: as much grain as from a whole number of pixels.
            guard let between = try await render(ObjectRemover.clone(picture, after: [], mask: mask, offset: CGVector(dx: -200.5, dy: 0.5), heal: false)) else {
                throw RemovalError.failed
            }
            let grain = stats(between, inside).spread
            check(grain > 0.9 * orange.spread, String(format: "what's copied keeps its grain, from wherever it's copied (%.1f; the orange has %.1f)", grain, orange.spread))
            // A dab on the orange whose right edge lies on the blue beside it, healed with orange from the left:
            // the orange it paints stays the orange's color.
            guard let beside = try await render(ObjectRemover.clone(picture, after: [], mask: dab(CGRect(x: 150, y: 120, width: 60, height: 60)), offset: CGVector(dx: -100, dy: 0), heal: true)) else {
                throw RemovalError.failed
            }
            let kept = stats(beside, CGRect(x: 160, y: 135, width: 30, height: 30))
            check(distance(kept.mean, orange.mean) < 8,
                  String(format: "Heal takes its color from what the stroke is on, not from another thing under part of its rim (%.0f from the orange)", distance(kept.mean, orange.mean)))
            // The same with a soft-edged brush that's whole only on the orange (to x = 186) and fades out over the
            // blue: the blue under that faint edge is left as it was, where taking no color from it and painting
            // all the same would turn it orange.
            let soft = CIImage(color: .white).cropped(to: CGRect(x: 130, y: 110, width: 56, height: 80))
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 8])
                .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
            guard let faint = try await render(ObjectRemover.clone(picture, after: [], mask: soft, offset: CGVector(dx: -100, dy: 0), heal: true)) else {
                throw RemovalError.failed
            }
            let blueEdge = CGRect(x: 203, y: 135, width: 6, height: 30)
            let onBlue = distance(stats(faint, blueEdge).mean, stats(plain, blueEdge).mean), onOrange = distance(stats(faint, CGRect(x: 150, y: 135, width: 30, height: 30)).mean, orange.mean)
            check(onBlue < 1 && onOrange < 8,
                  String(format: "and its soft edge doesn't paint over that other thing (the blue there moved by %.1f of 255; the orange it paints is %.0f from the orange)", onBlue, onOrange))
        } catch {
            check(false, "Clone & Heal after other strokes, between pixels and beside another thing: \(error.localizedDescription)")
        }
        do {
            let fm = FileManager.default
            let folder = out.appendingPathComponent("clone-tool")
            try? fm.removeItem(at: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("Cloth.png").standardizedFileURL
            try ImageWriter.writeAsIs(made, to: file, format: .png, quality: 1)
            let model = ViewerModel()
            model.openFolder(folder, selecting: file)
            model.select(file)
            for _ in 0..<100 where model.decoded?.url != file { try? await Task.sleep(for: .milliseconds(50)) }
            model.beginCloneHeal()
            func menuOffersCrop() -> Bool { model.contextMenu().items.first { $0.title == "Crop…" }?.isEnabled ?? false }
            let open = model.activeTool == .cloneHeal, offered = model.canToggleCrop || menuOffersCrop()
            model.toggleCrop()
            model.toggleCrop(closing: false)
            check(open && !offered && model.activeTool == .cloneHeal,
                  "Crop doesn't open over Clone & Heal, from the toolbar, Adjust or the picture's menu (its strokes would be put away unkept)")
            // Extend opens in Crop, so it waits too (Intelligence ▸ Extend… went straight through).
            let extendOffered = model.canBeginExtend
            model.beginExtend(.match)
            check(model.canExtend && !extendOffered && model.activeTool == .cloneHeal, "nor does Extend, which opens in Crop")
            model.activeTool = nil
            let offeredNow = model.canToggleCrop && menuOffersCrop() && model.canBeginExtend
            model.toggleCrop()
            let cropping = model.activeTool == .crop
            model.toggleCrop()
            check(offeredNow && cropping && model.activeTool == nil && model.canToggleCrop, "with no other tool open it opens Crop, and closes it")
            // December 2026: "I cropped an image, used clone and heal, changed my mind and cropped the image again, and
            // the clone and heal had been reset." Done's copy was the picture as cropped just then, so the rest of
            // the picture was only in the original, which has no heals. The copy is now the whole picture retouched,
            // with the crop as its own edit: crop it again, wider too, and the heal is still there.
            model.stacksEnabled = true
            var cropped = EditState()
            cropped.crop = CGRect(x: 0.5, y: 0.2, width: 0.45, height: 0.6)   // most of the blue half
            cropped.exposure = 0.3
            model.setEditsDictionary(file, cropped)
            let copy = folder.appendingPathComponent("Cloth (Retouched).png").standardizedFileURL
            if let d = model.decoded, d.url == file, Prefs.makesCopy(.cloneHeal),
               let dab = try? await ObjectRemover.clone(d, after: [], mask: mask, offset: CGVector(dx: -200, dy: 0), heal: false) {
                var whole = cropped
                whole.removals = [dab]
                let before = EditRenderer.shared.renderSync(d, edits: whole, maxDimension: nil)?.image
                // (With only edited pictures showing, and a second window on the folder: the copy's crop is there
                // before it's listed, in both.)
                let other = ViewerModel()
                other.openFolder(folder, selecting: file)
                model.flagFilter = .edited
                model.finishRemovingObjects([dab], url: file, decoded: d, operation: .cloneHeal)
                for _ in 0..<300 where !fm.fileExists(atPath: copy.path) || model.decoded?.url != copy { try? await Task.sleep(for: .milliseconds(100)) }
                let kept = model.edits[copy], c = model.decoded?.url == copy ? model.decoded : nil
                check(c.map { $0.cgImage.width == w && $0.cgImage.height == h } ?? false && ImageStacks.source(of: copy) == "Cloth.png"
                      && kept?.crop == cropped.crop && kept?.exposure == 0 && kept?.removals == nil && model.edits[file] == cropped,
                      "Done on a cropped picture saves the whole picture retouched (\(c.map { "\($0.cgImage.width)×\($0.cgImage.height)" } ?? "none")), stacked, with the crop as the copy's own edit; the original stays as it was")
                check(model.currentURL == copy && kept != nil && other.edits[copy] == kept && PendingEdits.shared.restore(in: folder, recursive: false, restrictedTo: nil)[copy] == kept,
                      "it's shown though only edited pictures are showing, a second window on the folder has its crop too, and so will the next launch")
                model.flagFilter = .all
                func far(_ a: CGImage?, _ b: CGImage?, _ r: CGRect) -> Double {
                    guard let a, let b, a.width == b.width, a.height == b.height else { return 999 }
                    return zip(stats(a, r).mean, stats(b, r).mean).map { abs($0 - $1) }.max() ?? 999
                }
                // As shown, the copy is what the tool showed: the crop is 180 by 180, the dab at 70 to 130 across in it.
                let after = c.flatMap { EditRenderer.shared.renderSync($0, edits: kept ?? EditState(), maxDimension: nil)?.image }
                let same = max(far(before, after, CGRect(x: 85, y: 75, width: 30, height: 30)), far(before, after, CGRect(x: 10, y: 10, width: 40, height: 160)))
                check(same < 2, String(format: "and shows as it did in the tool: cropped, the light as it was set (%.1f of 255 apart)", same))
                // Cropped again, wider (the whole height, from 160 across): the dab is there, orange on the blue.
                var wider = kept ?? EditState()
                wider.crop = CGRect(x: 0.4, y: 0, width: 0.6, height: 1)
                if let c, let wide = EditRenderer.shared.renderSync(c, edits: wider, maxDimension: nil)?.image, wide.width == 240, wide.height == h {
                    let onDab = stats(wide, CGRect(x: 125, y: 135, width: 30, height: 30)).mean, onBlue = stats(wide, CGRect(x: 60, y: 135, width: 30, height: 30)).mean
                    check(onDab[0] - onBlue[0] > 100, String(format: "cropped again, wider, the copy still has what was painted (red %.0f on the dab, %.0f on the blue beside it)", onDab[0], onBlue[0]))
                } else {
                    check(false, "the retouched copy cropped again, wider")
                }
                // Another folder opened while the copy was being saved: its crop waits for it with the unsaved edits,
                // and is there when its folder is opened again.
                let elsewhere = out.appendingPathComponent("clone-elsewhere")
                try? fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
                let second = folder.appendingPathComponent("Cloth (Retouched) 2.png").standardizedFileURL
                model.select(file)
                for _ in 0..<100 where model.decoded?.url != file { try? await Task.sleep(for: .milliseconds(50)) }
                if let again = model.decoded, again.url == file {
                    model.finishRemovingObjects([dab], url: file, decoded: again, operation: .cloneHeal)
                    model.openFolder(elsewhere, selecting: nil)
                    for _ in 0..<300 where !fm.fileExists(atPath: second.path) { try? await Task.sleep(for: .milliseconds(100)) }
                    for _ in 0..<50 where PendingEdits.shared.restore(in: folder, recursive: false, restrictedTo: nil)[second] == nil { try? await Task.sleep(for: .milliseconds(100)) }
                    let waiting = PendingEdits.shared.restore(in: folder, recursive: false, restrictedTo: nil)[second]
                    let size = (try? ImageDecoder.decode(url: second, page: 0, allowHDR: false)).map { "\($0.cgImage.width)×\($0.cgImage.height)" } ?? "none"
                    model.openFolder(folder, selecting: second)
                    check(size == "\(w)×\(h)" && waiting?.crop == cropped.crop && model.edits[second]?.crop == cropped.crop,
                          "saved after another folder was opened, the copy (\(size)) has its crop when its folder is opened again")
                } else {
                    check(false, "open the cropped picture again")
                }
            } else {
                check(false, "a dab to keep on a cropped picture")
            }
            // The two parts of such a copy (`EditState.copyParts`) show the same as the edits did in one, whatever the
            // shape: straightened, turned and flipped, tilted, squared up, with a vignette. Means over a grid of
            // 40-pixel cells (straightening after sharpening, or before, differs in the grain alone).
            var shapes: [(String, EditState)] = []
            var one = EditState()
            one.crop = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6); one.straighten = 4; one.sharpness = 0.5; one.vignette = 0.5; one.exposure = -0.4
            shapes.append(("straightened", one))
            one = EditState()
            one.quarterTurns = 1; one.flipHorizontal = true; one.crop = CGRect(x: 0.1, y: 0.3, width: 0.7, height: 0.5); one.contrast = 0.3; one.saturation = -0.5
            shapes.append(("turned and flipped", one))
            one = EditState()
            one.verticalTilt = 10; one.horizontalTilt = -6; one.crop = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5); one.temperature = 0.4
            shapes.append(("tilted", one))
            one = EditState()
            one.perspective = Quad(topLeft: CGPoint(x: 0.1, y: 0.08), topRight: CGPoint(x: 0.92, y: 0.12), bottomRight: CGPoint(x: 0.95, y: 0.9), bottomLeft: CGPoint(x: 0.06, y: 0.93))
            one.crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8); one.vignette = 0.3; one.brightness = 0.1
            shapes.append(("squared up", one))
            one = EditState()
            one.straighten = -3; one.exposure = 0.2
            shapes.append(("straightened, no crop", one))
            one = EditState()
            one.crop = CGRect(x: 0.15, y: 0.1, width: 0.7, height: 0.75); one.straighten = 2; one.highlights = -0.6; one.shadows = 0.6; one.vibrance = 0.5
            one.tint = 0.3; one.noiseReduction = 0.5; one.filter = .chrome; one.filterIntensity = 0.7; one.autoEnhance = true
            one[mix: .orange, .saturation] = -0.6; one[mix: .blue, .brightness] = 0.4; one[mix: .blue, .hue] = 0.3
            shapes.append(("with every kind of look", one))
            var apart: [String] = []
            for (name, e) in shapes {
                guard let parts = e.copyParts, let whole = EditRenderer.shared.renderSync(picture, edits: parts.baked, maxDimension: nil)?.image,
                      whole.width == w, whole.height == h, parts.shape.exposure == 0, parts.baked.crop == nil, parts.baked.vignette == 0,
                      let asOne = EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image else { apart.append("\(name) (no parts)"); continue }
                let saved = DecodedImage(url: out.appendingPathComponent("whole-\(name).png"), cgImage: whole, isHDR: false, isAnimated: false,
                                         pageCount: 1, pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
                guard let inTwo = EditRenderer.shared.renderSync(saved, edits: parts.shape, maxDimension: nil)?.image,
                      abs(inTwo.width - asOne.width) <= 1, abs(inTwo.height - asOne.height) <= 1 else { apart.append("\(name) (size)"); continue }
                var worst = 0.0
                let cw = min(inTwo.width, asOne.width), ch = min(inTwo.height, asOne.height)
                for y in stride(from: 4, to: ch - 44, by: 40) {
                    for x in stride(from: 4, to: cw - 44, by: 40) {
                        let r = CGRect(x: x, y: y, width: 40, height: 40)
                        // (`stats` counts rows from the bottom of each picture: the two may differ by a row.)
                        worst = max(worst, zip(stats(asOne, r).mean, stats(inTwo, r).mean).map { abs($0 - $1) }.max() ?? 999)
                    }
                }
                if worst > 4 { apart.append(String(format: "%@ (%.1f of 255)", name, worst)) }
            }
            var turnedOnly = EditState(); turnedOnly.quarterTurns = 1; turnedOnly.exposure = 0.5
            var extended = EditState(); extended.crop = CGRect(x: -0.1, y: 0, width: 1.2, height: 1)
            check(apart.isEmpty && turnedOnly.copyParts == nil && extended.copyParts == nil && EditState().copyParts == nil,
                  "saved whole with its shape kept beside it, a picture shows as it did, however it was shaped" + (apart.isEmpty ? "" : ": not \(apart.joined(separator: ", "))")
                  + "; a turn alone, or a picture extended, is saved as it shows")
            // A lab, not a check: `AOK_CLONE_PHOTO=<a photo>` replays Done on a real photo, read as the app reads it
            // (HDR too), cropped and straightened with a heal in it, and says how far the saved copy, shown with the
            // shape it kept, is from what the tool showed. `AOK_CLONE_OUT=<folder>` keeps both pictures to look at.
            if let path = ProcessInfo.processInfo.environment["AOK_CLONE_PHOTO"] {
                await replayCopyOfCroppedPhoto(URL(fileURLWithPath: path), out: out)
            }
        } catch {
            check(false, "a picture to open Clone & Heal on: \(error.localizedDescription)")
        }

        // An HDR photo (PQ): wood, lighter to the right. Painted with itself (copied from no distance away), nothing
        // should change. A patch faded out in 8 bits came back with a thin line around it, far brighter than the
        // wood: where it had all but faded out its color had one level left, and in PQ that's the brightest there is.
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let wood = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: CGFloat(w), y: 0),
            "inputColor0": CIColor(red: 0.45, green: 0.22, blue: 0.08, alpha: 1, colorSpace: linear)!,
            "inputColor1": CIColor(red: 0.75, green: 0.45, blue: 0.2, alpha: 1, colorSpace: linear)!,
        ])?.outputImage?.cropped(to: frame)
        guard let wood, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
              let hdr = ImageDecoder.ciContext.createCGImage(wood, from: frame, format: .RGBAh, colorSpace: pq) else {
            return check(false, "an HDR picture for Clone & Heal")
        }
        let photo = DecodedImage(url: out.appendingPathComponent("clone-hdr.png"), cgImage: hdr, isHDR: true, isAnimated: false,
                                 pageCount: 1, pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        let stroke = CIImage(color: .white).cropped(to: CGRect(x: 120, y: 100, width: 160, height: 100))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 12])
            .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
        func light(_ image: CGImage?) -> [Float] {
            var p = [Float](repeating: 0, count: w * h * 4)
            guard let image else { return p }
            ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: w * 16, bounds: frame, format: .RGBAf, colorSpace: linear)
            return p
        }
        do {
            let plain = light(EditRenderer.shared.renderSync(photo, edits: EditState(), maxDimension: nil)?.image)
            var worst: Float = 0
            for heal in [false, true] {
                var e = EditState()
                e.removals = [try await ObjectRemover.clone(photo, after: [], mask: stroke, offset: .zero, heal: heal)]
                let painted = light(EditRenderer.shared.renderSync(photo, edits: e, maxDimension: nil)?.image)
                for i in 0..<(w * h) { for c in 0..<3 { worst = max(worst, abs(painted[i * 4 + c] - plain[i * 4 + c])) } }
            }
            check(plain[1] > 0.1 && worst < 0.05,
                  String(format: "a soft brush leaves no bright line around what it paints on an HDR photo (off by at most %.3f, white being 1)", worst))
            // Remove Objects' patches fade out the same way. (Filled from the wood, nothing can be brighter than it.)
            let mark = CIImage(color: .white).cropped(to: CGRect(x: 170, y: 120, width: 60, height: 60))
                .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
            var e = EditState()
            e.removals = [try await ObjectRemover.remove(photo, after: [], mask: mark, grow: 4, method: .match, seed: 7)]
            let removed = light(EditRenderer.shared.renderSync(photo, edits: e, maxDimension: nil)?.image)
            var over: Float = 0
            for c in 0..<3 {
                let brightest = stride(from: c, to: plain.count, by: 4).reduce(Float(0)) { max($0, plain[$1]) }
                for i in stride(from: c, to: removed.count, by: 4) { over = max(over, removed[i] - brightest) }
            }
            check(over < 0.05, String(format: "nor around what Remove Objects fills (at most %.3f brighter than the photo's brightest)", over))
        } catch {
            check(false, "Clone & Heal on an HDR photo: \(error.localizedDescription)")
        }
        // December 2026, on an HDR photo (the picture it was reported on is one): lit cloth beside a dark thing, 90
        // of 255 apart to the eye and under 30 in the photo's own numbers (PQ), where nothing between them
        // counted as an edge and the dark was carried across the cloth all the same. Heal tells what's another
        // thing from the same pixels in sRGB.
        do {
            let cloth = CIImage(color: CIColor(red: 0.45, green: 0.38, blue: 0.25, alpha: 1, colorSpace: linear)!).cropped(to: frame)
            let dark = CIImage(color: CIColor(red: 0.10, green: 0.09, blue: 0.08, alpha: 1, colorSpace: linear)!).cropped(to: CGRect(x: 200, y: 0, width: 200, height: h))
            guard let two = ImageDecoder.ciContext.createCGImage(dark.composited(over: cloth), from: frame, format: .RGBAh, colorSpace: pq) else { throw RemovalError.failed }
            let lit = DecodedImage(url: out.appendingPathComponent("clone-hdr-beside.png"), cgImage: two, isHDR: true, isAnimated: false,
                                   pageCount: 1, pageIndex: 0, typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
            let dab = CIImage(color: .white).cropped(to: CGRect(x: 150, y: 120, width: 60, height: 60)).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3])
                .composited(over: CIImage(color: .black).cropped(to: frame)).cropped(to: frame)
            var e = EditState()
            e.removals = [try await ObjectRemover.clone(lit, after: [], mask: dab, offset: CGVector(dx: -100, dy: 0), heal: true)]
            guard let plain = EditRenderer.shared.renderSync(lit, edits: EditState(), maxDimension: nil)?.image,
                  let healed = EditRenderer.shared.renderSync(lit, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
            let spot = CGRect(x: 160, y: 135, width: 30, height: 30)
            let apart = zip(stats(plain, spot).mean, stats(plain, CGRect(x: 260, y: 135, width: 30, height: 30)).mean).map { abs($0 - $1) }.max() ?? 0
            let off = zip(stats(healed, spot).mean, stats(plain, spot).mean).map { abs($0 - $1) }.max() ?? 255
            check(apart > 60 && off < 8,
                  String(format: "on an HDR photo too, Heal takes its light from the cloth and not from the dark thing at its rim (the cloth it paints is %.0f of 255 from the cloth; the two are %.0f apart)", off, apart))
        } catch {
            check(false, "Clone & Heal beside another thing on an HDR photo: \(error.localizedDescription)")
        }
    }

    /// Smart Crop: the crop holds what Vision sees as worth keeping, with room round each subject, in the shape
    /// asked for if one is; a picture is well framed only when less than a tenth would come off; and most of the
    /// test photos get a crop. (`AOK_SELFTEST_ONLY=smartcrop` runs just these.)
    private static func smartCropChecks(folder: URL) async {
        func area(_ r: CGRect) -> CGFloat { r.width * r.height }
        func shared(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let both = a.intersection(b), s = both.isNull ? 0 : area(both)
            return s / (area(a) + area(b) - s)
        }
        func holds(_ outer: CGRect, _ inner: CGRect) -> Bool { outer.insetBy(dx: -0.002, dy: -0.002).contains(inner) }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        // The rule until December 2026 (attention's box, 18% added all round, grown to the picture's shape,
        // taken under 85% of the picture), to hold the new one against: whether it gave a crop.
        func before(_ seen: SmartCrop.Seen, _ size: CGSize) -> Bool {
            guard var box = seen.attention.first else { return false }
            for r in seen.attention.dropFirst() { box = box.union(r) }
            let W = size.width, H = size.height
            box = CGRect(x: box.minX * W, y: box.minY * H, width: box.width * W, height: box.height * H)
            box = box.insetBy(dx: -box.width * 0.18, dy: -box.height * 0.18)
            if box.width / box.height < W / H { box.size.width = box.height * W / H } else { box.size.height = box.width * H / W }
            if box.width > W || box.height > H {
                let s = min(W / box.width, H / box.height)
                box.size = CGSize(width: box.width * s, height: box.height * s)
            }
            return box.width * box.height < W * H * 0.85
        }
        // The photo it was reported on, as Vision saw it (its numbers, not the photo): a small bird low in the
        // middle of a pen, attention over two thirds of the frame. "This image is already well framed", "the
        // answer far too often"; its owner's own crop was x 0.071–0.881, y 0.074–0.929.
        let size = CGSize(width: 1024, height: 768)
        let bird = CGRect(x: 0.434, y: 0.527, width: 0.084, height: 0.250)
        let pen = SmartCrop.Seen(attention: [CGRect(x: 0.041, y: 0.033, width: 0.863, height: 0.742)], subjects: [bird])
        let byHand = CGRect(x: 0.071, y: 0.074, width: 0.810, height: 0.855)
        if case .crop(let c) = SmartCrop.answer(pen, size: size) {
            check(!before(pen, size) && shared(c, byHand) > 0.8 && c.maxY - bird.maxY > 0.08 && holds(unit, c),
                  String(format: "a small bird in a pen gets a crop where the rule before said well framed: it shares %.0f%% with the one made by hand, with room under the bird (%.0f%% of the height)",
                         shared(c, byHand) * 100, (c.maxY - bird.maxY) * 100))
        } else {
            check(false, "a small bird in a pen gets a crop (it was “already well framed”)")
        }
        // Well framed is for a picture its subject fills; nothing seen is said as that.
        let filled = SmartCrop.Seen(attention: [CGRect(x: 0.2, y: 0.15, width: 0.6, height: 0.6)], subjects: [CGRect(x: 0.05, y: 0.04, width: 0.9, height: 0.93)])
        check(SmartCrop.answer(filled, size: size) == .wellFramed && SmartCrop.answer(SmartCrop.Seen(), size: size) == .nothingToFrame,
              "a picture its subject fills is well framed, and one with nothing seen in it has nothing to frame")
        // A fox cut by the right edge: the crop keeps that edge and all of the fox, and takes the trees off the left.
        let fox = CGRect(x: 0.55, y: 0.08, width: 0.45, height: 0.86)
        if case .crop(let c) = SmartCrop.answer(SmartCrop.Seen(attention: [CGRect(x: 0.46, y: 0.09, width: 0.41, height: 0.78)], subjects: [fox]), size: CGSize(width: 1024, height: 1024)) {
            check(holds(c, fox) && c.maxX > 0.999 && c.minX > 0.25 && c.minX < fox.minX - 0.05,
                  String(format: "a subject at the picture's edge is kept whole, with room on its open side (the crop starts at %.2f, the fox at %.2f)", c.minX, fox.minX))
        } else {
            check(false, "a subject at the picture's edge gets a crop")
        }
        // A narrow box of attention and nothing else: the crop is grown to four tenths of the picture, in it.
        var grown = true
        for corner in [CGPoint(x: 0.45, y: 0.45), CGPoint(x: 0.0, y: 0.0), CGPoint(x: 0.9, y: 0.88)] {
            let small = CGRect(x: corner.x, y: corner.y, width: 0.1, height: 0.12)
            guard case .crop(let c) = SmartCrop.answer(SmartCrop.Seen(attention: [small]), size: size), holds(unit, c), holds(c, small), abs(area(c) - SmartCrop.leastKept) < 0.01 else { grown = false; continue }
        }
        check(grown, "a crop keeps four tenths of the picture at least, wherever the little that was seen is")
        // In a shape asked for: that shape, in the picture, round what's kept where it fits.
        var shaped = true, shapes = ""
        for aspect in [1.0, 16.0 / 9, 4.0 / 3, 0.75] as [CGFloat] {
            guard case .crop(let c) = SmartCrop.answer(pen, size: size, aspect: aspect) else { shapes += String(format: " %.2f: none", aspect); continue }
            let made = c.width * size.width / (c.height * size.height)
            if abs(made / aspect - 1) > 0.01 || !holds(unit, c) || !c.contains(CGPoint(x: bird.midX, y: bird.midY)) { shaped = false }
            shapes += String(format: " %.2f: %.2f", aspect, made)
        }
        check(shaped && shapes.contains("1.00: 1.00"), "with a shape chosen the crop has that shape, inside the picture, the subject in it (asked: made\(shapes))")
        // Whatever is seen: the crop lies in the picture, is a crop only under nine tenths of it, and with no
        // shape asked for cuts nothing that was seen and keeps four tenths of the picture (2000 made at random).
        var state: UInt64 = 20261206
        func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
        func box() -> CGRect {
            let w = 0.02 + 0.9 * next() * next(), h = 0.02 + 0.9 * next() * next()
            return CGRect(x: (1 - w) * next(), y: (1 - h) * next(), width: w, height: h)
        }
        var wrong = 0, crops = 0
        for k in 0..<2000 {
            var seen = SmartCrop.Seen()
            if k % 7 != 0 { seen.attention = [box()] }
            for _ in 0..<(k % 4) { seen.subjects.append(box()) }
            let s = CGSize(width: 300 + 1500 * next(), height: 300 + 1500 * next())
            let aspect: CGFloat? = k % 3 == 0 ? 0.5 + 2 * next() : nil
            switch SmartCrop.answer(seen, size: s, aspect: aspect) {
            case .crop(let c):
                crops += 1
                if !holds(unit, c) || area(c) >= SmartCrop.wellFramedFrom + 0.001 { wrong += 1 }
                if aspect == nil, !(seen.attention + seen.subjects).allSatisfy({ holds(c, $0) }) || area(c) < SmartCrop.leastKept - 0.001 { wrong += 1 }
                if let aspect, abs(c.width * s.width / (c.height * s.height) / aspect - 1) > 0.01 { wrong += 1 }
            case .wellFramed: break
            case .nothingToFrame: if !(seen.attention + seen.subjects).isEmpty { wrong += 1 }
            }
        }
        check(wrong == 0 && crops > 500, "2000 made at random: every crop lies in the picture, in the shape asked for, and without one cuts nothing that was seen and keeps four tenths of the picture (\(wrong) wrong, \(crops) crops)")
        // The test photos, through Vision as the app does it: most get a crop (the rule before gave one or two),
        // each crop holds the subjects found, and the fox's takes the trees off its left.
        let names = ["Alpine Peaks", "Autumn Path", "Desert Canyon", "Fruit Bowl", "Harbor Village", "Hummingbird", "Lighthouse", "Morning Coffee", "Mountain Lake",
                     "Rainy Street", "Red Fox", "Sailboat", "Sleeping Cat", "Sunflowers", "Tulip Field", "Waterfall"]
        var now = 0, was = 0, looked = 0, cut = 0, foxCrop: CGRect?, list = ""
        for name in names {
            guard let d = try? ImageDecoder.decode(url: folder.appendingPathComponent(name + ".heic"), page: 0, allowHDR: false),
                  let proxy = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 1024, stage: .beforeCrop)?.image else { continue }
            looked += 1
            let seen = await SmartCrop.see(proxy), s = CGSize(width: proxy.width, height: proxy.height)
            if before(seen, s) { was += 1 }
            guard case .crop(let c) = SmartCrop.answer(seen, size: s) else { list += " \(name): well framed;"; continue }
            now += 1
            list += String(format: " %@: %.0f%%;", name, area(c) * 100)
            if !seen.subjects.allSatisfy({ holds(c, $0) }) { cut += 1 }
            if name == "Red Fox" { foxCrop = c }
        }
        print("  •\(list)")
        // A lab, not a check: `AOK_SMARTCROP_PHOTO=<a photo>` says what Vision saw in it and what's answered
        // (boxes as x and y from–to, of the picture, y from the top), with `AOK_SMARTCROP_BYHAND=x0,y0,x1,y1` how
        // much of a crop made by hand it shares.
        if let path = ProcessInfo.processInfo.environment["AOK_SMARTCROP_PHOTO"],
           let d = try? ImageDecoder.decode(url: URL(fileURLWithPath: path), page: 0, allowHDR: false),
           let proxy = await EditRenderer.shared.render(d, edits: EditState(), maxDimension: 1024, stage: .beforeCrop)?.image {
            func says(_ r: CGRect) -> String { String(format: "x %.2f–%.2f, y %.2f–%.2f (%.0f%%)", r.minX, r.maxX, r.minY, r.maxY, area(r) * 100) }
            let seen = await SmartCrop.see(proxy), s = CGSize(width: proxy.width, height: proxy.height)
            print("  lab: attention \(seen.attention.map(says).joined(separator: "; ")); subjects \(seen.subjects.map(says).joined(separator: "; "))")
            let answer = SmartCrop.answer(seen, size: s)
            if case .crop(let c) = answer {
                var line = "  lab: a crop: \(says(c)); the rule before: \(before(seen, s) ? "a crop" : "well framed")"
                if let v = ProcessInfo.processInfo.environment["AOK_SMARTCROP_BYHAND"]?.split(separator: ",").compactMap({ Double($0) }), v.count == 4 {
                    line += String(format: "; shares %.0f%% with the one made by hand", shared(c, CGRect(x: v[0], y: v[1], width: v[2] - v[0], height: v[3] - v[1])) * 100)
                }
                print(line)
            } else {
                print("  lab: \(answer); the rule before: \(before(seen, s) ? "a crop" : "well framed")")
            }
        }
        check(looked == names.count && now * 2 >= looked && cut == 0,
              "of \(looked) test photos \(now) get a crop (the rule before: \(was)), none cutting a subject Vision found (\(cut) do)")
        check(foxCrop.map { $0.minX > 0.2 && $0.maxX > 0.97 } ?? false,
              "the fox's crop takes the trees off its left and keeps the fox to the picture's edge" + (foxCrop.map { String(format: " (x %.2f–%.2f)", $0.minX, $0.maxX) } ?? " (no crop)"))
    }

    /// Objects adjusted on their own: the selection changes only what it covers, fading at its soft edge, and
    /// follows the picture through turns, flips, straightening, a document fix and a crop; it's kept as it was
    /// selected; it's this picture's own (not copied by Copy Edits, kept by Paste, cleared by Reset Adjustments,
    /// not part of what Extend continues); it reads edits from a later version; pending edits drop it when its
    /// selection is gone; the Adjust panel's preview darkens the rest. (`AOK_SELFTEST_ONLY=local` runs just these.)
    private static func localAdjustmentChecks(out: URL) async {
        let w = 400, h = 300
        // The object: an L shape (so a turn or flip the wrong way shows), top-down rows.
        func inObject(_ x: Int, _ y: Int) -> Bool { (60..<160).contains(x) && (40..<250).contains(y) || (160..<300).contains(x) && (190..<250).contains(y) }
        func picture(_ name: String, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> DecodedImage? {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { let c = color(x, y); let i = (y * w + x) * 4; px[i] = c.0; px[i + 1] = c.1; px[i + 2] = c.2 } }
            let url = out.appendingPathComponent(name)
            guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = ctx.makeImage(),
                  (try? ImageWriter.write(image, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil
            else { return nil }
            return try? ImageDecoder.decode(url: url, page: 0, allowHDR: false)
        }
        func rgba(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        // A gray picture with texture (so straightening's resampling has something to move), the same with the object
        // painted red (where the object is after the same edits), and the object's selection.
        func shade(_ x: Int, _ y: Int) -> UInt8 { UInt8(110 + (x / 8 + y / 8) % 2 * 20) }
        guard let gray = picture("local-gray.png", { x, y in (shade(x, y), shade(x, y), shade(x, y)) }),
              let marked = picture("local-marked.png", { x, y in inObject(x, y) ? (230, 20, 20) : (shade(x, y), shade(x, y), shade(x, y)) }),
              let selection = ObjectRemover.maskImage((0..<(w * h)).map { inObject($0 % w, $0 / w) ? 255 : 0 }, width: w, height: h),
              let path = try? SelectionStore.save(selection, size: CGSize(width: w, height: h))
        else { return check(false, "make the pictures and selection for objects adjusted on their own") }

        // Kept as it was selected (a soft mask's values aren't taken for gray levels).
        if let half = ObjectRemover.maskImage([UInt8](repeating: 128, count: 64 * 64), width: 64, height: 64),
           let halfPath = try? SelectionStore.save(half, size: CGSize(width: 64, height: 64)),
           let loaded = SelectionStore.load(halfPath) {
            let v = EditRenderer.shared.context.renderGray(loaded, bounds: loaded.extent)
            check(abs(Int(v[v.count / 2]) - 128) <= 1, "a selection is kept as it was selected (half selected stays \(v[v.count / 2]) of 255)")
        }

        var local = LocalAdjustment(mask: path)
        local.exposure = 1
        var e = EditState()
        e.localAdjustments = [local]
        // Brighter where the object is, and nothing else changed; through a turn, a flip, straightening, a document fix
        // and a crop, the brightened part is where the object went.
        let quad = Quad(topLeft: CGPoint(x: 0.04, y: 0.95), topRight: CGPoint(x: 0.92, y: 0.98),
                        bottomRight: CGPoint(x: 0.96, y: 0.06), bottomLeft: CGPoint(x: 0.03, y: 0.02))
        let shapes: [(String, (inout EditState) -> Void)] = [
            ("as taken", { _ in }),
            ("turned right and cropped", { $0.quarterTurns = 1; $0.crop = CGRect(x: 0.05, y: 0.08, width: 0.9, height: 0.8) }),
            ("turned left and flipped", { $0.quarterTurns = 3; $0.flipHorizontal = true }),
            ("straightened and cropped", { $0.straighten = 6; $0.crop = CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.85) }),
            ("corrected and turned over", { $0.perspective = quad; $0.quarterTurns = 2 }),
        ]
        for (name, shape) in shapes {
            var adjusted = e, plain = EditState(), where_ = EditState()
            shape(&adjusted); shape(&plain); shape(&where_)
            guard let a = EditRenderer.shared.renderSync(gray, edits: adjusted, maxDimension: nil)?.image,
                  let b = EditRenderer.shared.renderSync(gray, edits: plain, maxDimension: nil)?.image,
                  let m = EditRenderer.shared.renderSync(marked, edits: where_, maxDimension: nil)?.image,
                  a.width == m.width, a.height == m.height, b.width == m.width, b.height == m.height
            else { check(false, "render an object adjusted on its own in a picture \(name)"); continue }
            let (pa, pb, pm) = (rgba(a), rgba(b), rgba(m))
            var wrong = 0, object = 0, brighter = 0, changedOutside = 0
            for i in stride(from: 0, to: pa.count, by: 4) {
                let isObject = pm[i] > 200 && pm[i + 1] < 80
                let isRest = abs(Int(pm[i]) - Int(pm[i + 1])) < 6   // (gray: not the object, nor its blended edge)
                let lift = Int(pa[i + 1]) - Int(pb[i + 1])
                if isObject { object += 1; if lift > 30 { brighter += 1 } else { wrong += 1 } }
                if isRest, abs(lift) > 2 { changedOutside += 1; wrong += 1 }
            }
            let total = pa.count / 4
            check(object > total / 10 && Double(wrong) / Double(total) < 0.005,
                  "an object adjusted on its own in a picture \(name) is brightened (\(brighter) of \(object) pixels) and nothing else (\(changedOutside) changed)")
        }

        // A softly selected edge is adjusted part way.
        if let halfMask = ObjectRemover.maskImage([UInt8](repeating: 128, count: w * h), width: w, height: h),
           let halfPath = try? SelectionStore.save(halfMask, size: CGSize(width: w, height: h)) {
            var soft = EditState(), full = EditState()
            var a = LocalAdjustment(mask: halfPath); a.exposure = 1
            soft.localAdjustments = [a]
            full.exposure = 1
            if let s = EditRenderer.shared.renderSync(gray, edits: soft, maxDimension: nil)?.image,
               let f = EditRenderer.shared.renderSync(gray, edits: full, maxDimension: nil)?.image {
                let (ps, pf) = (rgba(s), rgba(f))
                let base = Int(shade(0, 0)), mid = Int(ps[1]), top = Int(pf[1])
                check(mid > base + 10 && mid < top - 10, "half selected is adjusted part way (\(base) → \(mid), all the way \(top))")
            }
        }

        // Its own, not the look's: Copy Edits leaves it, Paste keeps the picture's, Reset Adjustments takes it away,
        // and Extend's fill doesn't depend on it.
        var both = e
        both.exposure = 0.3
        check(both.adjustments.localAdjustments == nil, "Copy Edits doesn't copy an object's own adjustments")
        var pasted = both
        pasted.takeAdjustments(from: EditState())
        check(pasted.localAdjustments == e.localAdjustments && pasted.exposure == 0, "Paste Edits keeps the picture's own objects' adjustments")
        var reset = both
        reset.resetAdjustments()
        check(reset.localAdjustments == nil && reset.isIdentity, "Reset Adjustments takes objects' own adjustments away too")
        var more = both
        more.localAdjustments?[0].exposure = -0.5
        check(more.extendSourceKey == both.extendSourceKey, "Extend's fill doesn't depend on objects' own adjustments")
        var untouched = EditState()
        untouched.localAdjustments = [LocalAdjustment(mask: path)]
        check(untouched.isIdentity && !e.isIdentity, "an object selected but not yet adjusted isn't an edit")
        check(PhotosLibrary.stillOnly(e) && !PhotosLibrary.stillOnly(untouched), "a Live Photo with an object adjusted on its own saves as a still")
        var set = EditState()
        set.setLocalValue(\.shadows, 0.4, of: local.id, mask: path)
        set.setLocalValue(\.exposure, 0.2, of: local.id, mask: path)
        check(set.localAdjustments?.count == 1 && set.localValue(\.shadows, of: local.id) == 0.4 && set.localValue(\.exposure, of: local.id) == 0.2,
              "the sliders set one object's own values")

        // Saved and read back; edits from a later version (with a value this one doesn't know, and one missing) open.
        if let data = try? JSONEncoder().encode(e), let back = try? JSONDecoder().decode(EditState.self, from: data) {
            check(back == e, "an object's own adjustments are kept with the edits")
        }
        var laterLocal = LocalAdjustment(mask: path)
        laterLocal.exposure = 0.5
        var laterEdits = EditState()
        laterEdits.localAdjustments = [laterLocal]
        if let data = try? JSONEncoder().encode(laterEdits),
           var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           var locals = json["localAdjustments"] as? [[String: Any]] {
            locals[0]["clarity"] = 0.3
            locals[0]["shadows"] = nil
            json["localAdjustments"] = locals
            let later = (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? JSONDecoder().decode(EditState.self, from: $0) }
            check(later?.localAdjustments?.first?.exposure == 0.5 && later?.localAdjustments?.first?.shadows == 0,
                  "an object's adjustments from a later version open")
        }

        // Pending edits: an object whose selection is gone is dropped (the rest stays).
        let fm = FileManager.default
        let file = out.appendingPathComponent("local-pending.png").standardizedFileURL
        try? fm.removeItem(at: file)
        try? fm.copyItem(at: gray.url, to: file)
        var pending = e
        pending.exposure = 0.25
        pending.localAdjustments?.append({ var gone = LocalAdjustment(mask: out.appendingPathComponent("gone.png").path); gone.exposure = 1; return gone }())
        let storeURL = out.appendingPathComponent("LocalPendingEdits.json")
        let store = PendingEdits(fileURL: storeURL)
        let modDate = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        store.set(pending, for: file, modificationDate: modDate)
        store.flush()
        let restored = PendingEdits(fileURL: storeURL).restore(in: out, recursive: false, restrictedTo: [file])[file]
        check(restored?.localAdjustments == e.localAdjustments && restored?.exposure == 0.25,
              "pending edits keep an object's own adjustments, and drop one whose selection is gone")
        try? fm.removeItem(at: storeURL)

        // Adjust Objects finishes as Remove Objects does: Cancel leaves the picture as it was; Done saves
        // "<name> (Adjusted)", stacked on the original, which stays as it was; with its copies off, Done keeps the
        // adjustments as an edit of the picture.
        let folder = out.appendingPathComponent("adjust-objects")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("Gray.png").standardizedFileURL
        try? fm.copyItem(at: gray.url, to: photo)
        let before = try? Data(contentsOf: photo)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: photo)
        func open(_ url: URL) async -> Bool {
            model.select(url)
            for _ in 0..<100 where model.decoded?.url != url { try? await Task.sleep(for: .milliseconds(50)) }
            return model.decoded?.url == url
        }
        func adjustObject(exposure: Double) {
            model.beginAdjustingObjects()
            try? model.adjustSelection(selection, of: photo, size: CGSize(width: w, height: h))
            if let t = model.adjustTarget { model.changeObjects { $0.setLocalValue(\.exposure, exposure, of: t.id, mask: t.mask) } }
        }
        if await open(photo) {
            model.beginAdjustingObjects()
            check(model.activeTool == .selectToAdjust && model.objectSession != nil, "Adjust Objects opens on selecting an object")
            model.cancelSelectingToAdjust()
            check(model.activeTool == nil && model.objectSession == nil, "Cancel before selecting anything closes it")
            adjustObject(exposure: 1)
            check(model.activeTool == .adjustObjects && model.isAdjustingObjects && model.currentEdits.localAdjustments?.first?.exposure == 1
                  && model.edits[photo] == nil && !model.hasUnsavedEdits,
                  "the object's adjustments show on the picture as they're made, and aren't an edit until Done")
            model.undoObjectChange()
            let undone = model.currentEdits.localValue(\.exposure, of: model.adjustTarget?.id ?? UUID())
            model.redoObjectChange()
            check(undone == 0 && model.currentEdits.localAdjustments?.first?.exposure == 1, "⌘Z and ⇧⌘Z step through Adjust Objects' changes")
            model.cancelAdjustingObjects()
            check(model.edits[photo] == nil && model.activeTool == nil && model.objectSession == nil, "Cancel leaves the picture as it was")

            adjustObject(exposure: 1)
            model.finishAdjustingObjects()
            let copy = folder.appendingPathComponent("Gray (Adjusted).png")
            for _ in 0..<300 where !fm.fileExists(atPath: copy.path) || model.items.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
            check(fm.fileExists(atPath: copy.path) && (try? Data(contentsOf: photo)) == before && model.edits[photo] == nil
                  && ImageStacks.source(of: copy) == "Gray.png" && model.activeTool == nil && model.objectSession == nil,
                  "Done saves “Gray (Adjusted)”, stacked on the original, which stays as it was")
            if let c = try? ImageDecoder.decode(url: copy, page: 0, allowHDR: false), c.cgImage.width == w {
                let px = rgba(c.cgImage)
                func green(_ x: Int, _ y: Int) -> Int { Int(px[(y * w + x) * 4 + 1]) }
                check(green(100, 100) > Int(shade(100, 100)) + 30 && abs(green(350, 40) - Int(shade(350, 40))) <= 2,
                      "the copy has the object adjusted (\(shade(100, 100)) → \(green(100, 100))) and the rest as it was")
            }

            // On a picture that's been cropped and straightened, Done's copy is the whole picture with the object
            // adjusted in it, and that shape is the copy's own edit, to change later (as a retouched copy's is: see
            // the clone checks, and `EditState.copyParts`). Shown, it's what the tool showed.
            if await open(photo), let d = model.decoded {
                var shapedAs = EditState()
                shapedAs.crop = CGRect(x: 0.1, y: 0.1, width: 0.7, height: 0.8); shapedAs.straighten = 3; shapedAs.contrast = 0.2; shapedAs.vignette = 0.4
                model.setEditsDictionary(photo, shapedAs)
                adjustObject(exposure: 1)
                let working = model.currentEdits
                let asOne = EditRenderer.shared.renderSync(d, edits: working, maxDimension: nil)?.image
                model.finishAdjustingObjects()
                for _ in 0..<300 where model.currentURL == photo || model.decoded?.url != model.currentURL { try? await Task.sleep(for: .milliseconds(100)) }
                let second = model.decoded, kept = second.flatMap { model.edits[$0.url] }
                let inTwo = second.flatMap { EditRenderer.shared.renderSync($0, edits: kept ?? EditState(), maxDimension: nil)?.image }
                var worst = 999.0
                if let asOne, let inTwo, abs(asOne.width - inTwo.width) <= 1, abs(asOne.height - inTwo.height) <= 1 {
                    let (a, b) = (rgba(asOne), rgba(inTwo))
                    worst = 0
                    for cy in stride(from: 4, to: min(asOne.height, inTwo.height) - 44, by: 40) {
                        for cx in stride(from: 4, to: min(asOne.width, inTwo.width) - 44, by: 40) {
                            var sa = 0, sb = 0
                            for y in cy..<(cy + 40) { for x in cx..<(cx + 40) { sa += Int(a[(y * asOne.width + x) * 4 + 1]); sb += Int(b[(y * inTwo.width + x) * 4 + 1]) } }
                            worst = max(worst, abs(Double(sa - sb)) / 1600)
                        }
                    }
                }
                check(working.localAdjustments?.first?.exposure == 1 && second?.url.lastPathComponent == "Gray (Adjusted) 2.png"
                      && second?.cgImage.width == w && second?.cgImage.height == h
                      && kept?.crop == shapedAs.crop && kept?.straighten == 3 && kept?.vignette == 0.4 && kept?.contrast == 0 && kept?.localAdjustments == nil
                      && model.edits[photo] == shapedAs && worst < 4,
                      String(format: "Done on a cropped, straightened picture saves the whole picture adjusted (%@), its shape the copy's own edit; shown, it's as the tool showed it (%.1f of 255 apart)",
                             second.map { "\($0.cgImage.width)×\($0.cgImage.height)" } ?? "none", worst))
                model.setEditsDictionary(photo, nil)
            } else {
                check(false, "open a picture to adjust an object on, cropped")
            }

            Prefs.setBool(false, CopyOperation.adjustObjects.key)
            if await open(photo) {
                adjustObject(exposure: 0.5)
                model.finishAdjustingObjects()
                check(model.edits[photo]?.localAdjustments?.first?.exposure == 0.5 && model.activeTool == nil
                      && !fm.fileExists(atPath: folder.appendingPathComponent("Gray (Adjusted) 3.png").path),
                      "with its copies off, Done keeps the adjustments as an edit of the picture")
                model.beginAdjustingObjects()
                check(model.activeTool == .adjustObjects && model.currentAdjustTarget?.id == model.edits[photo]?.localAdjustments?.first?.id,
                      "Adjust Objects opens on the objects a picture has adjusted")
                if let t = model.currentAdjustTarget { model.changeObjects { $0.setLocalValue(\.exposure, -1, of: t.id, mask: t.mask) } }
                model.activeTool = nil   // (as moving to another picture does)
                check(model.edits[photo]?.localAdjustments?.first?.exposure == 0.5 && model.objectSession == nil,
                      "Adjust Objects put away another way is cancelled")
                model.updateEdits("Revert") { $0 = .identity }
            }
        } else {
            check(false, "open a picture for Adjust Objects")
        }

        // The Adjust panel's preview: the object as it is, the rest darkened.
        var turned = e
        turned.quarterTurns = 1
        if let preview = EditRenderer.shared.selectionPreview(gray, edits: turned, mask: path, maxDimension: 300),
           let shown = EditRenderer.shared.renderSync(gray, edits: turned, maxDimension: 300)?.image,
           let where_ = EditRenderer.shared.renderSync(marked, edits: { var t = EditState(); t.quarterTurns = 1; return t }(), maxDimension: 300)?.image,
           preview.width == shown.width, preview.height == shown.height, where_.width == shown.width {
            let (pp, ps, pm) = (rgba(preview), rgba(shown), rgba(where_))
            var same = 0, darker = 0, object = 0, rest = 0
            for i in stride(from: 0, to: pp.count, by: 4) {
                if pm[i] > 200 && pm[i + 1] < 80 { object += 1; if abs(Int(pp[i + 1]) - Int(ps[i + 1])) <= 3 { same += 1 } }
                else if abs(Int(pm[i]) - Int(pm[i + 1])) < 6 { rest += 1; if Int(pp[i + 1]) < Int(ps[i + 1]) - 30 { darker += 1 } }
            }
            check(same > object * 98 / 100 && darker > rest * 98 / 100,
                  "the Adjust panel shows which object it's adjusting (\(same) of \(object) as they are, \(darker) of \(rest) others darkened)")
        } else {
            check(false, "the Adjust panel's preview of the object it's adjusting")
        }
    }

    /// Saved presets: only a picture's adjustments are kept, on disk, under a name (the same name replaces one,
    /// whatever its case); renamed, changed and deleted; a file this version can't read is put aside, not written
    /// over. Applied, a preset replaces a picture's adjustments and leaves its own parts; on several pictures at
    /// once; and each has a preview. (`AOK_SELFTEST_ONLY=presets` runs just these.)
    private static func presetChecks(out: URL) async {
        let fm = FileManager.default
        let dir = out.appendingPathComponent("presets")
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("Presets.json")

        // What a preset keeps: the adjustments, not the picture's crop, turn, retouching or objects.
        var source = EditState()
        source.exposure = 0.3
        source.temperature = 0.25
        source.vignette = 0.4
        source.filter = .vivid
        source.filterIntensity = 0.6
        source.autoEnhance = true
        source.crop = CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6)
        source.quarterTurns = 1
        source.straighten = 3
        source.localAdjustments = [{ var l = LocalAdjustment(mask: "/nowhere.png"); l.exposure = 1; return l }()]
        let store = PresetStore(fileURL: file)
        let warm = store.save("  Warm  ", edits: source)
        check(warm.name == "Warm" && warm.edits.exposure == 0.3 && warm.edits.temperature == 0.25 && warm.edits.vignette == 0.4
              && warm.edits.filter == .vivid && warm.edits.filterIntensity == 0.6 && warm.edits.autoEnhance
              && warm.edits.crop == nil && warm.edits.quarterTurns == 0 && warm.edits.straighten == 0 && warm.edits.localAdjustments == nil,
              "a preset keeps the light, color, detail, filter and Auto, and none of the picture's own parts")
        var monoEdits = EditState()
        monoEdits.filter = .mono
        monoEdits.contrast = 0.2
        let mono = store.save("Mono", edits: monoEdits)
        check(PresetStore(fileURL: file).presets == [warm, mono], "presets are saved, and come back in the order they were made")
        check(PresetNameSheet.newName(in: store) == "Preset 3", "a new preset is offered the next free name")

        var warmer = source
        warmer.temperature = 0.5
        let replaced = store.save("warm", edits: warmer)
        check(store.presets.count == 2 && replaced.id == warm.id && store.presets.first?.edits.temperature == 0.5 && store.presets.first?.name == "warm",
              "saving under a name already used (in any case) replaces that preset, in its place")
        store.rename(mono.id, to: " Black & White ")
        check(store.preset(named: "black & white")?.id == mono.id && store.preset(named: "Black & White", except: mono.id) == nil,
              "a preset is renamed, and found by its name in any case")
        store.update(mono.id, edits: source)
        check(store.presets.last?.edits == warm.edits && store.presets.last?.name == "Black & White", "a preset takes another picture's adjustments, keeping its name")
        store.delete(warm.id)
        check(PresetStore(fileURL: file).presets.map(\.id) == [mono.id], "a deleted preset stays deleted")

        // Presets from a later version (with something this one doesn't know) open; a file it can't read is kept aside.
        if let data = try? Data(contentsOf: file), var json = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            json[0]["color"] = "blue"
            if var edits = json[0]["edits"] as? [String: Any] { edits["clarity"] = 0.3; json[0]["edits"] = edits }
            try? JSONSerialization.data(withJSONObject: json).write(to: file)
            check(PresetStore(fileURL: file).presets.first?.name == "Black & White", "presets saved by a later version open")
        }
        try? Data("not presets".utf8).write(to: file)
        let fresh = PresetStore(fileURL: file)
        fresh.save("New", edits: monoEdits)
        let aside = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("Presets (unreadable") }
        check(fresh.presets.count == 1 && aside.count == 1
              && (try? Data(contentsOf: dir.appendingPathComponent(aside[0]))) == Data("not presets".utf8),
              "a presets file that can't be read is put aside, not written over")

        // Applied: a preset in place of the picture's adjustments; the picture keeps its own parts.
        let w = 240, h = 160
        func write(_ name: String) -> URL? {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { let i = (y * w + x) * 4; px[i] = UInt8(60 + x * 150 / w); px[i + 1] = UInt8(90 + y * 100 / h); px[i + 2] = 140 } }
            let url = dir.appendingPathComponent(name).standardizedFileURL
            guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = ctx.makeImage(),
                  (try? ImageWriter.write(image, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil
            else { return nil }
            return url
        }
        guard let a = write("A.png"), let b = write("B.png") else { return check(false, "make pictures for presets") }
        let preset = AdjustmentPreset(name: "Warm", edits: source)
        let model = ViewerModel()
        model.openFolder(dir, selecting: a)
        for _ in 0..<100 where model.decoded?.url != a { try? await Task.sleep(for: .milliseconds(50)) }
        model.beginSavingPreset()
        check(model.presetNaming == nil, "nothing to save as a preset from a picture without adjustments")
        model.updateEdits("Crop") {
            $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
            $0.quarterTurns = 3
            $0.exposure = -0.5
            $0.saturation = 0.4
        }
        model.beginSavingPreset()
        if case .save(let edits)? = model.presetNaming?.kind {
            check(edits.exposure == -0.5 && edits.saturation == 0.4 && edits.crop == nil && edits.quarterTurns == 0,
                  "Save as Preset… offers the picture's adjustments alone")
        } else {
            check(false, "Save as Preset… asks for a name")
        }
        model.presetNaming = nil
        check(!preset.matches(model.currentEdits), "a preset isn't shown as the picture's before it's put on")
        model.applyPreset(preset)
        let applied = model.edits[a]
        check(applied?.exposure == 0.3 && applied?.saturation == 0 && applied?.filter == .vivid && applied?.temperature == 0.25
              && applied?.crop == CGRect(x: 0, y: 0, width: 0.5, height: 0.5) && applied?.quarterTurns == 3 && preset.matches(model.currentEdits),
              "a preset replaces the picture's adjustments, and the picture keeps its crop and turn")
        model.applyPreset(AdjustmentPreset(name: "Mono", edits: monoEdits), to: [a, b])
        check(model.edits[a]?.filter == .mono && model.edits[a]?.exposure == 0 && model.edits[a]?.crop != nil
              && model.edits[b]?.filter == .mono && model.edits[b]?.contrast == 0.2,
              "a preset goes on several pictures at once")

        // Previews: each preset on the picture.
        if let d = model.decoded {
            let previews = EditRenderer.shared.adjustmentPresetPreviews(d, edits: model.currentEdits,
                                                                        presets: [preset, AdjustmentPreset(name: "Mono", edits: monoEdits)], size: 120)
            func saturation(_ image: CGImage?) -> Int {
                guard let image, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return -1 }
                var total = 0
                for i in stride(from: 0, to: image.bytesPerRow * image.height - 4, by: 4) {
                    total += Int(max(p[i], p[i + 1], p[i + 2])) - Int(min(p[i], p[i + 1], p[i + 2]))
                }
                return total / max(1, image.width * image.height)
            }
            let colorful = saturation(previews[preset.id]), gray = saturation(previews.first { $0.key != preset.id }?.value)
            check(previews.count == 2 && previews.values.allSatisfy { max($0.width, $0.height) <= 120 } && colorful > 20 && gray < 4,
                  "each preset has a preview on the picture (color \(colorful), mono \(gray))")
        } else {
            check(false, "open a picture for presets")
        }
        model.edits.keys.forEach { model.setEditsDictionary($0, nil) }
    }

    /// Full screen with F: the picture alone, with the inspector and filmstrip put away, and everything back as
    /// it was afterwards; the grid or a panel asked for ends it; tools open over it. (The window's own part, going
    /// full screen and hiding its toolbar, needs a window: see DEVELOPMENT.md.) (`AOK_SELFTEST_ONLY=fullscreen`
    /// runs just these.)
    private static func fullScreenChecks(out: URL) async {
        let fm = FileManager.default
        let dir = out.appendingPathComponent("fullscreen")
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let w = 240, h = 160
        func write(_ name: String) -> URL? {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { let i = (y * w + x) * 4; px[i] = UInt8(60 + x * 150 / w); px[i + 1] = UInt8(90 + y * 100 / h); px[i + 2] = 140 } }
            let url = dir.appendingPathComponent(name).standardizedFileURL
            guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = ctx.makeImage(),
                  (try? ImageWriter.write(image, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil
            else { return nil }
            return url
        }
        guard let a = write("A.png"), let b = write("B.png") else { return check(false, "make pictures for full screen") }
        let model = ViewerModel()
        model.openFolder(dir, selecting: a)
        for _ in 0..<100 where model.decoded?.url != a { try? await Task.sleep(for: .milliseconds(50)) }
        guard model.currentURL == a else { return check(false, "open a picture for full screen") }

        // F and back: the panels are put away, and come back as they were.
        let strip = model.showsFilmstrip
        model.inspectorTab = .adjust
        model.showInspector = true
        model.toggleFullScreen()
        check(model.pictureOnly && !model.showInspector && !model.showsFilmstrip && model.viewMode == .viewer,
              "F shows the picture alone: the inspector and filmstrip are put away")
        model.next()
        check(model.pictureOnly && model.currentURL == b, "browsing goes on in full screen")
        model.toggleFullScreen()
        check(!model.pictureOnly && model.showInspector && model.inspectorTab == .adjust && model.showsFilmstrip == strip,
              "F again brings them back as they were")

        // From the grid: the selected picture, and back to the grid.
        model.showInspector = false
        model.viewMode = .grid
        model.toggleFullScreen()
        check(model.pictureOnly && model.viewMode == .viewer && model.currentURL == b, "F in the grid shows the selected picture")
        model.toggleFullScreen()
        check(!model.pictureOnly && model.viewMode == .grid, "and goes back to the grid")

        // The grid, or a panel, asked for: back to the window, there.
        model.viewMode = .viewer
        model.toggleFullScreen()
        model.viewMode = .grid
        check(!model.pictureOnly && model.viewMode == .grid, "the grid ends full screen")
        model.toggleFullScreen()
        model.toggleInspector(.info)
        check(!model.pictureOnly && model.showInspector && model.inspectorTab == .info && model.viewMode == .viewer,
              "a panel asked for ends full screen and shows, on the picture rather than back in the grid")

        // A panel open before, and the same one asked for in full screen: it shows (it wasn't on screen to hide).
        model.toggleFullScreen()
        model.toggleInspector(.info)
        check(!model.pictureOnly && model.showInspector, "asking for the panel that was open before shows it")

        // Tools work over the picture; the filmstrip's key waits.
        model.showInspector = false
        model.toggleFullScreen()
        model.activeTool = .crop
        check(model.pictureOnly && model.activeTool == .crop, "a tool opens over the full-screen picture")
        model.activeTool = nil
        model.toggleFullScreen()
        check(!model.pictureOnly && !model.showInspector, "and nothing is left over afterwards")

        // No picture: F leaves the window's toolbar alone.
        let empty = ViewerModel()
        empty.toggleFullScreen()
        check(!empty.pictureOnly, "with no picture open, F doesn't put the toolbar away")
    }

    /// White balance: the eyedropper makes what's clicked neutral (on a cropped photo too); Auto takes a cast out
    /// of a photo with something neutral in it, and leaves one with nothing neutral alone; presets go the right
    /// way. (`AOK_SELFTEST_ONLY=wb` runs just these.)
    private static func whiteBalanceChecks(out: URL) async {
        /// A picture whose top-down rows are filled by `color(x, y)` (sRGB bytes).
        func picture(_ name: String, width w: Int = 300, height h: Int = 200, _ color: (Int, Int) -> (Int, Int, Int)) -> DecodedImage? {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let c = color(x, y), i = (y * w + x) * 4
                    px[i] = UInt8(clamping: c.0); px[i + 1] = UInt8(clamping: c.1); px[i + 2] = UInt8(clamping: c.2)
                }
            }
            guard let provider = CGDataProvider(data: Data(px) as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
            return DecodedImage(url: out.appendingPathComponent(name), cgImage: image, isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0,
                                typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        }
        /// The rendered color (sRGB) at `p` (normalized, top-left origin) of `d` with `e`.
        func color(_ d: DecodedImage, _ e: EditState, at p: CGPoint) -> [Int] {
            guard let image = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { return [] }
            var px = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: -p.x * CGFloat(image.width) + 0.5, y: -(1 - p.y) * CGFloat(image.height) + 0.5,
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
            return px.prefix(3).map(Int.init)
        }
        func spread(_ c: [Int]) -> Int { (c.max() ?? 0) - (c.min() ?? 0) }
        func balanced(_ e: EditState, _ b: (temperature: Double, tint: Double)?) -> EditState {
            var e = e
            e.temperature = b?.temperature ?? 0
            e.tint = b?.tint ?? 0
            return e
        }
        // The eyedropper: warm gray on the left, red on the right.
        if let d = picture("wb-pick.png", { x, _ in x < 150 ? (205, 180, 140) : (200, 30, 30) }) {
            let pick = await WhiteBalance.neutral(d, edits: EditState(), at: CGPoint(x: 0.25, y: 0.5))
            let after = color(d, balanced(EditState(), pick.map { ($0.temperature, $0.tint) }), at: CGPoint(x: 0.25, y: 0.5))
            check(spread(after) <= 4, "the eyedropper makes what's clicked neutral: warm gray \(color(d, EditState(), at: CGPoint(x: 0.25, y: 0.5))) → \(after)")
        }
        // On a cropped photo, where it's clicked: warm gray on top, cool gray below, cropped to the bottom half.
        if let d = picture("wb-crop.png", { _, y in y < 100 ? (205, 180, 140) : (160, 172, 196) }) {
            var e = EditState()
            e.crop = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
            let pick = await WhiteBalance.neutral(d, edits: e, at: CGPoint(x: 0.5, y: 0.5))
            let after = color(d, balanced(e, pick.map { ($0.temperature, $0.tint) }), at: CGPoint(x: 0.5, y: 0.5))
            check(spread(after) <= 4 && (pick?.temperature ?? 0) > 0, "on a cropped photo, the eyedropper goes by what's clicked (cool gray → \(after))")
        }
        // Auto: a scene with a warm cast (a gray wall, a red chair, a green plant, texture) and one with nothing neutral.
        var seed: UInt32 = 7
        func noise() -> Int {
            seed = seed &* 1664525 &+ 1013904223
            return Int(seed >> 27) - 16
        }
        if let d = picture("wb-auto.png", { x, y in
            let n = noise()
            if x < 90 && y > 120 { return (190 + n, 40 + n, 30 + n) }   // the chair
            if x > 220 && y < 80 { return (60 + n, 150 + n, 40 + n) }   // the plant
            return (210 + n, 185 + n, 145 + n)                        // the wall, warm
        }) {
            let b = await WhiteBalance.auto(d, edits: EditState())
            let wall = color(d, balanced(EditState(), b), at: CGPoint(x: 0.5, y: 0.5))
            check(spread(wall) <= 12 && (b?.temperature ?? 0) < 0,
                  "Auto takes a warm cast out (\(b.map { String(format: "Warmth %+.2f, Tint %+.2f", $0.temperature, $0.tint) } ?? "nothing")): the wall \(wall)")
        }
        if let d = picture("wb-colorful.png", { x, _ in x < 100 ? (220, 40, 30) : x < 200 ? (30, 180, 40) : (30, 60, 220) }) {
            let b = await WhiteBalance.auto(d, edits: EditState())
            check(b == nil, "Auto leaves a photo with nothing neutral in it alone")
        }
        // Skin: natural skin is left alone; skin with a cast is brought back.
        func skin(_ r: Int, _ g: Int, _ b: Int) -> CIImage {
            CIImage(color: CIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1,
                                   colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        func hue(_ img: CIImage) -> Double {
            var px = [Float](repeating: 0, count: 4)
            EditRenderer.shared.context.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return Double(atan2(log(px[2] / px[1]), log(px[0] / px[1]))) * 180 / .pi
        }
        let natural = WhiteBalance.solve(skin(194, 150, 130), target: .skin)   // the ColorChecker's light skin
        let ghostly = skin(170, 165, 160)
        if let fixed = WhiteBalance.solve(ghostly, target: .skin) {
            let after = hue(WhiteBalance.apply(ghostly, temperature: fixed.temperature, tint: fixed.tint))
            check(natural.map { $0.temperature == 0 && $0.tint == 0 } == true && fixed.temperature > 0.2 && (-40 ... -12).contains(after),
                  String(format: "on a face, natural skin is left alone, and grayish skin is warmed to a natural hue (%.0f° → %.0f°)", hue(ghostly), after))
        } else {
            check(false, "on a face, skin is balanced")
        }

        let lamps = WhiteBalance.Light.lamps.setting, shade = WhiteBalance.Light.shade.setting, fluorescent = WhiteBalance.Light.fluorescent.setting
        check(lamps.temperature < 0 && shade.temperature > 0 && fluorescent.tint > 0,
              "presets: Indoor Lamps cools, Shade warms, Fluorescent takes green out")
    }

    /// The Adjust panel's eight colors, each changed on its own: the kernel is in the app; a color changed leaves
    /// the others and the grays exactly as they were; Saturation, Brightness and Hue each do what they say, and
    /// nothing clips; a sweep of hues stays in order whatever the settings; see-through, Display P3 and HDR
    /// pictures keep what's theirs; the settings are saved, copied, reset and kept in presets with the other
    /// adjustments; and the eyedropper names the color clicked. (`AOK_SELFTEST_ONLY=colors` runs just these.)
    private static func colorMixChecks(out: URL) async {
        let fm = FileManager.default
        let dir = out.appendingPathComponent("colors")
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!, linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let bands = ColorMix.Band.allCases

        check(ColorMix.kernel != nil, "the kernel that changes the colors is in the app")
        check(OverWhite.isAvailable && EditRenderer.canReduceNoise, "and so are the kernels that keep what's brighter than white through Brightness and Highlights, and Noise Reduction's")

        // OKLab lightness, chroma and hue (degrees) of a linear sRGB color, and back: as the kernel has them.
        func lch(_ c: [Double]) -> (L: Double, C: Double, h: Double) {
            let l = cbrt(0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2])
            let m = cbrt(0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2])
            let s = cbrt(0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2])
            let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
            var h = atan2(b, a) * 180 / .pi
            if h < 0 { h += 360 }
            return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, hypot(a, b), h)
        }
        func color(L: Double, C: Double, h: Double) -> [Double] {
            let a = C * cos(h * .pi / 180), b = C * sin(h * .pi / 180)
            let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
            let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
            return [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s]
        }
        func byte(_ v: Double) -> Int {
            let x = min(max(v, 0), 1)
            return Int(((x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055) * 255).rounded())
        }
        func light(_ v: Int) -> Double {
            let c = Double(v) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func apart(_ a: Double, _ b: Double) -> Double {
            let d = abs(a - b).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d)
        }
        func luminance(_ c: [Double]) -> Double { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }
        func saturation(_ c: [Double]) -> Double { let o = lch(c); return o.C / max(o.L, 1e-9) }

        func picture(_ name: String, _ image: CGImage, hdr: Bool = false) -> DecodedImage {
            DecodedImage(url: dir.appendingPathComponent(name), cgImage: image, isHDR: hdr, isAnimated: false, pageCount: 1, pageIndex: 0,
                         typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        }
        /// Stripes side by side, 40 pixels wide, of 8-bit colors in `space` (see-through where a color has a fourth part).
        func stripes(_ colors: [[Int]], in space: CGColorSpace) -> CGImage? {
            let sw = 40, w = colors.count * sw, h = 60
            var px = [UInt8](repeating: 255, count: w * h * 4)
            let alpha = colors.contains { $0.count > 3 }
            for y in 0..<h {
                for x in 0..<w {
                    let c = colors[x / sw], i = (y * w + x) * 4, a = c.count > 3 ? c[3] : 255
                    for k in 0..<3 { px[i + k] = UInt8(clamping: (c[k] * a + 127) / 255) }
                    px[i + 3] = UInt8(clamping: a)
                }
            }
            guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        /// A picture one color to the column, in linear sRGB (extended), 32-bit float.
        func columns(_ colors: [[Double]]) -> CGImage? {
            let w = colors.count, h = 8
            var px = [Float](repeating: 1, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = Float(colors[x][k]) } } }
            guard let provider = CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData) else { return nil }
            let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            return CGImage(width: w, height: h, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: w * 16, space: linear,
                           bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        func render(_ picture: DecodedImage, _ change: (inout EditState) -> Void = { _ in }) -> CGImage? {
            var e = EditState()
            change(&e)
            return EditRenderer.shared.renderSync(picture, edits: e, maxDimension: nil)?.image
        }
        /// The middle row of a rendered picture, `count` colors evenly spaced along it: linear sRGB (extended),
        /// not premultiplied, then how opaque.
        func row(_ image: CGImage?, _ count: Int) -> [[Double]] {
            guard let image else { return [[Double]](repeating: [0, 0, 0, 0], count: count) }
            let w = image.width
            var p = [Float](repeating: 0, count: w * 4)
            ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: w * 16,
                                          bounds: CGRect(x: 0, y: image.height / 2, width: w, height: 1), format: .RGBAf, colorSpace: linear)
            return (0..<count).map { k in
                let i = ((2 * k + 1) * w / (2 * count)) * 4, a = Double(p[i + 3])
                return a > 0 ? [Double(p[i]) / a, Double(p[i + 1]) / a, Double(p[i + 2]) / a, a] : [0, 0, 0, 0]
            }
        }
        /// The same places, as the bytes an 8-bit render holds (to see that nothing at all changed).
        func bytes(_ image: CGImage?, _ count: Int) -> [[UInt8]] {
            guard let image, image.bitsPerComponent == 8, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return [] }
            return (0..<count).map { k in
                let i = (image.height / 2) * image.bytesPerRow + ((2 * k + 1) * image.width / (2 * count)) * 4
                return [p[i], p[i + 1], p[i + 2], p[i + 3]]
            }
        }

        /// Colors (linear sRGB, extended; a fourth part is how opaque) straight through the kernel as the app has
        /// it, in float: what an 8-bit render would round off or clip is still there to see.
        func through(_ colors: [[Double]], gamut: CGColorSpace? = nil, headroom: Double = 1, _ change: (inout EditState) -> Void) -> [[Double]] {
            var e = EditState()
            change(&e)
            guard let mix = e.colorMix else { return colors.map { Array($0.prefix(3)) + [$0.count > 3 ? $0[3] : 1] } }
            return passed(colors) { mix.applied(to: $0, gamut: gamut ?? sRGB, headroom: headroom) }
        }
        /// The same colors as the kernel takes them before it changes anything (what the eyedropper reads).
        func held(_ colors: [[Double]], gamut: CGColorSpace? = nil) -> [[Double]] {
            passed(colors) { ColorMix.taken($0, gamut: gamut ?? sRGB) }
        }
        func passed(_ colors: [[Double]], _ pass: (CIImage) -> CIImage) -> [[Double]] {
            let w = min(colors.count, 2048), h = (colors.count + w - 1) / w
            var px = [Float](repeating: 0, count: w * h * 4)
            for (i, c) in colors.enumerated() {
                let a = c.count > 3 ? c[3] : 1
                for k in 0..<3 { px[i * 4 + k] = Float(c[k] * a) }
                px[i * 4 + 3] = Float(a)
            }
            let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
                                format: .RGBAf, colorSpace: linear)
            var out = [Float](repeating: 0, count: w * h * 4)
            EditRenderer.shared.context.render(pass(image), toBitmap: &out, rowBytes: w * 16,
                                               bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: linear)
            return (0..<colors.count).map { i in
                let a = Double(out[i * 4 + 3])
                return (0..<3).map { Double(out[i * 4 + $0]) / (a > 0 ? a : 1) } + [a]
            }
        }
        /// How far apart two colors look (their distance in OKLab; about 0.01 is a step that just shows in a smooth area).
        func far(_ a: [Double], _ b: [Double]) -> Double {
            let x = lch(a), y = lch(b)
            let dx = x.C * cos(x.h * .pi / 180) - y.C * cos(y.h * .pi / 180), dy = x.C * sin(x.h * .pi / 180) - y.C * sin(y.h * .pi / 180)
            return sqrt(pow(x.L - y.L, 2) + dx * dx + dy * dy)
        }

        // The panel's swatches are the colors they stand for; a gray is none; a color well between two is both.
        let swatches = bands.map { b in [b.swatch.red, b.swatch.green, b.swatch.blue].map { light(Int(($0 * 255).rounded())) } }
        func found(_ c: [Double]) -> ColorMix.Found? { ColorMix.band(of: (c[0], c[1], c[2])) }
        func told(_ f: ColorMix.Found?) -> String { f.map { $0.band.title + ($0.also.map { "+" + $0.title } ?? "") } ?? "none" }
        let between = found(color(L: 0.7, C: 0.1, h: 170)), ofSkin = found([194, 150, 130].map(light))
        check(zip(bands, swatches).allSatisfy { found($1) == ColorMix.Found(band: $0, also: nil) }
              && found([0.2, 0.2, 0.2]) == nil && found([0.00004, 0.00004, 0.0001]) == nil
              && ofSkin == ColorMix.Found(band: .orange, also: .red) && between == ColorMix.Found(band: .aqua, also: .green),
              "each swatch is the color it stands for (\(swatches.map { told(found($0)) }.joined(separator: " "))); a gray is none of them, and a color between two is told as both: a light skin (\(told(ofSkin))), a sea green (\(told(between)))")

        // Ten stripes: each color at its fullest (light, moderately colorful), a gray, and a light skin.
        let centers = bands.map { color(L: 0.7, C: 0.1, h: $0.center) }
        let gray = 8, skin = 9, n = 10
        guard centers.allSatisfy({ $0.allSatisfy { $0 >= 0 && $0 <= 1 } }),
              let striped = stripes(centers.map { $0.map(byte) } + [[128, 128, 128], [194, 150, 130]], in: sRGB) else {
            return check(false, "make a picture of the eight colors")
        }
        let d = picture("stripes.png", striped)
        let plain = render(d), plainRow = row(plain, n), plainBytes = bytes(plain, n)

        // A color taken out: gray, as light as it was; the colors two or more away, and the gray, not touched at all.
        var notes = ""
        for band in bands {
            let image = render(d) { $0[mix: band, .saturation] = -1 }
            let after = lch(row(image, n)[band.rawValue]), before = lch(plainRow[band.rawValue]), now = bytes(image, n)
            if !(after.C < 0.012 && abs(after.L - before.L) < 0.012) {
                notes += String(format: " %@ left at chroma %.3f, lightness %.3f → %.3f;", band.title, after.C, before.L, after.L)
            }
            for other in bands where min(abs(other.rawValue - band.rawValue), 8 - abs(other.rawValue - band.rawValue)) >= 2 && now[other.rawValue] != plainBytes[other.rawValue] {
                notes += " \(band.title) taken out changed \(other.title);"
            }
            if now[gray] != plainBytes[gray] { notes += " \(band.title) taken out changed the gray;" }
        }
        check(notes.isEmpty, "a color taken out is gray, as light as it was, and the gray and the colors two or more away aren't touched at all" + notes)

        // A sky deepened, every way at once: the skin under it, and the gray, exactly as they were.
        let sky = bytes(render(d) {
            for b in [ColorMix.Band.aqua, .blue, .purple] { $0[mix: b, .saturation] = 1; $0[mix: b, .brightness] = -1; $0[mix: b, .hue] = -1 }
        }, n)
        check(sky[skin] == plainBytes[skin] && sky[gray] == plainBytes[gray] && sky[ColorMix.Band.blue.rawValue] != plainBytes[ColorMix.Band.blue.rawValue],
              "the blues changed every way at once leave skin and gray exactly as they were")

        // Saturation up: more colorful, the same hue, and no stronger in its strongest part (so nothing clips).
        let blue = ColorMix.Band.blue.rawValue
        let richer = row(render(d) { $0[mix: .blue, .saturation] = 1 }, n)[blue], wasBlue = plainRow[blue]
        check(saturation(richer) > 1.3 * saturation(wasBlue) && apart(lch(richer).h, lch(wasBlue).h) < 2
              && richer.prefix(3).max()! <= wasBlue.prefix(3).max()! + 0.006,
              String(format: "Saturation up makes a color richer (%.3f → %.3f), its hue the same (%.0f° → %.0f°), and no stronger in its strongest part (%.3f → %.3f)",
                     saturation(wasBlue), saturation(richer), lch(wasBlue).h, lch(richer).h, wasBlue.prefix(3).max()!, richer.prefix(3).max()!))

        // Brightness: a stop darker, or lighter without reaching white; the same hue; nothing else moves.
        let green = ColorMix.Band.green.rawValue
        let darker = render(d) { $0[mix: .green, .brightness] = -1 }, lighter = render(d) { $0[mix: .green, .brightness] = 1 }
        let wasGreen = plainRow[green], dark = row(darker, n)[green], lit = row(lighter, n)[green]
        check(abs(luminance(dark) / luminance(wasGreen) - 0.5) < 0.03 && luminance(lit) > 1.3 * luminance(wasGreen) && lit.prefix(3).max()! < 0.999
              && apart(lch(dark).h, lch(wasGreen).h) < 2.5 && apart(lch(lit).h, lch(wasGreen).h) < 2.5
              && [darker, lighter].allSatisfy { image in
                  let now = bytes(image, n)
                  return now[gray] == plainBytes[gray] && now[ColorMix.Band.red.rawValue] == plainBytes[ColorMix.Band.red.rawValue] && now[blue] == plainBytes[blue]
              },
              String(format: "Brightness takes a color a stop down (%.2f of its light) or up (%.2f, short of white at %.3f), its hue the same, the others as they were",
                     luminance(dark) / luminance(wasGreen), luminance(lit) / luminance(wasGreen), lit.prefix(3).max()!))

        // Hue: three tenths of the way to the neighbor at the ends, as light as it was.
        let orange = ColorMix.Band.orange
        let wasOrange = lch(plainRow[orange.rawValue])
        let toYellow = lch(row(render(d) { $0[mix: .orange, .hue] = 1 }, n)[orange.rawValue])
        let toRed = lch(row(render(d) { $0[mix: .orange, .hue] = -1 }, n)[orange.rawValue])
        let up = orange.gap(to: .yellow) * ColorMix.hueReach, down = ColorMix.Band.red.gap(to: orange) * ColorMix.hueReach
        check(abs((toYellow.h - wasOrange.h) - up) < 1.5 && abs((wasOrange.h - toRed.h) - down) < 1.5
              && abs(toYellow.L - wasOrange.L) < 0.03 && abs(toRed.L - wasOrange.L) < 0.03 && toYellow.C > 0.07 && toRed.C > 0.07,
              String(format: "Hue turns a color three tenths of the way to its neighbor: orange %.0f° → %.0f° toward yellow, %.0f° toward red", wasOrange.h, toYellow.h, toRed.h))

        // Every hue, in float: whatever the settings, the hues stay in the order they were in (a gradient from
        // one color into the next can't fold over), and nothing leaves the gamut or passes white.
        let hues = stride(from: 0.0, to: 360.0, by: 0.5).map { color(L: 0.7, C: 0.1, h: $0) }
        if let image = columns(hues) {
            let sweep = picture("sweep.png", image)
            var seed: UInt32 = 11
            func random() -> Double {
                seed = seed &* 1664525 &+ 1013904223
                return Double(seed >> 8) / Double(1 << 24)
            }
            var folds = 0, lowest = 0.0, highest = 0.0, odd = 0
            for trial in 0..<14 {
                let out = row(render(sweep) { e in
                    for b in bands {
                        switch trial {
                        case 0: e[mix: b, .hue] = b.rawValue % 2 == 0 ? 1 : -1
                        case 1: e[mix: b, .hue] = b.rawValue % 2 == 0 ? -1 : 1
                        case 2: e[mix: b, .saturation] = 1
                        case 3: e[mix: b, .saturation] = 1; e[mix: b, .brightness] = 1; e[mix: b, .hue] = b.rawValue % 2 == 0 ? 1 : -1
                        default:
                            e[mix: b, .saturation] = trial < 9 ? (random() < 0.5 ? 1 : -0.8) : random() * 1.8 - 0.8
                            e[mix: b, .brightness] = trial < 9 ? (random() < 0.5 ? 1 : -1) : random() * 2 - 1
                            e[mix: b, .hue] = trial < 9 ? (random() < 0.5 ? 1 : -1) : random() * 2 - 1
                        }
                    }
                }, hues.count)
                for (i, c) in out.enumerated() {
                    if !c.allSatisfy(\.isFinite) { odd += 1; continue }
                    lowest = min(lowest, c.prefix(3).min()!)
                    highest = max(highest, c.prefix(3).max()!)
                    let next = out[(i + 1) % out.count]
                    guard lch(c).C > 0.02, lch(next).C > 0.02 else { continue }
                    var step = lch(next).h - lch(c).h
                    if step < -180 { step += 360 } else if step > 180 { step -= 360 }
                    if step < -0.2 { folds += 1 }
                }
            }
            check(folds == 0 && odd == 0 && lowest > -0.003 && highest < 1.003,
                  String(format: "over every hue and 14 settings, the hues stay in order (%d folds) and inside the picture's colors (%.4f…%.4f)", folds, lowest, highest))
        } else {
            check(false, "make a sweep of hues")
        }

        // A sky up to full blue, made richer: still in the order it was (no flat patch), none of it past white.
        let ramp = stride(from: 0.4, through: 1.0, by: 0.01).map { [0.25 * $0, 0.45 * $0, $0] }
        if let image = columns(ramp) {
            let out = row(render(picture("sky.png", image)) { $0[mix: .blue, .saturation] = 1 }, ramp.count)
            let steps = zip(out, out.dropFirst()).map { luminance($1) - luminance($0) }
            check(steps.allSatisfy { $0 > 0.0005 } && out.allSatisfy { $0.prefix(3).max()! < 1.003 }
                  && zip(out, ramp).allSatisfy { saturation($0) > 1.5 * saturation($1) && apart(lch($0).h, lch($1).h) < 0.6 },
                  String(format: "a bright sky made richer keeps its shading and stays under white (brightest %.3f; saturation %.2f → %.2f)",
                         out.map { $0.prefix(3).max()! }.max()!, saturation(ramp.last!), saturation(out.last!)))
        } else {
            check(false, "make a sky")
        }

        // No tears: colors a hair apart come out a hair apart. Strong blues one 8-bit step from each other (the
        // gamut's edge, followed at one hue, is in a different place for one than for the next, and a limit set
        // there sent them 0.035 apart: a line across a sky), and every hue by hundredths of a degree around
        // pure blue, where that is, and around yellow near white, where Brightness up meets the gamut's top.
        let neighbors: [([Int], [Int], ColorMix.Band, Double)] = [([30, 90, 255], [31, 90, 255], .blue, 1), ([0, 50, 255], [1, 50, 255], .blue, 0.25),
                                                                   ([51, 85, 160], [52, 85, 160], .blue, 1), ([0, 50, 255], [1, 50, 255], .purple, 1),
                                                                   ([82, 255, 75], [83, 255, 75], .green, 1)]
        var widest = 0.0, moved = true
        for (a, b, band, amount) in neighbors {
            let was = [a.map(light), b.map(light)], out = through(was) { $0[mix: band, .saturation] = amount }
            widest = max(widest, far(out[0], out[1]))
            if amount == 1, band != .purple, far(out[0], was[0]) < 0.004 { moved = false }
        }
        // (The furthest apart any two neighbors end: a hundredth of a degree is about 0.00005 here, so a tear of
        // the size that shows, 0.01, is two hundred times that.)
        // (Each sweep has to have colors in it: one here, of blues stronger than sRGB has at that lightness,
        // compared nothing for as long as it was there. And the yellows' never told one kernel from another,
        // 0.0002 to 0.0008 on all of them: it's the 8-bit yellows further down that tore. It stays, held to
        // what it reads.)
        var furthest = 0.0, furthestYellow = 0.0, compared = 0, fewest = Int.max
        func sweep(_ fine: [[Double]], _ changes: [(inout EditState) -> Void]) -> Double {
            var widest = 0.0, pairs = 0
            for change in changes {
                let out = through(fine, change)
                for i in 1..<fine.count where fine[i].min()! >= 0 && fine[i - 1].min()! >= 0 && fine[i].max()! <= 1 && fine[i - 1].max()! <= 1 {
                    pairs += 1
                    widest = max(widest, far(out[i], out[i - 1]))
                }
            }
            compared += pairs
            fewest = min(fewest, pairs)
            return widest
        }
        for C in [0.15, 0.2, 0.25] {
            furthest = max(furthest, sweep(stride(from: 250.0, to: 280.0, by: 0.01).map { color(L: 0.5, C: C, h: $0) },
                                           [{ $0[mix: .blue, .saturation] = 1 },
                                            { $0[mix: .purple, .saturation] = 1; $0[mix: .blue, .saturation] = 0.25 },
                                            { $0[mix: .blue, .hue] = -1; $0[mix: .purple, .hue] = 1 },
                                            { $0[mix: .blue, .brightness] = 1; $0[mix: .blue, .saturation] = 1; $0[mix: .blue, .hue] = -1 }]))
        }
        for (L, C) in [(0.93, 0.08), (0.95, 0.15), (0.9, 0.17)] {
            furthestYellow = max(furthestYellow, sweep(stride(from: 95.0, to: 125.0, by: 0.01).map { color(L: L, C: C, h: $0) },
                                                       [{ $0[mix: .yellow, .brightness] = 1 },
                                                        { e in for b in bands { e[mix: b, .brightness] = 1 } },
                                                        { e in for b in bands { e[mix: b, .brightness] = 0.3 } },
                                                        { $0[mix: .yellow, .brightness] = 1; $0[mix: .yellow, .saturation] = 1; $0[mix: .green, .hue] = -1 }]))
        }
        check(widest < 0.012 && moved && furthest < 0.004 && furthestYellow < 0.001 && compared > 15_000 && fewest > 2_000,
              String(format: "colors a hair apart come out a hair apart: strong blues one 8-bit step from each other at most %.4f apart, and among %d pairs of hues a hundredth of a degree apart (%d in the sparsest sweep), none ends more than %.4f apart around blue, %.4f around a light yellow",
                     widest, compared, fewest, furthest, furthestYellow))

        // More of a slider is never less of what it does. Saturation: strong colors, each step of the slider
        // (a boost that measured its room in steps that grew with the slider made a strong blue less saturated
        // at +100 than at +64). Brightness: the same, by lightness.
        let strong = [[24, 56, 255], [30, 90, 255], [0, 50, 255], [12, 0, 255], [7, 28, 124], [6, 24, 129], [137, 180, 255], [255, 0, 0], [0, 255, 0],
                      [255, 255, 0], [0, 255, 255], [255, 0, 255], [200, 40, 30], [40, 160, 60], [250, 254, 33], [240, 254, 180]].map { $0.map(light) }
        var fell = 0.0, dimmed = 0.0, rose = 0.0
        var lastRich = strong.map(saturation), lastLight = strong.map { lch($0).L }
        for step in 1...25 {
            let v = Double(step) / 25
            let rich = through(strong) { e in for b in bands { e[mix: b, .saturation] = v } }.map(saturation)
            let lightness = through(strong) { e in for b in bands { e[mix: b, .brightness] = v } }.map { lch($0).L }
            for i in strong.indices {
                fell = max(fell, lastRich[i] - rich[i])
                dimmed = max(dimmed, lastLight[i] - lightness[i])
            }
            if step == 25 { rose = zip(rich, strong.map(saturation)).map { $0 / $1 }.max()! }
            lastRich = rich
            lastLight = lightness
        }
        // Colors of one hue and lightness, from nearly gray out to the gamut's edge, made as rich as can be:
        // still in the order they were in (the more saturated of two doesn't come out the less).
        var swapped = 0.0, lines = 0
        for L in [0.3, 0.5, 0.7] {
            for h in stride(from: 0.0, to: 360.0, by: 3.0) {
                let line = stride(from: 0.03 * L, to: 0.4, by: 0.004 * L).map { color(L: L, C: $0, h: h) }.prefix { $0.min()! >= 0 && $0.max()! <= 1 }
                guard line.count > 3 else { continue }
                lines += 1
                let out = through(Array(line)) { e in for b in bands { e[mix: b, .saturation] = 1 } }.map(saturation)
                var most = 0.0
                for v in out {
                    swapped = max(swapped, most - v)
                    most = max(most, v)
                }
            }
        }
        // (The review's pair: the second is the more saturated, and came out the less.)
        let pair = through([[7, 28, 124], [6, 24, 129]].map { $0.map(light) }) { $0[mix: .blue, .saturation] = 1; $0[mix: .purple, .saturation] = 1 }.map { lch($0).C }
        check(fell < 0.0005 && dimmed < 0.0005 && rose > 1.2 && swapped < 0.003 && lines > 300 && pair[1] > pair[0],
              String(format: "more Saturation is never less saturated (the most any of %d strong colors fell between steps of the slider: %.4f), more Brightness never darker (%.4f), and along %d lines of one hue and lightness the richer color stays the richer (most out of order %.4f; a deep blue %.3f, a deeper one %.3f)",
                     strong.count, fell, dimmed, lines, swapped, pair[0], pair[1]))

        // Brightness up on a color that's already as strong as it can be: lighter by getting paler, the same hue,
        // nothing past white; and colors one 8-bit step from each other, at full strength and just short of it,
        // go the same way, not one over the gamut's top and the next along it (light yellows came out 0.03 to
        // 0.05 apart: red and green are level there, and which is the stronger changes from one to the next).
        let full = [[137, 180, 255], [255, 255, 0], [0, 0, 255], [255, 0, 0]].map { $0.map(light) }
        let paler = through(full) { e in for b in bands { e[mix: b, .brightness] = 1 } }
        var yellows: [[Double]] = [], pairs: [(Int, Int)] = []
        for b in stride(from: 0, through: 198, by: 18) {
            for r in [228, 236, 240, 246, 250, 253, 254, 255] {
                for g in [246, 250, 253, 254, 255] {
                    let at = yellows.count
                    yellows.append([r, g, b].map(light))
                    if r < 255 { pairs.append((at, yellows.count)); yellows.append([r + 1, g, b].map(light)) }
                    if g < 255 { pairs.append((at, yellows.count)); yellows.append([r, g + 1, b].map(light)) }
                }
            }
        }
        var steepestYellow = 0.0, widestYellow = 0.0
        let lifts: [(inout EditState) -> Void] = [{ $0[mix: .yellow, .brightness] = 1 }, { $0[mix: .green, .brightness] = 1 }, { $0[mix: .yellow, .brightness] = 0.3 },
                                                  { e in for b in bands { e[mix: b, .brightness] = 1 } }, { e in for b in bands { e[mix: b, .brightness] = 0.3 } }]
        for lift in lifts {
            let out = through(yellows, lift)
            for (i, j) in pairs {
                widestYellow = max(widestYellow, far(out[i], out[j]))
                steepestYellow = max(steepestYellow, far(out[i], out[j]) / far(yellows[i], yellows[j]))
            }
        }
        // (A full yellow is nearly as light as white already: lighter by a little. The sky has a stop's room.
        // The yellows' limits are what the gamut's top leaves: just under it a color has room to get lighter as
        // it is, at it only by paling, and the kernel eases from one to the other over a few 8-bit steps; the
        // kernel before stood at 0.022 and 9 times.)
        check(zip(paler, full).allSatisfy { lch($0).L > lch($1).L + min(0.01, (1 - lch($1).L) / 12) && saturation($0) < 0.95 * saturation($1)
                                           && apart(lch($0).h, lch($1).h) < 1 && $0.prefix(3).max()! < 1.003 && $0.prefix(3).min()! > -0.003 }
              && luminance(paler[0]) > 1.15 * luminance(full[0]) && widestYellow < 0.013 && steepestYellow < 8.5,
              String(format: "Brightness up makes a color at full strength lighter by making it paler (a sky at full blue %.2f times the light, saturation %.2f → %.2f; a full yellow's %.3f → %.3f), and among %d pairs of light yellows one 8-bit step from each other none ends more than %.4f apart (%.1f times as far as they began)",
                     luminance(paler[0]) / luminance(full[0]), saturation(full[0]), saturation(paler[0]), saturation(full[1]), saturation(paler[1]),
                     pairs.count * lifts.count, widestYellow, steepestYellow))

        // A picture in ProPhoto: its yellows at full strength under Brightness (the strongest part of a color
        // there rises and falls as the color pales, and a search for where it meets the top found a different
        // place for one color than for its neighbor), and a "color" only its numbers can make (its blue corner
        // is no light at all): taken as the nearest color there is, whichever sliders are set, and from there
        // like any other. (Left as it was, it stayed blue while everything round it went gray.)
        if let romm = CGColorSpace(name: CGColorSpace.rommrgb) {
            let own = ColorMix.rows(into: romm).map { [Double($0.x), Double($0.y), Double($0.z)] }
            func minor(_ r: Int, _ c: Int) -> Double {
                let i = [0, 1, 2].filter { $0 != r }, j = [0, 1, 2].filter { $0 != c }
                return own[i[0]][j[0]] * own[i[1]][j[1]] - own[i[0]][j[1]] * own[i[1]][j[0]]
            }
            let det = (0..<3).map { own[0][$0] * minor(0, $0) * ($0 == 1 ? -1 : 1) }.reduce(0, +)
            /// A color by its parts in ProPhoto (8-bit, as its files hold them), in linear sRGB.
            func fromRomm(_ c: [Int]) -> [Double] {
                let v = c.map { pow(Double($0) / 255, 1.8) }
                return (0..<3).map { r in (0..<3).map { k in minor(k, r) * ((r + k) % 2 == 0 ? 1 : -1) / det * v[k] }.reduce(0, +) }
            }
            func inRomm(_ c: [Double]) -> [Double] { own.map { $0[0] * c[0] + $0[1] * c[1] + $0[2] * c[2] } }
            var widestRomm = 0.0, top = 0.0, bottom = 0.0
            for b in [0, 86, 150] {
                let was = [[255, 254, b], [255, 255, b], [254, 255, b]].map(fromRomm)
                for amount in [0.3, 1.0] {
                    for band in [ColorMix.Band.yellow, .orange, .green] {
                        let out = through(was, gamut: romm) { $0[mix: band, .brightness] = amount }
                        widestRomm = max(widestRomm, far(out[0], out[1]), far(out[1], out[2]))
                        top = max(top, out.map { inRomm($0).max()! }.max()!)
                        bottom = min(bottom, out.map { inRomm($0).min()! }.min()!)
                    }
                }
            }
            let unreal = [[0, 0, 255], [0, 30, 255], [20, 0, 230]].map(fromRomm)
            /// How near a color is to being none: the least of its LMS over the greatest (the kernel takes from a fiftieth up).
            func realness(_ c: [Double]) -> Double {
                let v = [0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2], 0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2],
                         0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2]]
                return v.min()! / v.max()!
            }
            // As the kernel takes them; with a far color's slider (theirs untouched: back as they came, numbers
            // and all); with every Saturation down; and with everything set.
            let nearest = held(unreal, gamut: romm)
            let untouched = through(unreal, gamut: romm) { $0[mix: .yellow, .saturation] = 1 }
            let asCame = zip(untouched, unreal).map { now, was in zip(now, was).map { abs($0 - $1) }.max()! }.max()! < 1e-5
            let grayed = through(unreal, gamut: romm) { e in for b in bands { e[mix: b, .saturation] = -1 } }
            let pushed = through(unreal, gamut: romm) { e in
                for b in bands { e[mix: b, .saturation] = 1; e[mix: b, .brightness] = 1; e[mix: b, .hue] = b.rawValue % 2 == 0 ? 1 : -1 }
            }
            let moved = zip(nearest, unreal).map { now, was in zip(inRomm(now), inRomm(was)).map { abs($0 - $1) }.max()! }.max()!
            let taken = unreal.allSatisfy { realness($0) < 0 } && nearest.allSatisfy { realness($0) > 0.019 && inRomm($0).min()! > -0.003 } && moved < 0.12
            let grays = grayed.allSatisfy { lch($0).C < 0.004 }
            let sound = pushed.allSatisfy { $0.allSatisfy(\.isFinite) && realness($0) > -0.001 && inRomm($0).min()! > -0.003 && inRomm($0).max()! < 1.003 }
            let back = inRomm(fromRomm([255, 128, 0]))
            check(abs(back[0] - 1) < 1e-6 && abs(back[2]) < 1e-6 && widestRomm < 0.012 && top < 1.003 && bottom > -0.003 && taken && asCame && grays && sound,
                  String(format: "in a ProPhoto picture, full yellows one 8-bit step from each other end at most %.4f apart under Brightness, inside its colors (%.4f…%.4f); a number that is no color is taken as the nearest there is (%.3f of its range away, least LMS %.3f of the greatest), comes back as it was under another color's slider, goes gray with the rest (%.4f), and is a color in the picture once everything is set",
                         widestRomm, bottom, top, moved, nearest.map(realness).min()!, grayed.map { lch($0).C }.max()!))
        } else {
            check(false, "make a ProPhoto color space")
        }

        // Behind the stages that feed it, and before the ones it feeds. Warmth and Tint come first in the app
        // and, pushed far, leave strong colors with a part below zero: numbers the picture can't hold. The
        // sliders work on the color the picture can hold. Contrast and Saturation come after the colors (they
        // came before, and left many more such numbers, often no color at all: a kernel that took the numbers
        // as they came left such a color untouched, so with Contrast up a dark red stayed red under every
        // Saturation at -100, and of two neighbors one was changed and the other not. Every check above gives
        // the kernel colors from inside the gamut, and none of them saw it.)
        let fedColors: [[Int]] = [[70, 10, 55], [71, 10, 55], [200, 30, 30], [20, 30, 60], [0, 50, 255], [30, 90, 20], [230, 200, 40], [128, 128, 128]]
        if let image = stripes(fedColors, in: sRGB) {
            let fed = picture("fed.png", image)
            let before: [(inout EditState) -> Void] = [
                { $0.temperature = 1 }, { $0.temperature = -1 }, { $0.temperature = 1; $0.tint = 1 }, { $0.temperature = -1; $0.tint = -1 },
                { $0.temperature = 1; $0.tint = -1; $0.contrast = 0.5 }, { $0.temperature = -1; $0.tint = 1; $0.saturation = 1 },
                { $0.contrast = 0.1 }, { $0.contrast = 0.25 }, { $0.contrast = 0.5 }, { $0.contrast = 1 }, { $0.saturation = 1 },
                { $0.contrast = 0.5; $0.saturation = 1 }, { $0.contrast = -0.5; $0.saturation = 1 }, { $0.exposure = 1; $0.shadows = -1; $0.vibrance = 1 },
            ]
            var leastGray = 0, cases = 0
            for other in before {
                let out = bytes(render(fed) { e in
                    other(&e)
                    for b in bands { e[mix: b, .saturation] = -1 }
                }, fedColors.count)
                cases += out.count
                for c in out { leastGray = max(leastGray, Int(c.prefix(3).max()!) - Int(c.prefix(3).min()!)) }
            }
            // Two neighbors, one 8-bit step apart: they stay neighbors, with Warmth and Tint before the colors
            // and with Contrast after them.
            var widestFed = 0, changed = false
            for other: (inout EditState) -> Void in [{ $0.contrast = 0.1 }, { $0.temperature = -1; $0.tint = -1 }, { $0.temperature = 1; $0.tint = 1; $0.contrast = 0.3 }] {
                let plainFed = bytes(render(fed, other), fedColors.count)
                guard plainFed.count == fedColors.count else { widestFed = 255; break }
                let plainGap = (0..<3).map { abs(Int(plainFed[0][$0]) - Int(plainFed[1][$0])) }.max()!
                for change: (inout EditState) -> Void in [{ e in for b in bands { e[mix: b, .saturation] = 1 } }, { e in for b in bands { e[mix: b, .brightness] = 1 } },
                                                          { e in for b in bands { e[mix: b, .saturation] = 1; e[mix: b, .brightness] = 1 } },
                                                          { e in for b in bands { e[mix: b, .hue] = 1 } }, { e in for b in bands { e[mix: b, .saturation] = -0.5 } },
                                                          { e in for b in bands { e[mix: b, .saturation] = -0.05 } }, { e in for b in bands { e[mix: b, .brightness] = 0.05 } }] {
                    let out = bytes(render(fed) { e in other(&e); change(&e) }, fedColors.count)
                    guard out.count == fedColors.count else { widestFed = 255; break }
                    for k in 0..<3 { widestFed = max(widestFed, abs(Int(out[0][k]) - Int(out[1][k])) - plainGap) }
                    if out[0] != plainFed[0] { changed = true }
                }
            }
            // And the eyedropper there: the color the sliders go by. Contrast and Saturation, which come after,
            // don't change which that is: a red is still one of the reds with Saturation all the way down.
            var raised = EditState()
            raised.contrast = 0.1
            let shown = await ColorMix.band(in: fed, edits: raised, at: CGPoint(x: 0.5 / Double(fedColors.count), y: 0.5)).found
            raised.contrast = 1
            let onRed = await ColorMix.band(in: fed, edits: raised, at: CGPoint(x: 2.5 / Double(fedColors.count), y: 0.5)).found
            raised.saturation = -1
            let onGrayedRed = await ColorMix.band(in: fed, edits: raised, at: CGPoint(x: 2.5 / Double(fedColors.count), y: 0.5)).found
            var cooled = EditState()
            cooled.temperature = -1
            cooled.tint = 1
            let onCooled = await ColorMix.band(in: fed, edits: cooled, at: CGPoint(x: 7.5 / Double(fedColors.count), y: 0.5)).found
            // With the picture's own Saturation all the way down, a color's Brightness decides the gray it
            // leaves (a colored filter on the lens, for black and white), and the other colors' grays stay.
            var tone = (darker: 255, others: 0, gray: 0)
            for gray: (inout EditState) -> Void in [{ $0.saturation = -1 }, { $0.filter = .mono }] {
                let grayed = bytes(render(fed, gray), fedColors.count)
                let blueDown = bytes(render(fed) { gray(&$0); $0[mix: .blue, .brightness] = -1 }, fedColors.count)
                guard grayed.count == fedColors.count, blueDown.count == fedColors.count else { tone.darker = 0; break }
                tone.darker = min(tone.darker, Int(grayed[4][1]) - Int(blueDown[4][1]))
                tone.gray = max(tone.gray, Int(blueDown[4].prefix(3).max()!) - Int(blueDown[4].prefix(3).min()!))
                tone.others = max(tone.others, [2, 5, 6, 7].map { i in (0..<3).map { abs(Int(grayed[i][$0]) - Int(blueDown[i][$0])) }.max()! }.max()!)
            }
            check(tone.darker >= 15 && tone.gray <= 1 && tone.others <= 1,
                  "with the picture's Saturation at -100, and with the Mono filter, Blue's Brightness all the way down makes the gray a blue leaves darker (by \(tone.darker) of 255 at least, still gray to within \(tone.gray)) and leaves the red's, the green's, the yellow's and the gray's as they were (within \(tone.others))")
            check(cases == before.count * fedColors.count && leastGray <= 1 && widestFed <= 3 && changed && shown != nil && onRed?.band == ColorMix.Band.red
                  && onGrayedRed?.band == ColorMix.Band.red && onCooled != nil,
                  "with Warmth and Tint before the colors (which leave numbers the picture can't hold) and Contrast and Saturation after: every Saturation at -100 leaves only grays (parts at most \(leastGray) apart, \(cases) colors); two dark neighbors stay neighbors (at most \(widestFed) further apart in a part); and the eyedropper finds the color the sliders go by (\(shown?.band.title ?? "none"), \(onRed?.band.title ?? "none"); a red under Saturation -100: \(onGrayedRed?.band.title ?? "none"); a gray made cool: \(onCooled?.band.title ?? "none"))")
        } else {
            check(false, "make a picture of dark and strong colors")
        }

        // The rest of the picture, with the rest of the panel on. A color's slider changes that color: every
        // other pixel comes out as it did without it, whatever else is set, before the row or after it. (When
        // the colors were changed after Contrast and Saturation, the kernel's first step, on every pixel once
        // any slider was off zero, put what those two had left below zero at zero, and what follows, Sharpness,
        // Noise Reduction, a filter, worked from different numbers: moving the greens' slider in a picture with
        // no green in it changed its reds, blues and blacks. No check rendered a color's slider together with
        // anything after it.)
        let restColors: [[Int]] = [[200, 30, 30], [20, 30, 60], [0, 50, 255], [70, 10, 55], [150, 20, 20], [128, 128, 128], [40, 40, 40],
                                   [12, 12, 12], [245, 245, 245], [90, 20, 120]]
        if let image = stripes(restColors, in: sRGB) {
            let rest = picture("rest.png", image)
            /// Every byte of an 8-bit render.
            func all(_ image: CGImage?) -> [UInt8] {
                guard let image, image.bitsPerComponent == 8, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return [] }
                return Array(UnsafeBufferPointer(start: p, count: image.bytesPerRow * image.height))
            }
            let others: [(String, (inout EditState) -> Void)] = [
                ("Contrast, Sharpness", { $0.contrast = 0.3; $0.sharpness = 0.5 }),
                ("Contrast, Noise Reduction", { $0.contrast = 0.3; $0.noiseReduction = 0.5 }),
                ("Contrast, Sepia", { $0.contrast = 0.3; $0.filter = .sepia }),
                ("Contrast +100, Sepia", { $0.contrast = 1; $0.filter = .sepia }),
                ("Contrast -100, Cool", { $0.contrast = -1; $0.filter = .cool }),
                ("Saturation, Mono at half", { $0.saturation = 0.5; $0.filter = .mono; $0.filterIntensity = 0.5 }),
                ("Saturation +100, Warm", { $0.saturation = 1; $0.filter = .warm }),
                ("Contrast, Saturation, Vibrance, Sharpness, Vivid", { $0.contrast = 0.3; $0.saturation = 0.3; $0.vibrance = 0.5; $0.sharpness = 0.5; $0.filter = .vivid }),
                ("Warmth +100, Contrast, Sharpness", { $0.temperature = 1; $0.contrast = 0.3; $0.sharpness = 0.5 }),
                ("Warmth -100, Tint +100, Sepia", { $0.temperature = -1; $0.tint = 1; $0.filter = .sepia }),
                ("Warmth +100, Tint +100, Saturation, Noise Reduction", { $0.temperature = 1; $0.tint = 1; $0.saturation = 0.5; $0.noiseReduction = 0.5 }),
                ("Exposure, Shadows, Highlights, Dramatic", { $0.exposure = 1; $0.shadows = 0.5; $0.highlights = -0.5; $0.filter = .dramatic }),
                ("Exposure -1, Brightness, Shadows -100, Sharpness", { $0.exposure = -1; $0.brightness = 0.5; $0.shadows = -1; $0.sharpness = 1 }),
                ("Vibrance +100, Vignette, Chrome at half", { $0.vibrance = 1; $0.vignette = 0.5; $0.filter = .chrome; $0.filterIntensity = 0.5 }),
            ]
            // A color the picture has none of: nothing at all changes. (Reds, blues, purples and grays are two
            // or more colors from green, and stay so under these white balances: Tint toward green would make
            // the grays green, and the greens' sliders theirs.)
            var worstAbsent = 0, compared = 0, changedBy: [String] = []
            for (name, other) in others {
                let without = all(render(rest, other))
                let with = all(render(rest) { e in other(&e); e[mix: .green, .saturation] = 1; e[mix: .green, .brightness] = -1; e[mix: .green, .hue] = 1 })
                guard !without.isEmpty, without.count == with.count else { worstAbsent = 255; changedBy.append(name); break }
                compared += without.count / 4
                let d = zip(without, with).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
                worstAbsent = max(worstAbsent, d)
                if d > 1 { changedBy.append("\(name): \(d)") }
            }
            // A color it has, changed: the stripes of the other colors, away from their edges (Sharpness and
            // Noise Reduction mix a stripe's edge with its neighbor, which may be a red), are as they were.
            // (Not under Warmth or Tint, which make reds of the grays: the colors are judged after those.)
            var worstOther = 0, redsChanged = 0, settings = 0
            for (name, other) in others where !name.contains("Warmth") {
                settings += 1
                let without = bytes(render(rest, other), restColors.count)
                let with = bytes(render(rest) { e in other(&e); e[mix: .red, .saturation] = -0.5; e[mix: .red, .brightness] = 0.5 }, restColors.count)
                guard without.count == restColors.count, with.count == restColors.count else { worstOther = 255; changedBy.append(name); break }
                var d = 0
                for k in [1, 2, 5, 6, 7, 8, 9] { for c in 0..<3 { d = max(d, abs(Int(without[k][c]) - Int(with[k][c]))) } }
                worstOther = max(worstOther, d)
                if d > 1 { changedBy.append("the reds' with \(name): \(d)") }
                if without[0] != with[0] { redsChanged += 1 }
            }
            check(worstAbsent <= 1 && worstOther <= 1 && compared > 14 * 20_000 && redsChanged == settings && settings >= 10,
                  "a color's slider leaves the rest of the picture as it was, with the rest of the panel on (\(others.count) settings: Contrast, Saturation, Warmth, Sharpness, Noise Reduction, filters): the greens' sliders in a picture with no green change nothing (at most \(worstAbsent) of 255, \(compared) pixels), and the reds' leave the other colors (at most \(worstOther))\(changedBy.isEmpty ? "" : "; changed: " + changedBy.joined(separator: "; "))")
        } else {
            check(false, "make a picture of colors with no green")
        }

        // Black, and nothing at all (a see-through pixel has no color to go by): as they were, whatever the settings.
        let none = through([[0, 0, 0], [0, 0, 0, 0], [0.00001, 0, 0.00002]]) { e in
            for b in bands { e[mix: b, .saturation] = 1; e[mix: b, .brightness] = 1; e[mix: b, .hue] = b.rawValue % 2 == 0 ? 1 : -1 }
        }
        check(none.allSatisfy { $0.allSatisfy(\.isFinite) } && none[0].prefix(3).allSatisfy { abs($0) < 1e-6 } && none[0][3] == 1
              && none[1].allSatisfy { $0 == 0 } && none[2].prefix(3).allSatisfy { abs($0) < 1e-4 },
              "black stays black and a see-through pixel stays nothing, whatever the settings")

        // A see-through color: changed like an opaque one, and as see-through as it was.
        if let image = stripes([centers[blue].map(byte) + [128], centers[blue].map(byte) + [255], [128, 128, 128, 128]], in: sRGB) {
            let glass = picture("glass.png", image)
            let out = row(render(glass) { $0[mix: .blue, .saturation] = -1 }, 3), was = row(render(glass), 3)
            check(abs(out[0][3] - was[0][3]) < 0.005 && abs(was[0][3] - 0.5) < 0.01 && lch(out[0]).C < 0.02 && abs(lch(out[0]).L - lch(out[1]).L) < 0.02
                  && abs(out[2][3] - was[2][3]) < 0.005 && zip(out[2], was[2]).allSatisfy { abs($0 - $1) < 0.005 },
                  String(format: "a see-through color changes like an opaque one and stays as see-through (%.2f)", out[0][3]))
        } else {
            check(false, "make a see-through picture")
        }

        // Display P3: a red only P3 has passes through a change to the blues; a green goes out to P3's edge, not sRGB's.
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3), let image = stripes([[255, 0, 0], [90, 180, 90], [128, 128, 128]], in: p3) {
            let wide = picture("p3.png", image)
            let was = bytes(render(wide), 3)
            let blues = bytes(render(wide) { $0[mix: .blue, .saturation] = 1; $0[mix: .blue, .brightness] = 1; $0[mix: .blue, .hue] = 1 }, 3)
            let greener = render(wide) { $0[mix: .green, .saturation] = 1 }
            let out = row(greener, 3)[1], before = row(render(wide), 3)[1], held = bytes(greener, 3)
            check(!was.isEmpty && was[0] == [255, 0, 0, 255] && blues[0] == was[0] && blues[2] == was[2]
                  && saturation(out) > 1.3 * saturation(before) && out.prefix(3).min()! < -0.01 && held[2] == was[2],
                  String(format: "in a Display P3 picture, a red only P3 has is left alone by the blues, and a green made richer goes beyond sRGB (%.3f; %d %d %d in P3)",
                         out.prefix(3).min()!, held.count > 1 ? Int(held[1][0]) : -1, held.count > 1 ? Int(held[1][1]) : -1, held.count > 1 ? Int(held[1][2]) : -1))
            // But not beyond P3: in float, in P3's own primaries, where an 8-bit render would have clipped it anyway.
            let own = ColorMix.rows(into: p3)
            func inP3(_ c: [Double]) -> [Double] { own.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] } }
            let greens = stride(from: 0.2, through: 1.0, by: 0.05).map { k in [before[0] * k + 0.02 * (1 - k), before[1] * k, before[2] * k + 0.02 * (1 - k)] }
            let pushed = through(greens, gamut: p3) { e in for b in [ColorMix.Band.yellow, .green, .aqua] { e[mix: b, .saturation] = 1 } }
            let lowest = pushed.map { inP3($0).min()! }.min()!, beyond = pushed.map { $0.prefix(3).min()! }.min()!
            check(greens.allSatisfy { inP3($0).min()! >= 0 } && lowest > -0.002 && beyond < -0.01,
                  String(format: "greens made richer in a Display P3 picture stay inside P3 (lowest part %.4f there) while going beyond sRGB (%.3f)", lowest, beyond))
        } else {
            check(false, "make a Display P3 picture")
        }

        // HDR: colors brighter than white keep their brightness through a change to another color, and through
        // their own (measured in the picture's own primaries, where the kernel holds the strongest part).
        let bright = [color(L: 0.7, C: 0.1, h: ColorMix.Band.blue.center).map { $0 * 3.5 }, color(L: 0.7, C: 0.15, h: ColorMix.Band.red.center).map { $0 * 3 },
                      [3.0, 3.0, 3.0], [0.1, 0.5, 0.1]]
        if let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ), let image = columns(bright),
           let hdr = ImageDecoder.ciContext.createCGImage(CIImage(cgImage: image), from: CGRect(x: 0, y: 0, width: bright.count, height: 8), format: .RGBAh, colorSpace: pq) {
            let photo = picture("hdr.png", hdr, hdr: true)
            let own = ColorMix.rows(into: pq)
            func top(_ c: [Double]) -> Double { own.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] }.max()! }
            // (To a step of the half-float PQ they're kept in: with the kernel in the chain, Core Image rounds at another place.)
            func same(_ a: [Double], _ b: [Double]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 0.01 * max(1, abs($1)) } }
            let was = row(render(photo), 4)
            let noRed = row(render(photo) { $0[mix: .red, .saturation] = -1 }, 4)
            let bluer = row(render(photo) { $0[mix: .blue, .saturation] = 1 }, 4)
            let lifted = row(render(photo) { $0[mix: .blue, .brightness] = 1 }, 4)
            // (The ceiling is the one the app renders with; and the kernel keeps to whichever it is given.)
            let ceiling = ColorMix.headroom(of: photo)
            let under = [bright[0].map { $0 * 1.9 / top(bright[0]) }]
            let capped = through(under, gamut: pq, headroom: 2) { $0[mix: .blue, .brightness] = 1 }
                + through(under, gamut: pq, headroom: 2) { $0[mix: .blue, .saturation] = 1; $0[mix: .blue, .brightness] = 1 }
                + through(under, gamut: pq, headroom: 4) { $0[mix: .blue, .brightness] = 1 }
            let parts = [top(was[0]) > 2 && top(was[1]) > 1.5,
                         same(noRed[0], was[0]) && same(noRed[2], was[2]) && same(noRed[3], was[3]),
                         saturation(noRed[1]) < 0.02 && abs(lch(noRed[1]).L - lch(was[1]).L) < 0.01 && luminance(noRed[1]) > 1,
                         saturation(bluer[0]) > 1.2 * saturation(was[0]) && abs(top(bluer[0]) - top(was[0])) < 0.02 && same(bluer[1], was[1]),
                         top(lifted[0]) > 1.15 * top(was[0]) && top(lifted[0]) < ceiling * 1.003 && same(lifted[1], was[1]) && same(lifted[2], was[2]),
                         top(capped[0]) < 2.006 && top(capped[1]) < 2.006 && top(capped[0]) > 1.9 && top(capped[2]) > 2.1]
            check(!parts.contains(false),
                  String(format: "in an HDR picture, colors brighter than white stay that bright: a blue at %.2f is %.2f made richer, %.2f made lighter (the picture's ceiling %.2f; one at 1.90 is %.3f under a ceiling of 2, %.3f under one of 4); a red taken out is a gray as light (%.2f)%@",
                         top(was[0]), top(bluer[0]), top(lifted[0]), ceiling, top(capped[0]), top(capped[2]), luminance(noRed[1]), parts.contains(false) ? " \(parts)" : ""))
            // And with Contrast and Saturation there too: dark, strong colors, and a bright gray. (Those two came
            // before the colors once, and left these with parts below zero even in this picture's wide
            // primaries, numbers that are no color: the kernel of that time left 0.27 of chroma here. They come
            // after now, and what was made gray stays gray under them.)
            let deep = [[0.25, 0.02, 0.02], [0.02, 0.03, 0.3], [0.1, 0.5, 0.1], [3.0, 3.0, 3.0]]
            if let image = columns(deep),
               let deepHDR = ImageDecoder.ciContext.createCGImage(CIImage(cgImage: image), from: CGRect(x: 0, y: 0, width: deep.count, height: 8), format: .RGBAh, colorSpace: pq) {
                let fedPhoto = picture("hdr-fed.png", deepHDR, hdr: true)
                let fedHDR = row(render(fedPhoto) { e in e.contrast = 0.5; e.saturation = 0.5 }, 4)
                let drained = row(render(fedPhoto) { e in
                    e.contrast = 0.5
                    e.saturation = 0.5
                    for b in bands { e[mix: b, .saturation] = -1 }
                }, 4)
                let chroma = drained.map { lch(Array($0.prefix(3))).C }.max()!, colorful = fedHDR.prefix(3).map { lch(Array($0.prefix(3))).C }.min()!
                check(chroma < 0.01 && colorful > 0.1 && luminance(drained[3]) > 2.5 && abs(luminance(drained[3]) - luminance(fedHDR[3])) < 0.05,
                      String(format: "in an HDR picture with Contrast and Saturation up, every Saturation at -100 leaves only grays of dark strong colors (chroma %.2f and up before, %.4f at most after), a bright gray as bright as it was (%.2f)",
                             colorful, chroma, luminance(drained[3])))
            } else {
                check(false, "make an HDR picture of dark colors")
            }
        } else {
            check(false, "make an HDR picture")
        }

        // Where a gamut ends, found two ways: by the space's linear twin, and (for a space that has none) by
        // where its primaries and white are. The same rows for every space that has both.
        var rowsApart = 0.0, both = 0
        for id in [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998, CGColorSpace.itur_2020, CGColorSpace.rommrgb,
                   CGColorSpace.displayP3_PQ, CGColorSpace.displayP3_HLG, CGColorSpace.itur_2100_PQ, CGColorSpace.itur_2100_HLG] {
            guard let space = CGColorSpace(name: id), let twin = ColorMix.rows(byLinearized: space), let own = ColorMix.rows(byPrimariesOf: space) else { continue }
            both += 1
            for (a, b) in zip(twin, own) { rowsApart = max(rowsApart, abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z)) }
        }
        check(both == 9 && rowsApart < 0.0005, String(format: "where a gamut ends is found the same from a color space's primaries as from its linear twin (%d spaces, at most %.5f apart)", both, rowsApart))

        // An HDR photo as a phone makes it: a standard picture with a gain map. Decoded as HDR it's in a color
        // space with no name, that photo's own, which macOS can't make linear; the gamut's rows fell back to
        // sRGB's for it, so any color's slider cut such a photo's colors to sRGB and a boost stopped at sRGB's
        // edge. (The HDR picture above is in a named space, which has a linear twin: no check had a photo of
        // this kind, the kind people take.)
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3), let wide = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) {
            let own = ColorMix.rows(into: p3)
            func inP3(_ c: [Double]) -> [Double] { own.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] } }
            var kinds: [String] = [], made = 0, rowsOff = 0.0, lowest = 0.0, beyond = -10.0, richer = 10.0, asWas = 0.0
            // (Which kind of space a photo decodes to goes by what's in it; ramps like these, up to these many
            // times white, give the kind with no name and no linear twin on macOS 27, and 3 the named kind.)
            for peak in [2.0, 3.0, 4.5] {
                // Four bands, each a ramp from black up to `peak` times white: white, an orange, a blue, a green.
                let w = 256, h = 64
                let bandColors: [[Float]] = [[1, 1, 1], [1, 0.25, 0.1], [0.1, 0.35, 1], [0.2, 1, 0.3]]
                var px = [Float](repeating: 1, count: w * h * 4)
                for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = bandColors[y * 4 / h][k] * Float(x) / Float(w - 1) * Float(peak) } } }
                let hdrImage = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
                                       format: .RGBAf, colorSpace: wide)
                let sdr = hdrImage.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                                              "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
                let url = dir.appendingPathComponent("gainmap-\(peak).heic")
                guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: sdr, to: url, format: .RGBA8, colorSpace: p3, options: [.hdrImage: hdrImage])) != nil,
                      let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true), photo.isHDR, photo.cgImage.width == w else { continue }
                made += 1
                let space = EditRenderer.shared.outputColorSpace(for: photo)
                kinds.append(space.name == nil ? (ColorMix.rows(byLinearized: space) == nil ? "no name, no linear twin" : "no name") : "named")
                for (a, b) in zip(ColorMix.rows(into: space), own) { rowsOff = max(rowsOff, abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z)) }
                /// A rendered picture's pixels, linear sRGB (extended).
                func floats(_ image: CGImage?) -> [Float] {
                    var p = [Float](repeating: 0, count: w * h * 4)
                    guard let image else { return p }
                    ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                                  format: .RGBAf, colorSpace: linear)
                    return p
                }
                func at(_ p: [Float], _ x: Int, _ band: Int) -> [Double] { let i = ((band * h / 4 + h / 8) * w + x) * 4; return (0..<3).map { Double(p[i + $0]) } }
                let was = floats(render(photo)), greener = floats(render(photo) { $0[mix: .green, .saturation] = 1 })
                let reds = floats(render(photo) { $0[mix: .red, .saturation] = 1; $0[mix: .red, .brightness] = -1 })
                // The green band is the one that's greenest, whichever way up the picture was written.
                let green = (0..<4).max { a, b in let p = at(was, w / 2, a), q = at(was, w / 2, b); return p[1] - p[0] - p[2] < q[1] - q[0] - q[2] }!
                // A green under white (45 hundredths of it), which Display P3 has room to make richer and sRGB hasn't.
                let x = Int((0.45 / peak * Double(w - 1)).rounded()), before = at(was, x, green), after = at(greener, x, green)
                lowest = min(lowest, inP3(after).min()!)
                beyond = max(beyond, after.min()!)
                richer = min(richer, saturation(after) / max(saturation(before), 1e-9))
                // The reds' sliders: the green, blue and white bands as they were (the orange one is theirs).
                for band in 0..<4 where at(was, w / 2, band)[0] <= at(was, w / 2, band)[1] * 1.05 {
                    for x in stride(from: 8, to: w, by: 8) {
                        let a = at(was, x, band), b = at(reds, x, band)
                        for c in 0..<3 { asWas = max(asWas, abs(a[c] - b[c]) / max(1, abs(a[c]))) }
                    }
                }
            }
            if made == 0 {
                print("  • an HDR photo with a gain map couldn't be made or isn't decoded as HDR here: its colors not checked")
            } else {
                check(rowsOff < 0.002 && beyond < -0.01 && lowest > -0.003 && richer > 1.2 && asWas < 0.01,
                      String(format: "an HDR photo with a gain map (%d made; decoded into a space that is: %@) is kept in its own gamut, Display P3's (rows at most %.4f off): its green made richer goes beyond sRGB (%.3f) and not beyond P3 (%.4f), %.2f times as saturated; and the reds' sliders leave the other colors as they were (%.4f)",
                             made, kinds.joined(separator: "; "), rowsOff, beyond, lowest, richer, asWas))
            }
        } else {
            check(false, "make Display P3 color spaces")
        }

        // The settings: none that shows is none at all; they're saved and read back, and read from other versions.
        var e = EditState()
        e[mix: .blue, .saturation] = 0.004
        let hair = e.isIdentity && !e.hasAdjustments
        e[mix: .blue, .saturation] = 0.3
        e[mix: .green, .hue] = -2
        let shows = !e.isIdentity && e.hasAdjustments && e[mix: .green, .hue] == -1 && e.colorMix?.isChanged(.blue) == true && e.colorMix?.isChanged(.red) == false
        var cleared = e
        cleared[mix: .blue, .saturation] = 0
        cleared.resetColor(.green)
        var emptied = e
        emptied.resetColor(.blue)
        emptied.resetColor(.green)
        emptied.resetColor(.red)
        var zeroed = e
        zeroed[mix: .blue, .saturation] = 0
        zeroed[mix: .green, .hue] = 0
        check(hair && shows && cleared.isIdentity && cleared.colorMix == nil && zeroed.colorMix == nil && emptied == EditState(),
              "a color's sliders within a hair of zero aren't an edit; put back to zero, or reset color by color, no edit is left")
        let coder = JSONEncoder(), reader = JSONDecoder()
        let saved = try? coder.encode(e), plainJSON = (try? coder.encode(EditState())).flatMap { String(data: $0, encoding: .utf8) } ?? "colorMix"
        var other: EditState?
        if let saved, var json = (try? JSONSerialization.jsonObject(with: saved)) as? [String: Any] {
            json["colorMix"] = ["saturation": [2, -3, 0.5], "tone": [1]]
            other = (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? reader.decode(EditState.self, from: $0) }
        }
        check(saved.flatMap { try? reader.decode(EditState.self, from: $0) } == e && !plainJSON.contains("colorMix")
              && other?.colorMix?.saturation == [1, -1, 0.5, 0, 0, 0, 0, 0] && other?.colorMix?.hue == [Double](repeating: 0, count: 8),
              "the colors' settings are saved with the edits and read back; edits saved before there were any, or by another version, still open")

        // With the other adjustments: reset, copied, taken, and kept in a preset; the picture's own parts aside.
        e.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        var reset = e
        reset.resetAdjustments()
        var taker = EditState()
        taker.quarterTurns = 1
        taker[mix: .red, .brightness] = 0.5
        taker.takeAdjustments(from: e)
        let store = PresetStore(fileURL: dir.appendingPathComponent("Presets.json"))
        let preset = store.save("Deep Sky", edits: e)
        check(reset.colorMix == nil && reset.crop == e.crop && e.adjustments.colorMix == e.colorMix && e.adjustments.crop == nil
              && taker.colorMix == e.colorMix && taker.quarterTurns == 1
              && preset.edits.colorMix == e.colorMix && PresetStore(fileURL: dir.appendingPathComponent("Presets.json")).presets.first?.edits.colorMix == e.colorMix
              && preset.matches(taker),
              "the colors' settings are reset, copied and kept in presets with the other adjustments")

        // The eyedropper: the color where it's clicked, on the picture as it's shown (cropped here); a color already
        // taken out is still found; and it's the color after the white balance that counts.
        func spot(_ column: Int, of count: Int = n) -> CGPoint { CGPoint(x: (Double(column) + 0.5) / Double(count), y: 0.5) }
        var picked: [ColorMix.Found?] = []
        for band in bands { picked.append(await ColorMix.band(in: d, edits: EditState(), at: spot(band.rawValue)).found) }
        var cropped = EditState()
        cropped.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        cropped[mix: .blue, .saturation] = -1
        let inCrop = await ColorMix.band(in: d, edits: cropped, at: spot(0, of: 5)).found
        let onGray = await ColorMix.band(in: d, edits: EditState(), at: spot(gray))
        var warm = EditState()
        warm.temperature = 0.8
        let warmed = await ColorMix.band(in: d, edits: warm, at: spot(gray)).found
        check(zip(bands, picked).allSatisfy { $1 == ColorMix.Found(band: $0, also: nil) } && inCrop?.band == .blue && onGray == .gray
              && (warmed?.band == .orange || warmed?.band == .yellow),
              "the eyedropper finds each color where it's clicked, on a cropped picture too; a gray is none, until Warmth has made it one (\(warmed?.band.title ?? "none"))")

        // Up and down as well as across (the stripes above are the same all the way down): four colors in the
        // picture's quarters, the bottom right one see-through, the picture then turned a quarter.
        let corners: [[Int]] = [centers[0].map(byte) + [255], centers[3].map(byte) + [255], centers[5].map(byte) + [255], [0, 0, 0, 0]]
        var quarterBytes = [UInt8](repeating: 0, count: 80 * 60 * 4)
        for y in 0..<60 { for x in 0..<80 { for k in 0..<4 { quarterBytes[(y * 80 + x) * 4 + k] = UInt8(corners[(y < 30 ? 0 : 2) + (x < 40 ? 0 : 1)][k]) } } }
        if let provider = CGDataProvider(data: Data(quarterBytes) as CFData),
           let image = CGImage(width: 80, height: 60, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 320, space: sRGB,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) {
            let q = picture("quarters.png", image)
            func at(_ x: Double, _ y: Double, _ e: EditState = EditState()) async -> ColorMix.Picked { await ColorMix.band(in: q, edits: e, at: CGPoint(x: x, y: y)) }
            // (y up: 0.75 is the top half.)
            let topLeft = await at(0.25, 0.75), topRight = await at(0.75, 0.75), bottomLeft = await at(0.25, 0.25), bottomRight = await at(0.75, 0.25)
            var turned = EditState()
            turned.quarterTurns = 1
            let after = [await at(0.25, 0.75, turned), await at(0.75, 0.75, turned), await at(0.25, 0.25, turned), await at(0.75, 0.25, turned)]
            let colorsTurned = Set(after.compactMap { $0.found?.band })
            check(topLeft.found?.band == .red && topRight.found?.band == .green && bottomLeft.found?.band == .blue && bottomRight == .nothing
                  && colorsTurned == [.red, .green, .blue] && after.filter { $0 == .nothing }.count == 1 && after[0] != topLeft,
                  "the eyedropper finds the color at the height it's clicked as well as across, on a turned picture too, and says when there's nothing of the picture there (\([topLeft, topRight, bottomLeft, bottomRight].map { $0.found?.band.title ?? ($0 == .gray ? "gray" : "nothing") }.joined(separator: " ")))")
        } else {
            check(false, "make a picture in quarters")
        }

        // In a window's model: one eyedropper at a time; a click sets the sliders' color and says so; a tool puts
        // it away; and Copy and Paste Edits and Reset Adjustments carry the colors.
        let a = dir.appendingPathComponent("A.png").standardizedFileURL, b = dir.appendingPathComponent("B.png").standardizedFileURL
        guard [a, b].allSatisfy({ (try? ImageWriter.write(striped, to: $0, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil }) else {
            return check(false, "write pictures for the colors")
        }
        let model = ViewerModel()
        model.openFolder(dir, selecting: a)
        for _ in 0..<100 where model.decoded?.url != a { try? await Task.sleep(for: .milliseconds(50)) }
        guard model.decoded?.url == a else { return check(false, "open a picture for the colors") }
        model.pickingMixColor = true
        let asked = model.toast?.text ?? ""
        model.pickingWhiteBalance = true
        let whiteBalanceTook = !model.pickingMixColor
        model.pickingMixColor = true
        check(asked.hasPrefix("Click the color") && whiteBalanceTook && !model.pickingWhiteBalance, "one eyedropper is out at a time")
        model.pickMixColor(at: spot(blue))
        for _ in 0..<100 where model.mixBand != .blue { try? await Task.sleep(for: .milliseconds(20)) }
        check(model.mixBand == .blue && !model.pickingMixColor && model.toast?.text == "That's one of the blues",
              "a click with the eyedropper puts the sliders on that color, and says which (\(model.toast?.text ?? "nothing said"))")
        model.pickMixColor(at: spot(gray))
        for _ in 0..<100 where model.toast?.text.hasPrefix("That's too gray") != true { try? await Task.sleep(for: .milliseconds(20)) }
        check(model.mixBand == .blue && model.toast?.text.hasPrefix("That's too gray") == true, "a click on gray says it has no color, and leaves the sliders where they were")
        model.pickMixColor(at: CGPoint(x: 0.5, y: 3))
        for _ in 0..<100 where model.toast?.text.hasPrefix("There's nothing") != true { try? await Task.sleep(for: .milliseconds(20)) }
        check(model.mixBand == .blue && model.toast?.text.hasPrefix("There's nothing of the photo") == true,
              "a click where there's none of the photo says so, not that it's gray (\(model.toast?.text ?? "nothing said"))")
        model.pickingMixColor = true
        model.activeTool = .crop
        var putAway = !model.pickingMixColor
        model.activeTool = nil
        // And with its button out of sight: another tab of the panel, the panel closed, the grid.
        model.showInspector = true
        model.inspectorTab = .adjust
        model.pickingMixColor = true
        model.inspectorTab = .info
        putAway = putAway && !model.pickingMixColor
        model.inspectorTab = .adjust
        model.pickingWhiteBalance = true
        model.showInspector = false
        putAway = putAway && !model.pickingWhiteBalance
        model.pickingMixColor = true
        model.viewMode = .grid
        putAway = putAway && !model.pickingMixColor && model.mixColorMonitor == nil && model.whiteBalanceMonitor == nil
        model.viewMode = .viewer
        var odd = EditState()
        odd[mix: .red, .saturation] = .nan
        odd[mix: .red, .hue] = .infinity
        putAway = putAway && odd.colorMix == nil
        model.updateEdits("Blue Saturation") { $0[mix: .blue, .saturation] = 0.5; $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 0.5) }
        model.copyEdits()
        model.pasteEdits(to: [b])
        let pasted = model.edits[b]
        model.resetAdjustments()
        check(putAway && pasted?[mix: .blue, .saturation] == 0.5 && pasted?.crop == nil
              && model.edits[a]?.colorMix == nil && model.edits[a]?.crop != nil,
              "a tool puts the eyedropper away, and so does its button going out of sight (another tab, the panel closed, the grid); a setting that's no number is none; Paste Edits brings the colors' changes, and Reset Adjustments takes them off")
        model.edits.keys.forEach { model.setEditsDictionary($0, nil) }
    }

    /// The corrected model programs: each is in the app as recorded; one replaces only the program it was made for;
    /// and with the real models, a picture comes through the VAE as it went in (at half precision it can come back flat
    /// gray, which checks of sizes and flow don't notice). (`AOK_SELFTEST_ONLY=fixes` runs just these.)
    private static func modelFixChecks(_ photo: DecodedImage?) async {
        check(ModelFix.all.allSatisfy { $0.program != nil }, "the corrected model programs are in the app, as recorded")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelFix-\(UUID().uuidString).mlmodelc")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("model.mil")
        try? Data("a program we shipped".utf8).write(to: file)
        if let shipped = try? ModelDownloads.sha256(of: file) {
            let fix = ModelFix(resource: ModelFix.focus.resource, shipped: shipped, fixed: ModelFix.focus.fixed)
            fix.apply(to: folder)
            check((try? ModelDownloads.sha256(of: file)) == fix.fixed, "a program we shipped is replaced by its corrected one")
            fix.apply(to: folder)
            check((try? ModelDownloads.sha256(of: file)) == fix.fixed, "a corrected program stays as it is")
            let other = Data("a program converted some other way".utf8)
            try? other.write(to: file)
            fix.apply(to: folder)
            check((try? Data(contentsOf: file)) == other, "a program we didn't ship is left alone")
        }
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        if GenerativeModel.isInstalled, let photo {
            let side = StableDiffusionInpainter.size
            var bitmap = RGBABitmap(width: side, height: side)
            bitmap.draw(photo.cgImage, topLeftRect: CGRect(x: 0, y: 0, width: side, height: side), space: sRGB, quality: .high)
            let pixels = bitmap.pixels
            do {
                let back = try await GenerativeEngine.shared.run { try $0.roundTrip(pixels) }
                var total = 0
                for i in 0..<(side * side) { for c in 0..<3 { total += abs(Int(back[i * 4 + c]) - Int(pixels[i * 4 + c])) } }
                let difference = Double(total) / Double(3 * side * side)
                // (A busy photo comes back about 9 off; the flat gray of a broken VAE, about 80.)
                check(difference < 25, String(format: "a picture comes through the VAE as it went in (off by %.1f of 255)", difference))
            } catch {
                check(false, "the VAE: \(error.localizedDescription)")
            }
            for (fix, name) in [(ModelFix.vaeDecoder, "VAEDecoder"), (ModelFix.vaeEncoder, "VAEEncoder")] {
                let installed = try? ModelDownloads.sha256(of: GenerativeModel.directory.appendingPathComponent("\(name).mlmodelc/model.mil"))
                check(installed == fix.fixed, "\(name) has its corrected program once it's loaded")
            }
        }
        if let photo {
            for (model, fix) in [(BlurFixer.focusModel, ModelFix.focus), (BlurFixer.shakeModel, ModelFix.shake)] where model.isInstalled {
                _ = try? await model.predict(photo.cgImage, space: sRGB)
                let installed = try? ModelDownloads.sha256(of: model.directory.appendingPathComponent(model.modelName + "/model.mil"))
                check(installed == fix.fixed, "\(model.modelName) has its corrected program once it's loaded")
            }
        }
    }

    /// New Image from Description: titles and prompts; a preview in each shape's proportions, and the one kept
    /// finished at 2048 px (when the model is installed); saved into the folder under its title.
    /// (`AOK_SELFTEST_ONLY=newimage` runs just these.)
    private static func newImageChecks(out: URL) async {
        check(GenerativeImage.title(for: "a lighthouse on a rocky coast at sunset.") == "Lighthouse on a rocky coast at sunset"
              && GenerativeImage.title(for: "  ") == "New Image" && GenerativeImage.title(for: "cats/dogs: a story") == "Cats dogs a story",
              "a new image is named after its description")
        check(GenerativeImage.picturePrompt("a red fox").hasPrefix("a high quality photo of a red fox")
              && !GenerativeImage.picturePrompt("a watercolor of a sailboat").contains("photo of"),
              "a description is painted as a photo, unless it says it's another kind of picture")
        check(GenerativeImage.Shape.allCases.allSatisfy { s in
            let (w, h) = s.workingSize
            return min(w, h) == GenerativeExtend.window && w % 8 == 0 && h % 8 == 0
        } && GenerativeImage.Shape.wide.workingSize.width == 904, "each shape is painted with 512 on its short side")
        var made: CGImage?
        if GenerativeModel.isInstalled {
            do {
                let started = Date()
                let preview = try await GenerativeImage.picture("a red fox sitting in fresh snow", shape: .landscape, seed: 5)
                let previewTime = Date().timeIntervalSince(started)
                let finished = try await GenerativeImage.finished(preview, description: "a red fox sitting in fresh snow", seed: 5)
                writeJPEG(finished, to: out.appendingPathComponent("new-image.jpg"))
                /// How much the picture varies (0 for a blank one).
                func spread(_ image: CGImage) -> Double {
                    let stats = CIImage(cgImage: image).applyingFilter("CIAreaMinMaxRed", parameters: [kCIInputExtentKey: CIVector(cgRect: CGRect(x: 0, y: 0, width: image.width, height: image.height))])
                    var px = [UInt8](repeating: 0, count: 4)
                    ImageDecoder.ciContext.render(stats, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
                    return Double(px[1]) - Double(px[0])
                }
                check(preview.width == 768 && preview.height == 512 && max(finished.width, finished.height) == 2048
                      && abs(Double(finished.width) / Double(finished.height) - 1.5) < 0.01 && spread(finished) > 100,
                      String(format: "a preview is painted (768×512 in %.0f s) and finished at %d×%d, in %.0f s in all", previewTime,
                             finished.width, finished.height, Date().timeIntervalSince(started)))
                made = finished
            } catch {
                check(false, "painting a new image: \(error.localizedDescription)")
            }
        } else {
            print("  • generative model not installed; skipping painting a new image")
        }
        // Kept: saved into the folder under its title, and shown.
        let fm = FileManager.default
        let folder = out.appendingPathComponent("new-image")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = ViewerModel()
        model.openFolder(folder, selecting: nil)
        for _ in 0..<40 where model.folderURL == nil { try? await Task.sleep(for: .milliseconds(50)) }
        let picture = made ?? CIContext().createCGImage(CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)),
                                                       from: CGRect(x: 0, y: 0, width: 64, height: 64))
        if let picture {
            model.saveNewImage(picture, description: "a red fox sitting in fresh snow")
            let saved = folder.appendingPathComponent("Red fox sitting in fresh snow.heic")
            for _ in 0..<40 where model.currentURL != saved.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            check(fm.fileExists(atPath: saved.path) && model.currentURL == saved.standardizedFileURL,
                  "Keep saves “Red fox sitting in fresh snow.heic” into the folder and shows it")
        }
    }

    /// Shot Quality and Best Shots in a folder with stacks: a picture is scored on its own before the folder is
    /// analyzed, every shown picture (stacks' top copies too) after, and a copy made later is scored by itself.
    /// (`AOK_SELFTEST_ONLY=quality` runs just these.)
    private static func shotQualityChecks(folder: URL, out: URL) async {
        let fm = FileManager.default
        let qfolder = out.appendingPathComponent("quality")
        try? fm.createDirectory(at: qfolder, withIntermediateDirectories: true)
        for name in ["Mountain Lake.heic", "Red Fox.heic", "Sailboat.heic", "Sunflowers.heic", "sale-sign.jpg"] {
            try? fm.copyItem(at: folder.appendingPathComponent(name), to: qfolder.appendingPathComponent(name))
        }
        for name in ["Mountain Lake", "Red Fox"] {
            let copy = qfolder.appendingPathComponent("\(name) (2×).heic")
            try? fm.copyItem(at: folder.appendingPathComponent("\(name).heic"), to: copy)
            ImageStacks.markDerived(copy, from: qfolder.appendingPathComponent("\(name).heic"))
        }
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(qfolder, selecting: qfolder.appendingPathComponent("Sailboat.heic"))
        for _ in 0..<100 where model.items.count < 5 || model.decoded == nil { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .milliseconds(300))
        let ai = model.intelligence
        // Not analyzed yet: Shot Quality scores the picture shown, and only it.
        ai.scoreCurrentIfNeeded()
        for _ in 0..<100 where !ai.scoring.isEmpty || ai.index.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        check(model.currentURL.flatMap { ai.index[$0]?.score } != nil && ai.qualityScores.count == 1,
              "Shot Quality scores the shown picture on its own (\(ai.qualityScores.count) scored)")
        ai.analyzeFolder()
        for _ in 0..<600 where ai.isIndexing || ai.indexedCount < model.allItems.count { try? await Task.sleep(for: .milliseconds(100)) }
        var scores = ai.qualityScores
        check(model.items.allSatisfy { scores[$0.url] != nil }, "every shown picture, stacks' top copies too, has a score")
        model.sortKey = .quality
        try? await Task.sleep(for: .milliseconds(300))
        var ranked = model.items.map { scores[$0.url] ?? -2 }
        check(zip(ranked, ranked.dropFirst()).allSatisfy { $0 >= $1 }, "Best Shots lists them best first: \(model.items.map(\.name))")
        // A copy made afterwards tops its stack, and is scored without analyzing again.
        let later = qfolder.appendingPathComponent("Sunflowers (Retouched).heic")
        try? fm.copyItem(at: folder.appendingPathComponent("Sunflowers.heic"), to: later)
        ImageStacks.markDerived(later, from: qfolder.appendingPathComponent("Sunflowers.heic"))
        if let item = FolderScanner.item(for: later) { model.insertItem(item, select: false) }
        for _ in 0..<100 where ai.qualityScores[later.standardizedFileURL] == nil { try? await Task.sleep(for: .milliseconds(100)) }
        scores = ai.qualityScores
        ranked = model.items.map { scores[$0.url] ?? -2 }
        check(scores[later.standardizedFileURL] != nil && model.items.contains { $0.url == later.standardizedFileURL }
              && zip(ranked, ranked.dropFirst()).allSatisfy { $0 >= $1 },
              "a copy made later is scored by itself and keeps its stack in place")
        model.sortKey = .name
    }

    /// Fix Blur: a softened and a shaken detail come back closer to the original; faces are aligned to the
    /// template right; a copy is saved and stacked. (`AOK_SELFTEST_ONLY=blur` runs just these.)
    private static func fixBlurChecks(_ photo: DecodedImage, bird: DecodedImage?, out: URL) async {
        let ctx = EditRenderer.shared.context
        let space = photo.cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // The face template's points, turned, scaled and moved, are found again.
        let turn = CGAffineTransform(rotationAngle: 0.2).scaledBy(x: 2.5, y: 2.5).translatedBy(x: 40, y: -12)
        let moved = BlurFixer.template.map { $0.applying(turn) }
        if let found = BlurFixer.similarity(from: BlurFixer.template, to: moved) {
            let error = zip(BlurFixer.template.map { $0.applying(found) }, moved).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? 99
            check(error < 0.01, String(format: "faces are aligned to the template exactly (off by %.4f px)", error))
        } else {
            check(false, "faces are aligned to the template")
        }
        // The model runs twice, on the colors and on the brightness alone, and where the colors' run changed the
        // brightness far more, the other's is taken (`BlurFixer.secondOpinion`). By hand: a ramp with a step in its
        // middle; both runs sharpen the step alike, and the colors' run also paints dark blotches into the ramp, as
        // Out of Focus did into an album cover's smooth lavenders. The blotches go; the step stays as both made it.
        do {
            let w = 192, h = 96
            func context(_ value: (Int, Int) -> Int) -> CGContext? {
                guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let base = c.data else { return nil }
                for y in 0..<h {
                    for x in 0..<w {
                        let p = base.assumingMemoryBound(to: UInt8.self) + y * c.bytesPerRow + x * 4, v = UInt8(min(max(value(x, y), 0), 255))
                        p[0] = v; p[1] = v; p[2] = v; p[3] = 255
                    }
                }
                return c
            }
            func own(_ x: Int, _ y: Int) -> Int { 100 + x / 8 + (x >= w / 2 ? 40 : 0) }
            func sharpened(_ x: Int, _ y: Int) -> Int { let d = x - w / 2; return own(x, y) + (d >= -3 && d < 0 ? -12 : (d >= 0 && d < 3 ? 12 : 0)) }
            func blotched(_ x: Int, _ y: Int) -> Int {
                let bx = x % 24 - 12, by = y % 24 - 12
                return sharpened(x, y) - (x < w / 2 - 16 && bx * bx + by * by <= 16 ? 25 : 0)
            }
            if let gray = context(own), let color = context(blotched), let bright = context(sharpened) {
                // Which tiles run a second time: one the model changed much (here only the blotches, no step), not one it
                // left alone or only made a little lighter (Out of Focus shifts a tile's level a little; `keepColors`
                // puts that back). And the same on an HDR photo, which reaches Fix Blur as 8-bit PQ, where the same
                // blotches are far fewer levels (10 deep
                // here: past the test on 15% of the picture in sRGB, 8% through PQ and back, none read as PQ;
                // it needs half a percent).
                func blotchesOnly(_ x: Int, _ y: Int) -> Int { let bx = x % 24 - 12, by = y % 24 - 12; return own(x, y) - (bx * bx + by * by <= 16 ? 10 : 0) }
                func pq(_ image: CGImage) -> CGImage? {
                    guard let space = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
                          let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                    c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                    return c.makeImage()
                }
                // A detailed picture (a checker of 3-px squares, 30 levels each way) sharpened hard, to 45 each way:
                // a big change, but no bigger than the detail it sharpens, as on a sharp 48-megapixel photo.
                func checker(_ x: Int, _ y: Int, _ depth: Int) -> Int { own(x, y) + ((x / 3 + y / 3) % 2 == 0 ? depth : -depth) }
                if let plain = gray.makeImage(), let painted = context(blotchesOnly)?.makeImage(), let lighter = context({ own($0, $1) + 8 })?.makeImage(),
                   let plainPQ = pq(plain), let paintedPQ = pq(painted),
                   let detailed = context({ checker($0, $1, 30) })?.makeImage(), let sharper = context({ checker($0, $1, 45) })?.makeImage() {
                    let again = (plain: BlurFixer.needsSecondOpinion(before: plain, after: plain),
                                 lighter: BlurFixer.needsSecondOpinion(before: plain, after: lighter),
                                 painted: BlurFixer.needsSecondOpinion(before: plain, after: painted),
                                 paintedPQ: BlurFixer.needsSecondOpinion(before: plainPQ, after: paintedPQ),
                                 sharpened: BlurFixer.needsSecondOpinion(before: detailed, after: sharper))
                    check(!again.plain && !again.lighter && again.painted && again.paintedPQ && !again.sharpened,
                          "Fix Blur runs a tile again only where the model changed it far beyond its detail (unchanged: \(again.plain), 8 levels lighter: \(again.lighter), blotched: \(again.painted), blotched in HDR: \(again.paintedPQ), detail sharpened hard: \(again.sharpened))")
                } else {
                    check(false, "Fix Blur's pictures for which tiles run again")
                }
                /// RMS of the colors' run, as it is, from the sharpened picture over columns `xs`.
                func off(_ xs: Range<Int>) -> Double {
                    var sum = 0.0
                    let p = color.data!.assumingMemoryBound(to: UInt8.self)
                    for y in 0..<h { for x in xs { let d = Double(p[y * color.bytesPerRow + x * 4]) - Double(sharpened(x, y)); sum += d * d } }
                    return (sum / Double(h * xs.count)).squareRoot()
                }
                let before = off(0..<(w / 2 - 16))
                BlurFixer.secondOpinion(color: color, brightness: bright, gray: gray)
                let ramp = off(0..<(w / 2 - 16)), step = off((w / 2 - 6)..<(w / 2 + 6))
                check(ramp < 1.5 && step < 0.5, String(format: "Fix Blur takes the brightness run where the colors' run made up blotches (%.2f levels of them left of %.2f) and keeps what both runs sharpened (moved %.2f)", ramp, before, step))
            } else {
                check(false, "Fix Blur's two runs")
            }
            // The brightness run's change goes onto each of the picture's colors alike.
            if let picture = context({ _, _ in 0 }) {
                picture.setFillColor(CGColor(srgbRed: 200 / 255, green: 80 / 255, blue: 40 / 255, alpha: 1))
                picture.fill(CGRect(x: 0, y: 0, width: w, height: h))
                if let image = picture.makeImage(), let gray = BlurFixer.brightness(of: image, space: CGColorSpace(name: CGColorSpace.sRGB)!),
                   let made = context({ x, y in Int(gray.data!.assumingMemoryBound(to: UInt8.self)[y * gray.bytesPerRow + x * 4]) + 10 }),
                   BlurFixer.addBrightness(from: made, gray: gray, to: image) {
                    let p = made.data!.assumingMemoryBound(to: UInt8.self) + (h / 2) * made.bytesPerRow + (w / 2) * 4
                    check(abs(Int(p[0]) - 210) <= 1 && abs(Int(p[1]) - 90) <= 1 && abs(Int(p[2]) - 50) <= 1,
                          "Fix Blur adds the brightness run's change to each color alike (200, 80, 40 brightened by 10: \(p[0]), \(p[1]), \(p[2]))")
                } else {
                    check(false, "Fix Blur's brightness run onto colors")
                }
            }
        }
        guard let sharp = photo.cgImage.cropping(to: CGRect(x: 600, y: 600, width: 640, height: 640)) else { return check(false, "a detail") }
        let rect = CGRect(x: 0, y: 0, width: sharp.width, height: sharp.height)
        func degraded(_ filter: String, _ params: [String: Any]) -> CGImage? {
            ctx.createCGImage(CIImage(cgImage: sharp).clampedToExtent().applyingFilter(filter, parameters: params).cropped(to: rect),
                              from: rect, format: .RGBA8, colorSpace: space)
        }
        func distance(_ a: CGImage, _ b: CGImage) -> Double {
            func px(_ image: CGImage) -> [UInt8] {
                var p = [UInt8](repeating: 0, count: image.width * image.height * 4)
                let c = CGContext(data: &p, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return p
            }
            let pa = px(a), pb = px(b)
            var total = 0
            for i in stride(from: 0, to: pa.count, by: 4) { for c in 0..<3 { total += abs(Int(pa[i + c]) - Int(pb[i + c])) } }
            return Double(total) / Double(pa.count / 4 * 3)
        }
        /// Camera shake by hand: Core Image's motion blur differs between macOS versions, and this checks the model.
        func shaken(reach: Int, angle: Double) -> CGImage? {
            let w = sharp.width, h = sharp.height
            var p = [UInt8](repeating: 0, count: w * h * 4)
            let c = CGContext(data: &p, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            c?.draw(sharp, in: rect)
            let offsets = (-reach...reach).map { (x: Int((Double($0) * cos(angle)).rounded()), y: Int((Double($0) * sin(angle)).rounded())) }
            var blurred = p
            for y in 0..<h {
                for x in 0..<w {
                    var sum = (0, 0, 0)
                    for o in offsets {
                        let i = (min(max(y + o.y, 0), h - 1) * w + min(max(x + o.x, 0), w - 1)) * 4
                        sum = (sum.0 + Int(p[i]), sum.1 + Int(p[i + 1]), sum.2 + Int(p[i + 2]))
                    }
                    let i = (y * w + x) * 4
                    blurred[i] = UInt8(sum.0 / offsets.count)
                    blurred[i + 1] = UInt8(sum.1 / offsets.count)
                    blurred[i + 2] = UInt8(sum.2 / offsets.count)
                }
            }
            return blurred.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            }
        }
        let cases: [(BlurFixer.Blur, String, CGImage?)] = [
            (.focus, "soft focus", degraded("CIGaussianBlur", [kCIInputRadiusKey: 1.6])),
            (.shake, "camera shake", shaken(reach: 3, angle: 0.35)),
        ]
        for (blur, title, input) in cases {
            guard let input else { check(false, title); continue }
            guard blur.model?.isInstalled == true else { print("  • the \(blur.title) model isn't installed; skipping"); continue }
            var options = BlurFixer.Options()
            options.blur = blur
            options.faces = false
            let started = Date()
            do {
                let fixed = try await BlurFixer.fix(input, options)
                writeJPEG(fixed, to: out.appendingPathComponent("fixblur-\(blur.rawValue).jpg"))
                let before = distance(input, sharp), after = distance(fixed, sharp)
                check(after < before * 0.85, String(format: "%@ fixes %@: %.1f → %.1f from the sharp original, in %.1f s",
                                                    blur.title, title, before, after, Date().timeIntervalSince(started)))
                let sharper = BlurFixer.sharpening(from: input, to: fixed)
                check(sharper >= BlurFixer.littleSharpening, String(format: "…and the sheet doesn't say there was little blur to take out (%.2f times the edges; it says so below %.2f)",
                                                                    sharper, BlurFixer.littleSharpening))
            } catch {
                check(false, "\(blur.title) fixes \(title): \(error.localizedDescription)")
            }
        }
        // The note's rule: a result no sharper than the picture (the same, or softer, as Out of Focus left the user's
        // album cover with its glow) says there was little blur to take out. (Pictures to make that happen with the
        // models were tried: blurred far past rescue, the models add a lot to the faint edges, as a share of them; made
        // bigger, they really sharpen it. Their results on blurred pictures, above, are the other side.)
        if let softer = degraded("CIGaussianBlur", [kCIInputRadiusKey: 0.8]) {
            let same = BlurFixer.sharpening(from: sharp, to: sharp), soft = BlurFixer.sharpening(from: sharp, to: softer)
            check(abs(same - 1) < 0.001 && soft < 1 && same < BlurFixer.littleSharpening,
                  String(format: "a result no sharper than the picture says there was little blur to take out (the same: %.3f, softer: %.2f; below %.2f)",
                         same, soft, BlurFixer.littleSharpening))
        }
        // Camera Shake turned the hummingbird's magenta flower red, with a grid over it: the model's colors aren't kept.
        if BlurFixer.shakeModel.isInstalled, let flower = bird?.cgImage.cropping(to: CGRect(x: 640, y: 640, width: 640, height: 640)) {
            /// The most any 32 × 32 block's average red, green or blue differs between the two (steps of 255).
            func drift(_ a: CGImage, _ b: CGImage) -> Int {
                func blocks(_ image: CGImage) -> [UInt8] {
                    let n = image.width / 32, m = image.height / 32
                    var px = [UInt8](repeating: 0, count: n * m * 4)
                    let c = CGContext(data: &px, width: n, height: m, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    c.interpolationQuality = .high
                    c.draw(image, in: CGRect(x: 0, y: 0, width: n, height: m))
                    return px
                }
                let pa = blocks(a), pb = blocks(b)
                return stride(from: 0, to: pa.count, by: 4).map { i in (0..<3).map { abs(Int(pa[i + $0]) - Int(pb[i + $0])) }.max()! }.max() ?? 999
            }
            var options = BlurFixer.Options()
            options.blur = .shake
            options.faces = false
            if let fixed = try? await BlurFixer.fix(flower, options) {
                writeJPEG(fixed, to: out.appendingPathComponent("fixblur-flower.jpg"))
                let moved = drift(flower, fixed)
                check(moved <= 12, "Camera Shake keeps a saturated flower's color (its averages moved by up to \(moved) of 255)")
            } else {
                check(false, "Camera Shake on a saturated flower")
            }
        }
        if BlurFixer.faceModel.isInstalled {
            var options = BlurFixer.Options()
            options.blur = .none
            if let same = try? await BlurFixer.fix(sharp, options) {
                check(distance(same, sharp) < 0.5, "Restore Faces leaves a picture without faces as it was")
            } else {
                check(false, "Restore Faces on a picture without faces")
            }
        }
        // Done: a stacked copy.
        guard BlurFixer.focusModel.isInstalled else { return }
        let fm = FileManager.default
        let folder = out.appendingPathComponent("sharpen")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Harbor.png")
        try? ImageWriter.write(sharp, to: file, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: file)
        for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
        var options = BlurFixer.Options()
        options.faces = false
        model.fixBlurCurrent(options)
        let copy = folder.appendingPathComponent("Harbor (Sharpened).png")
        for _ in 0..<300 where !fm.fileExists(atPath: copy.path) { try? await Task.sleep(for: .milliseconds(100)) }
        for _ in 0..<50 where model.items.contains(where: { $0.url == file.standardizedFileURL }) && model.stackOf.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        check(fm.fileExists(atPath: copy.path) && ImageStacks.source(of: copy) == "Harbor.png",
              "Fix Blur saves “Harbor (Sharpened)”, stacked on the original\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
    }

    /// Ratings, captions and keywords written to files: in the file for JPEG, PNG, TIFF and HEIC (the picture,
    /// Finder label and other attributes unchanged), in a sidecar for RAW and GIF (Lightroom's settings in it
    /// kept); the rating keys, filter and sort; unsaved edits surviving the rewrite; Copy and Paste Edits.
    /// (`AOK_SELFTEST_ONLY=tags` runs just these.)
    private static func tagsChecks(out: URL) async {
        let fm = FileManager.default
        let folder = out.appendingPathComponent("tags")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: 301, height: 199, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return check(false, "test picture") }
        for y in 0..<199 {
            ctx.setFillColor(CGColor(srgbRed: Double(y) / 199, green: 0.4, blue: 1 - Double(y) / 199, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: 301, height: 1))
        }
        guard let picture = ctx.makeImage() else { return check(false, "test picture") }
        func pixels(_ url: URL) -> Data? {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return image.dataProvider?.data as Data?
        }
        func xattr(_ url: URL) -> String? {
            var buffer = [UInt8](repeating: 0, count: 64)
            let n = url.withUnsafeFileSystemRepresentation { getxattr($0, "com.oneopa.selftest", &buffer, 64, 0, 0) }
            return n > 0 ? String(decoding: buffer.prefix(n), as: UTF8.self) : nil
        }

        let update = FileTags.Update(rating: 3.5, title: "Gradient", caption: "A gradient from blue to red", keywords: ["gradient", "test"])
        for format in [ExportFormat.jpeg, .png, .tiff, .heic] {
            let file = folder.appendingPathComponent("Gradient.\(format.rawValue)")
            try? ImageWriter.write(picture, to: file, format: format, quality: 0.9, sourceProperties: [:], metadata: .removeAll)
            var labelled = file
            var values = URLResourceValues()
            values.labelNumber = Flag.pick.rawValue
            try? labelled.setResourceValues(values)
            _ = file.withUnsafeFileSystemRepresentation { setxattr($0, "com.oneopa.selftest", "kept", 4, 0, 0) }
            let before = pixels(file)
            do {
                _ = try FileTags.writeNow(update, to: file)
                let read = FileTags.read(file)
                let label = try? file.resourceValues(forKeys: [.labelNumberKey]).labelNumber
                check(FileTags.sidecar(for: file) == nil && read.rating == 3.5 && read.title == "Gradient"
                      && read.caption == "A gradient from blue to red" && read.keywords == ["gradient", "test"],
                      "\(format.rawValue): the rating, title, caption and keywords are written in the file (\(read))")
                check(before != nil && pixels(file) == before, "\(format.rawValue): the picture is unchanged")
                check(label == Flag.pick.rawValue && xattr(file) == "kept", "\(format.rawValue): its Finder label and other attributes are kept")
                _ = try FileTags.writeNow(FileTags.Update(rating: 0), to: file)
                let cleared = FileTags.read(file)
                check(cleared.rating == 0 && cleared.title == "Gradient", "\(format.rawValue): a rating is taken off, the rest kept")
            } catch {
                check(false, "\(format.rawValue): \(error.localizedDescription)")
            }
        }

        // RAW: a sidecar, keeping what Lightroom keeps in it.
        let raw = folder.appendingPathComponent("IMG_0001.CR2")
        fm.createFile(atPath: raw.path, contents: Data())
        let sidecar = folder.appendingPathComponent("IMG_0001.xmp")
        try? Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
         xmp:Rating="2" crs:Exposure2012="+0.45"/></rdf:RDF></x:xmpmeta>
        """.utf8).write(to: sidecar)
        check(FileTags.read(raw).rating == 2, "RAW: the rating in Lightroom's sidecar is read")
        do {
            _ = try FileTags.writeNow(FileTags.Update(rating: 4, keywords: ["fox"]), to: raw)
            let text = (try? String(contentsOf: sidecar, encoding: .utf8)) ?? ""
            check(FileTags.sidecar(for: raw) == sidecar && FileTags.read(raw).rating == 4 && FileTags.read(raw).keywords == ["fox"]
                  && text.contains("Exposure2012") && (try? Data(contentsOf: raw))?.isEmpty == true,
                  "RAW: the rating and keywords go in its sidecar, Lightroom's settings kept, the RAW untouched")
        } catch {
            check(false, "RAW sidecar: \(error.localizedDescription)")
        }
        let gif = folder.appendingPathComponent("Gradient.gif")
        try? ImageWriter.write(picture, to: gif, format: .gif, quality: 1, sourceProperties: [:], metadata: .removeAll)
        _ = try? FileTags.writeNow(FileTags.Update(rating: 5), to: gif)
        check(FileTags.read(gif).rating == 5 && fm.fileExists(atPath: folder.appendingPathComponent("Gradient.xmp").path),
              "GIF: a sidecar holds the rating")

        // The model: keys, half stars, filter and sort, and edits surviving the rewrite. (Not with the RAW, which
        // is no picture.)
        try? fm.removeItem(at: raw)
        try? fm.removeItem(at: sidecar)
        let jpeg = folder.appendingPathComponent("Gradient.jpeg").standardizedFileURL
        let png = folder.appendingPathComponent("Gradient.png").standardizedFileURL
        let model = ViewerModel()
        model.openFolder(folder, selecting: jpeg)
        for _ in 0..<100 where model.isScanning || model.allItems.contains(where: { $0.rating == nil }) { try? await Task.sleep(for: .milliseconds(50)) }
        check(model.allItems.first { $0.url == gif.standardizedFileURL }?.rating == 5, "a folder's ratings are read when it opens")
        model.updateEdits("Exposure") { $0.exposure = 0.4 }
        model.rateKey(3)
        check(model.currentItem?.rating == 3, "3 rates three stars")
        model.rateKey(3)
        check(model.currentItem?.rating == 3.5, "3 again makes it three and a half")
        let steps = [(3.5, true), (3.5, false), (3, true), (3, false), (5, true), (0, false), (4.5, true), (0.5, false)]
            .map { ViewerModel.steppedRating($0.0, up: $0.1) }
        check(steps == [4, 3, 4, 2, 5, 0, 5, 0], "⌥] and ⌥[ step a whole star, from a half star to the next whole one (\(steps))")
        for _ in 0..<60 where FileTags.read(jpeg).rating != 3.5 { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .milliseconds(200))
        // (A fresh URL: the one above has cached the date from before.)
        let fileDate = try? URL(fileURLWithPath: jpeg.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        check(FileTags.read(jpeg).rating == 3.5 && model.currentItem?.modificationDate == fileDate,
              "the rating is written to the file, and the window knows its new date (\(FileTags.read(jpeg).rating), "
              + "\(String(describing: model.currentItem?.modificationDate)) vs \(String(describing: fileDate)))")
        model.flagFilter = .threeStars
        check(Set(model.items.map(\.url)) == [jpeg, gif.standardizedFileURL], "★★★ or More shows the rated images")
        model.flagFilter = .all
        model.sortKey = .rating
        check(model.items.first?.url == gif.standardizedFileURL && model.items.dropFirst().first?.url == jpeg, "sorting by rating puts the best first")
        model.sortKey = .name
        let reopened = ViewerModel()
        reopened.openFolder(folder, selecting: jpeg)
        check(reopened.edits[jpeg]?.exposure == 0.4, "unsaved edits still come back after the rating rewrote the file")
        model.select(jpeg)
        model.rateKey(0)
        for _ in 0..<60 where FileTags.read(jpeg).rating != 0 { try? await Task.sleep(for: .milliseconds(50)) }
        check(model.currentItem?.rating == 0 && FileTags.read(jpeg).rating == 0, "0 takes the rating off")

        // Copy and Paste Edits: the adjustments, not the other picture's crop or turn.
        model.updateEdits("Crop") { $0.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5); $0.quarterTurns = 1; $0.contrast = 0.2 }
        model.copyEdits()
        model.select(png)
        model.updateEdits("Straighten") { $0.straighten = 2 }
        model.pasteEdits(to: [png])
        let pasted = model.edits[png]
        check(pasted?.exposure == 0.4 && pasted?.contrast == 0.2 && pasted?.crop == nil && pasted?.quarterTurns == 0 && pasted?.straighten == 2,
              "Paste Edits brings the light and color, and the picture keeps its own crop and straightening")
        model.edits.keys.forEach { model.setEditsDictionary($0, nil) }
        reopened.edits.keys.forEach { reopened.setEditsDictionary($0, nil) }
    }

    /// Stitch Pictures: views of one picture as a turning camera would see it (made by Core Image, so the two
    /// check each other) are lined up to within a pixel, and stitched match a single wide view of it; pictures
    /// that show nothing the others do are left out; the view is level, by the panning or by a phone's motion
    /// sensor; flat without a lens, wrapped for a wide view; what isn't covered is cropped away or filled; Save
    /// makes a stacked copy. (`AOK_SELFTEST_ONLY=stitch` runs just these.)
    private static func stitchChecks(folder: URL, out: URL) async {
        let fm = FileManager.default
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let harbor = try? ImageDecoder.decode(url: folder.appendingPathComponent("Harbor Village.heic"), page: 0, allowHDR: false),
              let lake = try? ImageDecoder.decode(url: folder.appendingPathComponent("Mountain Lake.heic"), page: 0, allowHDR: false) else {
            return check(false, "Harbor Village and Mountain Lake test images")
        }
        let world = harbor.cgImage
        typealias Camera = StitchViews.Camera
        let w = StitchViews.width, h = StitchViews.height
        func picture(_ image: CGImage?, lens: Bool) -> Stitch.Picture? {
            image.flatMap { Stitch.Picture($0, focal: lens ? StitchViews.focal : nil, space: sRGB) }
        }
        func bytes(_ image: CGImage) -> [UInt8] {
            var bitmap = RGBABitmap(width: image.width, height: image.height)
            bitmap.draw(image, topLeftRect: CGRect(x: 0, y: 0, width: image.width, height: image.height), space: sRGB, quality: .none)
            return bitmap.pixels
        }
        /// How far apart two pictures are on average (levels of 255) where both are opaque and `where` says to look.
        func difference(_ one: CGImage, _ two: CGImage, where include: (Int, Int) -> Bool = { _, _ in true }) -> (mean: Double, count: Int) {
            guard one.width == two.width, one.height == two.height else { return (.infinity, 0) }
            let a = bytes(one), b = bytes(two)
            var sum = 0.0, n = 0
            for y in stride(from: 0, to: one.height, by: 2) {
                for x in stride(from: 0, to: one.width, by: 2) {
                    let i = (y * one.width + x) * 4
                    guard a[i + 3] == 255, b[i + 3] == 255, include(x, y) else { continue }
                    for c in 0..<3 { sum += abs(Double(a[i + c]) - Double(b[i + c])) }
                    n += 3
                }
            }
            return (n > 0 ? sum / Double(n) : .infinity, n / 3)
        }

        // Two views half overlapping, the second hand-held and darker.
        let a = Camera(yaw: -15), b = Camera(yaw: 15, pitch: 2, roll: 1.5)
        guard let va = StitchViews.view(of: world, a), let vb = StitchViews.view(of: world, b), let dark = StitchViews.view(of: world, b, gain: 0.8),
              let pa = picture(va, lens: false), let pb = picture(vb, lens: false), let pd = picture(dark, lens: false) else {
            return check(false, "views of the harbor to stitch")
        }
        do {
            let layout = try Stitch.layout(of: [pa, pd])
            // (Whichever is the middle one, the other is laid on it.)
            let other = 1 - layout.reference
            let truth = other == 1 ? StitchViews.truth(b, onto: a) : StitchViews.truth(a, onto: b)
            var worst = 0.0, sum = 0.0, n = 0
            if let found = layout.onto[other] {
                for gy in 0..<12 {
                    for gx in 0..<16 {
                        let p = SIMD3((Double(gx) + 0.5) / 16 * Double(w), (Double(gy) + 0.5) / 12 * Double(h), 1)
                        let t = truth * p, f = found * p
                        guard t.z > 0, f.z > 0, t.x / t.z >= 0, t.y / t.z >= 0, t.x / t.z < Double(w), t.y / t.z < Double(h) else { continue }
                        let d = hypot(f.x / f.z - t.x / t.z, f.y / f.z - t.y / t.z)
                        worst = max(worst, d)
                        sum += d
                        n += 1
                    }
                }
            }
            check(n > 20 && worst < 1.5 && sum / Double(max(n, 1)) < 0.5,
                  String(format: "two views half overlapping are lined up to within a pixel (%.2f on average, %.2f at worst, over %d points)",
                         sum / Double(max(n, 1)), worst, n))
            check(layout.gains[1] > layout.gains[0] * 1.05,
                  String(format: "the darker one is brightened and the lighter one darkened to meet (× %.2f and × %.2f)", layout.gains[1], layout.gains[0]))
            check(!layout.knowsLens && !layout.isLevel && Stitch.shape(for: [pa, pd], layout: layout) == .flat,
                  "without a lens to go by, they're joined flat, as the middle one was taken")
        } catch {
            check(false, "lining two views up: \(error.localizedDescription)")
        }

        // Stitched, they're what one camera would have seen on a wider picture.
        do {
            let layout = try Stitch.layout(of: [pa, pb])
            let stitched = try Stitch.render([pa, pb], layout: layout, look: Stitch.Look(), sharp: true)
            let camera = layout.reference == 0 ? a : b
            let origin = CGPoint(x: layout.focal * stitched.origin.x + layout.center.x, y: layout.focal * stitched.origin.y + layout.center.y)
            let size = CGSize(width: stitched.image.width, height: stitched.image.height)
            if let wide = StitchViews.view(of: world, camera, origin: origin, size: size) {
                writeJPEG(stitched.image, to: out.appendingPathComponent("stitched.jpg"))
                let d = difference(stitched.image, wide)
                check(stitched.image.width > w * 3 / 2 && d.count > w * h / 8 && d.mean < 4,
                      String(format: "stitched, they match one wide view of the harbor (%d × %d; off by %.1f levels of 255 on average)",
                             stitched.image.width, stitched.image.height, d.mean))
            } else {
                check(false, "a wide view to compare the stitched picture with")
            }
            // What's kept by Crop is covered everywhere, and is most of it.
            let px = bytes(stitched.image)
            if let covered = stitched.covered {
                var holes = 0
                for y in stride(from: Int(covered.minY), to: Int(covered.maxY), by: 3) {
                    for x in stride(from: Int(covered.minX), to: Int(covered.maxX), by: 3) where px[(y * stitched.image.width + x) * 4 + 3] != 255 { holes += 1 }
                }
                let cropped = Stitch.finished(stitched, edges: .crop, filling: nil)
                check(holes == 0 && covered.width * covered.height > 0.4 * size.width * size.height && stitched.coverage < 0.999
                        && cropped?.width == Int(covered.width) && cropped?.height == Int(covered.height),
                      "Crop keeps the largest rectangle the pictures cover (\(Int(covered.width)) × \(Int(covered.height)) of \(Int(size.width)) × \(Int(size.height)))")
            } else {
                check(false, "a covered rectangle to crop to")
            }
        } catch {
            check(false, "stitching two views: \(error.localizedDescription)")
        }

        // A picture of something else is left out; two that share nothing can't be stitched.
        let elsewhere = picture(StitchViews.view(of: lake.cgImage, Camera()), lens: false)
        if let elsewhere {
            let three = try? Stitch.layout(of: [pa, elsewhere, pb])
            check(three?.joined == [0, 2], "a picture that shows nothing the others do is left out (joined: \(three?.joined ?? []))")
            var refused = false
            do { _ = try Stitch.layout(of: [pa, elsewhere]) } catch StitchError.noOverlap { refused = true } catch {}
            check(refused, "two pictures that share nothing aren't stitched")
        }

        // The cut between pictures is the cheapest there is: on small grids, every way of splitting them is tried.
        do {
            var state: UInt64 = 0x9E3779B97F4A7C15
            func random() -> Double {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                return Double(state >> 11) / 9007199254740992
            }
            var wrong = 0, tried = 0, refused = 0
            for round in 0..<400 {
                let gw = 2 + Int(random() * 3), gh = 2 + Int(random() * 2), n = gw * gh
                // (Whole numbers, so the sums are exact; some cells out of it, some with nothing to choose by, a few held to a side.)
                let inside = (0..<n).map { _ in UInt8(random() < 0.85 ? 1 : 0) }
                var zero = (0..<n).map { _ in Float(random() < 0.4 ? 0 : (random() * 9).rounded()) }
                var one = (0..<n).map { _ in Float(random() < 0.4 ? 0 : (random() * 9).rounded()) }
                if round % 3 == 0 { zero[Int(random() * Double(n))] += 1000; one[Int(random() * Double(n))] += 1000 }
                let right = (0..<n).map { _ in Float((random() * 9).rounded()) }, down = (0..<n).map { _ in Float((random() * 9).rounded()) }
                var labels = [UInt8](repeating: 0, count: n)
                guard iv_grid_cut(Int32(gw), Int32(gh), inside, zero, one, right, down, &labels) != 0 else { refused += 1; continue }
                func cost(_ side: (Int) -> Bool) -> Double {
                    var sum = 0.0
                    for i in 0..<n where inside[i] == 1 {
                        sum += Double(side(i) ? one[i] : zero[i])
                        if i % gw + 1 < gw, inside[i + 1] == 1, side(i) != side(i + 1) { sum += Double(right[i]) }
                        if i + gw < n, inside[i + gw] == 1, side(i) != side(i + gw) { sum += Double(down[i]) }
                    }
                    return sum
                }
                var least = Double.infinity
                for mask in 0..<(1 << n) { least = min(least, cost { mask >> $0 & 1 == 1 }) }
                tried += 1
                if abs(cost { labels[$0] == 1 } - least) > 1e-6 { wrong += 1 }
            }
            // And a bigger one with an answer: held to one side at the left edge and the other at the right, with one
            // column cheap to cut beside, that's where it's cut.
            let gw = 40, gh = 30, n = gw * gh, cheap = 13
            let inside = [UInt8](repeating: 1, count: n)
            let zero = (0..<n).map { Float($0 % gw == gw - 1 ? 1000 : 0) }, one = (0..<n).map { Float($0 % gw == 0 ? 1000 : 0) }
            let right = (0..<n).map { Float($0 % gw == cheap ? 1 : 10) }, down = [Float](repeating: 10, count: n)
            var labels = [UInt8](repeating: 2, count: n)
            let made = iv_grid_cut(Int32(gw), Int32(gh), inside, zero, one, right, down, &labels) != 0
            let along = (0..<n).allSatisfy { labels[$0] == ($0 % gw > cheap ? 1 : 0) }
            check(tried > 350 && wrong == 0 && refused == 0 && made && along,
                  "the line between pictures is drawn the cheapest way (\(tried) small grids against every way of splitting them: \(wrong) dearer; a cheap column is found)")
        }

        // Something near the camera, which two pictures taken a step apart show in different places: each place shows
        // one picture or the other, never the thing half see-through over what's behind it.
        let near = (color: (r: 40.0, g: 250.0, b: 60.0), radius: 56.0, inA: SIMD2(650.0, 380.0), inB: SIMD2(350.0, 420.0))
        func withThing(_ image: CGImage, at p: SIMD2<Double>) -> CGImage? {
            guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            ctx.setFillColor(CGColor(srgbRed: near.color.r / 255, green: near.color.g / 255, blue: near.color.b / 255, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: p.x - near.radius, y: Double(image.height) - p.y - near.radius, width: 2 * near.radius, height: 2 * near.radius))
            return ctx.makeImage()
        }
        if let ta = picture(withThing(va, at: near.inA), lens: false), let tb = picture(withThing(vb, at: near.inB), lens: false),
           let clean = try? Stitch.layout(of: [pa, pb]), let layout = try? Stitch.layout(of: [ta, tb]),
           let plain = try? Stitch.render([pa, pb], layout: clean, look: Stitch.Look(), sharp: true) {
            let background = bytes(plain.image)
            /// How many pixels of the thing's two places show it mixed with what's behind it (between a quarter and three
            /// quarters of the way from one to the other), and how many show it whole.
            func mixed(_ layout: Stitch.Layout) -> (mixed: Int, whole: Int, looked: Int) {
                guard let stitched = try? Stitch.render([ta, tb], layout: layout, look: Stitch.Look(), sharp: true) else { return (0, 0, 0) }
                let px = bytes(stitched.image)
                // (Both stitched pictures are the middle picture's own, wider: a place in one is the same place in the other,
                // but for where their corners are.)
                func corner(_ s: Stitch.Stitched, _ l: Stitch.Layout) -> SIMD2<Double> { SIMD2(l.focal * s.origin.x + l.center.x, l.focal * s.origin.y + l.center.y) }
                guard layout.reference == clean.reference else { return (0, 0, 0) }
                let here = corner(stitched, layout), there = corner(plain, clean)
                var mixed = 0, whole = 0, looked = 0
                for (i, at) in [near.inA, near.inB].enumerated() {
                    guard let onto = layout.onto[i] else { continue }
                    let p = onto * SIMD3(at.x, at.y, 1), cx = p.x / p.z - here.x, cy = p.y / p.z - here.y, r = near.radius * 0.8
                    for y in Int(cy - r)...Int(cy + r) {
                        for x in Int(cx - r)...Int(cx + r) where hypot(Double(x) - cx, Double(y) - cy) < r {
                            let bx = x + Int((here.x - there.x).rounded()), by = y + Int((here.y - there.y).rounded())
                            guard x >= 0, y >= 0, x < stitched.image.width, y < stitched.image.height,
                                  bx >= 0, by >= 0, bx < plain.image.width, by < plain.image.height else { continue }
                            let a = (y * stitched.image.width + x) * 4, b = (by * plain.image.width + bx) * 4
                            guard px[a + 3] == 255, background[b + 3] == 255 else { continue }
                            var toThing = 0.0, moved = 0.0
                            for (c, v) in [near.color.r, near.color.g, near.color.b].enumerated() {
                                toThing += abs(v - Double(background[b + c]))
                                moved += abs(Double(px[a + c]) - Double(background[b + c]))
                            }
                            // (Where the thing is hardly different from what's behind it, there's nothing to tell by.)
                            guard toThing > 200 else { continue }
                            looked += 1
                            if moved > 0.75 * toThing { whole += 1 } else if moved > 0.25 * toThing { mixed += 1 }
                        }
                    }
                }
                return (mixed, whole, looked)
            }
            let cut = mixed(layout)
            var faded = layout
            faded.seams = nil
            let before = mixed(faded)
            check(layout.seams != nil && cut.looked > 8000 && cut.whole > 3000 && Double(cut.mixed) < 0.02 * Double(cut.looked)
                    && Double(before.mixed) > 0.3 * Double(before.looked),
                  String(format: "something near, which two pictures show in different places, shows whole or not at all (mixed with what's behind it in %.1f%% of %d pixels; %.0f%% when the pictures cross-fade)",
                         100 * Double(cut.mixed) / Double(max(cut.looked, 1)), cut.looked, 100 * Double(before.mixed) / Double(max(before.looked, 1))))

            // The seams stay where they are when the view is turned, and at any size: two plain pictures, one red and one
            // blue, laid out and cut as those two.
            func plainPicture(_ r: Double, _ g: Double, _ b: Double) -> Stitch.Picture? {
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                return ctx.makeImage().flatMap { Stitch.Picture($0, space: sRGB) }
            }
            let looks = [Stitch.Look(shape: .flat, level: 5, tilt: 3, turn: 8), Stitch.Look(shape: .cylinder, level: -4, tilt: 2, turn: -6),
                         Stitch.Look(shape: .sphere, level: 3, tilt: -3, turn: 5)]
            if let red = plainPicture(1, 0, 0), let blue = plainPicture(0, 0, 1),
               let straight = try? Stitch.render([red, blue], layout: layout, look: Stitch.Look(shape: .flat), sharp: true),
               let small = try? Stitch.render([red, blue], layout: layout, look: Stitch.Look(shape: .flat), maxSide: 500) {
                let ps = bytes(straight.image), pm = bytes(small.image)
                /// 0 for the red picture's, 1 for the blue one's, nil where neither is there or they're mixed (at a seam).
                func whose(_ px: [UInt8], _ i: Int) -> Int? {
                    guard px[i + 3] == 255 else { return nil }
                    let r = Int(px[i]), b = Int(px[i + 2])
                    return r > 4 * b + 40 ? 0 : (b > 4 * r + 40 ? 1 : nil)
                }
                /// Of a view's places, how many are the picture's whose they are in the straight flat view, and how many the other's.
                func against(_ look: Stitch.Look) -> (same: Int, other: Int, least: Int, shape: Stitch.Shape)? {
                    guard let view = try? Stitch.render([red, blue], layout: layout, look: look, sharp: true) else { return nil }
                    let pt = bytes(view.image), turn = Stitch.turned(look)
                    var same = 0, other = 0, both = [0, 0]
                    for y in stride(from: 2, to: view.image.height, by: 5) {
                        for x in stride(from: 2, to: view.image.width, by: 5) {
                            guard let mine = whose(pt, (y * view.image.width + x) * 4) else { continue }
                            // This pixel's direction in the view, and where that direction shows in the straight one.
                            let u = (Double(x) + 0.5) / view.scale + view.origin.x, v = (Double(y) + 0.5) / view.scale + view.origin.y
                            let seen: SIMD3<Double>
                            switch view.shape {
                            case .cylinder: seen = SIMD3(sin(u), v, cos(u))
                            case .sphere: seen = SIMD3(sin(u) * cos(v), sin(v), cos(u) * cos(v))
                            default: seen = SIMD3(u, v, 1)
                            }
                            let ray = turn * seen
                            guard ray.z > 1e-6 else { continue }
                            let sx = Int(((ray.x / ray.z - straight.origin.x) * straight.scale).rounded(.down))
                            let sy = Int(((ray.y / ray.z - straight.origin.y) * straight.scale).rounded(.down))
                            guard sx >= 0, sy >= 0, sx < straight.image.width, sy < straight.image.height,
                                  let theirs = whose(ps, (sy * straight.image.width + sx) * 4) else { continue }
                            if mine == theirs { same += 1 } else { other += 1 }
                            both[mine] += 1
                        }
                    }
                    return (same, other, min(both[0], both[1]), view.shape)
                }
                let turned = looks.map(against)
                // (And the small one is the big one made smaller.)
                var smallSame = 0, smallOther = 0
                let f = Double(straight.image.width) / Double(small.image.width)
                for y in stride(from: 1, to: small.image.height, by: 3) {
                    for x in stride(from: 1, to: small.image.width, by: 3) {
                        let bx = min(straight.image.width - 1, Int((Double(x) + 0.5) * f)), by = min(straight.image.height - 1, Int((Double(y) + 0.5) * f))
                        guard let mine = whose(pm, (y * small.image.width + x) * 4), let theirs = whose(ps, (by * straight.image.width + bx) * 4) else { continue }
                        if mine == theirs { smallSame += 1 } else { smallOther += 1 }
                    }
                }
                let held = zip(looks, turned).allSatisfy { look, t in
                    t.map { $0.shape == look.shape && $0.same > 20000 && $0.least > 3000 && Double($0.other) < 0.004 * Double($0.same) } ?? false
                }
                check(held && smallSame > 10000 && Double(smallOther) < 0.004 * Double(smallSame),
                      "the seams stay where they are when the view is turned, in each shape, and at preview size ("
                        + turned.map { t in t.map { String(format: "%.2f%%", 100 * Double($0.other) / Double(max($0.same, 1))) } ?? "no view" }.joined(separator: ", ")
                        + String(format: " and %.2f%% of places given to the other picture)", 100 * Double(smallOther) / Double(max(smallSame, 1))))
            } else {
                check(false, "plain pictures to see the seams by")
            }
        } else {
            check(false, "views with something near to stitch")
        }

        // A picture taken at twice the zoom is joined to one that isn't: by the lenses the files name, each is compared
        // at the size that shows things as large as the other does.
        let zoomed = Camera(yaw: 8, pitch: 1)
        if let whole = StitchViews.view(of: world, zoomed, origin: CGPoint(x: w / 4, y: h / 4), size: CGSize(width: w / 2, height: h / 2)),
           let za = picture(va, lens: true),
           let enlarged = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let zb = ({ () -> Stitch.Picture? in
               enlarged.interpolationQuality = .high
               enlarged.draw(whole, in: CGRect(x: 0, y: 0, width: w, height: h))
               return enlarged.makeImage().flatMap { Stitch.Picture($0, focal: 2 * StitchViews.focal, space: sRGB) }
           })() {
            // (The middle half of what that camera sees, made as big as the other picture: what a lens twice as long shows.)
            let layout = try? Stitch.layout(of: [za, zb])
            var worst = 0.0, sum = 0.0, n = 0
            if let layout, layout.joined == [0, 1], let ontoA = layout.onto[1].map({ (layout.onto[0] ?? matrix_identity_double3x3).inverse * $0 }) {
                let truth = StitchViews.truth(zoomed, onto: a)
                for gy in 0..<10 {
                    for gx in 0..<12 {
                        // A point of the zoomed picture, and the same point in the whole view of its camera.
                        let p = SIMD3((Double(gx) + 0.5) / 12 * Double(w), (Double(gy) + 0.5) / 10 * Double(h), 1)
                        let t = truth * SIMD3(Double(w) / 4 + p.x / 2, Double(h) / 4 + p.y / 2, 1), f = ontoA * p
                        guard t.z > 0, f.z > 0, t.x / t.z >= 0, t.y / t.z >= 0, t.x / t.z < Double(w), t.y / t.z < Double(h) else { continue }
                        let d = hypot(f.x / f.z - t.x / t.z, f.y / f.z - t.y / t.z)
                        worst = max(worst, d)
                        sum += d
                        n += 1
                    }
                }
            }
            check(n > 40 && sum / Double(max(n, 1)) < 0.6 && worst < 2,
                  String(format: "a picture taken at twice the zoom is lined up with one that isn't (%.2f pixels off on average, %.2f at worst, over %d points)",
                         sum / Double(max(n, 1)), worst, n))
            // Where the zoomed picture lies, inside the other, the stitched picture is made of it: it shows a quarter
            // of what the other does (less its own rim), twice as finely. (Before, the line between two pictures cost
            // nothing only when the wider one took everything, and it did: of a set of 17 the three widest made up
            // five sixths of the stitched picture, enlarged.)
            if let owners = layout?.seams?.owners, let zoomedAt = layout?.joined.firstIndex(of: 1) {
                let covered = owners.cells.filter { $0 != 255 }.count, its = owners.cells.filter { $0 == UInt8(zoomedAt) }.count
                let share = Double(its) / Double(max(covered, 1))
                check(share > 0.15 && share < 0.27, String(format: "where a picture taken closer in lies inside a wider one, that part of the stitched picture is its own (%.1f%% of it, of the quarter it shows)", share * 100))
            } else {
                check(false, "seams for a zoomed picture and a wider one")
            }
        } else {
            check(false, "a zoomed view to stitch")
        }

        // Four times the zoom (a phone's 0.5× beside its 2×): both pictures 1,920 wide, one showing a quarter as far
        // across. How one lies on the other was judged as for one lens, where a picture a quarter the size can't be
        // right, so the pair was matched and then left out.
        func enlarged(_ image: CGImage?, focal: Double) -> Stitch.Picture? {
            guard let image, let ctx = CGContext(data: nil, width: 2 * w, height: 2 * h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 2 * w, height: 2 * h))
            return ctx.makeImage().flatMap { Stitch.Picture($0, focal: focal, space: sRGB) }
        }
        if let wideOne = enlarged(va, focal: 2 * StitchViews.focal),
           let closeOne = enlarged(StitchViews.view(of: world, zoomed, origin: CGPoint(x: w * 3 / 8, y: h * 3 / 8), size: CGSize(width: w / 4, height: h / 4)), focal: 8 * StitchViews.focal) {
            let layout = try? Stitch.layout(of: [wideOne, closeOne])
            var worst = 0.0, sum = 0.0, n = 0
            if let layout, layout.joined == [0, 1], let ontoA = layout.onto[1].map({ (layout.onto[0] ?? matrix_identity_double3x3).inverse * $0 }) {
                let truth = StitchViews.truth(zoomed, onto: a)
                for gy in 0..<10 {
                    for gx in 0..<12 {
                        let p = SIMD3((Double(gx) + 0.5) / 12 * Double(2 * w), (Double(gy) + 0.5) / 10 * Double(2 * h), 1)
                        let t = truth * SIMD3(Double(w) * 3 / 8 + p.x / 8, Double(h) * 3 / 8 + p.y / 8, 1), f = ontoA * p
                        guard t.z > 0, f.z > 0, t.x / t.z >= 0, t.y / t.z >= 0, t.x / t.z < Double(w), t.y / t.z < Double(h) else { continue }
                        let d = hypot(f.x / f.z - 2 * t.x / t.z, f.y / f.z - 2 * t.y / t.z)
                        worst = max(worst, d)
                        sum += d
                        n += 1
                    }
                }
            }
            check(n > 40 && sum / Double(max(n, 1)) < 1.5 && worst < 4,
                  n > 0 ? String(format: "a picture taken at four times the zoom is lined up with one that isn't (%.2f pixels off on average, %.2f at worst, over %d points)", sum / Double(max(n, 1)), worst, n)
                        : "a picture taken at four times the zoom is lined up with one that isn't (it wasn't joined)")
        } else {
            check(false, "views four times apart in zoom to stitch")
        }

        // Two pictures that agree only about what's far away (the rest of one is of somewhere else, as from a few
        // steps on) are still joined, by the strip they share: 86 of the picture's 720 rows here, which leaves some
        // 25 pairs agreeing of some 290 paired, where a tenth of them used to be asked for. (A strip that thin holds
        // a picture less firmly than a whole overlap does: within 4 pixels.) A strip of 72 rows leaves too few to
        // go by, and the picture is then left out, not put somewhere: counting every corner that lay about where
        // it should as agreeing, it was joined 45 pixels off.
        /// How far off the strip is placed at worst (nil when the pictures aren't joined), and at how many points.
        func joinedByStrip(_ strip: Int) -> (worst: Double?, points: Int) {
            let far = Camera(yaw: 15, pitch: 2, roll: 1.5)
            guard let other = StitchViews.view(of: lake.cgImage, Camera(yaw: 5)), let vf = StitchViews.view(of: world, far),
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return (nil, 0)
            }
            ctx.draw(other, in: CGRect(x: 0, y: 0, width: w, height: h))
            // (The top strip is the harbor's.)
            ctx.clip(to: CGRect(x: 0, y: h - strip, width: w, height: strip))
            ctx.draw(vf, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let mixed = picture(ctx.makeImage(), lens: false), let layout = try? Stitch.layout(of: [pa, mixed]), layout.joined == [0, 1],
                  let found = layout.onto[1 - layout.reference] else { return (nil, 0) }
            let truth = layout.reference == 0 ? StitchViews.truth(far, onto: a) : StitchViews.truth(a, onto: far)
            var worst = 0.0, n = 0
            for gy in 0..<5 {
                for gx in 0..<16 {
                    let p = SIMD3((Double(gx) + 0.5) / 16 * Double(w), (Double(gy) + 0.5) / 5 * Double(strip), 1)
                    let t = truth * p, f = found * p
                    guard t.z > 0, f.z > 0, t.x / t.z >= 0, t.y / t.z >= 0, t.x / t.z < Double(w), t.y / t.z < Double(h) else { continue }
                    worst = max(worst, hypot(f.x / f.z - t.x / t.z, f.y / f.z - t.y / t.z))
                    n += 1
                }
            }
            return (worst, n)
        }
        let strip = joinedByStrip(86)
        if let worst = strip.worst {
            check(strip.points > 15 && worst < 4,
                  String(format: "two pictures that agree only about what's far away are joined by that (%.2f pixels off at worst, over %d points of the strip they share)", worst, strip.points))
        } else {
            check(false, "two pictures that agree only about what's far away are joined by that (they weren't)")
        }
        let thin = joinedByStrip(72)
        check(thin.worst.map { $0 < 2 } ?? true,
              thin.worst.map { String(format: "a picture that shares too little to go by is left out, not put somewhere (it was joined, %.2f pixels off at worst)", $0) }
                  ?? "a picture that shares too little to go by is left out, not put somewhere")

        // With a lens: a camera panned while tilted up is leveled, and a wide view is wrapped on a cylinder.
        let up1 = Camera(yaw: -15, pitch: 9), up2 = Camera(yaw: 15, pitch: 9)
        if let p1 = picture(StitchViews.view(of: world, up1), lens: true), let p2 = picture(StitchViews.view(of: world, up2), lens: true),
           let layout = try? Stitch.layout(of: [p1, p2]) {
            let truth = StitchViews.rotation(layout.reference == 0 ? up1 : up2).transpose * SIMD3(0, 1, 0)
            let off = acos(min(1, simd_dot(simd_normalize(layout.upright.columns.1), truth))) * 180 / .pi
            check(layout.knowsLens && layout.isLevel && off < 2, String(format: "a camera panned while tilted up is looked at level (down is right to %.1f°)", off))
            let wrapped = Stitch.size(for: [p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder))
            let flat = Stitch.size(for: [p1, p2], layout: layout, look: Stitch.Look(shape: .flat))
            check(Stitch.shape(for: [p1, p2], layout: layout) == .cylinder && (flat?.size.width ?? 0) > (wrapped?.size.width ?? .infinity) * 1.05,
                  "a wide view is wrapped on a cylinder, which a flat one is wider than (\(Int(wrapped?.size.width ?? 0)) and \(Int(flat?.size.width ?? 0)) across)")
            // Level, Tilt and Turn re-aim the view: turned to the right, what was in the middle moves left.
            if let straight = try? Stitch.render([p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder), maxSide: 600),
               let turned = try? Stitch.render([p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder, turn: 10), maxSide: 600) {
                let moved = (straight.origin.x - turned.origin.x) * 180 / .pi
                check(abs(moved - 10) < 0.5, String(format: "Turn looks further round (the view starts %.1f° further left)", moved))
            }

            // Filled instead of cropped: nothing is left uncovered, and the pictures themselves are as they were.
            do {
                let canvas = try Stitch.render([p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder), maxSide: 900)
                let covered = Stitch.covered(RGBABitmap(width: canvas.image.width, height: canvas.image.height, pixels: bytes(canvas.image)), inset: 12)
                func inside(_ x: Int, _ y: Int) -> Bool { covered[y * canvas.image.width + x] == 1 }
                for method in ExtendMethod.allCases {
                    if method == .generate, !GenerativeModel.isInstalled { print("  • generative model not installed; skipping a generated fill"); continue }
                    let filling = try await Stitch.fill(canvas, method: method, prompt: GenerativeExtend.prompt("a harbor"), seed: 3)
                    guard let made = Stitch.finished(canvas, edges: .fill, filling: filling) else { check(false, "\(method.title) fills a stitched picture"); continue }
                    writeJPEG(made, to: out.appendingPathComponent("stitched-\(method.rawValue).jpg"))
                    let all = bytes(made)
                    var bare = 0, dark = 0, outside = 0
                    for i in 0..<(made.width * made.height) {
                        if all[i * 4 + 3] != 255 { bare += 1 }
                        if covered[i] == 0 { outside += 1; if all[i * 4] < 6 && all[i * 4 + 1] < 6 && all[i * 4 + 2] < 6 { dark += 1 } }
                    }
                    let d = difference(made, canvas.image, where: inside)
                    check(canvas.coverage < 0.97 && made.width == canvas.image.width && bare == 0 && dark < outside / 20 && d.mean < 2.5,
                          String(format: "%@ fills what the pictures don't cover (%.0f%% of it) and leaves them as they were (off by %.1f levels)",
                                 method.title, (1 - canvas.coverage) * 100, d.mean))
                }

                // Saved at the pictures' full size from a filling made much smaller, as Save does: the filled parts get the
                // pictures' own fine texture (without it they're an enlargement, smooth beside them), and no picture's
                // outermost pixels come out black (they did: a line between the pictures and what was filled in).
                let small = try Stitch.render([p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder), maxSide: 450)
                let full = try Stitch.render([p1, p2], layout: layout, look: Stitch.Look(shape: .cylinder), sharp: true)
                /// Whether each pixel is one of the pictures', and how many of their outermost pixels are black.
                func rim(_ image: CGImage) -> (covered: [Bool], rim: Int, black: Int) {
                    let px = bytes(image), w = image.width, h = image.height
                    let covered = (0..<(w * h)).map { px[$0 * 4 + 3] == 255 }
                    var rim = 0, black = 0
                    for y in 1..<(h - 1) {
                        for x in 1..<(w - 1) where covered[y * w + x] {
                            guard !covered[y * w + x - 1] || !covered[y * w + x + 1] || !covered[(y - 1) * w + x] || !covered[(y + 1) * w + x] else { continue }
                            rim += 1
                            if px[(y * w + x) * 4] < 4 && px[(y * w + x) * 4 + 1] < 4 && px[(y * w + x) * 4 + 2] < 4 { black += 1 }
                        }
                    }
                    return (covered, rim, black)
                }
                let preview = rim(small.image), saved = rim(full.image)
                check(preview.rim > 200 && saved.rim > 200 && preview.black * 20 < preview.rim && saved.black * 20 < saved.rim,
                      "the pictures' outermost pixels aren't black (\(preview.black) of \(preview.rim) in the preview, \(saved.black) of \(saved.rim) at full size)")
                let filling = try await Stitch.fill(small, method: .match, prompt: "", seed: 3)
                if let textured = Stitch.finished(full, edges: .fill, filling: filling),
                   let plain = Stitch.finished(full, edges: .fill, filling: filling, texture: false) {
                    writeJPEG(textured, to: out.appendingPathComponent("stitched-textured.jpg"))
                    writeJPEG(plain, to: out.appendingPathComponent("stitched-plain.jpg"))
                    let w = full.image.width, h = full.image.height
                    /// How much fine detail (a pixel against the four beside it, levels) the pictures' parts have, or the filled ones.
                    func fine(_ image: CGImage, pictures: Bool) -> Double {
                        let px = bytes(image)
                        func light(_ i: Int) -> Double { (Double(px[i * 4]) + 2 * Double(px[i * 4 + 1]) + Double(px[i * 4 + 2])) / 4 }
                        var sum = 0.0, n = 0
                        for y in 1..<(h - 1) {
                            for x in 1..<(w - 1) {
                                let i = y * w + x
                                guard saved.covered[i] == pictures, saved.covered[i - 1] == pictures, saved.covered[i + 1] == pictures,
                                      saved.covered[i - w] == pictures, saved.covered[i + w] == pictures else { continue }
                                let d = light(i) - (light(i - 1) + light(i + 1) + light(i - w) + light(i + w)) / 4
                                sum += d * d
                                n += 1
                            }
                        }
                        return n > 0 ? (sum / Double(n)).squareRoot() : 0
                    }
                    let theirs = fine(textured, pictures: true), with = fine(textured, pictures: false), without = fine(plain, pictures: false)
                    let counts = filling.detail?.counts
                    check(counts != nil && counts!.moved > 0 && counts!.none == 0 && with > without * 1.5 && with > theirs * 0.6 && with < theirs * 1.5,
                          String(format: "what's filled in is as finely textured as the pictures (%.1f levels of fine detail against their %.1f; %.1f enlarged without)",
                                 with, theirs, without))
                    let kept = difference(textured, full.image, where: { x, y in
                        x > 8 && y > 8 && x < w - 8 && y < h - 8 && saved.covered[(y - 8) * w + x] && saved.covered[(y + 8) * w + x]
                            && saved.covered[y * w + x - 8] && saved.covered[y * w + x + 8]
                    })
                    check(kept.mean < 0.5, String(format: "and the pictures are kept as they are to within a few pixels of their edges (off by %.2f levels)", kept.mean))
                } else {
                    check(false, "a filled stitched picture at full size")
                }

                // Fill's frame: the part of the stitched picture that's kept. Dragged by its edges and corners,
                // it stays on the picture and no smaller than a tenth of it; an edge let go near the picture's
                // own is on it; the inside moves it.
                let whole = StitchFrame.whole
                func near(_ a: CGRect, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Bool {
                    abs(a.minX - x) < 1e-9 && abs(a.minY - y) < 1e-9 && abs(a.width - w) < 1e-9 && abs(a.height - h) < 1e-9
                }
                let inner = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
                check(near(StitchFrame.dragged(whole, .left, by: CGSize(width: 0.3, height: 0.4)), 0.3, 0, 0.7, 1)
                        && near(StitchFrame.dragged(whole, .bottomRight, by: CGSize(width: -0.95, height: -0.95)), 0, 0, 0.1, 0.1)
                        && near(StitchFrame.dragged(whole, .topLeft, by: CGSize(width: 2, height: 2)), 0.9, 0.9, 0.1, 0.1)
                        && near(StitchFrame.dragged(inner, .inside, by: CGSize(width: 0.9, height: -0.9)), 0.5, 0, 0.5, 0.5)
                        && near(StitchFrame.dragged(inner, .left, by: CGSize(width: -0.195, height: 0)), 0, 0.2, 0.7, 0.5)
                        && near(StitchFrame.dragged(inner, .top, by: CGSize(width: 0.3, height: -0.1)), 0.2, 0.1, 0.5, 0.6)
                        && StitchFrame.dragged(StitchFrame.dragged(whole, .right, by: CGSize(width: -0.4, height: 0)), .right, by: CGSize(width: 0.395, height: 0)) == whole
                        && StitchFrame.holds(inner, inner.insetBy(dx: 0.05, dy: 0)) && !StitchFrame.holds(inner, inner.offsetBy(dx: 0.01, dy: 0))
                        && StitchFrame.holds(whole, inner) && !StitchFrame.holds(inner, whole),
                      "Fill's frame drags by its edges, corners and inside: on the picture, a tenth of it at least, back on the picture's edge when let go near it")

                // Part of a stitched picture is those pixels, placed where they were; how much of a frame is
                // covered is counted exactly.
                let f = CGRect(x: 0.0, y: 0.0, width: 0.55, height: 1.0), g = CGRect(x: 0.02, y: 0.03, width: 0.4, height: 0.97)
                let fp = Stitch.pixels(of: f, width: canvas.image.width, height: canvas.image.height)
                if let part = Stitch.part(of: canvas, frame: f), let cover = Stitch.Cover(canvas.image) {
                    let a = bytes(part.image), b = bytes(canvas.image)
                    var same = part.image.width == fp.width && part.image.height == fp.height, opaque = 0
                    if same {
                        for y in 0..<fp.height {
                            for x in 0..<fp.width {
                                let i = (y * fp.width + x) * 4, j = ((y + fp.y) * canvas.image.width + x + fp.x) * 4
                                if a[i + 3] == 255 { opaque += 1 }
                                if a[i] != b[j] || a[i + 1] != b[j + 1] || a[i + 2] != b[j + 2] || a[i + 3] != b[j + 3] { same = false }
                            }
                        }
                    }
                    let exact = Double(opaque) / Double(max(fp.width * fp.height, 1))
                    let all = Double((0..<(canvas.image.width * canvas.image.height)).reduce(0) { $0 + (b[$1 * 4 + 3] == 255 ? 1 : 0) }) / Double(canvas.image.width * canvas.image.height)
                    check(same && abs((part.origin.x - canvas.origin.x) * canvas.scale - Double(fp.x)) < 1e-6 && abs(part.origin.y - canvas.origin.y) < 1e-9
                            && part.scale == canvas.scale && abs(part.coverage - exact) < 1e-9 && abs(cover.coverage(of: f) - exact) < 1e-9
                            && abs(cover.coverage(of: nil) - all) < 1e-9 && exact < 0.999 && cover.coverage(of: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)) == 1
                            && Stitch.part(of: canvas, frame: whole)?.image.width == canvas.image.width,
                          String(format: "a frame's part of a stitched picture is those pixels where they were, and how much of it is covered is counted (%.1f%%, %.1f%% of the whole)",
                                 exact * 100, all * 100))
                } else {
                    check(false, "part of a stitched picture")
                }
                check(Stitch.fillSide(for: nil, width: 1800, height: 900) == Stitch.fillSide
                        && Stitch.fillSide(for: CGRect(x: 0.25, y: 0, width: 0.5, height: 1), width: 1800, height: 900) == 2 * Stitch.fillSide
                        && Stitch.fillSide(for: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), width: 1800, height: 900) == 3 * Stitch.fillSide,
                      "a frame is filled at the size a whole picture would be: the stitched picture is made bigger for it, up to three times")

                // "Nothing to fill" is for a frame the pictures cover, but perhaps for the pixels on its very
                // edge; not for one with a small bare corner (which the rule before took for covered: more than
                // 99.95% of it is, and saving it cut it down to Crop's rectangle).
                do {
                    let cw = 1800, ch = 900
                    func plate(_ isBare: (Int, Int) -> Bool) -> Stitch.Cover? {
                        var px = [UInt8](repeating: 255, count: cw * ch * 4)
                        for y in 0..<ch { for x in 0..<cw where isBare(x, y) { for c in 0..<4 { px[(y * cw + x) * 4 + c] = 0 } } }
                        let image = px.withUnsafeMutableBytes { raw -> CGImage? in
                            CGContext(data: raw.baseAddress, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
                        }
                        return image.flatMap { Stitch.Cover($0) }
                    }
                    let corner = plate { x, y in x + y < 39 }, ring = plate { x, y in x == 0 || y == 0 || x == cw - 1 || y == ch - 1 }
                    let two = plate { x, y in x < 2 }, none = plate { _, _ in false }
                    let past = CGRect(x: 40.0 / Double(cw), y: 0, width: 1 - 40.0 / Double(cw), height: 1)
                    check(corner != nil && ring != nil && two != nil && none != nil
                            && (corner?.coverage(of: nil) ?? 0) > 0.9995 && corner?.covers(nil) == false && corner?.covers(past) == true
                            && ring?.covers(nil) == true && two?.covers(nil) == false && none?.covers(nil) == true
                            && none?.covers(CGRect(x: 0.2, y: 0.3, width: 0.1, height: 0.1)) == true,
                          String(format: "there's nothing to fill only in a frame the pictures cover to its edge: a small bare corner is something to fill (%.3f%% covered), a bare pixel along the edge isn't",
                                 100 * (corner?.coverage(of: nil) ?? 0)))
                }

                // A frame with nothing to fill is kept as it is: the frame's own pixels at full size, the
                // pictures in it as they were, and the stray pixels they don't cover at its edge given their
                // neighbours' color (not Crop's rectangle inside it, which is smaller).
                if let inside = full.covered, let smallCover = Stitch.Cover(small.image), let smallInside = small.covered {
                    let fw = Double(full.image.width), fh = Double(full.image.height), k = 3.0
                    let x0 = max(0, inside.minX - k), y0 = max(0, inside.minY - k), x1 = min(fw, inside.maxX + k), y1 = min(fh, inside.maxY + k)
                    let loose = CGRect(x: x0 / fw, y: y0 / fh, width: (x1 - x0) / fw, height: (y1 - y0) / fh)
                    let sw = Double(small.image.width), sh = Double(small.image.height)
                    func grown(_ by: Double) -> CGRect {
                        let a = max(0, smallInside.minX - by), b = max(0, smallInside.minY - by), c = min(sw, smallInside.maxX + by), d = min(sh, smallInside.maxY + by)
                        return CGRect(x: a / sw, y: b / sh, width: (c - a) / sw, height: (d - b) / sh)
                    }
                    if let part = Stitch.part(of: full, frame: loose), let kept = Stitch.finished(part, edges: .fill, filling: nil),
                       let cropped = Stitch.finished(part, edges: .crop, filling: nil) {
                        let want = Stitch.pixels(of: loose, width: full.image.width, height: full.image.height)
                        let px = bytes(kept), top = bytes(part.image)
                        var open = 0, changed = 0, far = 0
                        let pw = part.image.width, ph = part.image.height
                        if kept.width == pw, kept.height == ph {
                            for y in 0..<ph {
                                for x in 0..<pw {
                                    let i = (y * pw + x) * 4
                                    if top[i + 3] == 255 {
                                        if px[i] != top[i] || px[i + 1] != top[i + 1] || px[i + 2] != top[i + 2] { changed += 1 }
                                    } else {
                                        open += 1
                                        // (Like something the pictures show within a few pixels of it.)
                                        var least = 765
                                        for yy in max(0, y - 5)...min(ph - 1, y + 5) {
                                            for xx in max(0, x - 5)...min(pw - 1, x + 5) where top[(yy * pw + xx) * 4 + 3] == 255 {
                                                let j = (yy * pw + xx) * 4
                                                least = min(least, abs(Int(px[i]) - Int(top[j])) + abs(Int(px[i + 1]) - Int(top[j + 1])) + abs(Int(px[i + 2]) - Int(top[j + 2])))
                                            }
                                        }
                                        if least > 60 { far += 1 }
                                    }
                                }
                            }
                        }
                        check(kept.width == want.width && kept.height == want.height && open > 0 && open < pw * ph / 20 && changed == 0 && far * 50 <= open
                                && (cropped.width < kept.width || cropped.height < kept.height)
                                && smallCover.covers(grown(0)) && smallCover.covers(grown(1)) && !smallCover.covers(grown(3)),
                              "a frame with nothing to fill is kept as it is (\(kept.width) × \(kept.height), where Crop would keep \(cropped.width) × \(cropped.height); \(open) stray pixels at its edge took their neighbours' color, \(far) of them unlike anything near)")
                    } else {
                        check(false, "a frame with nothing to fill is kept as it is")
                    }
                } else {
                    check(false, "a covered part of a stitched picture to frame")
                }

                // The same with no frame. How much of a picture as rendered is covered is sampled (a pixel in
                // every few hundred of a big one), so it can say "all" of a picture with a bare column at its
                // edge, which the pictures stopped half a pixel short of: those pixels aren't left black.
                do {
                    let ww = 400, hh = 240
                    var px = [UInt8](repeating: 255, count: ww * hh * 4)
                    for y in 0..<hh {
                        for x in 0..<ww {
                            let i = (y * ww + x) * 4
                            px[i] = UInt8(120 + x % 100); px[i + 1] = UInt8(140 + y % 90); px[i + 2] = 200
                            if x == ww - 1 || (x < 3 && y < 3) { for c in 0..<4 { px[i + c] = 0 } }
                        }
                    }
                    let plate = px.withUnsafeMutableBytes { raw -> CGImage? in
                        CGContext(data: raw.baseAddress, width: ww, height: hh, bitsPerComponent: 8, bytesPerRow: ww * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
                    }
                    if let plate, let kept = Stitch.finished(Stitch.Stitched(image: plate, covered: CGRect(x: 3, y: 0, width: ww - 4, height: hh), coverage: 1, shape: .flat,
                                                                              trimmed: false, scale: 1, origin: .zero), edges: .fill, filling: nil) {
                        let out = bytes(kept)
                        var black = 0, changed = 0
                        for y in 0..<hh {
                            for x in 0..<ww {
                                let i = (y * ww + x) * 4
                                if x == ww - 1 || (x < 3 && y < 3) {
                                    if out[i] < 60 && out[i + 1] < 60 { black += 1 }
                                } else if abs(Int(out[i]) - (120 + x % 100)) > 2 || abs(Int(out[i + 1]) - (140 + y % 90)) > 2 {
                                    changed += 1
                                }
                            }
                        }
                        check(kept.width == ww && kept.height == hh && black == 0 && changed == 0,
                              "a whole stitched picture with nothing to fill is kept as it is, a bare column at its edge and a bare speck in its corner colored (\(black) of \(hh + 9) left black, \(changed) others changed)")
                    } else {
                        check(false, "a whole stitched picture with nothing to fill is kept as it is")
                    }
                }

                // A frame filled and saved at full size, as the sheet does: the frame's pixels, none bare, the
                // pictures in it as they were. And a filling made for a frame holds for a frame drawn in within
                // it: it lies where it did (enlarged without the texture step, the two are the same picture).
                if let smallPart = Stitch.part(of: small, frame: f), let fullPart = Stitch.part(of: full, frame: f), let within = Stitch.part(of: full, frame: g) {
                    let framed = try await Stitch.fill(smallPart, method: .match, prompt: "", seed: 3)
                    let want = Stitch.pixels(of: f, width: full.image.width, height: full.image.height), wantWithin = Stitch.pixels(of: g, width: full.image.width, height: full.image.height)
                    if let made = Stitch.finished(fullPart, edges: .fill, filling: framed), let plainWide = Stitch.finished(fullPart, edges: .fill, filling: framed, texture: false),
                       let plainWithin = Stitch.finished(within, edges: .fill, filling: framed, texture: false), let texturedWithin = Stitch.finished(within, edges: .fill, filling: framed) {
                        writeJPEG(made, to: out.appendingPathComponent("stitched-framed.jpg"))
                        let px = bytes(made), top = bytes(fullPart.image)
                        var bare = 0, dark = 0, open = 0
                        for i in 0..<(made.width * made.height) {
                            if px[i * 4 + 3] != 255 { bare += 1 }
                            if top[i * 4 + 3] != 255 { open += 1; if px[i * 4] < 6 && px[i * 4 + 1] < 6 && px[i * 4 + 2] < 6 { dark += 1 } }
                        }
                        let pw = fullPart.image.width, ph = fullPart.image.height
                        let kept = difference(made, fullPart.image, where: { x, y in
                            x > 8 && y > 8 && x < pw - 8 && y < ph - 8 && top[((y - 8) * pw + x) * 4 + 3] == 255 && top[((y + 8) * pw + x) * 4 + 3] == 255
                                && top[(y * pw + x - 8) * 4 + 3] == 255 && top[(y * pw + x + 8) * 4 + 3] == 255
                        })
                        check(made.width == want.width && made.height == want.height && open > made.width * made.height / 50 && bare == 0 && dark < open / 20 && kept.mean < 0.5,
                              String(format: "a frame of a stitched picture is filled and kept at full size (%d × %d of %d × %d, %.0f%% of it filled; the pictures off by %.2f levels)",
                                     made.width, made.height, full.image.width, full.image.height, 100 * Double(open) / Double(made.width * made.height), kept.mean))
                        // The same place in both: the frame within, against that part of the wider one.
                        let a = bytes(plainWithin), b = bytes(plainWide), t = bytes(texturedWithin)
                        let ox = wantWithin.x - want.x, oy = wantWithin.y - want.y
                        var sum = 0.0, n = 0, filledIn = 0, bareWithin = 0
                        if plainWithin.width == wantWithin.width, plainWithin.height == wantWithin.height {
                            for y in 0..<wantWithin.height {
                                for x in 0..<wantWithin.width {
                                    let i = (y * wantWithin.width + x) * 4, j = ((y + oy) * plainWide.width + x + ox) * 4
                                    if t[i + 3] != 255 { bareWithin += 1 }
                                    if top[j + 3] != 255 { filledIn += 1 }
                                    for c in 0..<3 { sum += abs(Double(a[i + c]) - Double(b[j + c])) }
                                    n += 3
                                }
                            }
                        }
                        check(n > 0 && filledIn > wantWithin.width * wantWithin.height / 100 && bareWithin == 0 && sum / Double(max(n, 1)) < 0.5,
                              String(format: "a filling made for a frame holds for a frame drawn in within it, lying where it did (off by %.2f levels over %d pixels, %d of them filled in)",
                                     sum / Double(max(n, 1)), n / 3, filledIn))
                    } else {
                        check(false, "a frame of a stitched picture filled")
                    }
                } else {
                    check(false, "parts of a stitched picture to fill")
                }
            } catch {
                check(false, "filling a stitched picture: \(error.localizedDescription)")
            }
        } else {
            check(false, "views with a lens to stitch")
        }

        // Pictures looking steeply up aren't leveled: they're looked at as they were taken. (The same two views, said
        // by their sensors to have been taken looking 60° up, or level.)
        let left = Camera(yaw: -12), right = Camera(yaw: 12)
        func sensed(_ camera: Camera, down: SIMD3<Double>) -> Stitch.Picture? {
            StitchViews.view(of: world, camera).flatMap {
                Stitch.Picture($0, focal: StitchViews.focal, down: StitchViews.rotation(camera).transpose * simd_normalize(down), space: sRGB)
            }
        }
        let steep = SIMD3(0, 0.5, -0.87), flat = SIMD3(0.0, 1, 0)
        if let s1 = sensed(left, down: steep), let s2 = sensed(right, down: steep), let f1 = sensed(left, down: flat), let f2 = sensed(right, down: flat),
           let up = try? Stitch.layout(of: [s1, s2]), let ahead = try? Stitch.layout(of: [f1, f2]) {
            check(ahead.isLevel && !up.isLevel, "pictures taken looking steeply up (60°, by their sensors) aren't leveled; taken level, they are")
        } else {
            check(false, "views to try leveling on")
        }

        // What a phone's motion sensor read says which way is down: tilted up 20°.
        let lens = [kCGImagePropertyExifLensModel as String: "iPhone 16 Pro back triple camera 6.765mm f/1.78"]
        func reading(_ values: [Double], orientation: Int) -> [String: Any] {
            [kCGImagePropertyMakerAppleDictionary as String: ["8": values], kCGImagePropertyExifDictionary as String: lens,
             kCGImagePropertyOrientation as String: orientation]
        }
        let s = sin(20 * Double.pi / 180), c = cos(20 * Double.pi / 180)
        let expected = SIMD3(0, c, -s)
        // (Held level; on its side, either way up; upside down; and on its side in a file saved with the turn applied.)
        let holds = [([-c, 0, s], 1), ([0, -c, s], 6), ([0, c, s], 8), ([c, 0, s], 3), ([0, -c, s], 1)]
        let read = holds.map { Stitch.down(from: reading($0.0, orientation: $0.1), edits: .identity) }
        var turned = EditState()
        turned.quarterTurns = 1
        check(read.allSatisfy { $0.map { simd_length($0 - expected) < 0.01 } == true }
                && Stitch.down(from: reading([-c, 0, s], orientation: 1), edits: turned) == nil && Stitch.down(from: [:], edits: .identity) == nil,
              "a phone's motion sensor says which way was down, however the phone was held (not for a picture turned since)")

        // Save: three hand-held views from files, stitched into a copy stacked with the first.
        let dir = out.appendingPathComponent("stitch")
        try? fm.removeItem(at: dir)
        let urls = StitchViews.writeSet(of: world, into: dir)
        guard urls.count == 3 else { return check(false, "views written to stitch from files") }
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(dir, selecting: urls[0])
        for _ in 0..<100 where model.decoded?.url != urls[0].standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
        do {
            var opened: [(decoded: DecodedImage, picture: Stitch.Picture)] = []
            for url in urls { opened.append(try await Stitch.open(url, edits: .identity, maxSide: Stitch.workingSide, space: opened.first?.picture.space)) }
            let pictures = opened.map(\.picture)
            let layout = try Stitch.layout(of: pictures)
            check(layout.joined == [0, 1, 2] && layout.reference == 1 && layout.knowsLens && layout.isLevel,
                  "three views from files are joined, the middle one in the middle, by the lens their files name")
            model.beginStitch(urls)
            check(model.stitchRequest?.urls == urls, "Stitch Pictures starts with the pictures chosen")
            model.stitchRequest = nil
            let look = Stitch.Look()
            let fit = Stitch.size(for: pictures, layout: layout, look: look)?.fit ?? 1
            let preview = try Stitch.render(pictures, layout: layout, look: look, maxSide: 600)
            model.saveStitched(urls, decoded: opened[0].decoded, layout: layout, look: look, edges: .crop, filling: nil, fit: fit, space: pictures[0].space)
            let copy = dir.appendingPathComponent("View 1 (Stitched).jpg")
            for _ in 0..<200 where !fm.fileExists(atPath: copy.path) { try? await Task.sleep(for: .milliseconds(100)) }
            let saved = (CGImageSourceCreateWithURL(copy as CFURL, nil)).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
            let width = saved?[kCGImagePropertyPixelWidth as String] as? Int ?? 0, height = saved?[kCGImagePropertyPixelHeight as String] as? Int ?? 0
            // (As wide for its height as the sheet's preview showed it would be.)
            let shown = preview.covered.map { $0.width / max($0.height, 1) } ?? 0
            check(fm.fileExists(atPath: copy.path) && ImageStacks.source(of: copy) == "View 1.jpg" && width > w * 5 / 4
                    && abs(Double(width) / Double(max(height, 1)) - shown) < 0.05 * shown,
                  "Save makes “View 1 (Stitched)” (\(width) × \(height)), stacked with the first picture\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")

            // Saved with Fill and a frame: the frame's part of the whole stitched picture, with what the pictures
            // don't cover in it filled.
            let frame = CGRect(x: 0.1, y: 0, width: 0.75, height: 1)
            if let size = Stitch.size(for: pictures, layout: layout, look: look), let part = Stitch.part(of: preview, frame: frame) {
                let filling = try await Stitch.fill(part, method: .match, prompt: "", seed: 5)
                let before = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                model.saveStitched(urls, decoded: opened[0].decoded, layout: layout, look: look, edges: .fill, filling: filling, frame: frame, fit: fit, space: pictures[0].space)
                var made: URL?
                for _ in 0..<200 where made == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                    made = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).subtracting(before).first { $0.contains("Stitched") && !$0.hasPrefix(".") }.map { dir.appendingPathComponent($0) }
                }
                try? await Task.sleep(for: .milliseconds(300))
                let want = Stitch.pixels(of: frame, width: Int((size.size.width * size.fit).rounded(.up)), height: Int((size.size.height * size.fit).rounded(.up)))
                if let made, let image = CGImageSourceCreateWithURL(made as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) {
                    // (Its corners, which no picture covers, aren't left black.)
                    let px = bytes(image)
                    var dark = 0, corners = 0
                    for (cx, cy) in [(0, 0), (image.width - 12, 0), (0, image.height - 12), (image.width - 12, image.height - 12)] {
                        for y in cy..<(cy + 12) { for x in cx..<(cx + 12) { corners += 1; let i = (y * image.width + x) * 4; if px[i] < 6 && px[i + 1] < 6 && px[i + 2] < 6 { dark += 1 } } }
                    }
                    check(abs(image.width - want.width) <= 1 && abs(image.height - want.height) <= 1 && part.coverage < 0.99 && dark < corners / 10,
                          "Save with Fill and a frame keeps the frame's part, filled (\(image.width) × \(image.height), wanted \(want.width) × \(want.height); \(Int((1 - part.coverage) * 100))% of it was uncovered)\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
                } else {
                    check(false, "Save with Fill and a frame makes a picture\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
                }
            } else {
                check(false, "a frame of the views to save")
            }

            // Saved with Fill and a frame the pictures cover: nothing was filled, and the frame is what's saved
            // (it was cut down to Crop's rectangle inside it).
            if let size = Stitch.size(for: pictures, layout: layout, look: look), let inside = preview.covered, let cover = Stitch.Cover(preview.image) {
                let pw = Double(preview.image.width), ph = Double(preview.image.height)
                let x0 = max(0, inside.minX - 1), y0 = max(0, inside.minY - 1), x1 = min(pw, inside.maxX + 1), y1 = min(ph, inside.maxY + 1)
                let frame = CGRect(x: x0 / pw, y: y0 / ph, width: (x1 - x0) / pw, height: (y1 - y0) / ph)
                let before = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                model.saveStitched(urls, decoded: opened[0].decoded, layout: layout, look: look, edges: .fill, filling: nil, frame: frame, fit: fit, space: pictures[0].space)
                var made: URL?
                for _ in 0..<200 where made == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                    made = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).subtracting(before).first { $0.contains("Stitched") && !$0.hasPrefix(".") }.map { dir.appendingPathComponent($0) }
                }
                try? await Task.sleep(for: .milliseconds(300))
                let fullW = Int((size.size.width * size.fit).rounded(.up)), fullH = Int((size.size.height * size.fit).rounded(.up))
                let want = Stitch.pixels(of: frame, width: fullW, height: fullH)
                // (What Crop keeps of it: smaller by the pixel of the preview on each side, at full size.)
                let less = Int((2 * Double(fullW) / pw).rounded(.down))
                if let made, let image = CGImageSourceCreateWithURL(made as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) {
                    // (Nothing left black at its edge: black there, where the picture a little way in isn't.)
                    let px = bytes(image), iw = image.width, ih = image.height
                    var stark = 0
                    for y in 0..<ih {
                        for x in 0..<iw where x < 3 || y < 3 || x >= iw - 3 || y >= ih - 3 {
                            let i = (y * iw + x) * 4, j = (min(max(y, 10), ih - 11) * iw + min(max(x, 10), iw - 11)) * 4
                            if px[i] < 6 && px[i + 1] < 6 && px[i + 2] < 6 && max(px[j], px[j + 1], px[j + 2]) > 48 { stark += 1 }
                        }
                    }
                    check(cover.covers(frame) && cover.coverage(of: frame) < 1 && less >= 3 && abs(image.width - want.width) <= 1 && abs(image.height - want.height) <= 1 && stark < 8,
                          "Save with Fill and a frame the pictures cover keeps the frame as it is (\(image.width) × \(image.height), wanted \(want.width) × \(want.height); Crop's part of it is \(less) narrower; \(stark) pixels left black at its edge)\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
                } else {
                    check(false, "Save with Fill and a frame the pictures cover makes a picture\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
                }
            } else {
                check(false, "a covered frame of the views to save")
            }
        } catch {
            check(false, "stitching from files: \(error.localizedDescription)")
        }
    }

    /// Combine Pictures: the subject placed, sized and flipped where the layout says, lit and shadowed; a
    /// transparent picture's subject from its transparency, a photo's from Vision; the first placement where
    /// it was; the copy saved beside the background and stacked with it. (`AOK_SELFTEST_ONLY=combine` runs
    /// just these.)
    private static func combineChecks(folder: URL, out: URL) async {
        let fm = FileManager.default
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func solid(_ w: Int, _ h: Int, _ r: Double, _ g: Double, _ b: Double, alpha: Bool = false) -> CGImage? {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            if alpha {
                // A disc with its right half lighter, on transparency.
                ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: w, height: h))
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 0.4, alpha: 1))
                ctx.fill(CGRect(x: w / 2 + w / 8, y: h / 3, width: w / 8, height: h / 3))
            } else {
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            return ctx.makeImage()
        }
        func pixel(_ image: CGImage, _ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int) {
            var px = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: -x * Double(image.width), y: -(1 - y) * Double(image.height) + 1, width: Double(image.width), height: Double(image.height)))
            return (Int(px[0]), Int(px[1]), Int(px[2]))
        }
        guard let blue = solid(800, 500, 0.1, 0.2, 0.9), let disc = solid(200, 200, 0.9, 0.1, 0.1, alpha: true) else {
            return check(false, "test pictures")
        }
        do {
            let subject = try await Combine.subject(of: disc, transparent: true)
            check(abs(subject.rect.width - 1) < 0.02 && abs(subject.rect.height - 1) < 0.02, "a transparent picture's subject is what isn't transparent")
            let layout = Combine.Layout(center: CGPoint(x: 0.3, y: 0.6), height: 0.4)
            guard let made = Combine.compose(background: blue, subject: subject, layout: layout, matchLighting: 0, shadow: 0) else {
                return check(false, "compose")
            }
            let center = pixel(made, 0.3, 0.6), corner = pixel(made, 0.95, 0.05)
            let w = 0.4 * 500 / 800   // its width, as a fraction of the background's
            check(made.width == 800 && made.height == 500 && center.r > 180 && center.b < 80 && corner.b > 180,
                  "the subject sits where the layout puts it, on the background, at the background's size (\(center), \(corner))")
            check(pixel(made, 0.3 + w * 0.6, 0.6).b > 150 && pixel(made, 0.3 + w * 0.45, 0.6).r > 180,
                  "and at the size it says (its edge where it should be)")
            let rightLight = pixel(made, 0.3 + w * 0.19, 0.6)
            var flipped = layout
            flipped.flipped = true
            let mirrored = Combine.compose(background: blue, subject: subject, layout: flipped, matchLighting: 0, shadow: 0).map { pixel($0, 0.3 - w * 0.19, 0.6) }
            check(rightLight.g > 200 && mirrored.map { $0.g > 200 } == true, "Flip mirrors it (its light patch moves to the other side)")
            let lit = Combine.compose(background: blue, subject: subject, layout: layout, matchLighting: 1, shadow: 0).map { pixel($0, 0.3, 0.6) }
            // (Light multiplies: a red subject in dark blue light gets darker, and bluer for its red.)
            check(lit.map { $0.r < center.r - 20 && Double($0.b) / Double($0.r) > Double(center.b) / Double(center.r) } == true,
                  "Match Lighting moves its light toward the background's (\(String(describing: lit)) from \(center))")
            let below = (x: 0.3, y: 0.6 + 0.2 + 0.006)
            let shaded = Combine.compose(background: blue, subject: subject, layout: layout, matchLighting: 0, shadow: 1).map { pixel($0, below.x, below.y) }
            let plain = pixel(made, below.x, below.y)
            check(shaded.map { $0.b < plain.b - 10 } == true, "Shadow darkens the background just outside it")
            // Erase: a stroke across its middle takes it away there (the background shows), ⌥ puts back part of it.
            let across = Combine.Stroke(points: [CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.8, y: 0.5)], radius: 0.06, restore: false)
            let back = Combine.Stroke(points: [CGPoint(x: 0.25, y: 0.5)], radius: 0.05, restore: true)
            let erased = Combine.erased(subject, by: [across]), restored = Combine.erased(subject, by: [across, back])
            let gone = Combine.compose(background: blue, subject: erased, layout: layout, matchLighting: 0, shadow: 0).map { pixel($0, 0.3, 0.6) }
            let kept = Combine.compose(background: blue, subject: erased, layout: layout, matchLighting: 0, shadow: 0).map { pixel($0, 0.3, 0.6 - 0.1) }
            let putBack = Combine.compose(background: blue, subject: restored, layout: layout, matchLighting: 0, shadow: 0).map { pixel($0, 0.3 - w / 4, 0.6) }
            check(gone.map { $0.b > 180 } == true && kept.map { $0.r > 180 } == true && putBack.map { $0.r > 180 } == true,
                  "Erase takes away what's painted over (the rest kept), and ⌥ puts it back")
            let initial = Combine.Layout.initial(for: Combine.Subject(image: subject.image, rect: CGRect(x: 0.5, y: 0.4, width: 0.3, height: 0.5)),
                                                 on: CGSize(width: 800, height: 500))
            check(abs(initial.height - 0.5) < 0.001 && abs(initial.center.y + initial.height / 2 - 0.9) < 0.001 && abs(initial.center.x - 0.65) < 0.001,
                  "it starts where it was in its own picture, at the same height, its bottom where it was")
        } catch {
            check(false, "Combine: \(error.localizedDescription)")
        }

        // A photo's subject comes from Vision; Save makes a stacked copy of the background.
        let fox = folder.appendingPathComponent("Red Fox.heic"), lake = folder.appendingPathComponent("Mountain Lake.heic")
        guard fm.fileExists(atPath: fox.path), fm.fileExists(atPath: lake.path) else { return check(false, "Red Fox and Mountain Lake test images") }
        let dir = out.appendingPathComponent("combine")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let background = dir.appendingPathComponent("Mountain Lake.heic")
        try? fm.copyItem(at: lake, to: background)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(dir, selecting: background)
        for _ in 0..<100 where model.decoded?.url != background.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
        do {
            let fg = try await model.combinePicture(fox)
            let subject = try await Combine.subject(of: fg.picture, transparent: fg.transparent)
            check(subject.rect.width > 0.1 && subject.rect.width < 0.95 && subject.rect.height > 0.2, "Vision lifts the fox from its photo (\(subject.rect))")
            let bg = try await model.combinePicture(background)
            let layout = Combine.Layout.initial(for: subject, on: CGSize(width: bg.picture.width, height: bg.picture.height))
            if let made = Combine.compose(background: bg.picture, subject: subject, layout: layout, matchLighting: 0.6, shadow: 1) {
                let edges = [(0.002, 0.5), (0.5, 0.002), (0.002, 0.998), (0.3, 0.998)]
                check(edges.allSatisfy { pixel(made, $0.0, $0.1) == pixel(bg.picture, $0.0, $0.1) },
                      "the background far from the subject is left as it was (shadow and lighting only near it)")
            }
            model.saveCombined(background: background, decoded: bg.decoded, subject: subject, layout: layout, matchLighting: 0.6, shadow: 0.3)
            let copy = dir.appendingPathComponent("Mountain Lake (Combined).heic")
            for _ in 0..<200 where !fm.fileExists(atPath: copy.path) { try? await Task.sleep(for: .milliseconds(100)) }
            let size = (CGImageSourceCreateWithURL(copy as CFURL, nil)).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
            let width = size?[kCGImagePropertyPixelWidth as String] as? Int
            check(fm.fileExists(atPath: copy.path) && ImageStacks.source(of: copy) == "Mountain Lake.heic" && width == bg.picture.width,
                  "Save makes “Mountain Lake (Combined)” at the background's size, stacked with it\(model.alert.map { " (\($0.title): \($0.message))" } ?? "")")
        } catch {
            check(false, "Combine with photos: \(error.localizedDescription)")
        }
    }

    /// A made-up Photos library, for the checks of opening it as a folder: pictures from the test folder.
    nonisolated final class StandInLibrary: PhotosSource, @unchecked Sendable {
        struct Photo { var name: String; var record: PhotosCatalog.Record; var file: URL; var version: Date?; var edits: EditState?; var inCloud = false }

        private let lock = NSLock()
        private var photos: [Photo] = [] { didSet { places = nil } }
        /// Where each is in `photos` (looked up for every thumbnail).
        private var places: [String: Int]?
        private var albums: [String: (title: String, parent: String?, photos: [String])] = [:]
        private var changed: (@Sendable () -> Void)?
        private(set) var filesMade: [String] = []
        private(set) var downloads = 0
        private(set) var pictures = 0
        private var made: [String: CGImage] = [:]
        var refusesChanges = false

        init(_ photos: [Photo], albums: [String: (title: String, parent: String?, photos: [String])]) {
            self.photos = photos
            self.albums = albums
        }

        func change(_ id: String, _ body: (inout Photo) -> Void) {
            let tell = lock.withLock { () -> (@Sendable () -> Void)? in
                if let i = photos.firstIndex(where: { $0.record.id == id }) { body(&photos[i]) }
                return changed
            }
            tell?()
        }

        func remove(_ id: String) {
            lock.withLock { photos.removeAll { $0.record.id == id } }
            changed?()
        }

        func photo(_ id: String) -> Photo? {
            lock.withLock {
                let known = places ?? Dictionary(photos.enumerated().map { ($1.record.id, $0) }, uniquingKeysWith: { a, _ in a })
                places = known
                return known[id].map { photos[$0] }
            }
        }

        func photos(in place: PhotosCatalog.Place, recursive: Bool) -> [PhotosCatalog.Record] {
            lock.withLock {
                switch place {
                case .all: return photos.map(\.record)
                case .smart(let smart): return smart == .favorites ? photos.map(\.record).filter(\.isFavorite) : []
                case .album(let id): return photos.map(\.record).filter { albums[id]?.photos.contains($0.id) == true }
                case .list(let id):
                    let inside = albums.values.filter { $0.parent == id }.flatMap(\.photos)
                    return recursive ? photos.map(\.record).filter { inside.contains($0.id) } : []
                }
            }
        }

        private func folder(_ id: String) -> PhotosCatalog.Folder {
            .init(place: id.hasPrefix("list") ? .list(id) : .album(id), title: albums[id]?.title ?? "")
        }

        func folders(in place: PhotosCatalog.Place) -> [PhotosCatalog.Folder] {
            lock.withLock {
                let parent: String?
                switch place {
                case .all: parent = nil
                case .list(let id): parent = id
                default: return []
                }
                let own = albums.filter { $0.value.parent == parent }.keys.sorted().map(folder)
                return place == .all ? [.init(place: .smart(.favorites), title: "Favorites")] + own : own
            }
        }

        func parent(of place: PhotosCatalog.Place) -> PhotosCatalog.Folder? {
            guard case .album(let id) = place else { return nil }
            return lock.withLock { albums[id]?.parent.map(folder) }
        }

        private(set) var namesRead = 0

        func names(of ids: [String]) -> [String: String] {
            lock.withLock {
                namesRead += ids.count
            }
            if ids.count < 100 { return Dictionary(ids.compactMap { id in photo(id).map { (id, $0.name) } }, uniquingKeysWith: { a, _ in a }) }
            return lock.withLock {
                let wanted = Set(ids)
                return Dictionary(photos.filter { wanted.contains($0.record.id) }.map { ($0.record.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            }
        }

        func picture(_ id: String, side: Int, quick: Bool) async -> CGImage? {
            guard let file = photo(id)?.file else { return nil }
            let key = "\(side) \(file.path)"
            if let made = lock.withLock({ () -> CGImage? in pictures += 1; return made[key] }) { return made }
            let image = ImageDecoder.thumbnail(url: file, maxPixelSize: side)
            lock.withLock { made[key] = image }
            return image
        }

        func versions(of ids: [String]) -> [String: Date?] {
            lock.withLock { Dictionary(photos.filter { ids.contains($0.record.id) }.map { ($0.record.id, $0.version) }, uniquingKeysWith: { a, _ in a }) }
        }

        func makeFile(_ id: String, at file: URL, network: Bool, downloading: (@Sendable () -> Void)?) async throws -> PhotosLibrary.Made {
            guard let photo = photo(id) else { throw PhotosLibrary.Failure.notFound(file.lastPathComponent) }
            if photo.inCloud {
                try await Task.sleep(for: .milliseconds(60))
                guard network else { throw PhotosLibrary.Failure.inCloud }
                downloading?()
                try await Task.sleep(for: .milliseconds(200))
                lock.withLock { downloads += 1 }
            }
            try FileManager.default.copyItem(at: photo.file, to: file)
            lock.withLock { filesMade.append(id) }
            return .init(file: file, isLive: photo.record.isLive, edits: photo.edits, version: photo.version)
        }

        func writeCurrent(_ id: String, as file: URL) async throws -> URL {
            guard let photo = photo(id) else { throw PhotosLibrary.Failure.unreadable }
            let target = file.deletingPathExtension().appendingPathExtension(photo.file.pathExtension)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: photo.file, to: target)
            return target
        }

        func change(_ ids: [String], favorite: Bool?, rating: Int?) async throws {
            if refusesChanges { throw PhotosLibrary.Failure.saveFailed }
            for id in ids {
                change(id) {
                    if let favorite { $0.record.isFavorite = favorite }
                    if let rating { $0.record.rating = Double(rating) }
                }
            }
        }

        func watch(_ changed: @escaping @Sendable () -> Void) -> AnyObject? {
            lock.withLock { self.changed = changed }
            return NSObject()
        }
    }

    /// The Photos library opened as a folder, with a made-up library: what's listed and when files are made, albums as
    /// folders, edits made here before, photos only in iCloud, changes made elsewhere, and what can't be done to a
    /// photo's file. (`AOK_SELFTEST_ONLY=photos` runs just these. PhotoKit itself is tried in Photos on the test Mac.)
    private static func photosFolderChecks(folder: URL, out: URL) async {
        let fm = FileManager.default
        func test(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let names = ["Red Fox.heic", "Sailboat.heic", "sale-sign.jpg", "Hummingbird.heic", "Harbor Village.heic"]
        guard names.allSatisfy({ fm.fileExists(atPath: test($0).path) }) else { return check(false, "the test pictures for a library") }
        func settled(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
            return done()
        }
        func size(_ url: URL) -> CGSize { ImageDecoder.header(url: url)?.pixelSize ?? .zero }
        let day = Date(timeIntervalSince1970: 1_750_000_000)
        func photo(_ n: Int, _ name: String, _ file: String) -> StandInLibrary.Photo {
            .init(name: name, record: .init(id: "ID\(n)/L0/001", type: UTType(filenameExtension: (name as NSString).pathExtension), created: day + Double(n) * 86_400, modified: day + Double(n) * 86_400,
                                added: day + Double(10 - n) * 86_400, pixelSize: size(test(file))), file: test(file))
        }
        var saved = EditState()
        saved.exposure = 0.5
        var all = [photo(1, "IMG_0010.HEIC", names[0]), photo(2, "IMG_0002.HEIC", names[1]), photo(3, "IMG_0003.DNG", names[2]),
                   photo(4, "IMG_0004.HEIC", names[3]), photo(5, "IMG_0005.HEIC", names[4])]
        all[1].edits = saved
        all[1].version = day
        all[3].inCloud = true
        all[4].record.isFavorite = true
        func id(_ n: Int) -> String { "ID\(n)/L0/001" }
        let library = StandInLibrary(all, albums: ["a1": ("Trips/2026", nil, [id(1), id(2)]), "list1": ("Family", nil, []),
                                                   "a2": ("Birds", "list1", [id(4)]), "a3": ("Boats", "list1", [id(2)])])
        PhotosCatalog.shared.useForTesting(library)
        defer { PhotosCatalog.shared.useForTesting(nil) }
        func url(_ n: Int) -> URL { PhotosCatalog.itemURL(id: id(n), type: all[n - 1].record.type) }

        // URLs there and back.
        let places: [PhotosCatalog.Place] = [.all, .smart(.raw), .album("X/Y/L0/040"), .list("Z/L0/020")]
        check(places.allSatisfy { PhotosCatalog.place(of: PhotosCatalog.url(of: $0, title: "A/B ..")) == $0 }
              && PhotosCatalog.place(of: PhotosCatalog.url(of: .album("q"), title: "..")) == .album("q")
              && PhotosCatalog.assetID(of: url(1)) == id(1) && !PhotosCatalog.isFolder(url(1)) && !PhotosCatalog.isItem(PhotosCatalog.root)
              && !PhotosCatalog.isItem(PhotosLibrary.folder.appendingPathComponent("1234/IMG.HEIC")) && PhotosRoundTrip.isFromPhotos(url(1)),
              "every folder and photo of the library has a URL that says which it is, whatever it's called")

        let recentsBefore = RecentFolders.all
        let model = ViewerModel()
        model.sortKey = .name
        model.sortAscending = true
        model.viewMode = .grid
        model.openPhotosLibrary(selecting: url(2))
        _ = await settled(5) { model.items.count == 5 && !model.isLoading && model.decoded != nil && model.items.allSatisfy { !$0.name.isEmpty } }
        check(model.items.map(\.name) == ["IMG_0002.HEIC", "IMG_0003.DNG", "IMG_0004.HEIC", "IMG_0005.HEIC", "IMG_0010.HEIC"]
              && model.libraryPlace == .all && model.viewMode == .grid,
              "the library opens as a folder of its photos, in order of their names (\(model.items.map(\.name)))")
        check(library.filesMade == [id(2)], "listing it makes no files but the chosen photo's (\(library.filesMade))")
        check(model.items.allSatisfy { $0.pixelCount ?? 0 > 0 && $0.dateTaken != nil && $0.rating != nil }
              && model.items.first { $0.url == url(5) }?.flag == .pick, "sizes, dates and favorites are Photos', without reading the files")
        check(RecentFolders.all == recentsBefore && model.place?.folder == PhotosCatalog.root.path,
              "the library isn't a recent folder, and a window on it comes back at the next launch")

        // An edit made here before comes with its photo, and isn't unsaved.
        check(model.edits[url(2)] == saved && !model.hasUnsavedEdits, "an edit saved from here comes with its settings, and isn't unsaved")
        model.updateEdits("Revert") { $0 = .identity }
        check(model.unsavedURLs == [url(2)] && model.canSave, "taking it off is a change to save, and Save is offered")
        model.updateEdits("Exposure") { $0 = saved }

        // Only in iCloud: not downloaded for the grid, downloaded to look at.
        model.select(url(4))
        _ = await settled(3) { !model.isLoading }
        check(library.downloads == 0 && model.decoded == nil && model.display?.isPlaceholder == true && model.loadError == nil,
              "choosing a photo that's only in iCloud in the grid downloads nothing, and shows Photos' picture of it")
        model.viewMode = .viewer
        _ = await settled(5) { model.decoded?.url == url(4) }
        check(library.downloads == 1 && model.decoded?.url == url(4) && (model.currentItem?.fileSize ?? 0) > 0,
              "looking at it downloads it (\(library.downloads) download)")

        // A photo whose name isn't what its file is (a RAW edited in Photos is a JPEG).
        model.select(url(3))
        _ = await settled(5) { model.decoded?.url == url(3) }
        let shared = try? await PhotosLibrary.shared.sharedFile(for: url(3))
        check(model.decoded?.contentType == .jpeg && shared?.lastPathComponent == "IMG_0003.jpg",
              "a RAW photo edited in Photos opens as the JPEG it now is, and is handed on as one (\(shared?.lastPathComponent ?? "nothing"))")

        // Edited elsewhere: read again, unless it has unsaved changes here.
        model.select(url(1))
        _ = await settled(5) { model.decoded?.url == url(1) }
        let before = model.decoded?.pixelSize
        library.change(id(1)) { $0.file = test(names[2]); $0.version = day + 500; $0.record.modified = day + 500 }
        _ = await settled(6) { model.decoded?.url == url(1) && model.decoded?.pixelSize != before }
        check(model.decoded?.pixelSize == size(test(names[2])) && model.currentURL == url(1), "a photo edited in Photos meanwhile shows as it is now")
        model.updateEdits("Exposure") { $0.exposure = 0.3 }
        let made = library.filesMade.count
        library.change(id(1)) { $0.version = day + 900; $0.record.modified = day + 900 }
        try? await Task.sleep(for: .milliseconds(2500))
        check(model.edits[url(1)]?.exposure == 0.3 && library.filesMade.count == made, "with unsaved changes here, it's left alone")
        model.updateEdits("Revert") { $0 = .identity }
        library.remove(id(5))
        _ = await settled(6) { model.items.count == 4 }
        check(model.items.count == 4 && !model.items.contains { $0.url == url(5) }, "a photo deleted in Photos goes from the list")

        // Favorites and stars; no rejects, renaming, moving or trash.
        model.setFlag(.pick, for: [url(1)])
        _ = await settled(3) { library.photo(id(1))?.record.isFavorite == true }
        check(library.photo(id(1))?.record.isFavorite == true && model.allItems.first { $0.url == url(1) }?.flag == .pick, "P makes a photo a favorite")
        model.setFlag(.reject, for: [url(1)])
        check(model.allItems.first { $0.url == url(1) }?.flag == .pick, "X changes nothing in Photos")
        library.refusesChanges = true
        model.setFlag(.none, for: [url(1)])
        _ = await settled(3) { model.alert != nil }
        check(model.allItems.first { $0.url == url(1) }?.flag == .pick && model.alert != nil, "a change Photos refuses is put back, and said")
        library.refusesChanges = false
        model.alert = nil
        if ViewerModel.libraryHasRatings {
            model.setRating(3.5, for: [url(1)])
            _ = await settled(3) { library.photo(id(1))?.record.rating == 3 }
            check(library.photo(id(1))?.record.rating == 3 && model.allItems.first { $0.url == url(1) }?.rating == 3, "stars go to Photos, whole ones")
        }
        model.moveToTrash([url(1)])
        check(model.alert != nil && model.items.contains { $0.url == url(1) } && library.photo(id(1)) != nil, "a photo in the library can't be put in the Trash from here")
        model.alert = nil

        // Albums as folders.
        let folders = PhotosCatalog.shared.folders(in: .all)
        check(folders.map(\.title) == ["Favorites", "Trips/2026", "Family"], "albums are the library's folders (\(folders.map(\.title)))")
        model.includeSubfolders = false
        model.openFolder(folders[2].url, selecting: nil)
        _ = await settled(3) { !model.isScanning }
        let empty = model.items.isEmpty
        model.includeSubfolders = true
        _ = await settled(3) { model.items.count == 2 }
        check(empty && model.items.count == 2, "a folder of albums has no photos of its own; with subfolders included, its albums'")
        model.includeSubfolders = false
        model.openFolder(PhotosCatalog.Folder(place: .album("a2"), title: "Birds").url, selecting: nil)
        _ = await settled(3) { model.items.count == 1 && !model.isScanning }
        check(model.items.map(\.url) == [url(4)], "an album's photo has the same URL as in the library")
        model.openSiblingFolder(1)
        _ = await settled(3) { model.libraryPlace == .album("a3") && model.items.count == 1 }
        let next = model.libraryPlace == .album("a3")
        model.openEnclosingFolder()
        _ = await settled(3) { model.libraryPlace == .list("list1") }
        let up = model.libraryPlace == .list("list1")
        model.openEnclosingFolder()
        _ = await settled(3) { model.libraryPlace == .all && model.items.count == 4 }
        let top = model.libraryPlace == .all
        model.openEnclosingFolder()
        try? await Task.sleep(for: .milliseconds(200))
        check(next && up && top && model.libraryPlace == .all, "Next Folder and Enclosing Folder go through the albums, and no further up than the library")

        // A URL as it was remembered at first, with the photo's name in it.
        let again = ViewerModel()
        again.viewMode = .grid
        again.openFolder(PhotosCatalog.root, selecting: url(3).deletingLastPathComponent().appendingPathComponent("IMG_0003.DNG"))
        _ = await settled(5) { again.items.count > 1 && !again.isScanning }
        check(again.currentURL == url(3), "a photo remembered with its name in its URL is found again")

        // Edits to files of a folder the window was on before: kept for that folder, and nothing of the library's.
        let mine = out.appendingPathComponent("left-folder")
        try? fm.createDirectory(at: mine, withIntermediateDirectories: true)
        try? fm.copyItem(at: test("Sailboat.heic"), to: mine.appendingPathComponent("Left.heic"))
        let left = mine.appendingPathComponent("Left.heic").standardizedFileURL
        let moved = ViewerModel()
        moved.openFolder(mine, selecting: left)
        _ = await settled(5) { moved.decoded?.url == left && !moved.isScanning }
        moved.updateEdits("Exposure") { $0.exposure = 0.4 }
        let counted = moved.unsavedURLs == [left]
        moved.openPhotosLibrary(selecting: url(4))
        _ = await settled(5) { moved.items.count > 1 && moved.decoded?.url == url(4) }
        let quiet = !moved.unsavedURLs.contains(left)
        moved.updateEdits("Rotate") { $0.quarterTurns = 1 }
        let one = moved.unsavedURLs.contains(url(4)) && !moved.unsavedURLs.contains(left) && !moved.unsavedURLsOnlyHere.contains(left)
        moved.openFolder(mine, selecting: nil)
        _ = await settled(5) { moved.allItems.count == 1 && !moved.isScanning }
        check(counted && quiet && one && moved.edits[left]?.exposure == 0.4 && moved.unsavedURLs == [left, url(4)].sorted { $0.path < $1.path },
              "a window counts the edits of the folder it's on, and photos' that would be lost, not a folder's it has left (\(moved.unsavedURLs.map(\.lastPathComponent)))")
        moved.showUnsaved()
        _ = await settled(5) { moved.libraryPlace == .all && moved.allItems.count > 1 && !moved.isScanning }
        check(moved.items.map(\.url) == [url(4)], "Show Them goes to the photo whose edit would be lost")
        moved.select(url(4))
        moved.updateEdits("Rotate") { $0 = .identity }
        moved.flagFilter = .all
        moved.select(url(2))
        PendingEdits.shared.set(nil, for: left, modificationDate: nil)

        // Another window: the same edits. And files let go of, and made again.
        model.select(url(2))
        _ = await settled(3) { model.decoded?.url == url(2) }
        model.updateEdits("Exposure") { $0.exposure = 0.8 }
        let second = ViewerModel()
        second.viewMode = .grid
        second.openFolder(PhotosCatalog.root, selecting: url(2))
        _ = await settled(3) { second.edits[url(2)] != nil }
        check(second.edits[url(2)]?.exposure == 0.8, "a second window on the library has the first one's unsaved edits")
        PhotosLibrary.shared.trimFiles(to: 0)
        check(PhotosLibrary.shared.hasFile(url(2)) && !PhotosLibrary.shared.hasFile(url(4)) && PhotosLibrary.shared.hasFile(url(3)),
              "files of photos gone past are let go of, not an edited one's or one handed to another app")

        // Edits pasted on, and exporting, photos without a file yet: made first, so an edit from before isn't lost.
        model.updateEdits("Exposure") { $0 = saved }
        let fresh = StandInLibrary([photo(6, "IMG_0006.HEIC", names[0]), { var p = photo(7, "IMG_0007.HEIC", names[1]); p.edits = { var e = EditState(); e.quarterTurns = 1; return e }(); return p }()], albums: [:])
        PhotosCatalog.shared.useForTesting(fresh)
        let u7 = PhotosCatalog.itemURL(id: id(7), type: .heic), u6 = PhotosCatalog.itemURL(id: id(6), type: .heic)
        let third = ViewerModel()
        third.sortKey = .name
        third.viewMode = .grid
        third.openFolder(PhotosCatalog.root, selecting: nil)
        _ = await settled(3) { third.items.count == 2 && third.decoded != nil }
        let clip = EditClipboard.shared.adjustments
        EditClipboard.shared.adjustments = { var e = EditState(); e.exposure = 0.7; return e }()
        third.pasteEdits(to: [u6, u7])
        EditClipboard.shared.adjustments = clip ?? { var e = EditState(); e.exposure = 0.7; return e }()
        _ = await settled(4) { third.edits[u7]?.exposure == 0.7 }
        EditClipboard.shared.adjustments = clip
        check(third.edits[u7]?.exposure == 0.7 && third.edits[u7]?.quarterTurns == 1 && third.edits[u6]?.exposure == 0.7,
              "edits pasted on a photo not opened yet keep the turn it was saved with")
        PhotosLibrary.shared.trimFiles(to: 0)
        let exported = out.appendingPathComponent("from-library")
        try? fm.createDirectory(at: exported, withIntermediateDirectories: true)
        let result = await third.export([u6, u7], options: ExportOptions(), to: exported, singleName: nil) { _ in }
        check(result.written.count == 2 && result.errors.isEmpty, "photos in the library export (\(result.errors))")

        for m in [model, second, third] { ViewerRegistry.shared.remove(m) }
    }

    /// A library of 50,000 photos lists and sorts soon enough. (`AOK_SELFTEST_ONLY=photosize` runs just this.)
    private static func photosFolderSizeCheck(folder: URL) async {
        func settled(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
            return done()
        }
        let day = Date(timeIntervalSince1970: 1_750_000_000), picture = folder.appendingPathComponent("Red Fox.heic")
        defer { PhotosCatalog.shared.useForTesting(nil) }
        let many = (0..<50_000).map { n in
            StandInLibrary.Photo(name: "IMG_\(n).HEIC", record: .init(id: "M\(n)/L0/001", type: .heic, created: day + Double(n * 7919 % 50_000), modified: day,
                                               added: nil, pixelSize: CGSize(width: 4032, height: 3024)), file: picture)
        }
        let library = StandInLibrary(many, albums: [:])
        PhotosCatalog.shared.useForTesting(library)
        let big = ViewerModel()
        big.sortKey = .dateAdded
        big.viewMode = .grid
        var started = Date()
        big.openFolder(PhotosCatalog.root, selecting: nil)
        _ = await settled(30) { big.items.count == 50_000 }
        let listed = Date().timeIntervalSince(started)
        started = Date()
        for _ in 0..<10 { _ = big.hasUnsavedEdits; _ = big.windowSubtitle }
        let asked = Date().timeIntervalSince(started) / 10
        let latest = big.allItems.compactMap(\.creationDate).max()
        check(library.namesRead <= 1 && big.currentItem?.creationDate == latest && big.currentIndex == (big.sortAscending ? 49_999 : 0),
              "the library is listed without asking for every photo's name (\(library.namesRead) asked for), and opens on the newest")
        started = Date()
        big.sortKey = .name
        _ = await settled(20) { big.items.first?.name == (big.sortAscending ? "IMG_0.HEIC" : "IMG_49999.HEIC") }
        let sorted = Date().timeIntervalSince(started)
        check(big.items.allSatisfy { !$0.name.isEmpty } && library.namesRead <= 50_001, "sorting by name reads the names, about once each (\(library.namesRead))")
        big.searchText = "4321"
        _ = await settled(5) { big.items.count < 50_000 }
        check(big.items.contains { $0.name == "IMG_4321.HEIC" } && big.items.count < 100, "and a photo is found by its name (\(big.items.count) found)")
        big.searchText = ""
        check(listed < 4 && asked < 0.01 && sorted < 6, String(format: "50,000 photos list in %.2f s and sort by name in %.2f s; asking for unsaved edits takes %.2f ms", listed, sorted, asked * 1000))
        ViewerRegistry.shared.remove(big)
    }

    /// `-debugScene library`: a big made-up library in a real window, which the checks above have none of: how long
    /// opening it holds the window up, and scrolling it (in the grid, and stepping through with its filmstrip).
    static func libraryScrollTest(_ model: ViewerModel) async {
        func say(_ s: String) { FileHandle.standardError.write(Data(("LIBRARY " + s + "\n").utf8)) }
        guard let folder = model.folderURL, let window = model.window else { return say("no window") }
        let n = DebugHooks.librarySize
        let files = ["Red Fox.heic", "Sailboat.heic", "Hummingbird.heic", "Harbor Village.heic"].map(folder.appendingPathComponent)
        let day = Date(timeIntervalSince1970: 1_500_000_000)
        let many = (0..<n).map { i in
            StandInLibrary.Photo(name: "IMG_\(i % 10_000).HEIC", record: .init(id: UUID().uuidString + "/L0/001", type: .heic, created: day + Double(i) * 600,
                                               modified: day, added: day + Double(i) * 600, pixelSize: CGSize(width: 2048, height: 2048)),
                                 file: files[i % files.count])
        }
        PhotosCatalog.shared.useForTesting(StandInLibrary(many, albums: [:]))
        /// The longest the main thread was held up during `body`, and how many times it was for over 50 ms.
        func stalls(_ name: String, _ body: () async -> Void) async {
            var last = ContinuousClock.now, longest = Duration.zero, count = 0, total = Duration.zero
            let start = last
            let timer = Timer(timeInterval: 0.004, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let now = ContinuousClock.now, gap = now - last
                    last = now
                    longest = max(longest, gap)
                    if gap > .milliseconds(50) { count += 1; total += gap }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            await body()
            try? await Task.sleep(for: .milliseconds(20))
            timer.invalidate()
            say("\(name): \((ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds]))), longest stall \(longest.formatted(.units(allowed: [.milliseconds]))), \(count) over 50 ms, \(total.formatted(.units(allowed: [.milliseconds]))) in all")
        }
        func find(_ view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let s = view as? NSScrollView, (s.documentView?.frame.height ?? 0) > s.frame.height * 3 { return s }
            for v in view.subviews { if let s = find(v) { return s } }
            return nil
        }
        model.sortKey = .dateAdded
        model.sortAscending = true
        model.gridThumbnailSize = 160
        await stalls("opening \(n)") {
            model.openPhotosLibrary()
            for _ in 0..<3000 where model.items.count != n { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .seconds(2))
        }
        say("opened at \((model.currentIndex ?? -1) + 1) of \(model.items.count)")
        guard let scroll = find(window.contentView), let doc = scroll.documentView else { return say("no scroll view") }
        say("showing from \(Int(scroll.contentView.bounds.minY)) of \(Int(doc.frame.height))")
        func step(_ dy: CGFloat, _ times: Int) async {
            for _ in 0..<times {
                let b = scroll.contentView.bounds
                scroll.contentView.scroll(to: CGPoint(x: b.minX, y: min(max(0, b.minY + dy), doc.frame.height - b.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await stalls("scrolling up slowly") { await step(-60, 150) }
        await stalls("scrolling up fast") { await step(-900, 150) }
        await stalls("relisting") {
            model.libraryDidChange()
            try? await Task.sleep(for: .seconds(4))
        }
        model.viewMode = .viewer
        try? await Task.sleep(for: .seconds(2))
        await stalls("stepping through 20") {
            for _ in 0..<20 { model.step(-1); try? await Task.sleep(for: .milliseconds(100)) }
        }
        say("done")
    }

    /// Pictures another app puts in the folder showing (dropped in with Finder, exported from Photos, downloaded)
    /// show up by themselves, and ones it takes away go. (`AOK_SELFTEST_ONLY=watch` runs just these.)
    private static func folderWatchChecks(folder: URL, out: URL) async {
        let fm = FileManager.default
        let dir = out.appendingPathComponent("watched")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let sources = ((try? FolderScanner.scan(folder: folder, recursive: false, showHidden: false)) ?? [])
            .filter { $0.contentType == .jpeg || $0.contentType == .heic }.sorted { $0.fileSize < $1.fileSize }.map(\.url)
        guard sources.count >= 4 else { return check(false, "four test pictures to put in a folder") }
        func name(_ n: String, _ i: Int) -> String { "\(n).\(sources[i].pathExtension)" }
        func settled(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 20) where !done() { try? await Task.sleep(for: .milliseconds(50)) }
            return done()
        }
        try? fm.copyItem(at: sources[0], to: dir.appendingPathComponent(name("One", 0)))
        let model = ViewerModel()
        model.openFolder(dir, selecting: nil)
        _ = await settled(5) { model.items.count == 1 && !model.isScanning }
        check(model.items.map(\.name) == [name("One", 0)], "the folder opens with its picture (\(model.items.map(\.name)))")

        // Copied in whole.
        var started = Date()
        try? fm.copyItem(at: sources[1], to: dir.appendingPathComponent(name("Two", 1)))
        var shown = await settled(4) { model.items.contains { $0.name == name("Two", 1) } }
        check(shown, "a picture copied into the folder shows up (after \(String(format: "%.2f", Date().timeIntervalSince(started))) s: \(model.items.map(\.name)))")

        // Written slowly under its own name (an export, a download).
        let slow = dir.appendingPathComponent(name("Three", 2))
        let data = (try? Data(contentsOf: sources[2])) ?? Data()
        started = Date()
        fm.createFile(atPath: slow.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: slow) {
            try? handle.write(contentsOf: data.prefix(data.count / 3))
            try? await Task.sleep(for: .milliseconds(1500))
            try? handle.write(contentsOf: data.dropFirst(data.count / 3))
            try? handle.close()
        }
        shown = await settled(4) { model.items.contains { $0.name == name("Three", 2) } }
        let listed = model.allItems.first { $0.name == name("Three", 2) }
        check(shown, "a picture written slowly into the folder shows up (\(model.items.map(\.name)))")
        let whole = await settled(4) { model.allItems.first { $0.name == name("Three", 2) }?.fileSize == Int64(data.count) }
        check(whole, "and is listed whole once it's written (\(listed?.fileSize ?? -1) then \(model.allItems.first { $0.name == name("Three", 2) }?.fileSize ?? -1) of \(data.count) bytes)")
        let thumb = await ThumbnailCache.shared.thumbnail(for: slow.standardizedFileURL, tier: .small)
        check(thumb != nil, "with a thumbnail")

        // Moved in under its own name from a temporary one.
        let hidden = dir.appendingPathComponent(".arriving")
        try? fm.copyItem(at: sources[3], to: hidden)
        try? await Task.sleep(for: .milliseconds(600))
        try? fm.moveItem(at: hidden, to: dir.appendingPathComponent(name("Four", 3)))
        shown = await settled(4) { model.items.contains { $0.name == name("Four", 3) } }
        check(shown, "a picture renamed into the folder shows up (\(model.items.map(\.name)))")

        // Taken away.
        try? fm.removeItem(at: dir.appendingPathComponent(name("Two", 1)))
        shown = await settled(4) { !model.items.contains { $0.name == name("Two", 1) } }
        check(shown, "and one taken away goes (\(model.items.map(\.name)))")

        // In a subfolder: only with subfolders shown (and then it is: a watch on the folder alone never noticed).
        let trip = dir.appendingPathComponent("Trip")
        try? fm.createDirectory(at: trip, withIntermediateDirectories: true)
        try? fm.copyItem(at: sources[1], to: trip.appendingPathComponent(name("Five", 1)))
        try? await Task.sleep(for: .milliseconds(1200))
        check(!model.items.contains { $0.name == name("Five", 1) }, "a picture put in a subfolder isn't listed while subfolders aren't shown")
        let subfoldersBefore = model.includeSubfolders
        model.includeSubfolders = true
        shown = await settled(4) { model.items.contains { $0.name == name("Five", 1) } }
        check(shown, "with subfolders shown it is (\(model.items.map(\.name)))")
        started = Date()
        try? fm.copyItem(at: sources[2], to: trip.appendingPathComponent(name("Six", 2)))
        shown = await settled(4) { model.items.contains { $0.name == name("Six", 2) } }
        check(shown, "and a picture put in a subfolder then shows up (after \(String(format: "%.2f", Date().timeIntervalSince(started))) s)")
        // A folder of pictures moved in whole.
        let elsewhere = out.appendingPathComponent("elsewhere/Album")
        try? fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try? fm.copyItem(at: sources[3], to: elsewhere.appendingPathComponent(name("Seven", 3)))
        try? fm.moveItem(at: elsewhere, to: dir.appendingPathComponent("Album"))
        shown = await settled(4) { model.items.contains { $0.name == name("Seven", 3) } }
        check(shown, "a folder of pictures moved in shows them (\(model.items.map(\.name)))")
        try? fm.removeItem(at: trip)
        shown = await settled(4) { !model.items.contains { $0.name == name("Five", 1) || $0.name == name("Six", 2) } }
        check(shown, "and a subfolder taken away takes its pictures (\(model.items.map(\.name)))")
        model.includeSubfolders = subfoldersBefore

        // What's worth reading the folder again for.
        let made = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        let folderMade = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let tagged = FSEventStreamEventFlags(kFSEventStreamEventFlagItemXattrMod | kFSEventStreamEventFlagItemIsFile)
        let flat = FolderWatcher.Filter(root: "/Volumes/Photos/Trip", subfolders: false, hidden: false)
        let deep = FolderWatcher.Filter(root: "/Volumes/Photos/Trip", subfolders: true, hidden: false)
        check(flat.concerns("/Volumes/Photos/Trip/a.jpeg", made) && flat.concerns("/volumes/photos/trip/b.HEIC", made)
              && !flat.concerns("/Volumes/Photos/Trip/movie.mov.download", made) && !flat.concerns("/Volumes/Photos/Trip/.DS_Store", made)
              && !flat.concerns("/Volumes/Photos/Trip/a.jpeg", tagged) && !flat.concerns("/Volumes/Photos/Trip/Day 1/a.jpeg", made)
              && !flat.concerns("/Volumes/Photos/Trip/Day 1", folderMade) && !flat.concerns("/Volumes/Photos/Tripod/a.jpeg", made),
              "a folder is read again for its pictures: not for other files, tags, or what's in its subfolders")
        check(deep.concerns("/Volumes/Photos/Trip/Day 1/a.jpeg", made) && deep.concerns("/Volumes/Photos/Trip/Day 1", folderMade)
              && !deep.concerns("/Volumes/Photos/Trip/.cache/a.jpeg", made) && !deep.concerns("/Volumes/Photos/Trip/Day 1/notes.txt", made),
              "with subfolders shown, for theirs too: not for what's in a hidden folder")
        let library = dir.appendingPathComponent("Library.photoslibrary/originals")
        try? fm.createDirectory(at: library, withIntermediateDirectories: true)
        if let real = realpath(dir.path, nil) {
            let here = FolderWatcher.Filter(root: String(cString: real), subfolders: true, hidden: false)
            free(real)
            check(!here.concerns(here.root + "/Library.photoslibrary/originals/a.jpeg", made) && here.concerns(here.root + "/Album/a.jpeg", made),
                  "nor for what's inside a package (a Photos library)")
        }
    }

    /// Places: what's near where a photo was taken, from Wikipedia's answer and Apple Maps', by which way it faced,
    /// and a description that says where. (`AOK_SELFTEST_ONLY=places` runs just these.)
    private static func placesChecks(decodedByName: [String: DecodedImage]) async {
        let bridge = CLLocationCoordinate2D(latitude: 43.3231, longitude: -3.0172)
        let answer = Data("""
            {"batchcomplete":"","query":{"pages":{
            "1":{"pageid":1,"title":"Vizcaya Bridge","coordinates":[{"lat":43.3233,"lon":-3.0172,"dist":24}],"extract":"The Vizcaya Bridge is a transporter bridge. \(String(repeating: "It is old. ", count: 40))"},
            "2":{"pageid":2,"title":"2008 Getxo bombing","coordinates":[{"lat":43.3270,"lon":-3.0150,"dist":545}],"extract":"A van bomb went off."},
            "3":{"pageid":3,"title":"Portugalete","coordinates":[{"lat":43.3203,"lon":-3.0200,"dist":445}],"extract":"Portugalete is a town."},
            "4":{"pageid":4,"title":"Somewhere without coordinates","extract":"Nothing."}}}}
            """.utf8)
        let articles = PlaceLookup.parseWikipedia(answer, from: bridge).sorted { $0.meters < $1.meters }
        check(articles.map(\.name) == ["Vizcaya Bridge", "Portugalete"] && articles[0].meters == 24 && (articles[0].summary?.count ?? 0) <= 321
              && articles[1].bearing > 180 && articles[1].bearing < 270,
              "Wikipedia's nearby articles are read, without events, with short summaries and which way they are (\(articles.map { "\($0.name) \(Int($0.bearing))°" }))")
        func sight(_ name: String, _ meters: Int, _ bearing: Double) -> PlaceInfo.Nearby {
            PlaceInfo.Nearby(name: name, kind: "landmark", meters: meters, bearing: bearing)
        }
        let around = [sight("Behind", 100, 180), sight("Ahead", 800, 10), sight("Aside", 800, 90), sight("Far ahead", 2000, 355),
                      sight("ahead", 900, 15)]
        check(PlaceLookup.inView(around, heading: 0).map(\.name) == ["Behind", "Ahead"]
              && PlaceLookup.inView(around, heading: nil).map(\.name) == ["Behind"]
              && PlaceLookup.inView(around, heading: 80).map(\.name) == ["Behind", "Aside"],
              "sights are what's close by, or in front of the camera when the photo says which way it faced")
        check(abs(PlaceLookup.bearing(from: bridge, to: CLLocationCoordinate2D(latitude: 44.3231, longitude: -3.0172))) < 0.01
              && abs(PlaceLookup.bearing(from: bridge, to: CLLocationCoordinate2D(latitude: 43.3231, longitude: -2.0172)) - 90) < 1
              && PlaceLookup.kindName("MKPOICategoryNationalPark") == "national park", "bearings and kinds of place")
        let props: [String: Any] = [kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSImgDirection as String: 370.5]]
        check(MetadataFormatting.gpsHeading(props) == 10.5 && MetadataFormatting.gpsHeading([:]) == nil, "the direction a photo was taken in is read")
        let place = PlaceInfo(name: "Getxo, Bizkaia, Spain", nearby: [sight("Vizcaya Bridge", 24, 0), sight("Las Arenas", 1200, 5)])
        check(place.promptContext.contains("taken in Getxo, Bizkaia, Spain") && place.town == "Getxo" && place.country == "Spain" && place.promptContext.contains("- Vizcaya Bridge (landmark, 24 m)")
              && place.promptContext.contains("(landmark, 1.2 km)"), "Describe is told where, and what's near")
        // `AOK_SELFTEST_LIVE=1`: ask Apple Maps and Wikipedia themselves.
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_LIVE"] == "1" {
            let found = await PlaceLookup.surroundings(at: bridge, heading: 0, wikipedia: true)
            print("  • \(found?.name ?? "nothing"); \(found?.nearby.map { "\($0.name) (\($0.kind ?? "wikipedia"), \($0.meters) m)" } ?? [])")
            check(found?.name.contains("Spain") == true && found?.nearby.contains { $0.name.contains("Vizcaya") || $0.name.contains("Bizkaia") } == true,
                  "Apple Maps names the place and Wikipedia the bridge")
        }
        // Where it was taken goes into its caption or keywords.
        if ImageDescriber.support.isAvailable, let lighthouse = decodedByName["Lighthouse.heic"] {
            let small = VisionServices.downscaledSync(lighthouse.cgImage, maxDimension: 1024)
            let labels = ImageDescriber.support == .vision ? [] : await VisionServices.classify(small)
            let place = PlaceInfo(name: "Peggys Cove, Nova Scotia, Canada",
                                  nearby: [PlaceInfo.Nearby(name: "Peggys Point Lighthouse", kind: "landmark", meters: 60, bearing: 0)])
            do {
                let desc = try await ImageDescriber.describe(small, labels: labels, text: "", place: place)
                print("  • with a place: \(desc.title) — \(desc.caption) \(desc.keywords)")
                let said = desc.title + " " + desc.caption
                check(desc.place == place.name && ["Peggy", "Nova Scotia", "Canada"].contains { said.localizedCaseInsensitiveContains($0) }
                      && desc.keywords.contains("canada"), "a description says where the photo was taken, and has its country as a keyword")
            } catch {
                check(false, "describe with a place: \(ImageDescriber.friendlyError(error))")
            }
        }
    }

    /// A phone's 48-megapixel HDR photo (a standard picture with a gain map, which decodes to 10 bits a channel),
    /// decoded as the viewer decodes it and drawn by CoreGraphics over and over, as the Info panel's histogram
    /// draws it: on macOS 27.2.1 CoreGraphics reads past the end of ImageIO's buffer for such a picture, about
    /// every other run of twenty draws, and that took the app down. The decoder hands on a copy with pixels of
    /// its own, which is safe. Without the copy the run ends in that fault as often as not, and the check fails
    /// in any case: the copy is counted.
    /// (`AOK_SELFTEST_ONLY=hdr` runs just this.)
    private static func hdrBufferChecks(out: URL) async {
        let w = 6048, h = 8064
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB), let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let bright = CIColor(red: 3.0, green: 2.4, blue: 1.2, colorSpace: linear),
              let hdr = CIFilter(name: "CILinearGradient", parameters: [
                  "inputPoint0": CIVector(x: 0, y: 0), "inputColor0": CIColor(red: 0.05, green: 0.08, blue: 0.2),
                  "inputPoint1": CIVector(x: CGFloat(w), y: CGFloat(h)), "inputColor1": bright,
              ])?.outputImage?.cropped(to: rect)
        else { return check(false, "make an HDR picture") }
        let sdr = hdr.applyingFilter("CIToneMapHeadroom", parameters: ["inputTargetHeadroom": 1.0])
        let url = out.appendingPathComponent("hdr-48mp.jpg")
        do {
            try ImageDecoder.ciContext.writeJPEGRepresentation(of: sdr, to: url, colorSpace: p3, options: [.hdrImage: hdr])
        } catch {
            return print("  • a 48-megapixel HDR picture couldn't be made here (\(error.localizedDescription)): not checked")
        }
        let copiedBefore = ImageDecoder.copiesMadeSoFar
        guard let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { return check(false, "decode the HDR picture") }
        let copied = ImageDecoder.copiesMadeSoFar - copiedBefore
        guard d.cgImage.bitsPerComponent > 8 else {
            return print("  • the HDR picture decodes to \(d.cgImage.bitsPerComponent) bits here: nothing to check")
        }
        let t0 = Date()
        var first: [UInt8]?, same = true
        for _ in 0..<20 {
            let sw = 192, sh = 256
            var px = [UInt8](repeating: 0, count: sw * sh * 4)
            guard let ctx = CGContext(data: &px, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return check(false, "a bitmap to draw into") }
            ctx.interpolationQuality = .low
            ctx.draw(d.cgImage, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            if let first { same = same && first == px } else { first = px }
        }
        // (The picture runs from dark at one corner to bright at the opposite one: its top right, as it's drawn.)
        let dark = first.map { Int($0[(240 * 192 + 12) * 4]) } ?? -1, light = first.map { Int($0[(12 * 192 + 180) * 4]) } ?? -1
        // (Copied out of ImageIO's buffer: counted, since the fault shows itself only about every other run. And
        // still an HDR picture: the copy has the headroom the decoded one had.)
        check(copied == 1 && d.isHDR && ImageDecoder.isHDR(d.cgImage) && same && light > dark + 60,
              String(format: "a 48-megapixel HDR photo (%d bits, headroom %.1f) is copied out of ImageIO's buffer when it's decoded, and drawn by CoreGraphics 20 times over, the same each time (%d at its dark corner, %d at its bright one; %.1f s)",
                     d.cgImage.bitsPerComponent, d.cgImage.contentHeadroom, dark, light, Date().timeIntervalSince(t0)))
        if !(copied == 1 && d.isHDR && ImageDecoder.isHDR(d.cgImage) && same) {
            print("    (copied: \(copied), HDR as decoded: \(d.isHDR), HDR as handed on: \(ImageDecoder.isHDR(d.cgImage)), the same each time: \(same))")
        }
    }

    /// An HDR photo's light through the Adjust panel, on photos made here as a phone makes them (a gain map over
    /// ramps of white, an orange, a blue and a green up to 2, 3.4 and 6 times white), so what each point should
    /// come to is known: Brightness and Highlights turned up leave what's brighter than white as bright (Core
    /// Image's tone curve cut it all to white); Highlights turned down brings it down (its highlight filter
    /// made it brighter, up to eight times); nothing is taken past the photo's own headroom, so the file saved
    /// holds what was shown, also when a vignette is put over the saved picture afterwards (a tool's copy of a
    /// cropped photo); and an ordinary picture, sRGB or Display P3, renders as it did.
    /// (`AOK_SELFTEST_ONLY=hdr` runs these too.)
    private static func hdrLightChecks(out: URL) async {
        guard let wide = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3), let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB), let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return check(false, "color spaces") }
        let w = 512, h = 64
        let bandColors: [[Float]] = [[1, 1, 1], [1, 0.25, 0.1], [0.1, 0.35, 1], [0.2, 1, 0.3]]
        func floats(_ image: CGImage?) -> [Float] {
            var p = [Float](repeating: 0, count: w * h * 4)
            guard let image, image.width == w, image.height == h else { return p }
            ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: linear)
            return p
        }
        func render(_ d: DecodedImage, _ change: (inout EditState) -> Void) -> CGImage? {
            var e = EditState(); change(&e)
            return EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image
        }
        let xs = Array(stride(from: 16, to: w, by: 16))
        func at(_ p: [Float], _ x: Int, _ band: Int) -> [Double] { let i = ((band * h / 4 + h / 8) * w + x) * 4; return (0..<3).map { Double(p[i + $0]) } }
        var made = 0, headrooms = ""
        var cut = 0.0                       // 1: how far what's above white is from where it was (a share of it), at worst
        var backwardAt = "nowhere"
        var ownBackward = 0.0, ownRough = 0.0   // how far the photo as read steps back along its ramp, and from point to point off a straight run (macOS 15 reads a gain map less evenly)
        var raisedBy = 0.0, notDown = 10.0, backward = 0.0   // 2: Highlights down: above where it was; how much of the top is left; a step down along the ramp
        var past = 0.0, savedOff = 0.0, plainOff = 0.0, colorOff = 0.0, vignetteOff = 0.0   // 3, 4
        var detailOff = 0.0
        var turnedOnes: [(own: Double, turned: Double, stillHDR: Bool)] = []
        for peak in [2.0, 3.4, 6.0] {
            var px = [Float](repeating: 1, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = bandColors[y * 4 / h][k] * Float(x) / Float(w - 1) * Float(peak) } } }
            let hdrImage = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: wide)
            let sdr = hdrImage.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let url = out.appendingPathComponent("light-\(peak).heic")
            guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: sdr, to: url, format: .RGBA8, colorSpace: p3, options: [.hdrImage: hdrImage])) != nil,
                  let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true), photo.isHDR, photo.cgImage.width == w, photo.cgImage.contentHeadroom > 1.2 else { continue }
            made += 1
            let H = Double(photo.cgImage.contentHeadroom)
            let turned = ImageDecoder.oriented(photo.cgImage, .right, deep: true)
            turnedOnes.append((H, Double(turned.contentHeadroom), turned.width == photo.cgImage.height && ImageDecoder.isHDR(turned)))
            headrooms += String(format: " %.2f", H)
            let rows = ColorMix.rows(into: EditRenderer.shared.outputColorSpace(for: photo))
            /// A color's strongest part in the photo's own primaries: how many times white it is.
            func top(_ c: [Double]) -> Double { rows.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] }.max()! }
            let was = floats(render(photo) { $0.exposure = 0.006 })   // (an edit that can't be seen: through the renderer)
            // The white band: the one whose parts are alike, whichever way up the picture was written.
            let white = (0..<4).min { a, b in let p = at(was, w / 2, a), q = at(was, w / 2, b); return p.max()! - p.min()! < q.max()! - q.min()! }!
            // 1. Brightness, and Highlights turned up.
            for change in [{ $0.brightness = 0.5 }, { $0.brightness = -0.5 }, { $0.highlights = 0.5 }] as [(inout EditState) -> Void] {
                let now = floats(render(photo, change))
                // (A strong color just above white is still cut a little, as it is at white and under it: from a quarter above.)
                for band in 0..<4 { for x in xs where top(at(was, x, band)) > (band == white ? 1.1 : 1.3) { cut = max(cut, abs(top(at(now, x, band)) / top(at(was, x, band)) - 1)) } }
            }
            // 2. Highlights turned down.
            for amount in [-0.3, -1.0] {
                let now = floats(render(photo) { $0.highlights = amount })
                for band in 0..<4 { for x in xs where top(at(was, x, band)) > 1.02 { raisedBy = max(raisedBy, top(at(now, x, band)) / top(at(was, x, band)) - 1) } }
                for (a, b) in zip(xs, xs.dropFirst()) where at(now, a, white)[1] - at(now, b, white)[1] > backward {
                    backward = at(now, a, white)[1] - at(now, b, white)[1]
                    backwardAt = String(format: "Highlights %.0f, where the photo is %.2f then %.2f and comes out %.3f then %.3f", amount * 100, at(was, a, white)[1], at(was, b, white)[1], at(now, a, white)[1], at(now, b, white)[1])
                }
                for (a, b) in zip(xs, xs.dropFirst()) { ownBackward = max(ownBackward, at(was, a, white)[1] - at(was, b, white)[1]) }
                for i in 1..<(xs.count - 1) where at(was, xs[i], white)[1] > 0.2 { ownRough = max(ownRough, abs(at(was, xs[i], white)[1] - (at(was, xs[i - 1], white)[1] + at(was, xs[i + 1], white)[1]) / 2) / at(was, xs[i], white)[1]) }
                if amount == -1 { notDown = min(notDown, 1 - at(now, xs.last!, white)[1] / at(was, xs.last!, white)[1]) }
            }
            // 3. Under its headroom, and saved as shown.
            // (Along the white band. A strong color far above white comes back from any file a little paler, edited
            // or not: the gain map ImageIO writes is one number a pixel. `colorOff` says how much, for the notes.)
            func apart(_ a: [Float], _ b: [Float], bands: [Int]? = nil) -> Double {
                var worst = 0.0
                for band in bands ?? [white] { for x in xs { let p = at(a, x, band), q = at(b, x, band); for k in 0..<3 { worst = max(worst, abs(p[k] - q[k]) / max(1, abs(p[k]))) } } }
                return worst
            }
            func saved(_ image: CGImage?, _ format: ExportFormat) -> DecodedImage? {
                guard let image else { return nil }
                let to = out.appendingPathComponent("light-saved." + (format == .heic ? "heic" : "jpg"))
                try? FileManager.default.removeItem(at: to)
                guard (try? ImageWriter.write(image, to: to, format: format, quality: 0.92, sourceProperties: [:], metadata: .removeAll)) != nil else { return nil }
                return try? ImageDecoder.decode(url: to, page: 0, allowHDR: true)
            }
            for format in [ExportFormat.heic, .jpeg] {
                let back = floats(saved(render(photo) { $0.exposure = 0.006 }, format)?.cgImage)
                plainOff = max(plainOff, apart(was, back)); colorOff = max(colorOff, apart(was, back, bands: [0, 1, 2, 3]))
            }
            if ProcessInfo.processInfo.environment["AOK_HDR_BANDS"] != nil, let copy = saved(render(photo) { $0.exposure = 0.006 }, .heic) {
                let back = floats(copy.cgImage)
                for band in 0..<4 {
                    print("    band \(band) to \(peak): " + stride(from: 64, to: w, by: 64).map { x in
                        let a = at(was, x, band), b = at(back, x, band)
                        return String(format: "%.2f %.2f %.2f → %.2f %.2f %.2f", a[0], a[1], a[2], b[0], b[1], b[2])
                    }.joined(separator: " | "))
                }
            }
            // (Warmth makes the white band a color, which no file gives back exactly above white: it's for the headroom alone.)
            for (n, change) in ([{ $0.exposure = 1 }, { $0.exposure = 0.3; $0.highlights = -0.3 }, { $0.contrast = 0.5 }, { $0.filter = .dramatic },
                                 { $0.exposure = 2; $0[mix: .orange, .brightness] = 1 }, { $0.temperature = 0.5; $0.exposure = 0.5 }] as [(inout EditState) -> Void]).enumerated() {
                let shown = render(photo, change), now = floats(shown)
                for band in 0..<4 { for x in xs { past = max(past, top(at(now, x, band)) / H - 1) } }
                if n < 5 { for format in [ExportFormat.heic, .jpeg] { savedOff = max(savedOff, apart(now, floats(saved(shown, format)?.cgImage))) } }
            }
            // 4. A vignette over the picture saved without it (a tool's copy of a cropped photo keeps its vignette
            //    as its own edit) is the picture as it was shown with both.
            let both = floats(render(photo) { $0.exposure = 1; $0.vignette = 0.5 })
            if let whole = saved(render(photo) { $0.exposure = 1 }, .heic) { vignetteOff = max(vignetteOff, apart(both, floats(render(whole) { $0.vignette = 0.5 }))) } else { vignetteOff = 9 }
            // Sharpness and Noise Reduction leave what's above white as bright.
            let detailed = floats(render(photo) { $0.sharpness = 1; $0.noiseReduction = 1 })
            for x in xs.dropFirst(2).dropLast(2) where at(was, x, white)[1] > 0.2 { detailOff = max(detailOff, abs(at(detailed, x, white)[1] / at(was, x, white)[1] - 1)) }
        }
        guard made > 0 else { return print("  • an HDR photo with a gain map couldn't be made or isn't decoded as HDR here: its light not checked") }
        check(made == 3 && cut < 0.03, String(format: "Brightness, and Highlights turned up, leave what's brighter than white in an HDR photo as bright (%d photos made, headroom%@; at most %.1f%% off)", made, headrooms, cut * 100))
        // (A hundredth of white. On macOS 15 a made ramp is read less evenly, 2% from point to point against 1% on macOS 27, and at
        // -100, where a part 1.9 times white comes out at 0.6, that shows as 0.006: nothing to see, and not there on macOS 27.)
        check(raisedBy < 0.01 && notDown > 0.3 && backward < 0.01,
              String(format: "Highlights turned down brings what's brighter than white down and nothing up (at most %.1f%% above where it was; at -100 the brightest is %.0f%% lower; brighter stays brighter along a ramp: %.3f back at most, the photo as read %.3f, uneven by %.1f%%; ", raisedBy * 100, notDown * 100, backward, ownBackward, ownRough * 100) + backwardAt + ")")
        // (How exactly a gain map gives a photo back is the system's: 4% on macOS 27, 8% on macOS 15. What's asked is that an edited one is no worse by much.)
        check(past < 0.02 && savedOff < plainOff + 0.04 && plainOff < 0.10,
              String(format: "light changes take nothing past the photo's own headroom (%.1f%% past, at most), and saved as HEIC or JPEG it's what was shown (grays %.1f%% off at worst, where the photo unchanged is %.1f%% off; its strong colors above white, unchanged, up to %.0f%%)", past * 100, savedOff * 100, plainOff * 100, colorOff * 100))
        check(vignetteOff < plainOff + 0.04, String(format: "a vignette over the picture saved without it is the picture shown with both (%.1f%% off at worst)", vignetteOff * 100))
        // (Cut to white, the top of the tallest ramp would be 80% off. Sharpness does sharpen an uneven ramp's steps: 2% on macOS 27, 3% on macOS 15.)
        check(detailOff < 0.06, String(format: "Sharpness and Noise Reduction leave what's brighter than white as bright (%.1f%% off at most)", detailOff * 100))

        // A photo stored on its side is turned as it's opened, through Core Image: it has to keep its headroom, or
        // nothing holds it under it (most photos taken upright are stored that way).
        check(!turnedOnes.isEmpty && turnedOnes.allSatisfy { abs($0.own - $0.turned) < 0.01 && $0.stillHDR },
              "an HDR photo turned upright as it's opened keeps its headroom (" + turnedOnes.map { String(format: "%.2f turned %.2f", $0.own, $0.turned) }.joined(separator: ", ") + ")")

        // An ordinary picture renders as it did: these filters on their own, as before December 2026.
        var same = 0, looked = 0, worst = 0
        var pushed: [(name: String, was: [Int], now: [Int])] = []
        for (name, space) in [("srgb", sRGB), ("p3", p3)] {
            let sw = 256, sh = 96
            var px = [UInt8](repeating: 255, count: sw * sh * 4)
            // Ramps of gray, red, green, blue, and two mixed colors, to the space's strongest.
            let bands: [[Double]] = [[1, 1, 1], [1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 0.6, 0.1], [0.2, 0.9, 1]]
            for y in 0..<sh { for x in 0..<sw { for k in 0..<3 { px[(y * sw + x) * 4 + k] = UInt8((bands[y * 6 / sh][k] * Double(x)).rounded()) } } }
            guard let provider = CGDataProvider(data: Data(px) as CFData),
                  let image = CGImage(width: sw, height: sh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: sw * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { continue }
            let url = out.appendingPathComponent("light-\(name).png")
            guard (try? ImageWriter.writeAsIs(image, to: url, format: .png, quality: 1)) != nil, let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { continue }
            func bytes(_ image: CGImage?) -> [UInt8] {
                var p = [UInt8](repeating: 0, count: sw * sh * 4)
                guard let image, image.width == sw, image.height == sh else { return p }
                ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .RGBA8, colorSpace: space)
                return p
            }
            func curve(_ b: Double, _ hi: Double) -> [String: Any] {
                func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
                return ["inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0.25, y: clamp(0.25 + b * 0.8)), "inputPoint2": CIVector(x: 0.5, y: clamp(0.5 + b)),
                        "inputPoint3": CIVector(x: 0.75, y: clamp(0.75 + b * 0.7 + hi)), "inputPoint4": CIVector(x: 1, y: 1)]
            }
            let base = CIImage(cgImage: d.cgImage)
            let cases: [((inout EditState) -> Void, CIImage)] = [
                ({ $0.brightness = 0.5 }, base.applyingFilter("CIToneCurve", parameters: curve(0.06, 0))),
                ({ $0.brightness = -0.7 }, base.applyingFilter("CIToneCurve", parameters: curve(-0.084, 0))),
                ({ $0.highlights = 0.5 }, base.applyingFilter("CIToneCurve", parameters: curve(0, 0.05))),
                ({ $0.highlights = -0.3 }, base.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.7, "inputShadowAmount": 0.0])),
                ({ $0.highlights = -1; $0.shadows = 0.4 }, base.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.0, "inputShadowAmount": 0.4])),
                ({ $0.filter = .dramatic }, base.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.7, "inputShadowAmount": 0.25])
                    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.85, kCIInputContrastKey: 1.22, kCIInputBrightnessKey: -0.02])),
            ]
            if name == "srgb" {
                for (label, amount) in [("-50", 0.5), ("-100", 0.0)] {
                    let was = bytes(EditRenderer.shared.createCGImage(base.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1.0])
                        .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": amount, "inputShadowAmount": 0.0]), like: d))
                    let now = bytes(render(d) { $0.exposure = 1; $0.highlights = amount - 1 })
                    func gray(_ p: [UInt8]) -> [Int] { [153, 204, 255].map { Int(p[(8 * sw + $0) * 4 + 1]) } }
                    pushed.append((label, gray(was), gray(now)))
                }
            }
            for (change, expected) in cases {
                looked += 1
                let a = bytes(render(d, change)), b = bytes(EditRenderer.shared.createCGImage(expected, like: d))
                let far = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 255
                worst = max(worst, far)
                if far <= 1 { same += 1 }
            }
        }
        check(looked == 12 && same == looked, "an ordinary picture, sRGB or Display P3 with its strongest colors, renders as before with Brightness, Highlights, Shadows and the Dramatic filter (\(same) of \(looked) the same; \(worst) of 255 apart at worst)")
        // What does differ in an ordinary picture: where Exposure has pushed it past white before Highlights gets
        // to it. Up to half way down it shows as before (white). All the way down, the filter alone brought what was
        // a little past white under it and left the brightest white; now all of it comes down, in order.
        check(pushed.count == 2 && pushed.allSatisfy { $0.now[0] <= $0.now[1] && $0.now[1] <= $0.now[2] } && pushed[0].now == pushed[0].was
              && pushed[1].was[2] >= 254 && pushed[1].now[2] < 250 && pushed[1].now[1] < pushed[1].now[2],
              "in an ordinary picture, where Exposure has pushed parts past white, Highlights at -50 shows as before and at -100 brings the brightest back under white too, in order (a gray ramp a stop up, at 60%, 80% and 100% of it: " +
              pushed.map { "at \($0.name) it was \($0.was.map(String.init).joined(separator: " ")), now \($0.now.map(String.init).joined(separator: " "))" }.joined(separator: "; ") + ")")
    }

    /// Sharpness and Noise Reduction, on pictures made here: with noise that's known, Noise Reduction leaves
    /// less of it at every setting (Core Image's filter with its own sharpening left more) and a good part of it
    /// gone; grain as seen with the picture fitted to a window is reduced in a large picture as in a small one;
    /// Sharpness shows as much in a picture twice as large, seen fitted; and what shows while a slider is
    /// dragged (the picture made small first) is what shows when it's let go. (`AOK_SELFTEST_ONLY=detail` runs
    /// just these.)
    private static func detailChecks(out: URL) async {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let w = 1024, h = 768
        // A picture with flat parts, slopes, edges and fine texture: soft at its edges, as a photo is.
        var scene = CIImage(color: CIColor(red: 0.45, green: 0.5, blue: 0.55)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        if let slope = CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: 0, y: 0), "inputColor0": CIColor(red: 0.15, green: 0.2, blue: 0.3),
                                                                      "inputPoint1": CIVector(x: CGFloat(w), y: CGFloat(h)), "inputColor1": CIColor(red: 0.85, green: 0.8, blue: 0.7)])?.outputImage {
            scene = slope.cropped(to: scene.extent)
        }
        for (i, r) in [CGRect(x: 80, y: 90, width: 260, height: 200), CGRect(x: 420, y: 60, width: 180, height: 300), CGRect(x: 680, y: 140, width: 250, height: 160), CGRect(x: 120, y: 420, width: 330, height: 250)].enumerated() {
            let colors = [CIColor(red: 0.85, green: 0.3, blue: 0.2), CIColor(red: 0.1, green: 0.1, blue: 0.12), CIColor(red: 0.95, green: 0.95, blue: 0.9), CIColor(red: 0.2, green: 0.55, blue: 0.3)]
            scene = CIImage(color: colors[i]).cropped(to: r).composited(over: scene)
        }
        if let checks = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputCenter": CIVector(x: 0, y: 0), "inputColor0": CIColor(red: 0.62, green: 0.6, blue: 0.5), "inputColor1": CIColor(red: 0.4, green: 0.42, blue: 0.5),
                                                                              "inputWidth": 6, "inputSharpness": 1])?.outputImage {
            scene = checks.cropped(to: CGRect(x: 560, y: 400, width: 380, height: 300)).composited(over: scene)
        }
        scene = scene.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.8]).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        func bytes(_ ci: CIImage, _ bw: Int, _ bh: Int) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: bw * bh * 4)
            ImageDecoder.ciContext.render(ci, toBitmap: &px, rowBytes: bw * 4, bounds: CGRect(x: 0, y: 0, width: bw, height: bh), format: .RGBA8, colorSpace: sRGB)
            return px
        }
        func picture(_ px: [UInt8], _ pw: Int, _ ph: Int) -> CGImage? {
            CGDataProvider(data: Data(px) as CFData).flatMap {
                CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pw * 4, space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
        }
        /// A picture through a file, as the app reads one.
        func decoded(_ image: CGImage?, _ name: String) -> DecodedImage? {
            let url = out.appendingPathComponent("detail-\(name).png")
            guard let image, (try? ImageWriter.writeAsIs(image, to: url, format: .png, quality: 1)) != nil else { return nil }
            return try? ImageDecoder.decode(url: url, page: 0, allowHDR: true)
        }
        /// `image` made `times` as large (soft, as a large photo is at its pixels). The same picture at any `times`,
        /// as seen: enlarged pixel by pixel instead, one eight times the size isn't one four times the size made
        /// twice as large, and the same sharpening shows a third less in it.
        func enlarged(_ image: CGImage, _ times: Int) -> CGImage? {
            let ci = CIImage(cgImage: image).clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: Double(times), kCIInputAspectRatioKey: 1])
            return ImageDecoder.ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: image.width * times, height: image.height * times), format: .RGBA8, colorSpace: sRGB)
        }
        /// A picture as seen fitted: made `1/times` as large.
        func fitted(_ image: CGImage?, _ times: Int) -> [UInt8] {
            guard let image else { return [UInt8](repeating: 0, count: w * h * 4) }
            let ci = times == 1 ? CIImage(cgImage: image) : CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 1 / Double(times), kCIInputAspectRatioKey: 1])
            return bytes(ci, w, h)
        }
        func rms(_ a: [UInt8], _ b: [UInt8]) -> Double {
            var s = 0.0
            for i in 0..<(w * h) { for k in 0..<3 { let d = Double(a[i * 4 + k]) - Double(b[i * 4 + k]); s += d * d } }
            return (s / Double(w * h * 3)).squareRoot()
        }
        func edges(_ a: [UInt8], _ w: Int = w, _ h: Int = h) -> Double {
            var sum = 0.0
            for y in 0..<(h - 1) { for x in 0..<(w - 1) { let i = (y * w + x) * 4 + 1; sum += abs(Double(a[i + 4]) - Double(a[i])) + abs(Double(a[i + w * 4]) - Double(a[i])) } }
            return sum / Double((w - 1) * (h - 1))
        }
        func render(_ d: DecodedImage?, proxy: Bool = false, _ change: (inout EditState) -> Void) -> CGImage? {
            guard let d else { return nil }
            var e = EditState(); change(&e)
            return EditRenderer.shared.renderSync(d, edits: e, maxDimension: proxy ? ViewerModel.proxyDimension : nil)?.image
        }
        let clean = bytes(scene, w, h)
        guard let cleanImage = picture(clean, w, h), let cleanPhoto = decoded(cleanImage, "clean") else { return check(false, "a picture to test detail on") }
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func gauss() -> Double {
            func u() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
            return (-2 * log(max(u(), 1e-12))).squareRoot() * cos(2 * .pi * u())
        }
        // 1. Noise that's known.
        var more = 0.0, left: [Double] = [], grain = "", noisyImages: [Double: CGImage] = [:]
        for sigma in [6.0, 14.0] {
            var noisy = clean
            for i in 0..<(w * h) { for k in 0..<3 { noisy[i * 4 + k] = UInt8(max(0, min(255, (Double(clean[i * 4 + k]) + sigma * gauss()).rounded()))) } }
            guard let image = picture(noisy, w, h), let d = decoded(image, "noisy-\(Int(sigma))") else { continue }
            noisyImages[sigma] = image
            let before = rms(clean, fitted(d.cgImage, 1))
            var best = 10.0
            for amount in [0.25, 0.5, 1.0] {
                let after = rms(clean, fitted(render(d) { $0.noiseReduction = amount }, 1))
                more = max(more, after / before - 1); best = min(best, after / before)
                grain += String(format: " %.0f at %.0f: %.2f→%.2f;", sigma, amount * 100, before, after)
            }
            left.append(best)
        }
        check(left.count == 2 && more < 0.02 && left.allSatisfy { $0 < 0.6 },
              "Noise Reduction leaves less of a known noise at every setting, and under six tenths of it at its best (noise of 6 and 14 of 255, off the clean picture before and after:\(grain))")
        // 2. A clean picture keeps its edges.
        let smoothed = fitted(render(cleanPhoto) { $0.noiseReduction = 0.5 }, 1)
        check(rms(clean, smoothed) < 2.5 && edges(smoothed) / edges(clean) > 0.8,
              String(format: "at 50 it changes a clean picture little and keeps its edges (%.2f of 255 off; edges %.0f%% as strong)", rms(clean, smoothed), edges(smoothed) / edges(clean) * 100))
        // 3. Grain in a picture four times the size (16 times the pixels), as seen fitted: reduced as in the small one.
        var large = "", largeLeft = 10.0, dragged = 10.0
        if let noisy = noisyImages[14.0], let big = enlarged(noisy, 4), let d = decoded(big, "noisy-large") {
            let before = rms(clean, fitted(d.cgImage, 4))
            for amount in [0.5, 1.0] {
                let after = rms(clean, fitted(render(d) { $0.noiseReduction = amount }, 4))
                largeLeft = min(largeLeft, after / before)
                large += String(format: " at %.0f: %.2f→%.2f;", amount * 100, before, after)
                // What shows while the slider is dragged (the picture made small first) against that: both fitted.
                if amount == 0.5, let small = render(d, proxy: true, { $0.noiseReduction = amount }) {
                    let shown = bytes(CIImage(cgImage: small).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: Double(w) / Double(small.width), kCIInputAspectRatioKey: 1]), w, h)
                    dragged = abs(rms(clean, shown) - after) / before
                    large += String(format: " (while dragging %.2f);", rms(clean, shown))
                }
            }
        }
        check(largeLeft < 0.75 && dragged < 0.2,
              "grain in a picture four times the size is reduced as seen fitted to a window (under three quarters left:\(large)), and what shows while the slider is dragged is what's left when it's let go (\(String(format: "%.0f%%", dragged * 100)) of the grain apart)")
        // 4. Sharpness, in a picture four times the size and in one eight times, each seen fitted to a window
        //    twice the small picture's size (as a 12 or 48 megapixel photo is on a screen: a few of its pixels to one).
        var gains: [Double] = [], draggedGain = 0.0
        let sw = w * 2, sh = h * 2
        func seen(_ image: CGImage?) -> [UInt8] {
            guard let image else { return [UInt8](repeating: 0, count: sw * sh * 4) }
            return bytes(CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: Double(sw) / Double(image.width), kCIInputAspectRatioKey: 1]), sw, sh)
        }
        /// How strong a picture's edges are: by the square of each step, so that its few real edges count and the
        /// rounding of its smooth slopes (most of its steps, and sharpened too) doesn't.
        func steps(_ a: [UInt8]) -> Double {
            var sum = 0.0
            for y in 0..<(sh - 1) { for x in 0..<(sw - 1) { let i = (y * sw + x) * 4 + 1, dx = Double(a[i + 4]) - Double(a[i]), dy = Double(a[i + sw * 4]) - Double(a[i]); sum += dx * dx + dy * dy } }
            return sum.squareRoot()
        }
        for times in [4, 8] {
            guard let big = enlarged(cleanImage, times), let d = decoded(big, "soft-\(times)") else { continue }
            gains.append(steps(seen(render(d) { $0.sharpness = 0.5 })) / steps(seen(d.cgImage)))
            // (While dragging: the picture made small first. An edit that can't be seen stands in for none.)
            if times == 8, let a = render(d, proxy: true, { $0.exposure = 0.006 }), let b = render(d, proxy: true, { $0.sharpness = 0.5 }) {
                draggedGain = steps(seen(b)) / steps(seen(a))
            }
        }
        // (The small picture drawn while dragging is sharpened at the very pixels it's seen at here, the large one
        // at finer ones, of which the finest are lost when it's fitted: so dragging shows up to half as much again,
        // at this size. Sized in the picture's own pixels, as it was, dragging showed four times what was left.)
        check(gains.count == 2 && gains[0] > 1.04 && abs(gains[1] - gains[0]) < 0.25 * (gains[0] - 1) && abs(draggedGain - gains[1]) < 0.6 * (gains[1] - 1),
              String(format: "Sharpness at 50 shows as much in a picture twice as large again, seen fitted (edges ×%.3f and ×%.3f), and while the slider is dragged (×%.3f)", gains.first ?? 0, gains.last ?? 0, draggedGain))
        // 5. A Live Photo's video frames are smaller than the still, and come at a `renderScale` of 1: Sharpness has to
        //    reach as far across a frame as across the still, not as many pixels. A frame a quarter of the still's
        //    size, sharpened, against the still sharpened and then made that size: both seen at twice the frame's size.
        if let big = enlarged(cleanImage, 8), let still = decoded(big, "soft-8"), let frameImage = enlarged(cleanImage, 2) {
            var sharp = EditState(); sharp.sharpness = 0.5
            let plain = steps(seen(frameImage))
            let framed = EditRenderer.shared.applyToFrame(CIImage(cgImage: frameImage), edits: sharp, still: still, renderScale: 1)
            let asFrame = steps(seen(ImageDecoder.ciContext.createCGImage(framed, from: framed.extent, format: .RGBA8, colorSpace: sRGB))) / plain
            let asStill = steps(seen(render(still) { $0.sharpness = 0.5 })) / plain
            check(asStill > 1.03 && abs(asFrame - asStill) < 0.6 * (asStill - 1),
                  String(format: "a Live Photo's smaller frame is sharpened as far across as the still (edges ×%.3f in a frame a quarter of the size, ×%.3f in the still seen at that size)", asFrame, asStill))
        }
    }

    /// How a generated window meets what's known (`iv_drift_blend`), on a made one: a gray picture known from column
    /// 190 on, with a dark post at its edge; and a model's version of it, its colors a little off (darker at the top,
    /// lighter at the bottom), with the post painted eight pixels over, into the new area. Measured at the edge, as it
    /// was until December 2026, the post counted as a color cast and made all of the new area dark (or, the other way
    /// round, pale: the snow beside Red Fox, extended).
    private static func driftBlendChecks() {
        // (The model may paint up to 11 pixels of the photo again: see `redrawnMargin`.)
        let w = 512, h = 400, edge = 190, again = 11
        func truth(_ y: Int) -> Int { 120 + y / 8 }
        func off(_ y: Int) -> Int { y * 12 / h - 6 }
        var reference = [UInt8](repeating: 255, count: w * h * 4), fill = reference
        var known = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                known[i] = x >= edge ? 1 : 0
                let kept = x >= edge && x < edge + again ? 40 : truth(y), painted = x >= edge - again && x < edge ? 40 : truth(y) + off(y)
                for c in 0..<3 {
                    reference[i * 4 + c] = x >= edge ? UInt8(kept) : 0
                    fill[i * 4 + c] = UInt8(painted)
                }
            }
        }
        func blended(_ mask: [UInt8], _ fill: [UInt8], _ reference: [UInt8]) -> [UInt8]? {
            var out = fill
            let status = out.withUnsafeMutableBufferPointer { o in
                reference.withUnsafeBufferPointer { r in
                    mask.withUnsafeBufferPointer { iv_drift_blend(o.baseAddress, r.baseAddress, $0.baseAddress, Int32(w), Int32(h),
                                                                  GenerativeExtend.redrawnMargin, GenerativeExtend.seamFade) }
                }
            }
            return Int(status) == IV_FILL_OK ? out : nil
        }
        guard let out = blended(known, fill, reference) else { return check(false, "a generated window meets what's known") }
        var worst = 0, kept = true
        for y in 0..<h {
            for x in 0..<w {
                let v = Int(out[(y * w + x) * 4])
                if x < edge - 40 { worst = max(worst, abs(v - truth(y))) }
                if x >= edge, v != Int(reference[(y * w + x) * 4]) { kept = false }
            }
        }
        // (Far from the photo the drift settles to its average along the edge, here up to 6 off either way.)
        check(worst <= 4, "a thing painted a few pixels over at the photo's edge doesn't color the whole new area (off by at most \(worst) of 255)")
        check(kept, "what's known is kept as it was where a generated window meets it")
        // Only a sliver known (less than the part that's painted again): nothing to measure the colors by but that.
        check(blended(known.indices.map { $0 % w >= w - 5 ? 1 : 0 }, fill, reference) != nil, "a generated window meets a sliver of a photo")
        // A small dark subject on a new, lighter background, which the model painted over the subject's rim too: all
        // of a small one, all but the middle of a larger. Neither may darken the background.
        for side in [17, 21, 29, 61] {
            let x0 = (w - side) / 2, y0 = (h - side) / 2
            var subject = [UInt8](repeating: 0, count: w * h), given = [UInt8](repeating: 255, count: w * h * 4)
            var made = [UInt8](repeating: 200, count: w * h * 4)
            for y in y0..<(y0 + side) {
                for x in x0..<(x0 + side) {
                    let i = y * w + x, deep = min(x - x0, x0 + side - 1 - x, y - y0, y0 + side - 1 - y) >= again
                    subject[i] = 1
                    for c in 0..<3 { given[i * 4 + c] = 60; if deep { made[i * 4 + c] = 60 } }
                }
            }
            guard let out = blended(subject, made, given) else { check(false, "a small subject meets a new background"); continue }
            let off = abs(Int(out[(20 * w + 20) * 4]) - 200)
            check(off <= 2, "a subject \(side) pixels across doesn't color its new background (off by \(off) of 255)")
        }
    }

    /// Extend on an HDR photo: the photo folded into an ordinary picture comes back as it was, to the step eight
    /// bits allow, with its colors as they were. (`AOK_SELFTEST_ONLY=extendhdr` runs just these.)
    /// Generate's finished fill is given the photo's fine texture at the photo's own size (`ExtendRenderer.textured`):
    /// a made photo of fine grain, extended to the right with a fill made at a quarter of its size (the grain
    /// averages away there, as a lawn's did in the report of 2026-12-20).
    private static func extendTextureChecks(out: URL) async {
        let pw = 1600, ph = 1200, sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var px = [UInt8](repeating: 255, count: pw * ph * 4)
        var seed: UInt64 = 0x2545F4914F6CDD1D
        for i in 0..<(pw * ph) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = Int((seed >> 33) % 25) - 12
            // (Its outermost two columns lighter, as a photo's are where it was resampled.)
            let edge = i % pw >= pw - 2 ? 14 : 0
            px[i * 4] = UInt8(70 + v + edge); px[i * 4 + 1] = UInt8(130 + v + edge); px[i * 4 + 2] = UInt8(60 + v / 2 + edge)
        }
        let url = out.appendingPathComponent("texture-grain.png")
        guard let made = RGBABitmap(width: pw, height: ph, pixels: px).makeImage(space: sRGB),
              (try? ImageWriter.write(made, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
              let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { return check(false, "a made photo of fine grain") }
        var e = EditState()
        e.crop = CGRect(x: 0, y: 0, width: 1.3, height: 1)
        // The fill at a quarter of the size: the photo, smooth there, and what's new a little darker than its mean
        // color, with a band just inside the photo's edge (which Generate redraws) going over from one to the other.
        let fw = 520, fh = 300
        var small = RGBABitmap(width: 400, height: 300)
        small.draw(photo.cgImage, topLeftRect: CGRect(x: 0, y: 0, width: 400, height: 300), space: sRGB, quality: .high)
        var filling = RGBABitmap(width: fw, height: fh)
        for i in 0..<(fw * fh) {
            let t = min(max(Double(i % fw - 392) / 8, 0), 1), darker = UInt8((10 * t).rounded())
            filling.pixels[i * 4] = 70 - darker; filling.pixels[i * 4 + 1] = 130 - darker; filling.pixels[i * 4 + 2] = 60 - darker / 2; filling.pixels[i * 4 + 3] = 255
        }
        guard let original = small.makeImage(space: sRGB) else { return check(false, "a quarter-size photo") }
        guard let inner = original.cropping(to: CGRect(x: 0, y: 0, width: 392, height: 300)) else { return check(false, "a quarter-size photo") }
        filling.draw(inner, topLeftRect: CGRect(x: 0, y: 0, width: 392, height: 300), space: sRGB, quality: .none)
        guard let fill = filling.makeImage(space: sRGB) else { return check(false, "a quarter-size fill") }
        let finished = await ExtendRenderer.textured(fill, original: original, origin: .zero, band: 8, decoded: photo, edits: e,
                                                     canvas: e.crop!, content: nil)
        let cw = Int((1.3 * Double(pw)).rounded())
        guard finished.width == cw, finished.height == ph else {
            return check(false, "Extend's finished fill is made at the photo's own size (\(finished.width)×\(finished.height), not \(cw)×\(ph))")
        }
        func green(_ image: CGImage) -> [UInt8] {
            var b = RGBABitmap(width: cw, height: ph)
            b.draw(image, topLeftRect: CGRect(x: 0, y: 0, width: cw, height: ph), space: sRGB, quality: .high)
            return (0..<(cw * ph)).map { b.pixels[$0 * 4 + 1] }
        }
        let after = green(finished), before = green(fill)
        func grain(_ g: [UInt8], _ x0: Int, _ x1: Int) -> Double {
            var sum = 0.0, n = 0.0
            for y in stride(from: 100, to: ph - 100, by: 2) { for x in x0..<x1 { sum += abs(Double(g[y * cw + x + 1]) - Double(g[y * cw + x])); n += 1 } }
            return sum / n
        }
        let own = grain(after, 1250, 1550), new = grain(after, 1700, 2000), was = grain(before, 1700, 2000)
        check(new > 0.6 * own && was < 0.3 * own,
              String(format: "Extend's new area takes the photo's fine grain at full size (%.1f against the photo's %.1f; enlarged alone, %.1f)", new, own, was))
        // No line where the photo ends (its lighter outermost columns not taken as texture): each column's mean
        // against its neighbors' three away, at the edge and, for how much the grain alone makes that wander, away
        // from it on both sides.
        let c: [Double] = (0..<cw).map { x in var s = 0.0; for y in 100..<(ph - 100) { s += Double(after[y * cw + x]) }; return s / Double(ph - 200) }
        func off(_ x: Int) -> Double { abs(c[x] - (c[x - 3] + c[x + 3]) / 2) }
        let line = (1590...1610).map(off).max() ?? 0
        let wander = (Array(1200..<1560) + Array(1640..<2000)).map(off).max() ?? 0
        check(line <= wander + 0.25, String(format: "no line where the photo ends in Extend's finished fill (a column off its neighbors by %.2f of 255 there, %.2f elsewhere)", line, wander))

        // The finished fill is drawn at its own size: a 5,000 px fill of one-pixel gray stripes, stored as the app
        // stores fills, under a photo extended to 5,000 px and rendered whole. (Read as a 4,096 px thumbnail, as
        // until 2026-12-21, the stripes average away: a lawn's fine contrast went that way.)
        let bw = 4000, bh = 400, fw2 = 5000
        var stripes = RGBABitmap(width: fw2, height: bh), plainPhoto = RGBABitmap(width: bw, height: bh)
        for i in 0..<(fw2 * bh) { let v: UInt8 = (i % fw2) % 2 == 0 ? 80 : 176; stripes.pixels[i * 4] = v; stripes.pixels[i * 4 + 1] = v; stripes.pixels[i * 4 + 2] = v; stripes.pixels[i * 4 + 3] = 255 }
        for i in 0..<(bw * bh) { plainPhoto.pixels[i * 4] = 128; plainPhoto.pixels[i * 4 + 1] = 128; plainPhoto.pixels[i * 4 + 2] = 128; plainPhoto.pixels[i * 4 + 3] = 255 }
        let bigURL = out.appendingPathComponent("texture-big.png")
        guard let stripeImage = stripes.makeImage(space: sRGB), let plainImage = plainPhoto.makeImage(space: sRGB),
              (try? ImageWriter.write(plainImage, to: bigURL, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
              let big = try? ImageDecoder.decode(url: bigURL, page: 0, allowHDR: false),
              let stored = try? ExtendFillStore.save(stripeImage) else { return check(false, "a striped 5,000 px fill, stored") }
        var wide = EditState()
        wide.crop = CGRect(x: 0, y: 0, width: 1.25, height: 1)
        wide.extendFill = ExtendFill(path: stored, canvas: wide.crop!)
        guard let shown = await EditRenderer.shared.render(big, edits: wide, maxDimension: nil)?.image, shown.width == fw2 else {
            return check(false, "a photo extended by a 5,000 px fill, rendered whole")
        }
        var seenStripes = RGBABitmap(width: fw2, height: bh)
        seenStripes.draw(shown, topLeftRect: CGRect(x: 0, y: 0, width: fw2, height: bh), space: sRGB, quality: .none)
        var step = 0.0, n = 0.0
        for y in stride(from: 50, to: bh - 50, by: 10) { for x in 4200..<4900 { step += abs(Double(seenStripes.pixels[(y * fw2 + x + 1) * 4]) - Double(seenStripes.pixels[(y * fw2 + x) * 4])); n += 1 } }
        check(step / n > 0.6 * 96, String(format: "Extend's fill is drawn at its own size (one-pixel stripes %.0f of 255 apart where they were 96)", step / n))
    }

    /// An HDR picture with nothing brighter than white, saved. (Also in `AOK_SELFTEST_ONLY=sketch`: a sketch of an HDR
    /// photo is one.)
    private static func whiteOnlySaveChecks(out: URL) {
        // HDR (PQ) with nothing brighter than white, as an HDR photo in black and white or as a pencil sketch: white,
        // and Display P3's red (outside sRGB). An ordinary picture in every format, white still white and red still
        // red. (As a gain map, its white was 0.73 where the gain map isn't applied.)
        let p3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1, colorSpace: p3)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 48))
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1, colorSpace: p3)!).cropped(to: CGRect(x: 32, y: 0, width: 32, height: 48))
        if let plain = ImageDecoder.ciContext.createCGImage(red.composited(over: white), from: CGRect(x: 0, y: 0, width: 64, height: 48), format: .RGBAh,
                                                            colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!) {
            var results: [String] = []
            var fine = ImageDecoder.isHDR(plain)
            for format in [ExportFormat.jpeg, .heic, .png] {
                let url = out.appendingPathComponent("white-only.\(format.fileExtension)")
                try? ImageWriter.write(plain, to: url, format: format, quality: 0.95, sourceProperties: [:], metadata: .removeAll)
                let src = CGImageSourceCreateWithURL(url as CFURL, nil)
                let gain = src.flatMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeISOGainMap) } != nil
                guard let read = src.flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { fine = false; continue }
                // (As ImageIO hands it to an app that doesn't ask for HDR, read in Display P3.)
                var px = [Float](repeating: 0, count: 8)
                for (i, x) in [16, 48].enumerated() {
                    var one = [Float](repeating: 0, count: 4)
                    ImageDecoder.ciContext.render(CIImage(cgImage: read), toBitmap: &one, rowBytes: 16, bounds: CGRect(x: x, y: 24, width: 1, height: 1),
                                                  format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
                    px.replaceSubrange(i * 4..<i * 4 + 4, with: one)
                }
                let ok = !gain && !ImageDecoder.isHDR(read) && min(px[0], px[1], px[2]) > 0.97 && px[4] > 0.95 && px[5] < 0.06 && px[6] < 0.06
                fine = fine && ok
                results.append(String(format: "%@: gain map %@, white %.2f, red %.2f %.2f %.2f (%d bits, %@, headroom %.1f)", format.fileExtension, gain ? "yes" : "no", min(px[0], px[1], px[2]), px[4], px[5], px[6],
                                          read.bitsPerComponent, (read.colorSpace?.name as String?) ?? "?", read.contentHeadroom))
            }
            check(fine, "HDR with nothing brighter than white is written as an ordinary picture, white still white (JPEG, HEIC, PNG)")
            if !fine { print("    (" + results.joined(separator: "; ") + ")") }
        }
    }

    /// Pencil Sketch and Colored Pencil (`PencilSketch`), on a made photo: a light gray left half with a thin dark
    /// line down it, a darker right half, and on it a red square and a dark one. (`AOK_SELFTEST_ONLY=sketch` runs just these.)
    private static func pencilSketchChecks(out: URL) async {
        let pw = 1600, ph = 1200, sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var made = RGBABitmap(width: pw, height: ph)
        for y in 0..<ph {
            for x in 0..<pw {
                var c: (UInt8, UInt8, UInt8) = x < 800 ? (225, 225, 225) : (150, 150, 150)
                if (396..<404).contains(x) { c = (40, 40, 40) }
                if (1000..<1400).contains(x), (300..<700).contains(y) { c = (200, 50, 50) }
                if (1000..<1400).contains(x), (800..<1100).contains(y) { c = (50, 50, 50) }
                let i = (y * pw + x) * 4
                made.pixels[i] = c.0; made.pixels[i + 1] = c.1; made.pixels[i + 2] = c.2; made.pixels[i + 3] = 255
            }
        }
        // (A see-through corner in a second copy.)
        var holed = made
        for y in 0..<300 { for x in 0..<300 { for k in 0..<4 { holed.pixels[(y * pw + x) * 4 + k] = 0 } } }
        func opened(_ b: RGBABitmap, _ name: String) -> DecodedImage? {
            let url = out.appendingPathComponent(name)
            guard let image = b.makeImage(space: sRGB),
                  (try? ImageWriter.write(image, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil else { return nil }
            return try? ImageDecoder.decode(url: url, page: 0, allowHDR: false)
        }
        guard let photo = opened(made, "sketch-made.png"), let cut = opened(holed, "sketch-holed.png") else { return check(false, "a made photo to draw") }
        func drawn(_ preset: FilterPreset, _ size: CGFloat?, of picture: DecodedImage, edits: EditState = EditState()) -> RGBABitmap? {
            var e = edits
            e.filter = preset
            guard let shown = EditRenderer.shared.renderSync(picture, edits: e, maxDimension: size)?.image else { return nil }
            var b = RGBABitmap(width: shown.width, height: shown.height)
            b.draw(shown, topLeftRect: CGRect(x: 0, y: 0, width: shown.width, height: shown.height), space: sRGB, quality: .none)
            return b
        }
        var cropped = EditState()
        cropped.crop = CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.5)
        var half = EditState()
        half.filterIntensity = 0.5
        let before = PencilSketch.drawings.made
        guard let small = drawn(.pencil, 800, of: photo), let full = drawn(.pencil, nil, of: photo), let part = drawn(.pencil, nil, of: photo, edits: cropped),
              drawn(.pencil, nil, of: photo, edits: half) != nil else { return check(false, "the made photo drawn in pencil") }
        let once = PencilSketch.drawings.made - before
        guard let colored = drawn(.coloredPencil, nil, of: photo), let seeThrough = drawn(.pencil, nil, of: cut) else { return check(false, "the made photo drawn in colored pencil") }
        // (Means over a block, in the full picture's pixels, 0…1.)
        func mean(_ b: RGBABitmap, _ x: Range<Int>, _ y: Range<Int>, _ ch: Int) -> Double {
            var s = 0.0
            for yy in y { for xx in x { s += Double(b.pixels[(yy * b.width + xx) * 4 + ch]) } }
            return s / Double(x.count * y.count) / 255
        }
        func spread(_ b: RGBABitmap, _ x: Range<Int>, _ y: Range<Int>) -> Double {
            let m = mean(b, x, y, 1)
            var s = 0.0
            for yy in y { for xx in x { let v = Double(b.pixels[(yy * b.width + xx) * 4 + 1]) / 255 - m; s += v * v } }
            return (s / Double(x.count * y.count)).squareRoot()
        }
        // Tones as a drawing has them: paper, gray, dark, and strokes with paper between them.
        let light = mean(full, 100..<300, 200..<1000, 1), gray = mean(full, 840..<960, 200..<1000, 1), dark = mean(full, 1060..<1340, 860..<1040, 1)
        let tint = abs(mean(full, 100..<300, 200..<1000, 0) - mean(full, 100..<300, 200..<1000, 2)), strokes = spread(full, 840..<960, 200..<1000)
        check(light > gray + 0.08 && gray > dark + 0.15 && light > 0.85 && tint < 0.06,
              String(format: "Pencil Sketch draws light, gray and dark places in their order on white paper (%.2f, %.2f, %.2f; red and blue apart by %.2f)", light, gray, dark, tint))
        check(strokes > 0.05, String(format: "Pencil Sketch shades with strokes, not an even gray (an even gray place varies by %.3f)", strokes))
        let line = mean(full, 397..<403, 200..<1000, 1)
        check(line < light - 0.3, String(format: "Pencil Sketch draws a thin line (%.2f against the paper's %.2f)", line, light))
        // One drawing for every size, for a crop and for another Intensity.
        check(once == 1, "Pencil Sketch draws a picture once, for the window, full size, a crop and half Intensity (drawn \(once) times)")
        // The same strokes at half size: the full picture's shading halved, against the small one's (how alike they
        // vary, 1 being the same). Two different drawings of this photo come to about 0.
        var a = [Double](), c = [Double]()
        for y in 100..<500 {
            for x in 420..<480 {
                a.append(mean(full, (2 * x)..<(2 * x + 2), (2 * y)..<(2 * y + 2), 1))
                c.append(Double(small.pixels[(y * small.width + x) * 4 + 1]) / 255)
            }
        }
        let ma = a.reduce(0, +) / Double(a.count), mc = c.reduce(0, +) / Double(c.count)
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in a.indices { ab += (a[i] - ma) * (c[i] - mc); aa += (a[i] - ma) * (a[i] - ma); bb += (c[i] - mc) * (c[i] - mc) }
        let alike = ab / max((aa * bb).squareRoot(), 1e-9)
        check(small.width == 800 && alike > 0.8, String(format: "Pencil Sketch draws the same strokes at half size and at full size (alike %.2f)", alike))
        var off = 0
        for y in 0..<part.height { for x in 0..<part.width { off = max(off, abs(Int(part.pixels[(y * part.width + x) * 4 + 1]) - Int(full.pixels[((y + 300) * pw + x + 800) * 4 + 1]))) } }
        check(part.width == 400 && part.height == 600 && off <= 2, "a cropped Pencil Sketch is that part of the whole one (\(part.width)×\(part.height), at most \(off) of 255 apart)")
        // Closer than it was drawn (a 48 MP photo at full size) it has finer grain, and the same tones: the window's
        // picture doesn't change when the full-size one takes its place.
        let close = PencilSketch.Model(picture: CIImage(cgImage: photo.cgImage), unit: 0.8, keeps: false)
        for kind in [false, true] {
            guard let d = PencilSketch.drawings.drawing(of: close, colored: kind) else { check(false, "a drawing to look at closely"); continue }
            func tones(_ scale: Int) -> [Double] {
                [(840, 200), (840, 700), (1060, 860), (1100, 400)].map { x, y in
                    let n = 160 * scale
                    var b = [UInt8](repeating: 0, count: n * n * 4)
                    guard iv_drawing_render(d.strokes, Int32(pw * scale), Int32(ph * scale), Int32(x * scale), Int32(y * scale), Int32(n), Int32(n), &b, Int32(n * 4)) != 0 else { return -1 }
                    return stride(from: 1, to: b.count, by: 4).reduce(0.0) { $0 + Double(b[$1]) } / Double(n * n) / 255
                }
            }
            let near = tones(4), usual = tones(1), apart = zip(near, usual).map { abs($0 - $1) }.max() ?? 1
            check(apart < 0.035, String(format: "%@ keeps its tones four times the size it was drawn (at most %.3f apart)", kind ? "Colored Pencil" : "Pencil Sketch", apart))
        }
        // Made again from nothing, the same drawing to the last pixel (strokes are laid on every core at once).
        let model = PencilSketch.Model(picture: CIImage(cgImage: photo.cgImage), unit: 0.8, keeps: true)
        func bytes(_ d: PencilSketch.Drawing?) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: pw * ph * 4)
            guard let d, iv_drawing_render(d.strokes, Int32(pw), Int32(ph), 0, 0, Int32(pw), Int32(ph), &b, Int32(pw * 4)) != 0 else { return [] }
            return b
        }
        for kind in [false, true] {
            let first = PencilSketch.Drawings().drawing(of: model, colored: kind), second = PencilSketch.Drawings().drawing(of: model, colored: kind)
            let one = bytes(first)
            check(!one.isEmpty && one == bytes(second), "\(kind ? "Colored Pencil" : "Pencil Sketch") made twice is the same drawing (\(first?.count ?? 0) and \(second?.count ?? 0) strokes)")
        }
        // Colored Pencil keeps the red square red; Pencil Sketch draws it gray.
        let red = (mean(colored, 1040..<1360, 340..<660, 0), mean(colored, 1040..<1360, 340..<660, 1))
        let plain = (mean(full, 1040..<1360, 340..<660, 0), mean(full, 1040..<1360, 340..<660, 1))
        check(red.0 > red.1 + 0.2 && abs(plain.0 - plain.1) < 0.05,
              String(format: "Colored Pencil keeps the photo's colors (a red square's red %.2f, green %.2f; in Pencil Sketch %.2f, %.2f)", red.0, red.1, plain.0, plain.1))
        let clear = mean(seeThrough, 20..<280, 20..<280, 3), solid = mean(seeThrough, 500..<700, 500..<700, 3)
        check(clear < 0.01 && solid > 0.99, String(format: "Pencil Sketch leaves a see-through part see-through (alpha %.2f there, %.2f elsewhere)", clear, solid))

        // What tells the Adjust panel that its previews are out of date says the same for the same edits, however often
        // it's asked (it didn't: they were made again for as long as the panel was open), and not for others.
        var many = EditState()
        many.exposure = 0.3; many.temperature = -0.3; many.tint = 0.45; many.sharpness = 0.7; many.noiseReduction = 0.9; many.vignette = 0.2; many.autoEnhance = true
        var more = many
        more.exposure = 0.31
        // (The order comes from where in memory each is written, so something else is put there in between.)
        var prints = Set<Data?>(), unordered = Set<Data?>(), between: [[Int]] = []
        for i in 0..<400 {
            prints.insert(many.fingerprint)
            unordered.insert(try? JSONEncoder().encode(many))
            between.append([Int](repeating: i, count: 16 + i % 160))
        }
        let plainly = unordered.count + between.count - 400
        check(prints.count == 1 && prints.first != nil && more.fingerprint != many.fingerprint,
              "the same edits always have the same fingerprint (\(prints.count) in 400; written without an order, \(plainly)), and others another")
        // Many wanted at once, as when a slider is dragged with Adjust open: the window's picture, the filters' tiles
        // and a save, more of them than there are threads. (It once stopped for good: a drawing being made inside a
        // render waited for Vision to find faces, Vision for a thread, and every thread for that render to end.)
        var few = RGBABitmap(width: 640, height: 480)
        for y in 0..<480 { for x in 0..<640 { for k in 0..<4 { few.pixels[(y * 640 + x) * 4 + k] = made.pixels[(y * 5 / 2 * pw + x * 5 / 2) * 4 + k] } } }
        guard let little = opened(few, "sketch-little.png") else { return check(false, "a small made photo to draw") }
        let wanted = 60, done = OSAllocatedUnfairLock(initialState: 0), missed = PencilSketch.unanswered.withLock { $0 }
        for i in 0..<wanted {
            var e = EditState()
            e.exposure = Double(i % 12) * 0.05
            let edits = e
            Task.detached(priority: i % 2 == 0 ? .userInitiated : .utility) {
                if i % 4 == 3 {
                    _ = EditRenderer.shared.presetPreviews(little, edits: edits, size: 150)
                } else {
                    var e = edits
                    e.filter = i % 4 == 1 ? .coloredPencil : .pencil
                    _ = EditRenderer.shared.renderSync(little, edits: e, maxDimension: i % 4 == 0 ? 150 : 620)
                }
                done.withLock { $0 += 1 }
            }
        }
        let start = Date()
        // (Watched from a thread of its own: were they stuck, nothing on Swift's threads would run again. Stuck is none
        // more made in a minute, however long all of them take: beside a large build that has been over a minute.)
        let finished = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            Thread.detachNewThread {
                var made = 0, last = Date()
                while made < wanted {
                    let now = done.withLock { $0 }
                    if now > made { (made, last) = (now, Date()) }
                    if Date().timeIntervalSince(last) > 60 {
                        print("  ✗ \(wanted) drawings wanted at once: stuck with \(made) made, none more in a minute")
                        exit(1)
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                c.resume(returning: true)
            }
        }
        check(finished, String(format: "%d pictures and tiles drawn at once all get done (%.1f s; Vision too late for %d)", wanted, Date().timeIntervalSince(start), PencilSketch.unanswered.withLock { $0 } - missed))
    }

    /// Extend's sample area (`EditState.extendSample`): a made photo grainy on its left half and smooth on its right,
    /// the same color, extended to the right. Copied from the whole photo the new area is smooth (what's beside it);
    /// from a sample on the left half, grainy. Match Photo's fill and the texture step Generate's fill is finished
    /// with are both checked; and the sample turns and flips with the picture.
    private static func extendSampleChecks(out: URL) async {
        var e = EditState()
        e.extendSample = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        e.rotate(clockwise: true)
        let turned = e.extendSample
        e.rotate(clockwise: false)
        e.flip(horizontal: true)
        check(turned.map { abs($0.minX - 0.4) < 1e-9 && abs($0.minY - 0.1) < 1e-9 && abs($0.width - 0.4) < 1e-9 } == true
              && e.extendSample.map { abs($0.minX - 0.6) < 1e-9 && abs($0.minY - 0.2) < 1e-9 } == true,
              "Extend's sample area turns and flips with the picture")
        e = EditState()
        e.crop = CGRect(x: 0, y: 0, width: 1.3, height: 1)
        e.extendSample = CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)
        check(e.extendSourceKey != EditState().extendSourceKey && e.shown.extendSample != nil,
              "a sample area is part of what a generated fill is made of (its cache key) and is kept")
        var inside = e
        inside.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        check(inside.shown.extendSample == nil, "a crop inside the photo keeps no sample area")

        let pw = 1600, ph = 1200, sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var px = [UInt8](repeating: 255, count: pw * ph * 4)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<(pw * ph) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = i % pw < pw / 2 ? Int((seed >> 33) % 61) - 30 : 0
            px[i * 4] = UInt8(90 + v); px[i * 4 + 1] = UInt8(120 + v); px[i * 4 + 2] = UInt8(150 + v)
        }
        let url = out.appendingPathComponent("sample-halves.png")
        guard let made = RGBABitmap(width: pw, height: ph, pixels: px).makeImage(space: sRGB),
              (try? ImageWriter.write(made, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
              let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { return check(false, "a made photo, half grainy") }
        /// How grainy the new area of `image` (the whole canvas) is, well away from the photo's edge.
        func grain(_ image: CGImage) -> Double {
            let w = image.width, h = image.height
            var b = RGBABitmap(width: w, height: h)
            b.draw(image, topLeftRect: CGRect(x: 0, y: 0, width: w, height: h), space: sRGB, quality: .none)
            var sum = 0.0, n = 0.0
            for y in stride(from: h / 8, to: h * 7 / 8, by: 2) {
                for x in (w * 85 / 100)..<(w * 97 / 100) { sum += abs(Double(b.pixels[(y * w + x + 1) * 4 + 1]) - Double(b.pixels[(y * w + x) * 4 + 1])); n += 1 }
            }
            return sum / max(n, 1)
        }
        var whole = e
        whole.extendSample = nil
        guard let plain = try? await ExtendRenderer.makeFill(photo, edits: whole), let sampled = try? await ExtendRenderer.makeFill(photo, edits: e)
        else { return check(false, "Match Photo's fills, with and without a sample area") }
        let (gPlain, gSampled) = (grain(plain.fill), grain(sampled.fill))
        check(gPlain < 3 && gSampled > 10,
              String(format: "Match Photo copies only from the sample area (the new area's grain %.1f from a grainy sample, %.1f from the whole photo)", gSampled, gPlain))

        // The texture step: a fill a quarter of the size, the photo smooth there and the new area its color.
        let fw = 520, fh = 300
        var small = RGBABitmap(width: 400, height: 300)
        small.draw(photo.cgImage, topLeftRect: CGRect(x: 0, y: 0, width: 400, height: 300), space: sRGB, quality: .high)
        var filling = RGBABitmap(width: fw, height: fh)
        for i in 0..<(fw * fh) { filling.pixels[i * 4] = 90; filling.pixels[i * 4 + 1] = 120; filling.pixels[i * 4 + 2] = 150; filling.pixels[i * 4 + 3] = 255 }
        guard let original = small.makeImage(space: sRGB), let inner = original.cropping(to: CGRect(x: 0, y: 0, width: 392, height: 300))
        else { return check(false, "a quarter-size photo") }
        filling.draw(inner, topLeftRect: CGRect(x: 0, y: 0, width: 392, height: 300), space: sRGB, quality: .none)
        guard let fill = filling.makeImage(space: sRGB) else { return check(false, "a quarter-size fill") }
        let anywhere = await ExtendRenderer.textured(fill, original: original, origin: .zero, band: 8, decoded: photo, edits: e,
                                                     canvas: e.crop!, content: nil)
        let fromSample = await ExtendRenderer.textured(fill, original: original, origin: .zero, band: 8, decoded: photo, edits: e,
                                                       canvas: e.crop!, content: nil, sample: e.extendSample)
        let (tAnywhere, tSample) = (grain(anywhere), grain(fromSample))
        check(anywhere.width > fill.width && tAnywhere < 3 && tSample > 10,
              String(format: "Generate's texture comes only from the sample area (the new area's grain %.1f from a grainy sample, %.1f from the whole photo)", tSample, tAnywhere))
    }

    private static func extendHDRChecks(out: URL) async {
        guard let wide = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return check(false, "color spaces") }
        check(HighlightFold.isAvailable, "the kernels that fold an HDR picture are in the app")
        let w = 512, h = 64
        let bandColors: [[Float]] = [[1, 1, 1], [1, 0.25, 0.1], [0.1, 0.35, 1], [1, 0.97, 0.9]]
        var report = ""
        var lost = 0.0, low = 0.0, tint = 0.0, top = 255, over = 0, backward = 0
        for peak in [1.0, 2.0, 3.03, 8.0] {
            var px = [Float](repeating: 1, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = bandColors[y * 4 / h][k] * Float(x) / Float(w - 1) * Float(peak) } } }
            let picture = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: wide)
            let fold = HighlightFold(headroom: peak)
            guard let kept = fold.picture(of: picture, context: ImageDecoder.ciContext) else { check(false, "a folded picture"); continue }
            var folded = [UInt8](repeating: 0, count: w * h * 4)
            ImageDecoder.ciContext.render(CIImage(cgImage: kept), toBitmap: &folded, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: HighlightFold.space)
            var back = [Float](repeating: 0, count: w * h * 4)
            ImageDecoder.ciContext.render(fold.unfolded(CIImage(cgImage: kept)), toBitmap: &back, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: wide)
            var worst = 0.0
            for band in 0..<4 {
                // (CIImage(bitmapData:) has row 0 at the top, as the bitmaps read back do.)
                let row = band * h / 4 + h / 8
                var before = -1.0
                for x in stride(from: 4, to: w, by: 4) {
                    let i = (row * w + x) * 4
                    let was = (0..<3).map { Double(px[i + $0]) }, now = (0..<3).map { Double(back[i + $0]) }
                    let strongest = was.max()!, k = was.firstIndex(of: strongest)!
                    for c in 0..<3 { top = min(top, 255); over = max(over, Int(folded[i + c])) }
                    if strongest > HighlightFold.knee {
                        worst = max(worst, abs(now[k] / strongest - 1))
                        // Its color: each part's share of the strongest, as it was.
                        for c in 0..<3 { tint = max(tint, abs(now[c] / now[k] - was[c] / strongest)) }
                    } else {
                        low = max(low, (0..<3).map { abs(now[$0] - was[$0]) }.max()!)
                    }
                    if now[k] < before - 1e-4 { backward += 1 }
                    before = now[k]
                }
            }
            lost = max(lost, worst)
            let last = (h / 8 * w + w - 1) * 4
            report += String(format: " to %.2f: %.1f%% (white ends at %d of 255, back at %.2f)", peak, worst * 100, Int(folded[last]), back[last])
            if abs(Double(back[last]) / peak - 1) > 0.04 || (peak > 1.5 && folded[last] < 250) { top = 0 }
        }
        check(lost < 0.04 && low < 0.012 && tint < 0.02 && top > 0 && backward == 0,
              String(format: "an HDR picture folded into eight bits comes back as it was: what's above the knee within %.1f%% of itself, what's under it within %.4f, a color's parts within %.3f of their share, nothing out of order (%d)%@",
                     lost * 100, low, tint, backward, report))

        // 2. A photo as the app reads one (an ordinary picture with a gain map, decoded as HDR), folded as Extend is
        //    handed it. (Core Image tone-maps such a photo by itself on the way into an ordinary color space: the
        //    fold has to be of its light, not of that.)
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { return }
        func floats(_ image: CIImage) -> [Float] {
            var p = [Float](repeating: 0, count: w * h * 4)
            ImageDecoder.ciContext.render(image, toBitmap: &p, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: wide)
            return p
        }
        var photos = 0, photoOff = 0.0, photoLow = 0.0, photoReport = ""
        for peak in [2.0, 3.4] {
            var px = [Float](repeating: 1, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = bandColors[y * 4 / h][k] * Float(x) / Float(w - 1) * Float(peak) } } }
            let hdrImage = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: wide)
            let sdr = hdrImage.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let url = out.appendingPathComponent("fold-\(peak).heic")
            guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: sdr, to: url, format: .RGBA8, colorSpace: p3, options: [.hdrImage: hdrImage])) != nil,
                  let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true), photo.isHDR, photo.cgImage.width == w,
                  let fold = HighlightFold(photo), fold.headroom > 1.2 else { continue }
            guard let folded = EditRenderer.shared.renderSync(photo, edits: EditState(), maxDimension: nil, stage: .geometry, fold: fold)?.image else { check(false, "a photo folded"); continue }
            photos += 1
            let was = floats(CIImage(cgImage: photo.cgImage)), now = floats(fold.unfolded(CIImage(cgImage: folded)))
            var worst = 0.0
            for band in 0..<4 {
                for x in stride(from: 8, to: w - 4, by: 8) {
                    let i = ((band * h / 4 + h / 8) * w + x) * 4
                    let a = (0..<3).map { Double(was[i + $0]) }, b = (0..<3).map { Double(now[i + $0]) }
                    let strongest = a.max()!, k = a.firstIndex(of: strongest)!
                    if strongest > HighlightFold.knee { worst = max(worst, abs(b[k] / strongest - 1)) } else { photoLow = max(photoLow, (0..<3).map { abs(b[$0] - a[$0]) }.max()!) }
                }
            }
            photoOff = max(photoOff, worst)
            photoReport += String(format: " headroom %.2f: %.1f%% (%d bits, %@)", fold.headroom, worst * 100, folded.bitsPerComponent, (folded.colorSpace?.name as String?) ?? "no name")
        }
        check(photos == 2 && photoOff < 0.05 && photoLow < 0.015,
              String(format: "an HDR photo folded for Extend is the photo's own light under the fold, not a tone-mapped one: unfolded, what's above the knee is within %.1f%% of the photo, what's under it within %.4f (%d photos)%@",
                     photoOff * 100, photoLow, photos, photoReport))

        // 3. Extend itself, on a photo with a known answer: every row alike, bright and tinted along it, so what
        //    belongs above it is the same row again. Filled by matching (no model needed), kept and drawn as the
        //    app does. Made in the photo's own space at eight bits, as it was until December 2026, a color's
        //    parts each landed on the nearest of 43 steps between gray and white, a different one from the next.
        let pw = 512, ph = 384
        var px = [Float](repeating: 1, count: pw * ph * 4)
        for x in 0..<pw {
            let t = Float(x) / Float(pw - 1)
            let strongest = 0.3 + 2.9 * t
            let color: [Float] = [1 - 0.2 * t, 0.95 - 0.05 * t, 0.86 + 0.14 * t]
            for y in 0..<ph { for k in 0..<3 { px[(y * pw + x) * 4 + k] = color[k] / color.max()! * strongest } }
        }
        let scene = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: pw * 16, size: CGSize(width: pw, height: ph), format: .RGBAf, colorSpace: wide)
        let clamp: [String: Any] = ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)]
        struct Extended { var photo: DecodedImage; var edits: EditState; var fill: ExtendRenderer.Fill; var lightOff = 0.0, shareOff = 0.0, shareMean = 0.0 }
        /// How far the new part of an extended picture is from the rows under it: its strongest color's light, and
        /// the others' shares of it (at worst, and on average).
        func newPart(_ photo: DecodedImage, _ e: EditState) -> (light: Double, share: Double, mean: Double)? {
            guard let full = EditRenderer.shared.renderSync(photo, edits: e, maxDimension: nil)?.image, full.width == pw, full.height > ph + 80 else { return nil }
            let fh = full.height, strip = fh - ph
            var all = [Float](repeating: 0, count: pw * fh * 4)
            ImageDecoder.ciContext.render(CIImage(cgImage: full), toBitmap: &all, rowBytes: pw * 16, bounds: CGRect(x: 0, y: 0, width: pw, height: fh), format: .RGBAf, colorSpace: wide)
            func column(_ x: Int, rows: Range<Int>) -> [Double] {
                var sum = [0.0, 0.0, 0.0]
                for y in rows { for k in 0..<3 { sum[k] += Double(all[(y * pw + x) * 4 + k]) } }
                return sum.map { $0 / Double(rows.count) }
            }
            var light = 0.0, share = 0.0, mean = 0.0, n = 0.0
            for x in stride(from: 24, to: pw - 24, by: 4) {
                let new = column(x, rows: (strip / 8)..<(strip * 5 / 8)), own = column(x, rows: (strip + 8)..<(strip + 40))
                let k = own.firstIndex(of: own.max()!)!
                light = max(light, abs(new[k] / own[k] - 1))
                let off = (0..<3).map { abs(new[$0] / new[k] - own[$0] / own[k]) }.max()!
                share = max(share, off); mean += off; n += 1
            }
            return (light, share, mean / max(n, 1))
        }
        /// The picture at `url` extended upward by a quarter, and how far the new part is from the rows under it.
        func extended(_ url: URL) async -> Extended? {
            // (Says which step failed: under Rosetta in a VM one did, and the check's name alone didn't say which.)
            func none(_ why: String) -> Extended? { print("    \(url.lastPathComponent): \(why)"); return nil }
            guard let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { return none("wasn't read") }
            guard photo.cgImage.width == pw else { return none("read \(photo.cgImage.width) wide") }
            var e = EditState()
            e.crop = CGRect(x: 0, y: -0.25, width: 1, height: 1.25)
            e.extendSeed = 3
            let made: ExtendRenderer.Fill
            do { made = try await ExtendRenderer.makeFill(photo, edits: e) } catch { return none("no fill: \(error)") }
            guard let path = try? ExtendFillStore.save(made.fill, folded: made.headroom != nil) else { return none("the fill wasn't saved") }
            e.extendFill = made.extendFill(path)
            guard let off = newPart(photo, e) else { return none("wasn't rendered whole") }
            var result = Extended(photo: photo, edits: e, fill: made)
            (result.lightOff, result.shareOff, result.shareMean) = off
            return result
        }
        // The same colors a third as bright, all under white, as an ordinary picture: what this Mac's eight bits
        // and its HEIC do to a fill by themselves (macOS 15's leave a share six times as far off as macOS 27's).
        let hdrURL = out.appendingPathComponent("fold-rows.heic"), plainURL = out.appendingPathComponent("fold-rows-plain.heic")
        let dim = scene.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.3, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.3, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0.3, w: 0)])
        guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: scene.applyingFilter("CIColorClamp", parameters: clamp), to: hdrURL, format: .RGBA8, colorSpace: p3, options: [.hdrImage: scene])) != nil,
              (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: dim, to: plainURL, format: .RGBA8, colorSpace: p3, options: [:])) != nil,
              let hdr = await extended(hdrURL), let plain = await extended(plainURL) else { return check(false, "an HDR photo extended, and an ordinary one") }
        guard hdr.photo.isHDR, !plain.photo.isHDR else {
            // macOS 15's decoder, run as Intel code under Rosetta, reads this one made photo as an ordinary picture
            // (10 bits, sRGB, headroom 1). The file is right: arm64 code on the same system reads headroom 3.18
            // from it, and the 45 other HDR pictures a run makes read alike both ways. With no HDR photo there's
            // nothing to extend here, which isn't the app's doing.
            var translated: Int32 = 0, size = MemoryLayout<Int32>.size
            if !hdr.photo.isHDR, !plain.photo.isHDR, sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 {
                print("  • under Rosetta the system reads the made HDR photo as an ordinary one; skipping Extend on it")
                return
            }
            return check(false, "an HDR photo extended, and an ordinary one (read as \(hdr.photo.isHDR ? "HDR" : "ordinary") and \(plain.photo.isHDR ? "HDR" : "ordinary"))")
        }
        let (photo, e, made) = (hdr.photo, hdr.edits, hdr.fill)
        // (Made the old way on macOS 27, a share was 0.0125 off on average and 0.073 at worst, where an ordinary picture's is 0.001.)
        check(made.headroom != nil && made.fill.bitsPerComponent == 8 && made.fill.colorSpace?.name == HighlightFold.space.name && plain.fill.headroom == nil
              && hdr.lightOff < 0.10 && hdr.shareOff < 0.03 && hdr.shareMean < 2 * plain.shareMean + 0.003,
              String(format: "Extend on an HDR photo whose rows are all alike makes more of the same row: as bright (within %.1f%%, up to 3.2 times white), and the same color, about as an ordinary picture's fill keeps it (a part's share within %.4f at worst and %.4f on average; the same colors under white, as an ordinary picture: %.4f and %.4f); the fill is kept folded, in %@ (headroom %@)",
                     hdr.lightOff * 100, hdr.shareOff, hdr.shareMean, plain.shareOff, plain.shareMean, (made.fill.colorSpace?.name as String?) ?? "a space with no name", made.headroom.map { String(format: "%.2f", $0) } ?? "none"))

        // 3b. An HDR photo opened in standard range (HDR turned off in Settings, or as Stitch and Combine take a
        //    picture) with a fill made of it as HDR: the fill is drawn folded, as it was made. This photo's
        //    standard-range picture has its highlights rolled off, as a phone's has (the photo above has them cut
        //    off at white, and so can't tell): unfolded, the fill went up to 3.2 times white beside a picture that
        //    ends at white and came out plain white, a third brighter than the rows under it.
        let rolledURL = out.appendingPathComponent("fold-rows-rolled.heic")
        let rolled = HighlightFold(headroom: 3.2).folded(scene).applyingFilter("CIColorClamp", parameters: clamp)
        if (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: rolled, to: rolledURL, format: .RGBA8, colorSpace: p3, options: [.hdrImage: scene])) != nil,
           let asHDR = await extended(rolledURL), asHDR.photo.isHDR, asHDR.fill.headroom != nil,
           let flat = try? ImageDecoder.decode(url: rolledURL, page: 0, allowHDR: false), !flat.isHDR, let off = newPart(flat, asHDR.edits) {
            check(off.light < 0.08 && off.share < 0.05,
                  String(format: "an HDR photo's fill under the photo opened in standard range is as bright as the photo there (within %.1f%% of the rows under it, where it was cut off to white; a part's share within %.3f)",
                         off.light * 100, off.share))
        } else {
            check(false, "an HDR photo with rolled-off highlights, extended and opened in standard range")
        }

        // 4. What the crop tool shows meanwhile: the generated canvas with the picture's adjustments (here the
        //    photo folded stands in for it), and the quick fill made of what the tool shows. Both come back as HDR
        //    pictures as bright as the photo.
        guard let fold = HighlightFold(photo), let shown = EditRenderer.shared.renderSync(photo, edits: EditState(), maxDimension: nil, stage: .beforeCrop)?.image,
              let folded = EditRenderer.shared.renderSync(photo, edits: EditState(), maxDimension: nil, stage: .geometry, fold: fold)?.image else { return check(false, "an HDR photo as the crop tool has it") }
        /// How bright the picture is along the row `down` of the way down it (a share of its height), at the same
        /// places across whatever its size.
        func light(_ image: CGImage?, down: Double) -> [Double]? {
            guard let image, image.width >= 64, image.height >= 64 else { return nil }
            let iw = image.width, ih = image.height, row = min(ih - 1, Int(down * Double(ih)))
            var p = [Float](repeating: 0, count: iw * ih * 4)
            ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &p, rowBytes: iw * 16, bounds: CGRect(x: 0, y: 0, width: iw, height: ih), format: .RGBAf, colorSpace: wide)
            return stride(from: 0.06, to: 0.95, by: 0.02).map { f in (0..<3).map { Double(p[(row * iw + Int(f * Double(iw))) * 4 + $0]) }.max()! }
        }
        func apart(_ a: [Double]?, _ b: [Double]?) -> Double { a.flatMap { a in b.map { b in zip(a, b).map { abs($0 / max($1, 1e-3) - 1) }.max() ?? 9 } } ?? 9 }
        let own = light(shown, down: 0.5)
        let preview = EditRenderer.shared.adjusted(folded, like: photo, edits: EditState(), scale: 1, fold: fold)
        let quick = try? await ExtendRenderer.previewFill(base: shown, crop: e.crop!, seed: 3, fold: fold).image
        // (The photo twice the size, as the tool has a large one: the quick fill is then made of it made smaller.)
        let large = CIImage(cgImage: shown).clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 2.0, kCIInputAspectRatioKey: 1])
        let shownLarge = EditRenderer.shared.createCGImage(large.cropped(to: CGRect(x: 0, y: 0, width: pw * 2, height: ph * 2)), like: photo)
        let quickLarge = shownLarge == nil ? nil : try? await ExtendRenderer.previewFill(base: shownLarge!, crop: e.crop!, seed: 3, fold: fold).image
        let previewOff = apart(light(preview, down: 0.5), own)
        // (The canvas is the photo and a quarter of its height above it: the photo's middle is 0.6 of the way down, the new part's 0.1.)
        let quickOwn = apart(light(quick, down: 0.6), own), quickNew = apart(light(quick, down: 0.1), own)
        let largeOwn = apart(light(quickLarge, down: 0.6), own), largeNew = apart(light(quickLarge, down: 0.1), own)
        check(previewOff < 0.05 && quickOwn < 0.05 && quickNew < 0.12 && largeOwn < 0.06 && largeNew < 0.12 && (quickLarge?.width ?? 0) < pw * 2
              && (preview?.bitsPerComponent ?? 0) > 8 && (quick?.bitsPerComponent ?? 0) > 8 && (quickLarge?.bitsPerComponent ?? 0) > 8,
              String(format: "the crop tool's previews of an HDR photo's fill are HDR pictures as bright as the photo: the generated canvas within %.1f%%, the quick fill within %.1f%% where the photo is and %.1f%% above it, and of the photo twice the size (made %d wide) within %.1f%% and %.1f%% (%d, %d and %d bits)",
                     previewOff * 100, quickOwn * 100, quickNew * 100, quickLarge?.width ?? 0, largeOwn * 100, largeNew * 100, preview?.bitsPerComponent ?? 0, quick?.bitsPerComponent ?? 0, quickLarge?.bitsPerComponent ?? 0))
    }

    /// A lab, not a check (`AOK_SELFTEST_ONLY=hdr AOK_HDR_LAB=1`): what saving does to an HDR picture's light.
    /// Gray ramps up to several times white, written as a phone writes them (a gain map), read as the viewer
    /// reads them, with light changes, saved as HEIC and JPEG and read again: at points along the ramp, the
    /// light the picture has as edited beside what the saved file gives back. `AOK_HDR_PHOTO=<photo>` does the
    /// same for a real photo, by how bright each pixel is as edited.
    private static func hdrSaveLab(out: URL) async {
        guard let wide = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3), let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return }
        var looks: [(String, (inout EditState) -> Void)] = [
            ("as it is", { _ in }),
            ("Auto", { $0.autoEnhance = true }),
            ("Exposure +0.3, Highlights -30", { $0.exposure = 0.3; $0.highlights = -0.3 }),
            ("Exposure +1", { $0.exposure = 1 }),
            ("Exposure -1", { $0.exposure = -1 }),
            ("Highlights -30", { $0.highlights = -0.3 }),
            ("Highlights -100", { $0.highlights = -1 }),
            ("Highlights +50", { $0.highlights = 0.5 }),
            ("Brightness +50", { $0.brightness = 0.5 }),
            ("Brightness -50", { $0.brightness = -0.5 }),
            ("Contrast +50", { $0.contrast = 0.5 }),
            ("Contrast -50", { $0.contrast = -0.5 }),
            ("Shadows +50", { $0.shadows = 0.5 }),
            ("Shadows -50", { $0.shadows = -0.5 }),
            ("Saturation +50", { $0.saturation = 0.5 }),
            ("Vibrance +50", { $0.vibrance = 0.5 }),
            ("Warmer", { $0.temperature = 0.5 }),
            ("Tint +50", { $0.tint = 0.5 }),
            ("Sharpness 100", { $0.sharpness = 1 }),
            ("Noise Reduction 100", { $0.noiseReduction = 1 }),
            ("Vignette 50", { $0.vignette = 0.5 }),
            ("Oranges' brightness +50", { $0[mix: .orange, .brightness] = 0.5 }),
        ]
        for preset in FilterPreset.allCases where preset != .none { looks.append(("filter \(preset)", { $0.filter = preset })) }
        if let only = ProcessInfo.processInfo.environment["AOK_HDR_LOOKS"] { looks = looks.filter { only.split(separator: ",").contains(Substring($0.0)) } }
        func floats(_ image: CGImage, scale: CGFloat = 1) -> (px: [Float], w: Int, h: Int) {
            let ci = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let w = max(1, Int(ci.extent.width)), h = max(1, Int(ci.extent.height))
            var p = [Float](repeating: 0, count: w * h * 4)
            ImageDecoder.ciContext.render(ci, toBitmap: &p, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: linear)
            return (p, w, h)
        }
        func saved(_ image: CGImage, _ format: ExportFormat, _ name: String) -> DecodedImage? {
            let url = out.appendingPathComponent(name + "." + (format == .heic ? "heic" : "jpg"))
            try? FileManager.default.removeItem(at: url)
            guard (try? ImageWriter.write(image, to: url, format: format, quality: 0.92, sourceProperties: [:], metadata: .removeAll)) != nil else { return nil }
            return try? ImageDecoder.decode(url: url, page: 0, allowHDR: true)
        }
        func kind(_ image: CGImage) -> String {
            String(format: "%d-bit %@, headroom %.2f", image.bitsPerComponent, (image.colorSpace?.name as String?) ?? "unnamed space", image.contentHeadroom)
        }
        if let path = ProcessInfo.processInfo.environment["AOK_HDR_PHOTO"] {
            guard let photo = try? ImageDecoder.decode(url: URL(fileURLWithPath: path), page: 0, allowHDR: true) else { return print("  (lab: couldn't read the photo)") }
            print("  lab: the photo as read: \(photo.cgImage.width)×\(photo.cgImage.height), \(kind(photo.cgImage))")
            let edges: [Double] = [0, 0.02, 0.05, 0.1, 0.2, 0.35, 0.5, 0.7, 0.9, 1.0, 1.25, 1.6, 2, 2.5, 3.2, 4, 5, 6.5, 8, 11, 16, 1000]
            let s = min(1, 1500 / CGFloat(max(photo.cgImage.width, photo.cgImage.height)))
            for (name, change) in looks {
                var e = EditState(); change(&e)
                guard let shown = EditRenderer.shared.renderSync(photo, edits: e, maxDimension: nil)?.image else { continue }
                let a = floats(shown, scale: s)
                var lums = (0..<(a.w * a.h)).map { 0.2126 * Double(a.px[$0 * 4]) + 0.7152 * Double(a.px[$0 * 4 + 1]) + 0.0722 * Double(a.px[$0 * 4 + 2]) }
                lums.sort()
                let over = Double(lums.count - (lums.firstIndex { $0 > 1.02 } ?? lums.count)) / Double(max(lums.count, 1)) * 100
                print(String(format: "  lab: %@: as edited %@; brighter than white %.1f%% of it; its brightest (the 99.9th hundredth) %.2f×, the very brightest %.2f×", name, kind(shown), over, lums[min(lums.count - 1, lums.count * 999 / 1000)], lums.last ?? 0))
                if ProcessInfo.processInfo.environment["AOK_HDR_SAVE"] == nil { continue }
                for format in [ExportFormat.heic, .jpeg] {
                    guard let copy = saved(shown, format, "photo-lab") else { print("    \(format): not saved"); continue }
                    let b = floats(copy.cgImage, scale: s)
                    guard a.w == b.w, a.h == b.h else { print("    \(format): another size"); continue }
                    var n = [Double](repeating: 0, count: edges.count - 1), sa = n, sb = n, sdr = 0.0
                    for i in 0..<(a.w * a.h) {
                        func y(_ p: [Float]) -> Double { 0.2126 * Double(p[i * 4]) + 0.7152 * Double(p[i * 4 + 1]) + 0.0722 * Double(p[i * 4 + 2]) }
                        let ya = y(a.px), yb = y(b.px)
                        guard let bin = edges.indices.dropLast().last(where: { ya >= edges[$0] }) else { continue }
                        n[bin] += 1; sa[bin] += ya; sb[bin] += yb
                        sdr += abs(pow(max(0, min(ya, 1)), 1 / 2.2) - pow(max(0, min(yb, 1)), 1 / 2.2)) * 255
                    }
                    let total = n.reduce(0, +)
                    let rows = n.indices.filter { n[$0] > 0 }.map { String(format: "%.2f→%.2f (%.1f%%)", sa[$0] / n[$0], sb[$0] / n[$0], n[$0] / total * 100) }
                    print(String(format: "    %@ as read %@; on an SDR screen %.2f of 255 apart on average; by brightness as edited → as saved (share): ", "\(format)", kind(copy.cgImage), sdr / max(total, 1)) + rows.joined(separator: ", "))
                }
            }
            return
        }
        let w = 512, h = 64
        for peak in [2.0, 3.4, 6.0] {
            var px = [Float](repeating: 1, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { for k in 0..<3 { px[(y * w + x) * 4 + k] = Float(x) / Float(w - 1) * Float(peak) } } }
            let hdrImage = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: wide)
            let sdr = hdrImage.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let url = out.appendingPathComponent("ramp-\(peak).heic")
            guard (try? ImageDecoder.ciContext.writeHEIFRepresentation(of: sdr, to: url, format: .RGBA8, colorSpace: p3, options: [.hdrImage: hdrImage])) != nil,
                  let photo = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { print("  (lab: no ramp to \(peak))"); continue }
            print("  lab: a ramp to \(peak)× white, as read: \(kind(photo.cgImage))\(photo.isHDR ? "" : " (not HDR)")")
            // Where along the ramp to look: these many times white in the file.
            let marks = [0.1, 0.25, 0.5, 0.75, 0.9, 1.0, 1.2, 1.5, 2.0, 2.5, 3.0, 3.4, 4.0, 5.0, 6.0].filter { $0 <= peak }
            func along(_ image: CGImage) -> [Double] {
                let f = floats(image)
                return marks.map { Double(f.px[((h / 2) * w + Int(($0 / peak * Double(w - 1)).rounded())) * 4]) }
            }
            func row(_ v: [Double]) -> String { v.map { String(format: "%5.2f", $0) }.joined(separator: " ") }
            print("    in the file:      " + row(marks))
            for (name, change) in looks {
                var e = EditState(); change(&e)
                guard let shown = EditRenderer.shared.renderSync(photo, edits: e, maxDimension: nil)?.image else { continue }
                print("    \(name): as edited (\(kind(shown)))")
                print("      as edited:      " + row(along(shown)))
                if ProcessInfo.processInfo.environment["AOK_HDR_SAVE"] == nil { continue }
                for format in [ExportFormat.heic, .jpeg] {
                    guard let copy = saved(shown, format, "ramp-lab") else { print("      \(format): not saved"); continue }
                    print("      saved as \(format == .heic ? "HEIC" : "JPEG"): " + row(along(copy.cgImage)) + "   (\(kind(copy.cgImage)))")
                }
            }
        }
    }

    /// A lab, not a check (`AOK_SELFTEST_ONLY=hdr AOK_DETAIL_LAB=<a picture>`): what Sharpness and Noise Reduction
    /// change. The picture with each at several settings beside the picture without, as it's seen fitted to a
    /// window (1600 pixels) and at 100% (its middle): how far apart on average and at the 95th hundredth, of
    /// 255, and how much stronger its edges are (the mean step between neighbors). Then the same picture with
    /// noise added (known, so what's left of it can be counted). `AOK_DETAIL_OUT=<folder>` keeps crops to look at.
    private static func detailLab(_ source: URL, out: URL) async {
        guard let photo = try? ImageDecoder.decode(url: source, page: 0, allowHDR: true) else { return print("  (lab: couldn't read the picture)") }
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let keep = ProcessInfo.processInfo.environment["AOK_DETAIL_OUT"].map { URL(fileURLWithPath: $0) }
        if let keep { try? FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true) }
        /// Gray levels (0...255, as seen: sRGB) of a part of a picture, `side` pixels at most.
        func seen(_ image: CGImage, fit: Bool, side: Int = 1600) -> (g: [Float], w: Int, h: Int) {
            var ci = CIImage(cgImage: image)
            if fit {
                let s = min(1, CGFloat(side) / max(ci.extent.width, ci.extent.height))
                if s < 1 { ci = ci.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1]) }
            } else {
                let w = min(CGFloat(side), ci.extent.width), h = min(CGFloat(side) * 0.75, ci.extent.height)
                ci = ci.cropped(to: CGRect(x: ((ci.extent.width - w) / 2).rounded(), y: ((ci.extent.height - h) / 2).rounded(), width: w, height: h))
            }
            let r = ci.extent.integral, w = Int(r.width), h = Int(r.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            ImageDecoder.ciContext.render(ci, toBitmap: &px, rowBytes: w * 4, bounds: r, format: .RGBA8, colorSpace: sRGB)
            return ((0..<(w * h)).map { 0.2126 * Float(px[$0 * 4]) + 0.7152 * Float(px[$0 * 4 + 1]) + 0.0722 * Float(px[$0 * 4 + 2]) }, w, h)
        }
        func edges(_ a: (g: [Float], w: Int, h: Int)) -> Double {
            var sum = 0.0
            for y in 0..<(a.h - 1) { for x in 0..<(a.w - 1) { let i = y * a.w + x; sum += Double(abs(a.g[i + 1] - a.g[i]) + abs(a.g[i + a.w] - a.g[i])) } }
            return sum / Double(max(1, (a.w - 1) * (a.h - 1)))
        }
        func apart(_ a: (g: [Float], w: Int, h: Int), _ b: (g: [Float], w: Int, h: Int)) -> String {
            guard a.w == b.w, a.h == b.h else { return "another size" }
            var d = zip(a.g, b.g).map { abs($0 - $1) }
            let mean = d.reduce(0, +) / Float(max(d.count, 1))
            d.sort()
            return String(format: "%.2f on average, %.1f at the 95th hundredth, edges ×%.2f", mean, d[d.count * 95 / 100], edges(b) / max(edges(a), 1e-9))
        }
        func rms(_ a: (g: [Float], w: Int, h: Int), _ b: (g: [Float], w: Int, h: Int)) -> Double {
            guard a.w == b.w, a.h == b.h else { return -1 }
            return (zip(a.g, b.g).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) } / Double(max(a.g.count, 1))).squareRoot()
        }
        func rendered(_ d: DecodedImage, proxy: Bool = false, _ change: (inout EditState) -> Void) -> CGImage? {
            var e = EditState(); change(&e)
            return e.isIdentity ? d.cgImage : EditRenderer.shared.renderSync(d, edits: e, maxDimension: proxy ? ViewerModel.proxyDimension : nil)?.image
        }
        func crop(_ image: CGImage?, _ name: String) {
            guard let keep, let image else { return }
            let w = min(900, image.width), h = min(600, image.height)
            guard let part = image.cropping(to: CGRect(x: (image.width - w) / 2, y: (image.height - h) / 2, width: w, height: h)) else { return }
            try? ImageWriter.writeAsIs(part, to: keep.appendingPathComponent(name + ".png"), format: .png, quality: 1)
        }
        print("  lab: \(photo.cgImage.width)×\(photo.cgImage.height)\(photo.isHDR ? " HDR" : "")")
        guard let plain = rendered(photo, { _ in }) else { return }
        crop(plain, "plain")
        let plainFit = seen(plain, fit: true), plainFull = seen(plain, fit: false)
        let plainProxy = rendered(photo, proxy: true) { $0.exposure = 0.006 }.map { seen($0, fit: true) }
        for (name, change) in [("Sharpness 25", { $0.sharpness = 0.25 }), ("Sharpness 50", { $0.sharpness = 0.5 }), ("Sharpness 100", { $0.sharpness = 1 }),
                               ("Noise Reduction 25", { $0.noiseReduction = 0.25 }), ("Noise Reduction 50", { $0.noiseReduction = 0.5 }), ("Noise Reduction 100", { $0.noiseReduction = 1 })] as [(String, (inout EditState) -> Void)] {
            guard let with = rendered(photo, change) else { continue }
            crop(with, name.replacingOccurrences(of: " ", with: "-"))
            var line = "  lab: \(name): fitted to a window \(apart(plainFit, seen(with, fit: true))); at 100% \(apart(plainFull, seen(with, fit: false)))"
            // (The preview while a slider is dragged: the picture made small first. An edit that can't be seen stands in for none.)
            if let plainProxy, let small = rendered(photo, proxy: true, { $0.exposure = 0.006; change(&$0) }) { line += "; while dragging \(apart(plainProxy, seen(small, fit: true)))" }
            print(line)
        }
        // Noise that's known: the picture at half size (clean), with noise added to each channel of each pixel.
        let half = CIImage(cgImage: plain).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.5, kCIInputAspectRatioKey: 1])
        let r = half.extent.integral, w = Int(r.width), h = Int(r.height)
        var clean = [UInt8](repeating: 0, count: w * h * 4)
        ImageDecoder.ciContext.render(half, toBitmap: &clean, rowBytes: w * 4, bounds: r, format: .RGBA8, colorSpace: sRGB)
        func picture(_ px: [UInt8]) -> CGImage? {
            px.withUnsafeBytes { CGDataProvider(data: Data($0) as CFData) }.flatMap {
                CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: sRGB,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
        }
        guard let cleanImage = picture(clean) else { return }
        let cleanFit = seen(cleanImage, fit: true), cleanFull = seen(cleanImage, fit: false)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func gauss() -> Float {
            func u() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(seed >> 40) / Float(1 << 24) }
            return (-2 * log(max(u(), 1e-7))).squareRoot() * cos(2 * .pi * u())
        }
        for sigma in [6.0, 14.0] as [Float] {
            var noisy = clean
            for i in 0..<(w * h) { for k in 0..<3 { noisy[i * 4 + k] = UInt8(max(0, min(255, (Float(clean[i * 4 + k]) + sigma * gauss()).rounded()))) } }
            let url = out.appendingPathComponent("noisy-\(Int(sigma)).png")
            guard let image = picture(noisy), (try? ImageWriter.writeAsIs(image, to: url, format: .png, quality: 1)) != nil,
                  let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) else { continue }
            crop(d.cgImage, "noisy-\(Int(sigma))")
            var line = String(format: "  lab: noise of %.0f added (%d×%d): off the clean picture by %.2f fitted, %.2f at 100%%", sigma, w, h, rms(cleanFit, seen(d.cgImage, fit: true)), rms(cleanFull, seen(d.cgImage, fit: false)))
            for amount in [0.25, 0.5, 1.0] {
                guard let with = rendered(d, { $0.noiseReduction = amount }) else { continue }
                crop(with, "noisy-\(Int(sigma))-nr-\(Int(amount * 100))")
                line += String(format: "; Noise Reduction %.0f: %.2f fitted, %.2f at 100%%", amount * 100, rms(cleanFit, seen(with, fit: true)), rms(cleanFull, seen(with, fit: false)))
            }
            print(line)
        }
    }

    /// Remove Shadows: a shadow over a textured picture (made here, so what's under it is known) is found from a
    /// click and lifted to what's under it, with no line where its edge was and nothing changed outside it; a
    /// shallow one over a busier picture is lifted when painted over, roughly; a click where there's no shadow, or
    /// on a busy picture's dark parts, finds none; a lamp in the shade is left alone; a patch painted in the middle
    /// of a shadow needs what an earlier lift learned; Strength eases it; Done saves a stacked copy.
    /// (`AOK_SELFTEST_ONLY=shadow` runs just these.)
    private static func shadowChecks(out: URL) async {
        let w = 800, h = 600
        func hash(_ a: Int, _ b: Int) -> Double {
            var x = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663) &* 0x9E3779B97F4A7C15
            x ^= x >> 29; x &*= 0xBF58476D1CE4E5B9; x ^= x >> 32
            return Double(x % 10_000) / 10_000
        }
        func srgb(_ l: Double) -> UInt8 { UInt8(max(0, min(255, ((l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055) * 255).rounded()))) }
        // Paving: stones of uneven brightness with dark joints; a red band across it, and a white mark (things of
        // other colors the shadow falls on too). `busy`: patches of many colors and brightnesses instead.
        func scene(busy: Bool) -> [Double] {
            var px = [Double](repeating: 0, count: w * h * 3)
            for y in 0..<h {
                for x in 0..<w {
                    var c: (Double, Double, Double)
                    if busy {
                        let k = hash(x / 23, y / 19), k2 = hash(x / 23 + 7, y / 19 + 3), k3 = hash(x / 23 + 31, y / 19 + 11)
                        c = (0.04 + 0.7 * k, 0.04 + 0.6 * k2, 0.03 + 0.5 * k3)
                        let fine = 0.8 + 0.4 * hash(x / 3, y / 3)
                        c = (c.0 * fine, c.1 * fine, c.2 * fine)
                    } else {
                        let stone = 0.78 + 0.44 * hash(x / 11, y / 9)
                        let joint = (x % 11 == 0 || y % 9 == 0) ? 0.45 : 1.0
                        let grain = 0.93 + 0.14 * hash(x, y)
                        c = (0.30 * stone * joint * grain, 0.22 * stone * joint * grain, 0.16 * stone * joint * grain)
                        if abs((x - 2 * y) - 120) < 26 { c = (0.55 * grain, 0.06 * grain, 0.05 * grain) }
                        if (500..<560).contains(x) && (430..<446).contains(y) { c = (0.8 * grain, 0.8 * grain, 0.78 * grain) }
                    }
                    px[(y * w + x) * 3] = c.0; px[(y * w + x) * 3 + 1] = c.1; px[(y * w + x) * 3 + 2] = c.2
                }
            }
            return px
        }
        // How much of the sun's light each pixel loses, 0...1: below a slanted line, or within a blob; soft-edged.
        func shade(blob: Bool) -> [Double] {
            (0..<(w * h)).map { i in
                let x = Double(i % w), y = Double(i / w)
                let dist = blob ? (1 - (pow((x - 330) / 190, 2) + pow((y - 350) / 140, 2)).squareRoot()) * 150
                                : ((y - 300) - 0.45 * (x - 400)) / (1 + 0.45 * 0.45).squareRoot()
                let t = max(0, min(1, dist / 6 + 0.5))
                return t * t * (3 - 2 * t)
            }
        }
        func picture(_ name: String, _ linear: [Double]) -> DecodedImage? {
            var bytes = [UInt8](repeating: 255, count: w * h * 4)
            for i in 0..<(w * h) { for c in 0..<3 { bytes[i * 4 + c] = srgb(linear[i * 3 + c]) } }
            let url = out.appendingPathComponent(name)
            guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = ctx.makeImage(),
                  (try? ImageWriter.write(image, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil
            else { return nil }
            return try? ImageDecoder.decode(url: url, page: 0, allowHDR: false)
        }
        func shaded(_ linear: [Double], _ m: [Double], gain: (Double, Double, Double)) -> [Double] {
            var o = linear
            for i in 0..<(w * h) {
                o[i * 3] *= 1 - m[i] * (1 - 1 / gain.0); o[i * 3 + 1] *= 1 - m[i] * (1 - 1 / gain.1); o[i * 3 + 2] *= 1 - m[i] * (1 - 1 / gain.2)
            }
            return o
        }
        func rgba(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        func rendered(_ d: DecodedImage, _ removals: [Removal]) -> [UInt8]? {
            var e = EditState()
            e.removals = removals.isEmpty ? nil : removals
            return EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image.width == w ? rgba(EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)!.image) : nil
        }
        // Mean difference from the picture without its shadow (sRGB levels): in the shadow, along its edge, and outside.
        func errors(_ got: [UInt8], _ want: [UInt8], _ m: [Double]) -> (inside: Double, edge: Double, outside: Double) {
            var sums = (0.0, 0.0, 0.0), counts = (0.0, 0.0, 0.0)
            for i in 0..<(w * h) {
                let e = (0..<3).reduce(0.0) { $0 + abs(Double(got[i * 4 + $1]) - Double(want[i * 4 + $1])) } / 3
                if m[i] > 0.02 && m[i] < 0.98 { sums.1 += e; counts.1 += 1 }
                else if m[i] >= 0.98 { sums.0 += e; counts.0 += 1 }
                else { sums.2 += e; counts.2 += 1 }
            }
            return (sums.0 / max(counts.0, 1), sums.1 / max(counts.1, 1), sums.2 / max(counts.2, 1))
        }
        func text(_ e: (inside: Double, edge: Double, outside: Double)) -> String {
            String(format: "%.1f in it, %.1f along its edge, %.2f outside", e.inside, e.edge, e.outside)
        }

        // 1. A deep shadow across paving, clicked.
        let paving = scene(busy: false), half = shade(blob: false)
        guard let plain = picture("shadow-paving.png", paving),
              let dark = picture("shadow-paving-shaded.png", shaded(paving, half, gain: (12, 13, 6))),
              let want = rendered(plain, []), let before = rendered(dark, [])
        else { return check(false, "make the pictures for Remove Shadows") }
        let was = errors(before, want, half)
        var learned: [Float]?
        do {
            let lifted = try await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.2, y: 0.8))
            learned = lifted.learned
            if let got = rendered(dark, [lifted.removal]) {
                let now = errors(got, want, half)
                check(now.inside < 9 && now.inside < was.inside / 6 && now.edge < 14 && now.outside < 0.6,
                      "a shadow clicked is lifted to what's under it, with no line at its edge (\(text(now)); it was \(text(was)))")
                if let cg = EditRenderer.shared.renderSync(dark, edits: { var e = EditState(); e.removals = [lifted.removal]; return e }(), maxDimension: nil)?.image {
                    writeJPEG(cg, to: out.appendingPathComponent("shadow-paving-lifted.jpg"))
                }
                // Strength: half of it shows.
                var eased = lifted.removal
                eased.opacity = 0.5
                if let half_ = rendered(dark, [eased]) {
                    let i = (480 * w + 150) * 4
                    let a = Int(before[i + 1]), b = Int(got[i + 1]), c = Int(half_[i + 1])
                    check(c > a + (b - a) / 4 && c < b - (b - a) / 8, "Strength eases the lift (\(a) in shade, \(c) at half, \(b) lifted)")
                }
            } else {
                check(false, "render a lifted shadow")
            }
            let r = lifted.removal.rect
            check(r.minX < 0.02 && r.maxY > 0.98 && r.minY > 0.15 && r.minY < 0.22 && r.width > 0.9, "the patch covers the shadow and not the rest (\(String(format: "%.2f %.2f %.2f %.2f", r.minX, r.minY, r.width, r.height)))")
        } catch {
            check(false, "a shadow clicked is lifted: \(error.localizedDescription)")
        }

        // 2. Where there's no shadow, a click finds none.
        do {
            _ = try await ObjectRemover.liftShadow(plain, after: [], at: CGPoint(x: 0.2, y: 0.8))
            check(false, "a click on a picture without a shadow finds none")
        } catch {
            check((error as? RemovalError).map { if case .noShadow = $0 { true } else { false } } == true,
                  "a click on a picture without a shadow finds none (“\(error.localizedDescription)”)")
        }

        // 3. A shallow shadow over a busy picture (patches of every color: nothing to tell it by but the colors of
        //    the shade and of the sun): a click lifts it, or declines; it's never made worse. Painting over it lifts it.
        let busy = scene(busy: true), blob = shade(blob: true)
        if let busyPlain = picture("shadow-busy.png", busy), let busyDark = picture("shadow-busy-shaded.png", shaded(busy, blob, gain: (4, 4.4, 2.6))),
           let busyWant = rendered(busyPlain, []), let busyBefore = rendered(busyDark, []) {
            let busyWas = errors(busyBefore, busyWant, blob)
            var clicked = "declined", clickFine = true
            do {
                let lifted = try await ObjectRemover.liftShadow(busyDark, after: [], at: CGPoint(x: 0.41, y: 0.58))
                if let got = rendered(busyDark, [lifted.removal]) {
                    let now = errors(got, busyWant, blob)
                    clicked = "lifted: \(text(now))"
                    clickFine = now.inside < busyWas.inside / 2 && now.edge < busyWas.edge * 1.2 && now.outside < 1.5
                }
            } catch {}
            // Painted roughly: the shadow, a dozen pixels too far here and short there.
            let rough = (0..<(w * h)).map { i -> UInt8 in
                let x = Double(i % w), y = Double(i / w)
                let wobble = 12 * sin(x / 37) * sin(y / 29)
                return (1 - (pow((x - 330) / (190 + wobble), 2) + pow((y - 350) / (140 + wobble), 2)).squareRoot()) > 0 ? 255 : 0
            }
            if let mask = ObjectSelection.image(rough, width: w, height: h) {
                do {
                    let lifted = try await ObjectRemover.liftShadow(busyDark, after: [], at: CGPoint(x: 0.5, y: 0.5), painted: mask)
                    if let got = rendered(busyDark, [lifted.removal]) {
                        let now = errors(got, busyWant, blob)
                        check(clickFine && now.inside < busyWas.inside / 3 && now.edge < busyWas.edge && now.outside < 1.5,
                              "a shallow shadow on a busy picture is lifted from a click or declined (\(clicked)), and lifted when painted over (\(text(now)); it was \(text(busyWas)))")
                    }
                } catch {
                    check(false, "a shadow painted over is lifted: \(error.localizedDescription)")
                }
            }
        }

        // 3b. A shadow circled, the paint running well over its edge onto the sunlit paving (as a broad brush does):
        //     the paint is trimmed to the shade in it, and the paving round it left as it was.
        let over = (0..<(w * h)).map { i -> UInt8 in
            let x = Double(i % w), y = Double(i / w)
            return ((y - 300) - 0.45 * (x - 400)) / (1 + 0.45 * 0.45).squareRoot() > -45 ? 255 : 0
        }
        if let mask = ObjectSelection.image(over, width: w, height: h) {
            do {
                let lifted = try await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.5, y: 0.5), painted: mask)
                if let got = rendered(dark, [lifted.removal]) {
                    let now = errors(got, want, half)
                    check(now.inside < 9 && now.edge < 14 && now.outside < 1.0,
                          "a shadow painted over with 45 pixels to spare all round is lifted, and the sunlit paving in the paint left alone (\(text(now)))")
                }
            } catch {
                check(false, "a shadow painted over generously is lifted: \(error.localizedDescription)")
            }
        }

        // 3b'. A shadow painted over in two pieces, each with room to spare: the first piece's edge runs through the
        //      shade where it stops (no step there to go by, and none to move the edge to), and the second lies
        //      against the first, lifted. Each is lifted as deep as the whole would be, and together they're the whole.
        func piece(_ keep: (Int) -> Bool) -> CIImage? {
            ObjectSelection.image((0..<(w * h)).map { i -> UInt8 in
                let x = Double(i % w), y = Double(i / w)
                return ((y - 300) - 0.45 * (x - 400)) / (1 + 0.45 * 0.45).squareRoot() > -40 && keep(i % w) ? 255 : 0
            }, width: w, height: h)
        }
        if let leftPiece = piece({ $0 < 420 }), let rightPiece = piece({ $0 >= 380 }) {
            do {
                let left = try await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.5, y: 0.5), painted: leftPiece)
                let right = try await ObjectRemover.liftShadow(dark, after: [left.removal], at: CGPoint(x: 0.5, y: 0.5), painted: rightPiece, learned: left.learned)
                if let first = rendered(dark, [left.removal]), let both = rendered(dark, [left.removal, right.removal]) {
                    // (Green, well inside each piece: lifted on the left after the first, still in shade on the right.)
                    func level(_ px: [UInt8], _ xs: Range<Int>) -> Double {
                        var sum = 0.0, count = 0.0
                        for y in 520..<580 { for x in xs { sum += Double(px[(y * w + x) * 4 + 1]); count += 1 } }
                        return sum / count
                    }
                    let now = errors(both, want, half)
                    let lifted = level(first, 100..<300), wanted = level(want, 100..<300), waiting = level(first, 520..<700), shade = level(before, 520..<700)
                    check(abs(lifted - wanted) < 9 && abs(waiting - shade) < 2 && now.inside < 9 && now.edge < 16 && now.outside < 1.0,
                          String(format: "a shadow painted over in two pieces: the first lifted as deep as the whole (%.0f, the paving %.0f) with the rest left in shade (%.0f, %.0f), and both together the whole (%@)",
                                 lifted, wanted, waiting, shade, text(now)))
                }
            } catch {
                check(false, "part of a shadow painted over is lifted: \(error.localizedDescription)")
            }
            // A ring painted round the first piece (a loop too tight for the editor to fill it): what it encloses
            // is lifted with it.
            let ring = (0..<(w * h)).map { i -> UInt8 in
                let x = Double(i % w), y = Double(i / w)
                let depth = ((y - 300) - 0.45 * (x - 400)) / (1 + 0.45 * 0.45).squareRoot()
                return depth > -40 && x < 420 && !(depth > 30 && x > 70 && x < 350 && y < 530) ? 255 : 0
            }
            if let mask = ObjectSelection.image(ring, width: w, height: h), let lifted = try? await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.5, y: 0.5), painted: mask),
               let got = rendered(dark, [lifted.removal]) {
                var sum = 0.0, wanted = 0.0, count = 0.0
                for y in 440..<500 { for x in 120..<280 { sum += Double(got[(y * w + x) * 4 + 1]); wanted += Double(want[(y * w + x) * 4 + 1]); count += 1 } }
                check(abs(sum / count - wanted / count) < 9, String(format: "a ring painted round a shadow lifts what it encloses too (%.0f in its middle, the paving %.0f)", sum / count, wanted / count))
            } else {
                check(false, "lift a shadow with a ring painted round it")
            }
        }

        // 3c. Shade that isn't lit alike all over: deeper in the shadow it's darker and bluer than at its edge (less
        //     of the sunlit ground's light reaches it, and more of what does is the sky's). The paving is followed
        //     across the shadow, so far from the edge it still comes out the color it is in the sun.
        var drifting = paving
        for i in 0..<(w * h) {
            let x = Double(i % w), y = Double(i / w)
            let deep = max(0, min(1, (((y - 300) - 0.45 * (x - 400)) / (1 + 0.45 * 0.45).squareRoot()) / 250))
            let gain = (12 * (1 + 0.5 * deep), 13 * (1 + 0.45 * deep), 6 * (1 - 0.2 * deep))
            drifting[i * 3] *= 1 - half[i] * (1 - 1 / gain.0); drifting[i * 3 + 1] *= 1 - half[i] * (1 - 1 / gain.1); drifting[i * 3 + 2] *= 1 - half[i] * (1 - 1 / gain.2)
        }
        if let drifted = picture("shadow-paving-drifting.png", drifting), let lifted = try? await ObjectRemover.liftShadow(drifted, after: [], at: CGPoint(x: 0.2, y: 0.8)),
           let got = rendered(drifted, [lifted.removal]) {
            // (The lower left corner: as deep in the shadow as the picture goes. Red and blue, lifted, against the paving's own.)
            var sums = (0.0, 0.0, 0.0, 0.0), count = 0.0
            for y in 500..<580 { for x in 40..<160 { let i = (y * w + x) * 4; sums.0 += Double(got[i]); sums.1 += Double(got[i + 2]); sums.2 += Double(want[i]); sums.3 += Double(want[i + 2]); count += 1 } }
            let red = sums.0 / count - sums.2 / count, blue = sums.1 / count - sums.3 / count
            check(abs(red) < 12 && abs(blue) < 12 && abs(blue - red) < 10,
                  String(format: "shade that's darker and bluer deep in the shadow is lifted to the paving's own color there too (red %+.1f, blue %+.1f levels off)", red, blue))
        } else {
            check(false, "lift a shadow whose shade changes across it")
        }

        // 4. A lamp in the shade (too bright to be a matte thing there) is left as it is.
        var lit = shaded(paving, half, gain: (12, 13, 6))
        for y in 470..<500 { for x in 300..<340 { lit[(y * w + x) * 3] = 0.85; lit[(y * w + x) * 3 + 1] = 0.8; lit[(y * w + x) * 3 + 2] = 0.6 } }
        if let lamp = picture("shadow-lamp.png", lit), let lampBefore = rendered(lamp, []),
           let lifted = try? await ObjectRemover.liftShadow(lamp, after: [], at: CGPoint(x: 0.2, y: 0.8)), let got = rendered(lamp, [lifted.removal]) {
            let i = (485 * w + 320) * 4, j = (520 * w + 200) * 4
            check(abs(Int(got[i]) - Int(lampBefore[i])) <= 6 && abs(Int(got[i + 2]) - Int(lampBefore[i + 2])) <= 6 && Int(got[j + 1]) > Int(lampBefore[j + 1]) + 60,
                  "a lamp in the shade is left as it is (\(lampBefore[i]) → \(got[i])) while the paving round it is lifted (\(lampBefore[j + 1]) → \(got[j + 1]))")
        } else {
            check(false, "lift a shadow with a lamp in it")
        }

        // 5. A patch painted in the middle of the shadow has nothing sunlit beside it: it's lifted by what an
        //    earlier lift in the picture learned, and not without.
        let disc = (0..<(w * h)).map { i -> UInt8 in pow(Double(i % w) - 160, 2) + pow(Double(i / w) - 480, 2) < 50 * 50 ? 255 : 0 }
        if let mask = ObjectSelection.image(disc, width: w, height: h) {
            var alone = false
            do { _ = try await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.2, y: 0.8), painted: mask) } catch { alone = true }
            if let learned, let lifted = try? await ObjectRemover.liftShadow(dark, after: [], at: CGPoint(x: 0.2, y: 0.8), painted: mask, learned: learned),
               let got = rendered(dark, [lifted.removal]) {
                var sum = 0.0, count = 0.0, sumWas = 0.0
                for y in 450..<510 { for x in 130..<190 { let i = (y * w + x) * 4; sum += abs(Double(got[i + 1]) - Double(want[i + 1])); sumWas += abs(Double(before[i + 1]) - Double(want[i + 1])); count += 1 } }
                let far = (350 * w + 100) * 4
                check(alone && sum / count < 12 && sum / count < sumWas / count / 4 && abs(Int(got[far + 1]) - Int(before[far + 1])) <= 2,
                      "a patch painted in the middle of a shadow is lifted by what an earlier lift learned (\(String(format: "%.1f", sum / count)) off, from \(String(format: "%.1f", sumWas / count))), and not without")
            } else {
                check(false, "lift a patch in the middle of a shadow")
            }
        }

        // 5b. A thing standing in a shadow that's been lifted round it (a dark post the first paint left out): painted
        //     over, it's lifted by what that lift learned, not taught by its own edge, which is a post against
        //     paving and would turn it the paving's color. The paving in the paint round it isn't lifted twice.
        var withPost = paving
        for y in 430..<530 { for x in 150..<185 { withPost[(y * w + x) * 3] = 0.10; withPost[(y * w + x) * 3 + 1] = 0.16; withPost[(y * w + x) * 3 + 2] = 0.30 } }
        let roundPost = (0..<(w * h)).map { i -> UInt8 in
            let x = i % w, y = i / w
            return half[i] > 0.5 && !((140..<195).contains(x) && (420..<540).contains(y)) ? 255 : 0
        }
        let overPost = (0..<(w * h)).map { i -> UInt8 in (135..<200).contains(i % w) && (415..<545).contains(i / w) ? 255 : 0 }
        if let postPlain = picture("shadow-post.png", withPost), let postDark = picture("shadow-post-shaded.png", shaded(withPost, half, gain: (12, 13, 6))),
           let postWant = rendered(postPlain, []), let first = ObjectSelection.image(roundPost, width: w, height: h), let second = ObjectSelection.image(overPost, width: w, height: h),
           let ground = try? await ObjectRemover.liftShadow(postDark, after: [], at: CGPoint(x: 0.5, y: 0.5), painted: first) {
            do {
                let post = try await ObjectRemover.liftShadow(postDark, after: [ground.removal], at: CGPoint(x: 0.5, y: 0.5), painted: second, learned: ground.learned)
                if let got = rendered(postDark, [ground.removal, post.removal]) {
                    var off = (0.0, 0.0, 0.0), count = 0.0, round = 0.0, roundCount = 0.0
                    for y in 440..<520 { for x in 156..<180 { let i = (y * w + x) * 4; off.0 += Double(got[i]) - Double(postWant[i]); off.1 += Double(got[i + 1]) - Double(postWant[i + 1]); off.2 += Double(got[i + 2]) - Double(postWant[i + 2]); count += 1 } }
                    for y in 440..<520 { for x in 200..<230 { let i = (y * w + x) * 4; round += abs(Double(got[i + 1]) - Double(postWant[i + 1])); roundCount += 1 } }
                    let r = off.0 / count, g = off.1 / count, b = off.2 / count
                    // (Taught by its own edge it came out 36 too red and 44 short of blue: the paving's color.)
                    check(abs(r) < 22 && abs(g) < 22 && abs(b) < 22 && b - r > -30 && round / roundCount < 12,
                          String(format: "a post left dark in a lifted shadow, painted over, comes out its own color (red %+.0f, green %+.0f, blue %+.0f levels off; the paving beside it %.1f)", r, g, b, round / roundCount))
                }
            } catch {
                check(false, "a thing standing in a lifted shadow is lifted when painted over: \(error.localizedDescription)")
            }
        } else {
            check(false, "lift a shadow round a post")
        }

        // 5c. A deep shadow on the ground at the foot of a wall in its own shade (six times darker at its foot than
        //     at its top, and as dark there as the shaded ground), with a pale animal lying in the shadow, its face
        //     black and white, and a dark one standing. By darkness the wall is in the shadow too and the ground
        //     beside the dark things is taken for lit; by color it isn't a shadow either. (It found none: the click
        //     itself counted as lit.) Clicked anywhere on it, the ground's shadow is lifted with the animals in
        //     it, and the wall is left. A dark rock in the sun isn't a shadow, as before.
        do {
            var px = [Double](repeating: 0, count: w * h * 3), cast = [Double](repeating: 0, count: w * h), isWall = [Bool](repeating: false, count: w * h)
            func smooth(_ t: Double) -> Double { let t = max(0, min(1, t)); return t * t * (3 - 2 * t) }
            for y in 0..<h {
                for x in 0..<w {
                    let grain = 0.9 + 0.2 * hash(x, y), patch = 0.85 + 0.3 * hash(x / 13, y / 7)
                    let foot = 300 + 0.08 * Double(x), i = y * w + x
                    var c: (Double, Double, Double)
                    if x < 520 && y >= 90 && Double(y) < foot {
                        let up = (foot - Double(y)) / (foot - 90)
                        let k = (0.10 + 0.50 * up) * (0.94 + 0.12 * hash(x / 40, y / 30)) * grain
                        c = (0.62 * k, 0.30 * k, 0.14 * k)
                        isWall[i] = true
                    } else if y < 90 || (x >= 520 && Double(y) < foot) {
                        let k = (0.35 + 0.5 * hash(x / 9, y / 8)) * grain                       // (bushes in the sun)
                        c = (0.30 * k, 0.42 * k, 0.16 * k)
                    } else {
                        let k = patch * grain
                        c = (0.44 * k, 0.34 * k, 0.24 * k)
                        if pow(Double(x - 230) / 95, 2) + pow(Double(y - 400) / 30, 2) < 1 { c = (0.50 * grain, 0.42 * grain, 0.33 * grain) }
                        if (300..<345).contains(x) && (372..<410).contains(y) { c = ((x - 300) / 9) % 2 == 0 ? (0.75 * grain, 0.75 * grain, 0.75 * grain) : (0.02 * grain, 0.02 * grain, 0.02 * grain) }
                        if pow(Double(x - 440) / 45, 2) + pow(Double(y - 370) / 28, 2) < 1 { c = (0.07 * grain, 0.055 * grain, 0.045 * grain) }
                        if pow(Double(x - 680) / 50, 2) + pow(Double(y - 500) / 35, 2) < 1 { c = (0.05 * grain, 0.02 * grain, 0.012 * grain) }
                        cast[i] = smooth(((470 - 0.25 * Double(x - 300)) - Double(y)) / 6 + 0.5) * smooth(Double(600 - x) / 6 + 0.5)
                    }
                    px[i * 3] = c.0; px[i * 3 + 1] = c.1; px[i * 3 + 2] = c.2
                }
            }
            if let wallPlain = picture("shadow-wall.png", px), let wallDark = picture("shadow-wall-shaded.png", shaded(px, cast, gain: (12, 11, 7.5))),
               let wallWant = rendered(wallPlain, []), let wallBefore = rendered(wallDark, []) {
                let wallWas = errors(wallBefore, wallWant, cast)
                // (On the ground by the wall, in the open, on the pale animal, beside the dark one, at the shadow's far end.)
                var said: [String] = [], fine = true
                for (n, at) in [CGPoint(x: 0.4, y: 0.72), CGPoint(x: 0.2, y: 0.74), CGPoint(x: 0.29, y: 0.67), CGPoint(x: 0.1, y: 0.6), CGPoint(x: 0.55, y: 0.68)].enumerated() {
                    guard let lifted = try? await ObjectRemover.liftShadow(wallDark, after: [], at: at), let got = rendered(wallDark, [lifted.removal]) else {
                        fine = false
                        said.append("none found at \(at.x), \(at.y)")
                        continue
                    }
                    let now = errors(got, wallWant, cast)
                    var wallOff = 0.0, wallCount = 0.0, most = 0.0
                    for i in 0..<(w * h) where isWall[i] {
                        let e = (0..<3).reduce(0.0) { $0 + abs(Double(got[i * 4 + $1]) - Double(wallBefore[i * 4 + $1])) } / 3
                        wallOff += e; wallCount += 1; most = max(most, e)
                    }
                    fine = fine && now.inside < 12 && now.inside < wallWas.inside / 5 && now.outside < 1 && wallOff / wallCount < 0.5
                    said.append(String(format: "%.1f in it, %.2f outside, the wall %.2f", now.inside, now.outside, wallOff / wallCount))
                    if n == 0, let cg = EditRenderer.shared.renderSync(wallDark, edits: { var e = EditState(); e.removals = [lifted.removal]; return e }(), maxDimension: nil)?.image {
                        writeJPEG(cg, to: out.appendingPathComponent("shadow-wall-lifted.jpg"))
                    }
                }
                check(fine, "a shadow at the foot of a wall that's in its own shade, with animals lying in it, is lifted wherever it's clicked, and the wall is left (\(said.joined(separator: "; ")); it was \(text(wallWas)))")
                var rock = "found one"
                do { _ = try await ObjectRemover.liftShadow(wallDark, after: [], at: CGPoint(x: 0.85, y: 0.83)) } catch { rock = "none" }
                var sunlit = "found one"
                do { _ = try await ObjectRemover.liftShadow(wallDark, after: [], at: CGPoint(x: 0.8, y: 0.7)) } catch { sunlit = "none" }
                check(rock == "none" && sunlit == "none", "and a dark rock in the sun beside it isn't a shadow (\(rock)), nor the sunlit ground (\(sunlit))")
            } else {
                check(false, "make the pictures for a shadow at the foot of a wall")
            }
        }

        // 5d. The same shadow with a sunlit animal reaching into it: it stands in the sun below the shadow, its neck
        //     and head (the ground's own color, a black stripe across the head) over the shaded ground, and two thin
        //     horns a few cells apart. The head's outline against the shade is a step of the shadow's own color,
        //     and was taken for the shadow's soft edge (on a photo: the ground round the head brought to the fur's
        //     level, the lit fur lifted again); and the ground between the horns and beside them counted as sunlit,
        //     and stayed dark. Clicked, the head and its stripe stay as they were, and the ground is lifted up to
        //     the head and between the horns. (The stripe is as dark as the shade and as near the shadow as the
        //     ground between the horns is: taking both lifted it 33 levels. As released in 1.12.0: 7 levels off round
        //     the head, and 105 between the horns, as dark as it was.)
        do {
            var px = [Double](repeating: 0, count: w * h * 3), cast = [Double](repeating: 0, count: w * h)
            var fur = [Bool](repeating: false, count: w * h), stripe = fur, beside = fur, between = fur
            func smooth(_ t: Double) -> Double { let t = max(0, min(1, t)); return t * t * (3 - 2 * t) }
            // (How far a point is from a line's stretch.)
            func off(_ x: Int, _ y: Int, _ a: (Double, Double), _ b: (Double, Double)) -> Double {
                let dx = b.0 - a.0, dy = b.1 - a.1
                let t = max(0, min(1, ((Double(x) - a.0) * dx + (Double(y) - a.1) * dy) / (dx * dx + dy * dy)))
                let ox = Double(x) - a.0 - t * dx, oy = Double(y) - a.1 - t * dy
                return (ox * ox + oy * oy).squareRoot()
            }
            let hx = 88.0, hy = 455.0
            for y in 0..<h {
                for x in 0..<w {
                    let grain = 0.9 + 0.2 * hash(x, y), patch = 0.85 + 0.3 * hash(x / 13, y / 7)
                    let foot = 300 + 0.08 * Double(x), i = y * w + x
                    var c: (Double, Double, Double)
                    if x < 520 && y >= 90 && Double(y) < foot {
                        let up = (foot - Double(y)) / (foot - 90)
                        let k = (0.10 + 0.50 * up) * (0.94 + 0.12 * hash(x / 40, y / 30)) * grain
                        c = (0.62 * k, 0.30 * k, 0.14 * k)
                    } else if y < 90 || (x >= 520 && Double(y) < foot) {
                        let k = (0.35 + 0.5 * hash(x / 9, y / 8)) * grain
                        c = (0.30 * k, 0.42 * k, 0.16 * k)
                    } else {
                        let k = patch * grain
                        c = (0.44 * k, 0.34 * k, 0.24 * k)
                        if pow(Double(x - 230) / 95, 2) + pow(Double(y - 400) / 30, 2) < 1 { c = (0.50 * grain, 0.42 * grain, 0.33 * grain) }
                        if (300..<345).contains(x) && (372..<410).contains(y) { c = ((x - 300) / 9) % 2 == 0 ? (0.75 * grain, 0.75 * grain, 0.75 * grain) : (0.02 * grain, 0.02 * grain, 0.02 * grain) }
                        if pow(Double(x - 440) / 45, 2) + pow(Double(y - 370) / 28, 2) < 1 { c = (0.07 * grain, 0.055 * grain, 0.045 * grain) }
                        if pow(Double(x - 680) / 50, 2) + pow(Double(y - 500) / 35, 2) < 1 { c = (0.05 * grain, 0.02 * grain, 0.012 * grain) }
                        cast[i] = smooth(((470 - 0.25 * Double(x - 300)) - Double(y)) / 6 + 0.5) * smooth(Double(600 - x) / 6 + 0.5)
                        let onHead = pow((Double(x) - hx) / 16, 2) + pow((Double(y) - hy) / 22, 2)
                        let body = pow((Double(x) - hx + 18) / 45, 2) + pow((Double(y) - hy - 105) / 28, 2) < 1
                        let neck = off(x, y, (hx - 3, hy + 15), (hx - 13, hy + 80))
                        let a = off(x, y, (hx - 6, hy - 19), (hx - 14, hy - 70)), b = off(x, y, (hx + 6, hy - 19), (hx, hy - 70))
                        if onHead < 1 || body || neck < 10 || a < 1.6 || b < 1.6 {
                            c = (0.50 * grain, 0.42 * grain, 0.33 * grain)
                            if onHead >= 1 && (a < 1.6 || b < 1.6) { c = (0.55 * grain, 0.50 * grain, 0.42 * grain) }
                            if onHead < 1 && (Int(hy) - 3..<Int(hy) + 4).contains(y) {
                                c = (0.02 * grain, 0.02 * grain, 0.02 * grain)
                                stripe[i] = onHead < 0.4
                            } else {
                                fur[i] = onHead < 0.6
                            }
                            cast[i] = 0
                        } else {
                            beside[i] = cast[i] > 0.98 && onHead > 1.5 && onHead < 4.5 && a > 5 && b > 5 && neck >= 18
                            between[i] = Double(y) > hy - 64 && Double(y) < hy - 26 && a > 3 && b > 3 && a + b < 15
                        }
                    }
                    px[i * 3] = c.0; px[i * 3 + 1] = c.1; px[i * 3 + 2] = c.2
                }
            }
            if let plainPicture = picture("shadow-head.png", px), let darkPicture = picture("shadow-head-shaded.png", shaded(px, cast, gain: (12, 11, 7.5))),
               let headWant = rendered(plainPicture, []), let headBefore = rendered(darkPicture, []) {
                func mean(_ got: [UInt8], _ other: [UInt8], _ part: [Bool]) -> Double {
                    var sum = 0.0, count = 0.0
                    for i in 0..<(w * h) where part[i] {
                        sum += (0..<3).reduce(0.0) { $0 + abs(Double(got[i * 4 + $1]) - Double(other[i * 4 + $1])) } / 3
                        count += 1
                    }
                    return sum / max(count, 1)
                }
                let gapWas = mean(headBefore, headWant, between)
                var said: [String] = [], fine = true
                // (On the open ground, on the pale animal lying in the shadow, and on the ground beside the head.)
                for (n, at) in [CGPoint(x: 0.4, y: 0.72), CGPoint(x: 0.25, y: 0.62), CGPoint(x: 0.05, y: 0.7)].enumerated() {
                    guard let lifted = try? await ObjectRemover.liftShadow(darkPicture, after: [], at: at), let got = rendered(darkPicture, [lifted.removal]) else {
                        fine = false
                        said.append("none found at \(at.x), \(at.y)")
                        continue
                    }
                    let now = errors(got, headWant, cast)
                    let furOff = mean(got, headBefore, fur), stripeOff = mean(got, headBefore, stripe)
                    let besideOff = mean(got, headWant, beside), gap = mean(got, headWant, between)
                    fine = fine && now.inside < 12 && now.outside < 1 && furOff < 3 && stripeOff < 6 && besideOff < 6 && gap < gapWas / 3
                    said.append(String(format: "%.1f in it, %.2f outside; its fur %.1f and its black stripe %.1f from what they were; the ground round it %.1f and between its horns %.1f from sunlit",
                                       now.inside, now.outside, furOff, stripeOff, besideOff, gap))
                    if n == 0, let cg = EditRenderer.shared.renderSync(darkPicture, edits: { var e = EditState(); e.removals = [lifted.removal]; return e }(), maxDimension: nil)?.image {
                        writeJPEG(cg, to: out.appendingPathComponent("shadow-head-lifted.jpg"))
                    }
                }
                check(fine, String(format: "a sunlit head reaching into a lifted shadow stays as it was, and the ground is lifted up to it and between its horns (%@; between the horns it was %.1f)",
                                   said.joined(separator: "; "), gapWas))
            } else {
                check(false, "make the pictures for a sunlit head in a shadow")
            }
        }

        // 5e. An arm's shadow on a gray shirt, two people in the sun: long brown hair falls over the shirt, and
        //     there's a black top, a cap, dark glasses and trees. By darkness and by color those are "the shadow" along
        //     with the arm's, and what their edges show is no shadow. (Of a photo like it: "not detected, no matter
        //     where I click in it".) Clicked anywhere in it, the shirt's shadow is lifted, and nothing else is
        //     touched; the sunlit shirt, a bare arm, a face and the cap show none.
        //     The shade has faint blocks of false color, as a JPEG's has: nobody sees them there, and lifted with the
        //     shirt they were yellow, pink and blue all over it. Then the same with a yellow shirt, which was left
        //     well short of its brightness. Then a cream one with faint stripes of two colors and a black strap over
        //     it: the strap is of the shade's hue, and is no fold of the shirt; and the stripes are no speckle.
        //     (Lifting alone leaves 0.55 of their color, as it flattens all texture; taken for speckle, 0.27.)
        for kind in 0..<3 {
            let yellow = kind == 1, striped = kind == 2
            let shirt = yellow ? (0.75, 0.68, 0.10) : striped ? (0.52, 0.47, 0.39) : (0.40, 0.43, 0.46)
            func strap(_ x: Int, _ y: Int) -> Bool { striped && y > 235 && (430..<500).contains(x) }
            var px = [Double](repeating: 0, count: w * h * 3), cast = [Double](repeating: 0, count: w * h)
            func oval(_ x: Int, _ y: Int, _ cx: Double, _ cy: Double, _ a: Double, _ b: Double) -> Double {
                pow((Double(x) - cx) / a, 2) + pow((Double(y) - cy) / b, 2)
            }
            for y in 0..<h {
                for x in 0..<w {
                    let grain = 0.9 + 0.2 * hash(x, y), i = y * w + x, fx = Double(x), fy = Double(y)
                    func of(_ r: Double, _ g: Double, _ b: Double, _ k: Double) -> (Double, Double, Double) { (r * k, g * k, b * k) }
                    let skin = (0.9 + 0.2 * hash(x / 6, y / 9)) * grain
                    // Trees and bright walls, with the sky above.
                    let behind = hash(x / 17, y / 13)
                    var c = behind < 0.55 ? of(0.6, 1, 0.4, 0.02 + 0.10 * hash(x / 5, y / 4)) : of(0.75, 0.8, 0.85, 0.35 + 0.5 * hash(x / 17 + 3, y / 13))
                    if y < 90 && behind >= 0.3 { c = (0.22, 0.38, 0.75) }
                    if y > 230 && fx > 250 + 0.10 * (fy - 230) && fx < 700 - 0.12 * (fy - 230) {
                        // The shirt, with the shadow of a forearm and a hand.
                        c = of(shirt.0, shirt.1, shirt.2, (0.93 + 0.14 * hash(x / 3, y / 2)) * (1 + 0.10 * sin(fx / 61 + fy / 83)) * grain)
                        if striped { let s = x / 16 % 2 == 0 ? 0.5 : -0.5; c = (c.0 * exp(0.12 * s), c.1 * exp(-0.08 * s), c.2 * exp(-0.08 * s)) }
                        let arm = abs((fy - (640 - 0.62 * (fx - 250))) / (1 + 0.62 * 0.62).squareRoot()) - 52
                        let hand = (oval(x, y, 560, 395, 78, 92).squareRoot() - 1) * 82
                        let t = max(0, min(1, -(arm < hand && x < 590 ? arm : hand) / 5 + 0.5))
                        cast[i] = t * t * (3 - 2 * t)
                    } else if y > 230 && x >= 600 {
                        c = of(0.62, 0.38, 0.26, skin)
                    } else if y > 300 && x < 300 {
                        c = of(1, 1, 1.1, (0.7 + 0.6 * hash(x / 9, y / 11)) * grain * 0.012)
                    }
                    let inFace = oval(x, y, 190, 250, 62, 80) < 1
                    if oval(x, y, 480, 170, 75, 95) < 1 { c = of(0.60, 0.36, 0.25, skin) }
                    if inFace { c = of(0.62, 0.38, 0.27, skin) }
                    if oval(x, y, 480, 100, 88, 50) < 1 { c = of(1, 1.05, 0.8, (0.8 + 0.4 * hash(x / 3, y / 3)) * grain * 0.035) }
                    if !inFace && oval(x, y, 185, 260, 105, 130) < 1 { c = of(1.5, 1, 0.5, (hash(x / 4, y / 40) < 0.5 ? 0.03 : 0.30) * grain) }
                    if [(170.0, 235.0), (215, 235), (455, 160), (507, 160)].contains(where: { oval(x, y, $0.0, $0.1, 23, 14) < 1 }) { c = of(1, 1, 1, 0.01 * grain) }
                    // Locks of hair over the shirt.
                    if (226..<330).contains(x) && (251..<520).contains(y) && (Int(fx + 12 * sin(fy / 37)) / 5) % 3 == 0 {
                        c = of(1.5, 1, 0.5, (hash(x / 4, y / 40) < 0.5 ? 0.03 : 0.40) * grain)
                        cast[i] = 0
                    }
                    if strap(x, y) { c = of(1, 1, 1, 0.016 * grain); cast[i] = 0 }
                    px[i * 3] = c.0; px[i * 3 + 1] = c.1; px[i * 3 + 2] = c.2
                }
            }
            var dim = shaded(px, cast, gain: (4, 3.7, 3))
            for i in 0..<w * h where cast[i] > 0 {
                let x = i % w / 8, y = i / w / 8, a = 0.15 * (hash(x + 7, y) - 0.5), b = 0.15 * (hash(x, y + 9) - 0.5)
                for (ch, off) in [a, -a - b, b].enumerated() { dim[i * 3 + ch] *= exp(cast[i] * off) }
            }
            let name = yellow ? "shadow-shirt-yellow" : striped ? "shadow-shirt-striped" : "shadow-shirt"
            if let shirtPlain = picture("\(name).png", px), let shirtDark = picture("\(name)-shaded.png", dim),
               let shirtWant = rendered(shirtPlain, []), let shirtBefore = rendered(shirtDark, []) {
                if striped {
                    guard let lifted = try? await ObjectRemover.liftShadow(shirtDark, after: [], at: CGPoint(x: 0.70, y: 0.66)), let got = rendered(shirtDark, [lifted.removal]) else {
                        check(false, "find an arm's shadow on a striped shirt")
                        continue
                    }
                    // The stripes' red over green, one color less the other; and how much of the strap is brighter.
                    func contrast(_ p: [UInt8]) -> Double {
                        var sum = [0.0, 0.0], count = [0.0, 0.0]
                        for i in 0..<w * h where cast[i] >= 0.98 {
                            let s = i % w / 16 % 2
                            sum[s] += Double(p[i * 4]) - Double(p[i * 4 + 1]); count[s] += 1
                        }
                        return sum[0] / max(count[0], 1) - sum[1] / max(count[1], 1)
                    }
                    let kept = contrast(got) / contrast(shirtWant)
                    var brighter = 0.0, all = 0.0
                    for i in 0..<w * h where strap(i % w, i / w) {
                        all += 1
                        if Int(got[i * 4 + 1]) > Int(shirtBefore[i * 4 + 1]) + 8 { brighter += 1 }
                    }
                    check(kept > 0.45 && kept < 1.2, String(format: "a striped shirt keeps its faint stripes where an arm's shadow is lifted (%.2f of their color)", kept))
                    check(brighter < 0.02 * all, String(format: "and a black strap over it isn't lifted with it (%.1f%% of it)", 100 * brighter / max(all, 1)))
                    continue
                }
                let shirtWas = errors(shirtBefore, shirtWant, cast)
                var said: [String] = [], fine = true
                // (On the hand, its middle, top and side; where it meets the arm; and down the arm.)
                for (n, at) in [CGPoint(x: 0.70, y: 0.66), CGPoint(x: 0.70, y: 0.55), CGPoint(x: 0.64, y: 0.72), CGPoint(x: 0.52, y: 0.80), CGPoint(x: 0.42, y: 0.88)].enumerated() {
                    guard let lifted = try? await ObjectRemover.liftShadow(shirtDark, after: [], at: at), let got = rendered(shirtDark, [lifted.removal]) else {
                        fine = false
                        said.append("none found at \(at.x), \(at.y)")
                        continue
                    }
                    let now = errors(got, shirtWant, cast)
                    fine = fine && now.inside < 6 && now.edge < shirtWas.edge / 2 && now.outside < 0.5
                    said.append(text(now))
                    if n == 0, !yellow {
                        // How far a pixel's color is from the shirt's, whatever its brightness (sRGB levels).
                        var off = 0.0, count = 0.0
                        for i in 0..<w * h where cast[i] >= 0.98 {
                            let d = (0..<3).map { Double(got[i * 4 + $0]) - Double(shirtWant[i * 4 + $0]) }, mean = d.reduce(0, +) / 3
                            off += d.reduce(0.0) { $0 + abs($1 - mean) } / 3
                            count += 1
                        }
                        check(off / max(count, 1) < 1.5, String(format: "and the blocks of false color in the shade don't show in the lifted shirt (%.2f levels off its color)", off / max(count, 1)))
                    }
                    if n == 0, let cg = EditRenderer.shared.renderSync(shirtDark, edits: { var e = EditState(); e.removals = [lifted.removal]; return e }(), maxDimension: nil)?.image {
                        writeJPEG(cg, to: out.appendingPathComponent("\(name)-lifted.jpg"))
                    }
                }
                check(fine, "an arm's shadow on a \(yellow ? "yellow " : "")shirt is lifted wherever it's clicked, in a picture full of darker things, and they're left (\(said.joined(separator: "; ")); it was \(text(shirtWas)))")
                if yellow { continue }
                var found: [String] = []
                for (name, at) in [("the sunlit shirt", CGPoint(x: 0.5, y: 0.5)), ("the bare arm", CGPoint(x: 0.9, y: 0.8)), ("a face", CGPoint(x: 0.6, y: 0.35)), ("the cap", CGPoint(x: 0.6, y: 0.17))]
                where (try? await ObjectRemover.liftShadow(shirtDark, after: [], at: at)) != nil { found.append(name) }
                check(found.isEmpty, "and none is found on the sunlit shirt, the bare arm, a face or the dark cap\(found.isEmpty ? "" : ": found on " + found.joined(separator: ", "))")
            } else {
                check(false, "make the pictures for an arm's shadow on a shirt")
            }
        }

        // 5f. A shadow across a bare arm, which is round (darker toward one side), with a gray sleeve and shirt in the
        //     sun beside it and black cloth against its dark side. (Of the photo above, once its shirt was lifted: on
        //     the arm no shadow was found, and what painting it gave was poor. So it was here: clicks found none, and what
        //     was painted was half lifted.) The arm's shadow is what's lifted wherever it's
        //     clicked, and where the paint runs over the sleeve and the shirt; the skin in the sun on the arm's dark
        //     side, no brighter than the shade is on the whole, is left as it is.
        for (n, (gain, round)) in [((3.5, 3.4, 3.0), 0.9), ((2.6, 2.5, 2.2), 1.5)].enumerated() {
            var px = [Double](repeating: 0, count: w * h * 3), cast = [Double](repeating: 0, count: w * h)
            var strokes = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x, fx = Double(x), fy = Double(y), grain = 0.9 + 0.2 * hash(x, y)
                    // Across the arm (it's 105 to each side) and along it.
                    let across = ((fy - 330) - 0.45 * (fx - 400)) / (1 + 0.45 * 0.45).squareRoot()
                    let along = ((fx - 400) + 0.45 * (fy - 330)) / (1 + 0.45 * 0.45).squareRoot()
                    let cloth = (0.93 + 0.14 * hash(x / 3, y / 2)) * (1 + 0.10 * sin(fx / 61 + fy / 83)) * grain
                    let black = 0.012 * (0.7 + 0.6 * hash(x / 9, y / 11)) * grain
                    var c = (0.40 * cloth, 0.43 * cloth, 0.46 * cloth)
                    if abs(across) < 105 && along >= -170 {
                        if along > 250 && along < 300 {
                            c = (black, black, 1.1 * black)
                        } else {
                            let turned = pow(max(0, (across / 105 + 0.15) / 1.15), 1.5)
                            let skin = exp(-round * turned) * (0.93 + 0.14 * hash(x / 6, y / 9)) * grain
                            c = (0.62 * skin, 0.38 * skin, 0.26 * skin)
                            let t = max(0, min(1, -(along - (40 + 0.55 * across)) / 9 + 0.5))
                            cast[i] = t * t * (3 - 2 * t)
                        }
                    } else if (across >= 105 && x < 470) || y > 540 {
                        c = (black, black, 1.1 * black)
                    }
                    px[i * 3] = c.0; px[i * 3 + 1] = c.1; px[i * 3 + 2] = c.2
                    if (pow(max(0, abs(across + 10) - 85), 2) + pow(max(0, abs(along + 75) - 95), 2)).squareRoot() < 30 { strokes[i] = 255 }
                }
            }
            // (Darker by so many times: the light's own way, with no half-lit color along the edge.)
            var dim = px
            for i in 0..<w * h where cast[i] > 0 {
                dim[i * 3] *= pow(gain.0, -cast[i]); dim[i * 3 + 1] *= pow(gain.1, -cast[i]); dim[i * 3 + 2] *= pow(gain.2, -cast[i])
            }
            guard let plain = picture("shadow-arm-\(n).png", px), let shaded = picture("shadow-arm-\(n)-shaded.png", dim),
                  let want = rendered(plain, []), let before = rendered(shaded, []), let paint = ObjectSelection.image(strokes, width: w, height: h)
            else { check(false, "make the pictures for a shadow on an arm"); continue }
            let was = errors(before, want, cast)
            var said: [String] = [], fine = true
            for (at, painted) in [(CGPoint(x: 0.33, y: 0.45), false), (CGPoint(x: 0.42, y: 0.5), false), (CGPoint(x: 0.45, y: 0.62), false), (CGPoint(x: 0.5, y: 0.5), true)] {
                guard let lifted = try? await ObjectRemover.liftShadow(shaded, after: [], at: at, painted: painted ? paint : nil),
                      let got = rendered(shaded, [lifted.removal]) else {
                    fine = false
                    said.append(painted ? "none found in the paint" : "none found at \(at.x), \(at.y)")
                    continue
                }
                let now = errors(got, want, cast)
                // (And the worst of it, over blocks of eight pixels: a small piece of sunlit skin lifted hides in a mean.)
                var worst = 0.0
                for by in 0..<h / 8 {
                    for bx in 0..<w / 8 {
                        var sum = 0.0
                        for y in by * 8..<by * 8 + 8 {
                            for x in bx * 8..<bx * 8 + 8 { let i = (y * w + x) * 4; sum += abs(Double(got[i + 1]) - Double(want[i + 1])) }
                        }
                        worst = max(worst, sum / 64)
                    }
                }
                fine = fine && now.inside < 10 && now.edge < was.edge / 3 && now.outside < 0.5 && worst < 45
                said.append(text(now) + String(format: ", %.0f at worst%@", worst, painted ? ", painted" : ""))
                if painted || n == 1 && said.count == 1, let cg = EditRenderer.shared.renderSync(shaded, edits: { var e = EditState(); e.removals = [lifted.removal]; return e }(), maxDimension: nil)?.image {
                    writeJPEG(cg, to: out.appendingPathComponent("shadow-arm-\(n)-\(painted ? "painted" : "clicked").jpg"))
                }
            }
            check(fine, "a shadow on a \(n == 0 ? "round" : "very round") bare arm among cloth is lifted, clicked or painted over (\(said.joined(separator: "; ")); it was \(text(was)))")
        }

        // 6. Done saves "<name> (Shadows Removed)", stacked on the original, which stays as it was.
        let fm = FileManager.default
        let folder = out.appendingPathComponent("remove-shadows")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("Square.png").standardizedFileURL
        try? fm.copyItem(at: dark.url, to: photo)
        let original = try? Data(contentsOf: photo)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: photo)
        model.select(photo)
        for _ in 0..<100 where model.decoded?.url != photo { try? await Task.sleep(for: .milliseconds(50)) }
        if let d = model.decoded, d.url == photo, let lifted = try? await ObjectRemover.liftShadow(d, after: [], at: CGPoint(x: 0.2, y: 0.8)) {
            model.beginRemoveShadows()
            let opened = model.activeTool == .removeShadows && model.activeTool?.paintsObjects == true
            model.activeTool = nil
            model.finishRemovingObjects([lifted.removal], url: photo, decoded: d, operation: .removeShadows)
            let copy = folder.appendingPathComponent("Square (Shadows Removed).png")
            for _ in 0..<300 where !fm.fileExists(atPath: copy.path) || model.items.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
            check(opened && fm.fileExists(atPath: copy.path) && (try? Data(contentsOf: photo)) == original && model.edits[photo] == nil
                  && ImageStacks.source(of: copy) == "Square.png",
                  "Remove Shadows opens as a retouching tool, and Done saves “Square (Shadows Removed)”, stacked on the original, which stays as it was")
            if let c = try? ImageDecoder.decode(url: copy, page: 0, allowHDR: false), c.cgImage.width == w {
                let now = errors(rgba(c.cgImage), want, half)
                check(now.inside < 9 && now.outside < 0.6, "the copy has the shadow lifted (\(text(now)))")
            }
        } else {
            check(false, "open a picture for Remove Shadows")
        }
        faceShadowChecks()
        armShadowChecks()
        cheekShadowChecks()
    }

    /// Remove Reflections. Without its model only the parts that need none are checked. With it: a known answer
    /// (Harbor Village seen through glass that reflects a quarter of Rainy Street's light, mirrored and soft),
    /// on the whole picture and painted on half of it (the other half stays exactly as it was), and Done's copy.
    private static func reflectionChecks(decodedByName: [String: DecodedImage], out: URL) async {
        // The reflection is only light the glass added (what the model made brighter isn't put back), and the layer
        // is opaque (Core Image's subtract blend mixes by its alpha).
        let layer = ObjectRemover.reflectionLayer(seen: [200, 50, 128, 255], clean: [100, 90, 128, 0], count: 1)
        check(layer[0] > 0.3 && layer[1] == 0 && layer[2] == 0 && layer[3] == 1,
              "the reflection is only the light the glass added, and is opaque (\(layer.map { String(format: "%.3f", $0) }.joined(separator: " ")))")
        // The model sees at least 512 pixels a side round a small mark, and never past the picture.
        let full = CGRect(x: 0, y: 0, width: 2000, height: 1500)
        let mark = CGRect(x: 10, y: 20, width: 40, height: 30), wide = CGRect(x: 100, y: 100, width: 1700, height: 1300)
        let small = ObjectRemover.contextRect(around: mark, in: full), big = ObjectRemover.contextRect(around: wide, in: full)
        check(small.width >= 512 && small.height >= 512 && small.contains(mark) && full.contains(small) && big.contains(wide) && full.contains(big),
              "the model sees room round what's painted, within the picture (\(small), \(big))")

        guard let harbor = decodedByName["Harbor Village.heic"], let street = decodedByName["Rainy Street.heic"] else {
            check(false, "open Harbor Village and Rainy Street for Remove Reflections")
            return
        }
        let side = 768
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!])
        func square(_ url: URL, side: Int = side) -> CIImage {
            let image = CIImage(contentsOf: url) ?? CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1)), e = image.extent
            let scale = CGFloat(side) / min(e.width, e.height)
            return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: -(e.width * scale - CGFloat(side)) / 2, y: -(e.height * scale - CGFloat(side)) / 2))
                .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
        }
        let scene = square(harbor.url)
        let glare = square(street.url)
            .transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(side), y: 0))
            .clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: scene.extent)
        guard let truth = context.createCGImage(scene, from: scene.extent, format: .RGBA8, colorSpace: sRGB),
              let reflected = context.createCGImage(glare, from: scene.extent, format: .RGBA8, colorSpace: sRGB) else {
            check(false, "make the picture through glass")
            return
        }
        func pixels(_ cg: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            let ctx = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return bytes
        }
        /// PSNR against the truth over columns `xs` (dB), and the largest difference from `other` there.
        func compare(_ a: [UInt8], _ b: [UInt8], xs: Range<Int>) -> (psnr: Double, largest: Int) {
            var sum = 0.0, n = 0, largest = 0
            for y in 0..<side {
                for x in xs {
                    for c in 0..<3 {
                        let d = Int(a[(y * side + x) * 4 + c]) - Int(b[(y * side + x) * 4 + c])
                        sum += Double(d * d); n += 1; largest = max(largest, abs(d))
                    }
                }
            }
            return (10 * log10(255 * 255 / max(1e-9, sum / Double(n))), largest)
        }
        let fm = FileManager.default
        let folder = out.appendingPathComponent("remove-reflections")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // What the glass adds: a quarter of the street's light, in linear light.
        func linear(_ v: UInt8) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func encoded(_ l: Double) -> UInt8 { let c = min(1, l); return UInt8((c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055) * 255 + 0.5) }
        let want = pixels(truth), glass = pixels(reflected)
        var before = want
        for i in 0..<(side * side * 4) where i % 4 != 3 { before[i] = encoded(linear(want[i]) + 0.25 * linear(glass[i])) }
        guard let seen = CGContext(data: &before, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: sRGB,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() else {
            check(false, "make the picture through glass")
            return
        }
        let photo = folder.appendingPathComponent("Glass.png").standardizedFileURL
        guard (try? ImageWriter.write(seen, to: photo, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)) != nil,
              let d = try? ImageDecoder.decode(url: photo, page: 0, allowHDR: false) else {
            check(false, "write and open the picture through glass")
            return
        }
        func made(_ removal: Removal) -> [UInt8]? {
            var e = EditState()
            e.removals = [removal]
            return (EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image).map(pixels)
        }
        let all = 0..<side
        let whole = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: side, height: side))

        // A reflection selected itself (no model): a bright, soft one, brighter than the scene where it lies (as a
        // reflected shirt over the sea: a tenth to a fifth of white, added), in an oval over the harbor's water.
        // Its light comes off inside, nothing changes well outside it, and nothing under it is left black. (It's
        // measured against the scene round it, so a bright thing under the selection, or crossing its edge, is
        // taken for reflection too: over the boats it does much less. That's the Guide's warning.) Once on a small
        // picture, worked at its own size, and once on a large one, worked smaller, with the oval cut off by the
        // picture's bottom edge (where what's round it is on three sides only). In a folder of their own, so the
        // Done check below sees only its own copy arrive.
        let liftFolder = out.appendingPathComponent("remove-reflections-lift")
        try? fm.removeItem(at: liftFolder)
        try? fm.createDirectory(at: liftFolder, withIntermediateDirectories: true)
        func liftCase(_ label: String, size n: Int, oval o: (cx: Double, cy: Double, rx: Double, ry: Double), gain: Double = 6, holeShare: Double = 0.005) async {
            do {
                let u = Double(n) / Double(side)
                let (cx, cy, rx, ry) = (Double(n) * o.cx, Double(n) * o.cy, Double(n) * o.rx, Double(n) * o.ry)
                func inOval(_ x: Int, _ y: Int, by: Double = 0) -> Bool {
                    pow((Double(x) - cx) / (rx + by * u), 2) + pow((Double(y) - cy) / (ry + by * u), 2) < 1
                }
                guard let sceneCG = context.createCGImage(square(harbor.url, side: n), from: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBA8, colorSpace: sRGB) else {
                    throw RemovalError.failed
                }
                var want = [UInt8](repeating: 0, count: n * n * 4)
                CGContext(data: &want, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: sRGB,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(sceneCG, in: CGRect(x: 0, y: 0, width: n, height: n))
                var bright = want
                for y in 0..<n {
                    for x in 0..<n where inOval(x, y) {
                        for c in 0..<3 {
                            let i = (y * n + x) * 4 + c
                            // (Soft folds, broader than the lift's own smoothing, as a reflection out of focus is.)
                            let fold = 0.5 + 0.5 * sin(Double(x) / (23 * u) + Double(c)) * cos(Double(y) / (31 * u))
                            bright[i] = encoded(linear(want[i]) + 0.12 + 0.1 * fold)
                        }
                    }
                }
                let oval = CIImage(cgImage: CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue).map { ctx -> CGImage in
                    ctx.setFillColor(gray: 1, alpha: 1)
                    ctx.fillEllipse(in: CGRect(x: cx - rx - 1, y: Double(n) - cy - ry - 1, width: 2 * rx + 2, height: 2 * ry + 2))
                    return ctx.makeImage()!
                }!)
                let shiny = liftFolder.appendingPathComponent("Shiny \(n).png").standardizedFileURL
                guard let cg = CGContext(data: &bright, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: sRGB,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage(),
                      (try? ImageWriter.write(cg, to: shiny, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)) != nil,
                      let sd = try? ImageDecoder.decode(url: shiny, page: 0, allowHDR: false) else {
                    check(false, "make the picture with a bright reflection (\(label))")
                    return
                }
                let removal = try await ObjectRemover.liftReflection(sd, after: [], mask: oval)
                var e = EditState()
                e.removals = [removal]
                guard let image = EditRenderer.shared.renderSync(sd, edits: e, maxDimension: nil)?.image, image.width == n, image.height == n else { throw RemovalError.failed }
                var got = [UInt8](repeating: 0, count: n * n * 4)
                CGContext(data: &got, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: sRGB,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
                var inside = (was: 0.0, now: 0.0, n: 0), holes = 0, outsideLargest = 0
                for y in 0..<n {
                    for x in 0..<n {
                        for c in 0..<3 {
                            let i = (y * n + x) * 4 + c
                            if inOval(x, y, by: -6) {
                                let a = Double(Int(bright[i]) - Int(want[i])), b = Double(Int(got[i]) - Int(want[i]))
                                inside.was += a * a; inside.now += b * b; inside.n += 1
                                if Int(got[i]) < Int(want[i]) - 60 { holes += 1 }
                            } else if !inOval(x, y, by: 16) {
                                outsideLargest = max(outsideLargest, abs(Int(got[i]) - Int(bright[i])))
                            }
                        }
                    }
                }
                let db = { (sum: Double) in 10 * log10(255 * 255 / max(1e-9, sum / Double(max(1, inside.n)))) }
                check(db(inside.now) > db(inside.was) + gain && outsideLargest <= 1 && Double(holes) < holeShare * Double(inside.n),
                      String(format: "a bright reflection selected itself (%@) has its light taken off (%.1f dB from the scene under it, %.1f before), nothing changes away from it (by %d at most), and little under it goes black (%d values of %d)",
                             label, db(inside.now), db(inside.was), outsideLargest, holes, inside.n))
            } catch {
                check(false, "take off a selected reflection (\(label)): \(error.localizedDescription)")
            }
        }
        // What's round a selection is carried in across it: with only a strip at one side known (as where a
        // selection runs off the picture's edge), every pixel is filled with what's known, none left at 0.
        do {
            var worst = Float(0), worstAt = ""
            for (w, h, known) in [(643, 378, "top"), (643, 378, "left"), (5, 3, "top"), (1000, 7, "right"), (300, 300, "corner")] {
                var weight = [Float](repeating: 0, count: w * h)
                for y in 0..<h {
                    for x in 0..<w where known == "top" ? y < max(1, h / 20) : known == "left" ? x < max(1, w / 20)
                        : known == "right" ? x >= w - max(1, w / 20) : (x < 8 && y < 8) { weight[y * w + x] = 1 }
                }
                let filled = Planes.pushPull(weight.map { $0 * 0.5 }, weight: weight, w, h)
                let low = filled.min() ?? 0, high = filled.max() ?? 0, off = max(abs(0.5 - low), abs(high - 0.5))
                if off > worst { worst = off; worstAt = "\(w)×\(h) known at the \(known): \(low)…\(high)" }
            }
            check(worst < 0.01, "what's round a selection fills all of it, even known only at one side (all 0.5 to within \(worst)\(worstAt.isEmpty ? "" : "; " + worstAt))")
        }
        await liftCase("768 pixels, over open water", size: side, oval: (0.75, 0.72, 0.1, 0.12))
        await liftCase("2048 pixels, at the bottom edge", size: 2048, oval: (0.79, 1.0, 0.19, 0.2))
        // Over the bright houses: they're darkened (the known limit), but held to the darkest light near them, not
        // left black (without that hold, about a ninth of what's under it goes black, and it's no better than before).
        await liftCase("over bright houses", size: side, oval: (0.6, 0.3, 0.12, 0.08), gain: 1, holeShare: 0.04)
        // All of the picture selected: there's nothing round it to go by, and it says so.
        do {
            _ = try await ObjectRemover.liftReflection(d, after: [], mask: whole)
            check(false, "selecting the whole picture as the reflection is declined")
        } catch {
            check((error as? RemovalError).map { if case .noSceneAround = $0 { true } else { false } } == true,
                  "selecting the whole picture as the reflection is declined: \(error.localizedDescription)")
        }

        guard ReflectionModel.isInstalled else {
            print("  – Remove Reflections' model isn't installed, so the rest is skipped")
            return
        }
        var wholeRemoval: Removal?
        if let removal = try? await ObjectRemover.removeReflections(d, after: [], mask: whole), let got = made(removal) {
            wholeRemoval = removal
            let was = compare(before, want, xs: all).psnr, now = compare(got, want, xs: all).psnr
            check(now > was + 4, String(format: "the whole picture's reflection is taken off (%.1f dB from what's behind the glass, %.1f before)", now, was))
        } else {
            check(false, "remove the reflections from the whole picture")
        }
        // Painted on the left half, soft-edged: the left comes nearer what's behind, the right stays as it was.
        let left = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: side / 2, height: side))
            .applyingGaussianBlur(sigma: 4).cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
        if let removal = try? await ObjectRemover.removeReflections(d, after: [], mask: left), let got = made(removal) {
            let was = compare(before, want, xs: 0..<(side / 2 - 16)).psnr, now = compare(got, want, xs: 0..<(side / 2 - 16)).psnr
            let right = compare(got, before, xs: (side / 2 + 16)..<side).largest
            check(now > was + 4 && right <= 1,
                  String(format: "painted on half the picture, that half's reflection is taken off (%.1f dB, %.1f before) and the other half is as it was (it differs by %d at most)",
                         now, was, right))
        } else {
            check(false, "remove the reflections from half the picture")
        }

        // Done saves "<name> (Reflections Removed)", stacked on the original, which stays as it was.
        guard let removal = wholeRemoval else { return }
        let original = try? Data(contentsOf: photo)
        let model = ViewerModel()
        model.stacksEnabled = true
        model.openFolder(folder, selecting: photo)
        model.select(photo)
        for _ in 0..<100 where model.decoded?.url != photo { try? await Task.sleep(for: .milliseconds(50)) }
        guard let shown = model.decoded, shown.url == photo else {
            check(false, "open a picture for Remove Reflections")
            return
        }
        model.beginRemoveReflections()
        let opened = model.activeTool == .removeReflections && model.activeTool?.paintsObjects == true
        model.activeTool = nil
        model.finishRemovingObjects([removal], url: photo, decoded: shown, operation: .removeReflections)
        let copy = folder.appendingPathComponent("Glass (Reflections Removed).png")
        for _ in 0..<300 where !fm.fileExists(atPath: copy.path) || model.items.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
        check(opened && fm.fileExists(atPath: copy.path) && (try? Data(contentsOf: photo)) == original && model.edits[photo] == nil
              && ImageStacks.source(of: copy) == "Glass.png",
              "Remove Reflections opens as a retouching tool, and Done saves “Glass (Reflections Removed)”, stacked on the original, which stays as it was")
        check(ImageStacks.sourceStem(fromName: "Glass (Reflections Removed)") == "Glass" && ImageStacks.sourceStem(fromName: "Glass (Reflections Removed) 2") == "Glass",
              "a copy without reflections is stacked on its original by its name too, when its file has lost what it was made from")
        if let c = try? ImageDecoder.decode(url: copy, page: 0, allowHDR: false), c.cgImage.width == side {
            let now = compare(pixels(c.cgImage), want, xs: all).psnr, was = compare(before, want, xs: all).psnr
            check(now > was + 4, String(format: "the copy has the reflection taken off (%.1f dB, %.1f before)", now, was))
        } else {
            check(false, "open the copy without reflections")
        }
    }

    /// What finding a shadow by its edge mustn't do, on the arm of the pictures above as the engine is given them:
    /// lift only the arm of a shadow painted across an arm and the shirt beside it (what the paint alone gives lifts
    /// both); lift a spot of sun in the shadow again; lift a shadow for a click on the skin in the sun beside it; or
    /// leave a light line along the end of the soft edge when the lift is laid on a picture larger than the copy.
    private static func armShadowChecks() {
        let w = 800, h = 600
        func hash(_ a: Int, _ b: Int) -> Double {
            var x = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663) &* 0x9E3779B97F4A7C15
            x ^= x >> 29; x &*= 0xBF58476D1CE4E5B9; x ^= x >> 32
            return Double(x % 10_000) / 10_000
        }
        func soft(_ e: Double) -> Double { let t = max(0, min(1, e / 9 + 0.5)); return t * t * (3 - 2 * t) }
        // (`thing`: 0 the shirt, 1 the arm in the middle, 4 the same well past the shadow's soft edge, 2 the arm near its sides, 3 black.)
        func made(zoom: Int, gain: [Double], round: Double, grain rough: Double, both: Bool = false, spot: Bool = false) -> (lit: [Float], dark: [Float], cast: [Float], thing: [UInt8]) {
            let n = w * zoom * h * zoom
            var lit = [Float](repeating: 0, count: n * 3), dark = lit, casts = [Float](repeating: 0, count: n), thing = [UInt8](repeating: 0, count: n)
            for row in 0..<h * zoom {
                for column in 0..<w * zoom {
                    let i = row * w * zoom + column, x = column / zoom, y = row / zoom
                    let fx = (Double(column) + 0.5) / Double(zoom) - 0.5, fy = (Double(row) + 0.5) / Double(zoom) - 0.5
                    let grain = 1 + rough * (hash(x, y) - 0.5)
                    let across = ((fy - 330) - 0.45 * (fx - 400)) / (1 + 0.45 * 0.45).squareRoot()
                    let along = ((fx - 400) + 0.45 * (fy - 330)) / (1 + 0.45 * 0.45).squareRoot()
                    var c = [0.40, 0.43, 0.46], k = (1 + 0.7 * rough * (hash(x / 3, y / 2) - 0.5)) * (1 + 0.10 * sin(fx / 61 + fy / 83)) * grain, cast = 0.0
                    if abs(across) < 105 && along >= -170 && !(along > 250 && along < 300) {
                        c = [0.62, 0.38, 0.26]
                        k = exp(-round * pow(max(0, (across / 105 + 0.15) / 1.15), 1.5)) * (1 + 0.7 * rough * (hash(x / 6, y / 9) - 0.5)) * grain
                        cast = soft(-(along - (40 + 0.55 * across)))
                        if spot { cast *= soft((pow(along + 60, 2) + pow(across + 20, 2)).squareRoot() - 30) }
                        thing[i] = abs(across) >= 70 ? 2 : along - (40 + 0.55 * across) > 8 ? 4 : 1
                    } else if (abs(across) < 105 && along >= -170) || (across >= 105 && x < 470) || y > 540 {
                        c = [0.012, 0.012, 0.013]
                        k = grain
                        thing[i] = 3
                    } else if both {
                        cast = soft(-(along - (40 + 0.55 * across))) * soft(across + 230)
                    }
                    casts[i] = Float(cast)
                    for ch in 0..<3 {
                        lit[i * 3 + ch] = Float(c[ch] * k)
                        dark[i * 3 + ch] = Float(c[ch] * k * pow(gain[ch], -cast))
                    }
                }
            }
            return (lit, dark, casts, thing)
        }
        /// The picture after a lift planned on `small` (`w` by `h`): its green, or nil where none is found.
        func lifted(_ dark: [Float], zoom: Int, at: (Double, Double), painted: [UInt8]? = nil) -> [Float]? {
            var small = [Float](repeating: 0, count: w * h * 3)
            for row in 0..<h * zoom {
                for column in 0..<w * zoom {
                    let i = row * w * zoom + column, j = row / zoom * w + column / zoom
                    for ch in 0..<3 { small[j * 3 + ch] += dark[i * 3 + ch] / Float(zoom * zoom) }
                }
            }
            var plan: OpaquePointer?, bounds = [Double](repeating: 0, count: 4), learned = [Float](repeating: 0, count: Int(IV_SHADOW_TRANSFER))
            guard iv_shadow_plan_make(small, Int32(w), Int32(h), at.0, at.1, painted, &learned, 0, &plan, &bounds) == 0, let plan else { return nil }
            defer { iv_shadow_plan_free(plan) }
            let n = w * zoom * h * zoom
            var rgba = [Float](repeating: 1, count: n * 4), cover = [UInt8](repeating: 0, count: n)
            for i in 0..<n { for ch in 0..<3 { rgba[i * 4 + ch] = dark[i * 3 + ch] } }
            iv_shadow_plan_apply(plan, &rgba, Int32(w * zoom), Int32(h * zoom), 0, 0, Int32(w * zoom), Int32(h * zoom), &cover)
            return (0..<n).map { rgba[$0 * 4 + 1] * Float(cover[$0]) / 255 + dark[$0 * 3 + 1] * (1 - Float(cover[$0]) / 255) }
        }
        let deep = [3.5, 3.4, 3.0]
        // Painted along its outline, on the arm and on the shirt.
        let two = made(zoom: 1, gain: deep, round: 0.9, grain: 0.2, both: true)
        if let got = lifted(two.dark, zoom: 1, at: (0.42, 0.5), painted: two.cast.map { $0 > 0.3 ? 255 : 0 }) {
            var off = [0.0, 0.0], of = [0.0, 0.0]
            for i in 0..<w * h where two.cast[i] > 0.99 {
                let on = two.thing[i] == 0 ? 0 : 1
                off[on] += Double(abs(log((got[i] + 0.001) / (two.lit[i * 3 + 1] + 0.001)))); of[on] += 1
            }
            check(off[0] / of[0] < 0.1 && off[1] / of[1] < 0.2, String(format: "a shadow painted across an arm and a shirt is lifted on both (off by %.2f on the shirt and %.2f on the arm, of 1.22)", off[0] / of[0], off[1] / of[1]))
        } else { check(false, "a shadow painted across an arm and a shirt is lifted on both: none found") }
        // A spot of sun in it.
        let holed = made(zoom: 1, gain: deep, round: 0.9, grain: 0.2, spot: true)
        if let got = lifted(holed.dark, zoom: 1, at: (0.42, 0.55)) {
            var over = 0, shade = 0.0, of = 0.0
            for i in 0..<w * h where holed.thing[i] != 0 && holed.thing[i] != 3 {
                let e = Double(log(got[i] / holed.lit[i * 3 + 1]))
                if holed.cast[i] < 0.01, e > 0.2 { over += 1 }
                if holed.cast[i] > 0.99 { shade += abs(e); of += 1 }
            }
            check(over < 100 && shade / of < 0.3, String(format: "a spot of sun inside a shadow on an arm isn't lifted again (%d pixels too bright; the shade round it off by %.2f of 1.22)", over, shade / of))
        } else { check(false, "a shadow on an arm with a spot of sun in it is found") }
        // A click on the skin in the sun.
        let faint = made(zoom: 1, gain: [1.75, 1.68, 1.575], round: 0.5, grain: 0.1)
        check(lifted(faint.dark, zoom: 1, at: (0.42, 0.5)) != nil && lifted(faint.dark, zoom: 1, at: (0.6, 0.5)) == nil, "a faint shadow on an arm is found from a click on it, and not from one on the skin in the sun")
        // Laid on a picture larger than the copy.
        let large = made(zoom: 2, gain: [2.6, 2.5, 2.2], round: 1.5, grain: 0)
        if let got = lifted(large.dark, zoom: 2, at: (0.42, 0.5)) {
            var most = 0.0, lit = 0
            for i in 0..<got.count where large.thing[i] == 4 {
                most = max(most, Double(log(got[i] / large.lit[i * 3 + 1]))); lit += 1
            }
            check(most < 0.03 && lit > 10_000, String(format: "no light line is left where a lifted shadow's soft edge ends, on a picture larger than the copy it's found on (%.1f%% at most)", 100 * most))
        } else { check(false, "a shadow on a very round arm in a larger picture is found") }
    }

    /// A shadow on a cheek between a beard and a shirt, found by its edge on the part round a face
    /// (`iv_shadow_plan_make_close`), however that part is framed: Vision's rectangle moves by a few pixels when
    /// something else in the photo has been lifted, and a click that found the shadow before found none then. And a
    /// side as dark, with an edge as soft, that isn't bluer than the lit one is a face in even light: it's left.
    private static func cheekShadowChecks() {
        func hash(_ a: Int, _ b: Int) -> Double {
            var x = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663) &* 0x9E3779B97F4A7C15
            x ^= x >> 29; x &*= 0xBF58476D1CE4E5B9; x ^= x >> 32
            return Double(x % 10_000) / 10_000
        }
        func soft(_ e: Double) -> Double { let t = max(0, min(1, e / 14 + 0.5)); return t * t * (3 - 2 * t) }
        // The picture `side` across from (left, top) on, sunlit or with the cheek in the shade, and how much in it.
        func made(_ side: Int, _ left: Int, _ top: Int, gain: [Double]) -> (lit: [Float], dark: [Float], shade: [Double]) {
            var lit = [Float](repeating: 0, count: side * side * 3), dark = lit, shade = [Double](repeating: 0, count: side * side)
            for row in 0..<side {
                for column in 0..<side {
                    let x = column + left, y = row + top, fx = Double(x), fy = Double(y), grain = 0.94 + 0.12 * hash(x, y)
                    let out = pow((fx - 430) / 235, 2) + pow((fy - 480) / 330, 2), face = out < 1
                    var c = [0.42, 0.44, 0.47], k = (0.9 + 0.2 * hash(x / 4, y / 3)) * grain
                    let bearded = fy > 640 + 30 * sin(fx / 40) || pow((fx - 430) / 95, 2) + pow((fy - 570) / 24, 2) < 1
                        || (x > 612 && y > 380) || (x < 545 && x > 330 && y > 455)
                    if pow((fx - 525) / 72, 2) + pow((fy - 400) / 42, 2) < 1 { c = [0.10, 0.02, 0.02]; k = grain }
                    else if face && bearded { c = [0.50, 0.45, 0.41]; k = (0.55 + 0.9 * hash(x / 3, y / 17)) * grain }
                    else if face { c = [0.66, 0.36, 0.27]; k = (1 - 0.3 * out * out) * (0.95 + 0.1 * hash(x / 7 + 90, y / 7)) * grain }
                    let i = row * side + column, m = face ? soft((fy - 505) - 0.12 * (fx - 560)) * soft(fx - (520 + 0.1 * (fy - 500))) : 0
                    shade[i] = m
                    for ch in 0..<3 {
                        lit[i * 3 + ch] = Float(c[ch] * k)
                        dark[i * 3 + ch] = Float(c[ch] * k * pow(gain[ch], -m))
                    }
                }
            }
            return (lit, dark, shade)
        }
        var missed: [Int] = [], worst = 0.0, before = 0.0, touched = 0
        for (n, side) in stride(from: 856, through: 928, by: 12).enumerated() {
            let left = n * 7 % 23, top = n * 11 % 19
            let (lit, dark, shade) = made(side, left, top, gain: [2.35, 2.15, 2.02])
            var plan: OpaquePointer?, bounds = [Double](repeating: 0, count: 4)
            guard iv_shadow_plan_make_close(dark, Int32(side), Int32(side), (578.5 - Double(left)) / Double(side), (570 - Double(top)) / Double(side), nil, &plan, &bounds) == 0, let plan
            else { missed.append(side); continue }
            var rgba = [Float](repeating: 1, count: side * side * 4), cover = [UInt8](repeating: 0, count: side * side)
            for i in 0..<side * side { for ch in 0..<3 { rgba[i * 4 + ch] = dark[i * 3 + ch] } }
            iv_shadow_plan_apply(plan, &rgba, Int32(side), Int32(side), 0, 0, Int32(side), Int32(side), &cover)
            iv_shadow_plan_free(plan)
            // The cheek's skin, well inside the shade: how far its level is from what it is in the sun.
            var got = 0.0, want = 0.0, was = 0.0
            for y in 540..<600 {
                for x in 560..<600 {
                    let i = (y - top) * side + x - left
                    guard shade[i] > 0.99 else { continue }
                    got += Double(rgba[i * 4 + 1]) * Double(cover[i]) / 255 + Double(dark[i * 3 + 1]) * (1 - Double(cover[i]) / 255)
                    want += Double(lit[i * 3 + 1]); was += Double(dark[i * 3 + 1])
                }
            }
            worst = max(worst, abs(got / want - 1)); before = was / want
            // (And nothing in the sun, the shirt, the beard or the rest of the face, is touched.)
            for i in 0..<side * side where shade[i] == 0 && cover[i] > 2 && abs(rgba[i * 4 + 1] / dark[i * 3 + 1] - 1) > 0.1 { touched += 1 }
        }
        check(missed.isEmpty && worst < 0.2 && touched < 700, String(format: "a shadow on a cheek between a beard and a shirt is lifted however the face is framed (%@its skin within %.0f%% of its level in the sun, from %.0f%% of it; %d pixels in the sun changed)",
                                                    missed.isEmpty ? "" : "none found at \(missed.map(String.init).joined(separator: ", ")) pixels; ", 100 * worst, 100 * before, touched))
        var even: [Int] = []
        for side in [856, 904] {
            let (_, dark, _) = made(side, 7, 11, gain: [2.12, 2.15, 2.2])
            var plan: OpaquePointer?, bounds = [Double](repeating: 0, count: 4)
            if iv_shadow_plan_make_close(dark, Int32(side), Int32(side), 571.5 / Double(side), 559 / Double(side), nil, &plan, &bounds) == 0 { even.append(side) }
            iv_shadow_plan_free(plan)
        }
        check(even.isEmpty, "and a side as dark that's no bluer than the lit one, a face in even light, is left\(even.isEmpty ? "" : ": lifted at \(even)")")
    }

    /// A shadow across a face, as the engine plans one (`iv_shadow_plan_make_face`; finding the face is Vision's
    /// part, and isn't tried here): a made face, skin of one color with some grain, a hard shadow across a third
    /// of it, dark glasses, hair above. The shade comes up near the sunlit skin's level and hue; the sunlit side,
    /// the lenses, the hair and the wall behind stay as they were. The same face evenly lit, and one whose cheek
    /// is only redder, are declined.
    private static func faceShadowChecks() {
        let w = 480, h = 480
        func hash(_ a: Int, _ b: Int) -> Float {
            var x = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663) &* 0x9E3779B97F4A7C15
            x ^= x >> 29; x &*= 0xBF58476D1CE4E5B9; x ^= x >> 32
            return Float(x % 10_000) / 10_000
        }
        let cx = 240.0, cy = 250.0, rx = 110.0, ry = 140.0
        let eyes = [(195.0, 215.0), (285.0, 215.0)], mouth = (240.0, 325.0)
        // (The face made: with dark glasses or with bare eyes; and where the shadow's edge crosses the line of
        // the eyes, the shade to its right.)
        var glasses = true, edge = 275.0
        // (What each pixel is: 0 the wall, 1 skin, 2 a lens, 3 hair, 4 the white of an eye, 5 its iris, 6 lips.)
        func kind(_ x: Int, _ y: Int) -> Int {
            let dx = (Double(x) - cx) / rx, dy = (Double(y) - cy) / ry
            for eye in eyes {
                if glasses { if pow((Double(x) - eye.0) / 34, 2) + pow((Double(y) - eye.1) / 22, 2) < 1 { return 2 } }
                else if pow((Double(x) - eye.0) / 26, 2) + pow((Double(y) - eye.1) / 11, 2) < 1 { return abs(Double(x) - eye.0) < 9 ? 5 : 4 }
            }
            if pow((Double(x) - mouth.0) / 36, 2) + pow((Double(y) - mouth.1) / 10, 2) < 1 { return 6 }
            if dx * dx + dy * dy < 1 { return y < 140 ? 3 : 1 }
            return pow((Double(x) - cx) / 135, 2) + pow((Double(y) - 215) / 150, 2) < 1 && y < 200 ? 3 : 0
        }
        func shaded(_ x: Int, _ y: Int) -> Bool { Double(x) + 0.35 * Double(y - 250) > edge }
        // `shadow`: how dark the shade is, per channel (1 = none). `flush`: instead, that part of the skin only redder.
        func face(shadow: [Float], flush: Bool = false) -> [Float] {
            var px = [Float](repeating: 0, count: w * h * 3)
            for y in 0..<h {
                for x in 0..<w {
                    var c: [Float]
                    switch kind(x, y) {
                    case 1:
                        // (Skin, a little darker toward the face's edge, as a face is.)
                        let dx = (Double(x) - cx) / rx, dy = (Double(y) - cy) / ry
                        let turn = Float(1 - 0.35 * pow(dx * dx + dy * dy, 2))
                        c = [0.62 * turn, 0.36 * turn, 0.27 * turn]
                    case 2: c = [0.02, 0.016, 0.02]
                    case 3: c = [0.05, 0.03, 0.02]
                    case 4: c = [0.50, 0.50, 0.50]
                    case 5: c = [0.05, 0.07, 0.10]
                    case 6: c = [0.50, 0.20, 0.18]
                    default: c = [0.30, 0.27, 0.22]
                    }
                    let grain = 1 + 0.08 * (hash(x, y) - 0.5)
                    let dark = shaded(x, y)
                    for ch in 0..<3 {
                        var v = c[ch] * grain
                        if dark, kind(x, y) != 0 { v *= flush ? [1, 0.55, 0.5][ch] : shadow[ch] }
                        px[(y * w + x) * 3 + ch] = v
                    }
                }
            }
            return px
        }
        let upright: [Double] = [cx / Double(w), cy / Double(h), rx / Double(w), ry / Double(h), eyes[0].0 / Double(w), eyes[0].1 / Double(h),
                                 eyes[1].0 / Double(w), eyes[1].1 / Double(h), mouth.0 / Double(w), mouth.1 / Double(h)]
        // The mean of the picture's green over the pixels of one kind, in the shade or out of it.
        func level(_ rgba: [Float], kind k: Int, shade: Bool) -> Float {
            var sum: Float = 0, count: Float = 0
            for y in stride(from: 150, to: 380, by: 2) {
                for x in stride(from: 110, to: 370, by: 2) where kind(x, y) == k && shaded(x, y) == shade && kind(x - 6, y) == k && kind(x + 6, y) == k && shaded(x - 8, y) == shade && shaded(x + 8, y) == shade {
                    sum += rgba[(y * w + x) * 4 + 1]; count += 1
                }
            }
            return count > 0 ? sum / count : 0
        }
        func filled(_ rgb: [Float]) -> [Float] {
            var rgba = [Float](repeating: 1, count: w * h * 4)
            for i in 0..<(w * h) { for ch in 0..<3 { rgba[i * 4 + ch] = rgb[i * 3 + ch] } }
            return rgba
        }
        // (`painted`: white where it's painted over, and then the point isn't used. `on`: the face, if not upright.)
        func lift(_ rgb: [Float], at point: (Double, Double), painted: [UInt8]? = nil, on: [Double]? = nil) -> [Float]? {
            var plan: OpaquePointer?
            var bounds = [Double](repeating: 0, count: 4), ellipse = on ?? upright
            let status = painted.map { $0.withUnsafeBufferPointer { iv_shadow_plan_make_face(rgb, Int32(w), Int32(h), point.0, point.1, $0.baseAddress, &ellipse, &plan, &bounds) } }
                ?? iv_shadow_plan_make_face(rgb, Int32(w), Int32(h), point.0, point.1, nil, &ellipse, &plan, &bounds)
            guard status == 0, let plan else { return nil }
            defer { iv_shadow_plan_free(plan) }
            var rgba = filled(rgb)
            let before = rgba
            var cover = [UInt8](repeating: 0, count: w * h)
            iv_shadow_plan_apply(plan, &rgba, Int32(w), Int32(h), 0, 0, Int32(w), Int32(h), &cover)
            // (What the plan doesn't cover is the picture as it was.)
            for i in 0..<(w * h) {
                let c = Float(cover[i]) / 255
                for ch in 0..<3 { rgba[i * 4 + ch] = before[i * 4 + ch] * (1 - c) + rgba[i * 4 + ch] * c }
            }
            return rgba
        }
        let dark = face(shadow: [0.30, 0.20, 0.18])
        let was = filled(dark)
        let sun = level(was, kind: 1, shade: false), shade = level(was, kind: 1, shade: true)
        if let got = lift(dark, at: (0.68, 0.6)) {
            let lifted = level(got, kind: 1, shade: true), sunNow = level(got, kind: 1, shade: false)
            check(shade < 0.3 * sun && lifted > 0.55 * sun && lifted < 1.05 * sun && abs(sunNow - sun) < 0.04 * sun,
                  String(format: "a shadow across a face is lifted: the shaded skin from %.2f of the sunlit skin's level to %.2f, the sunlit skin as it was (%.3f, was %.3f)", shade / sun, lifted / sun, sunNow, sun))
            let lens = level(got, kind: 2, shade: true) / max(level(was, kind: 2, shade: true), 1e-6)
            let hair = level(got, kind: 3, shade: true) / max(level(was, kind: 3, shade: true), 1e-6)
            let sunlitHair = level(got, kind: 3, shade: false) / max(level(was, kind: 3, shade: false), 1e-6)
            var wall: Float = 0, at = 0
            for i in 0..<(w * h) where kind(i % w, i / w) == 0 && abs(got[i * 4 + 1] - was[i * 4 + 1]) > wall { wall = abs(got[i * 4 + 1] - was[i * 4 + 1]); at = i }
            // (Hair right beside shaded skin goes up with it, by no more; hair in the sun stays; the wall is a
            // tenth of a stop at most from what it was, and that only at the face's very edge.)
            check(lens < 1.3 && hair < 1.1 * lifted / shade && sunlitHair < 1.15 && wall < 0.03,
                  String(format: "and what isn't skin: a dark lens in the shade stays (%.2f times as bright), the hair beside the shaded skin goes up no more than the skin (%.2f times, the skin %.2f), hair in the sun stays (%.2f), the wall behind stays (changed by %.4f at most, at %d %d)", lens, hair, lifted / shade, sunlitHair, wall, at % w, at / w))
            // The same from a click on the sunlit side.
            if let other = lift(dark, at: (0.4, 0.62)) {
                var most: Float = 0
                for i in 0..<(w * h * 4) { most = max(most, abs(other[i] - got[i])) }
                check(most < 0.03, String(format: "a click on the face's sunlit side does the same as one in its shade (differs by %.3f at most)", most))
            } else {
                check(false, "a click on the sunlit side of a shadowed face")
            }
            // Paint over the whole face, and paint over a small piece of the shade: the face's way too.
            var all = [UInt8](repeating: 0, count: w * h), piece = all
            for y in 0..<h {
                for x in 0..<w {
                    if pow((Double(x) - cx) / (1.1 * rx), 2) + pow((Double(y) - cy) / (1.1 * ry), 2) < 1 { all[y * w + x] = 255 }
                    if pow(Double(x) - 318, 2) + pow(Double(y) - 290, 2) < 22 * 22 { piece[y * w + x] = 255 }
                }
            }
            if let whole = lift(dark, at: (0.5, 0.5), painted: all) {
                let skin = level(whole, kind: 1, shade: true), lit = level(whole, kind: 1, shade: false), glass = level(whole, kind: 2, shade: true) / max(level(was, kind: 2, shade: true), 1e-6)
                check(skin > 0.55 * sun && skin < 1.05 * sun && abs(lit - sun) < 0.04 * sun && glass < 1.3,
                      String(format: "paint over the whole of a shadowed face lifts its shade as a click does (the shaded skin to %.2f of the sunlit skin's level, the sunlit skin %.3f, was %.3f; a lens %.2f times as bright)", skin / sun, lit, sun, glass))
            } else {
                check(false, "paint over the whole of a shadowed face")
            }
            if let part = lift(dark, at: (0.5, 0.5), painted: piece) {
                var under: Float = 0, count: Float = 0, away: Float = 0
                for y in 0..<h {
                    for x in 0..<w where kind(x, y) == 1 {
                        let d = pow(Double(x) - 318, 2) + pow(Double(y) - 290, 2)
                        if d < 14 * 14 { under += part[(y * w + x) * 4 + 1]; count += 1 }
                        if d > 40 * 40 { away = max(away, abs(part[(y * w + x) * 4 + 1] - was[(y * w + x) * 4 + 1])) }
                    }
                }
                under /= max(count, 1)
                check(under > 0.5 * sun && under < 1.05 * sun && away < 0.01,
                      String(format: "a small piece of a face's shadow painted over is lifted the same way (to %.2f of the sunlit skin's level under the paint; changed by %.4f at most away from it)", under / sun, away))
            } else {
                check(false, "a small piece of a face's shadow painted over")
            }
        } else {
            check(false, "plan a lift for a shadow across a face")
        }
        check(lift(face(shadow: [1, 1, 1]), at: (0.5, 0.6)) == nil && lift(face(shadow: [1, 1, 1], flush: true), at: (0.68, 0.6)) == nil,
              "a face evenly lit is declined as a face's shadow, and so is one whose cheek is only redder")
        // A click on a dark lens: the face's shadow all the same (or nothing), never the lens.
        do {
            let onLens = lift(dark, at: (eyes[1].0 / Double(w), eyes[1].1 / Double(h)))
            let lens = onLens.map { level($0, kind: 2, shade: true) / max(level(was, kind: 2, shade: true), 1e-6) } ?? 1
            let skin = onLens.map { level($0, kind: 1, shade: true) } ?? 0
            check((onLens == nil || (lens < 1.3 && skin > 0.55 * sun)) && lift(face(shadow: [1, 1, 1]), at: (eyes[0].0 / Double(w), eyes[0].1 / Double(h))) == nil,
                  String(format: "a click on a dark lens of a shadowed face lifts the face's shadow or nothing, not the lens (%@; the lens %.2f times as bright), and nothing on an evenly lit face", onLens == nil ? "nothing" : "the shadow", lens))
        }
        // What painting mustn't do: hair painted over on an evenly lit face isn't shade, nor is sunlit skin.
        do {
            let even = face(shadow: [1, 1, 1])
            var hair = [UInt8](repeating: 0, count: w * h), cheek = hair
            for y in 0..<h {
                for x in 0..<w {
                    if kind(x, y) == 3, y > 100, y < 140 { hair[y * w + x] = 255 }
                    if pow(Double(x) - 200, 2) + pow(Double(y) - 290, 2) < 30 * 30 { cheek[y * w + x] = 255 }
                }
            }
            let onHair = lift(even, at: (0.5, 0.5), painted: hair) == nil, onSkin = lift(even, at: (0.5, 0.5), painted: cheek) == nil, onLit = lift(dark, at: (0.5, 0.5), painted: cheek) == nil
            check(onHair && onSkin && onLit,
                  "paint over the hair of an evenly lit face lifts nothing\(onHair ? "" : " (it did)"), nor paint over sunlit skin on that face\(onSkin ? "" : " (it did)") or a shadowed one\(onLit ? "" : " (it did)")")
        }
        // A shallow shadow, which a click declines, painted over: the skin under the paint comes up, not the hair.
        do {
            let shallow = face(shadow: [0.6, 0.5, 0.48])
            let before = filled(shallow)
            var shade = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w where shaded(x, y) && kind(x, y) != 0 { shade[y * w + x] = 255 } }
            let click = lift(shallow, at: (0.68, 0.6))
            if let got = lift(shallow, at: (0.5, 0.5), painted: shade) {
                let skin = level(got, kind: 1, shade: true), hair = level(got, kind: 3, shade: true) / max(level(before, kind: 3, shade: true), 1e-6)
                // (Hair in the same shadow, against the skin, goes up about as the skin does: no more than that.)
                check(click == nil && skin > 0.66 * sun && skin < 1.02 * sun && hair < 1.2 * skin / max(level(before, kind: 1, shade: true), 1e-6),
                      String(format: "a shallow shadow across a face is declined on a click and lifted when painted over (the shaded skin from %.2f of the sunlit skin's level to %.2f; the hair in it %.2f times as bright)", level(before, kind: 1, shade: true) / sun, skin / sun, hair))
            } else {
                check(false, "a shallow shadow across a face, painted over")
            }
        }
        // Shade lit by an open sky, bluer than the sun's side where the first was redder.
        let skyLit = face(shadow: [0.19, 0.22, 0.28])
        if let got = lift(skyLit, at: (0.68, 0.6)) {
            let before = filled(skyLit)
            let lifted = level(got, kind: 1, shade: true), lens = level(got, kind: 2, shade: false) / max(level(before, kind: 2, shade: false), 1e-6)
            check(lifted > 0.55 * sun && lifted < 1.05 * sun && lens < 1.3,
                  String(format: "a bluer shadow across a face is lifted too (the shaded skin to %.2f of the sunlit skin's level; a lens in the sun %.2f times as bright)", lifted / sun, lens))
        } else {
            check(false, "a bluer shadow across a face")
        }
        // Bare eyes and lips in the shade go up with the skin round them. (The shadow farther across, over an eye.)
        glasses = false; edge = 250
        let bare = face(shadow: [0.30, 0.20, 0.18])
        if let got = lift(bare, at: (0.68, 0.6)) {
            let before = filled(bare)
            func rise(_ k: Int) -> Float { level(got, kind: k, shade: true) / max(level(before, kind: k, shade: true), 1e-6) }
            let skin = rise(1), white = rise(4), iris = rise(5), lips = rise(6), litLips = level(got, kind: 6, shade: false) / max(level(before, kind: 6, shade: false), 1e-6)
            check(skin > 2 && iris > 0.6 * skin && iris < 1.3 * skin && lips > 0.6 * skin && lips < 1.3 * skin && white > 1.5 && white < 1.3 * skin && litLips < 1.25,
                  String(format: "a bare eye and lips in a face's shadow go up with the skin round them (the skin %.2f times as bright, the iris %.2f, the white of the eye %.2f, the lips %.2f; the lips' sunlit half %.2f)", skin, iris, white, lips, litLips))
            // The same face on its side (the picture turned a quarter): the same lift.
            var turned = [Float](repeating: 0, count: w * h * 3)
            for y in 0..<h { for x in 0..<w { for ch in 0..<3 { turned[(y * w + x) * 3 + ch] = bare[(x * w + y) * 3 + ch] } } }
            // (Its radii are across the face and down it, whichever way it's turned.)
            let sideways = [upright[1], upright[0], upright[2], upright[3], upright[5], upright[4], upright[7], upright[6], upright[9], upright[8]]
            if let other = lift(turned, at: (0.6, 0.68), on: sideways) {
                var most: Float = 0, sum: Float = 0
                for y in 0..<h { for x in 0..<w { let d = abs(other[(y * w + x) * 4 + 1] - got[(x * w + y) * 4 + 1]); most = max(most, d); sum += d } }
                // (Not to the pixel: the engine's smoothing isn't the same along a row as down a column.)
                check(sum / Float(w * h) < 0.005, String(format: "the same face on its side is lifted the same (differs by %.4f on average, %.3f at most)", sum / Float(w * h), most))
            } else {
                check(false, "a shadowed face on its side")
            }
        } else {
            check(false, "plan a lift for a shadow across a face with bare eyes")
        }
    }

    /// Select Object's selection: what's painted is added or taken away exactly, a circled area is taken whole,
    /// what Vision finds changes only what it changed, each step can be taken back, and the selection shows three
    /// ways. Opened again it starts from what's cut out or adjusted (a selection goes onto the picture as shown
    /// and back); an object's cutout outlasts a relaunch; and Adjust Objects' Edit Selection gives an object
    /// another selection and keeps its adjustments. (`AOK_SELFTEST_ONLY=select` runs just these.)
    private static func selectionChecks(decodedByName: [String: DecodedImage], out: URL) async {
        let w = 400, h = 300
        func block(_ rect: CGRect, value: UInt8 = 255) -> [UInt8] {
            (0..<(w * h)).map { rect.contains(CGPoint(x: Double($0 % w) + 0.5, y: Double($0 / w) + 0.5)) ? value : 0 }
        }

        // Painting: exactly what's painted, in or out; a circled area whole.
        var s = ObjectSelection(width: w, height: h)
        check(s.isEmpty && !s.canUndo, "nothing is selected to begin with")
        let across = [CGPoint(x: 100, y: 150), CGPoint(x: 300, y: 150)]
        s.paint(across, diameter: 40, subtract: false)
        let expected = (200.0 * 40 + Double.pi * 400) / Double(w * h)
        check(s.value(x: 200, y: 150) == 255 && s.value(x: 200, y: 167) == 255 && s.value(x: 200, y: 173) == 0 && s.value(x: 85, y: 150) == 255
              && s.value(x: 76, y: 150) == 0 && abs(s.coverage - expected) < 0.002,
              "painting adds what's painted and no more (\(String(format: "%.4f", s.coverage)) of the picture, \(String(format: "%.4f", expected)) painted)")
        let painted = s.mask
        check(!s.paint(across, diameter: 30, subtract: false) && s.mask == painted, "painting over what's selected already changes nothing, and isn't a step")
        s.paint([CGPoint(x: 200, y: 100), CGPoint(x: 200, y: 200)], diameter: 20, subtract: true)
        check(s.value(x: 200, y: 150) == 0 && s.value(x: 195, y: 150) == 0 && s.value(x: 215, y: 150) == 255 && s.value(x: 120, y: 150) == 255,
              "painting with ⌥ takes away what's painted and no more")
        var circled = ObjectSelection(width: w, height: h)
        let ring = (0...40).map { i -> CGPoint in
            let a = Double(i) / 40 * 2 * Double.pi
            return CGPoint(x: 200 + 70 * cos(a), y: 150 + 70 * sin(a))
        }
        circled.paint(ring, diameter: 8, subtract: false)
        var line = ObjectSelection(width: w, height: h)
        line.paint(Array(ring.prefix(20)), diameter: 8, subtract: false)
        check(circled.value(x: 200, y: 150) == 255 && circled.value(x: 200, y: 60) == 0 && line.value(x: 200, y: 150) == 0,
              "circling something takes all of it; a stroke that doesn't come round takes only what it covers")

        // What Vision finds changes the selection only where its result changed.
        let left = CGRect(x: 40, y: 60, width: 120, height: 180), right = CGRect(x: 240, y: 60, width: 100, height: 100)
        var r = ObjectSelection(width: w, height: h)
        r.refine(block(left), adding: CGPoint(x: 0.25, y: 0.5), exclude: false)
        r.paint([CGPoint(x: 200, y: 260), CGPoint(x: 220, y: 260)], diameter: 20, subtract: false)        // painted in, outside it
        r.paint([CGPoint(x: 60, y: 80), CGPoint(x: 80, y: 80)], diameter: 16, subtract: true)              // painted out of it
        let lessLeft = CGRect(x: 40, y: 60, width: 120, height: 120)                                       // (its bottom third left out)
        let both = zip(block(lessLeft), block(right)).map { max($0, $1) }
        r.refine(both, adding: CGPoint(x: 0.72, y: 0.63), exclude: false)
        check(r.value(x: 100, y: 120) == 255 && r.value(x: 290, y: 110) == 255 && r.value(x: 100, y: 220) == 0,
              "a later click adds what it finds and takes away what it no longer does")
        check(r.value(x: 210, y: 260) == 255 && r.value(x: 70, y: 80) == 0 && r.included.count == 2 && r.marks.count == 2,
              "and what was painted in, or out, stays as painted")
        var soft = ObjectSelection(width: w, height: h)
        soft.refine(block(left, value: 128), adding: CGPoint(x: 0.25, y: 0.5), exclude: false)
        soft.refine(block(left, value: 200), adding: CGPoint(x: 0.3, y: 0.5), exclude: false)
        soft.paint([CGPoint(x: 100, y: 150)], diameter: 30, subtract: false)
        check(soft.value(x: 60, y: 100) == 200 && soft.value(x: 100, y: 150) == 255, "a soft edge stays as soft as it was found (\(soft.value(x: 60, y: 100)) of 255)")

        // An object found on its own (before macOS 27, or to take away with nothing clicked yet).
        var t = ObjectSelection(width: w, height: h)
        t.take(block(left), subtract: false, at: CGPoint(x: 0.25, y: 0.5))
        let unchanged = t.take(block(left), subtract: false, at: CGPoint(x: 0.25, y: 0.5))
        t.take(block(right), subtract: false, at: CGPoint(x: 0.72, y: 0.63))
        t.take(block(left), subtract: true, at: CGPoint(x: 0.25, y: 0.5))
        check(!unchanged && t.value(x: 100, y: 120) == 0 && t.value(x: 290, y: 110) == 255 && t.marks.map(\.added) == [true, true, false],
              "clicked objects add up, and ⌥-clicking one takes it away again")

        // Steps: each taken back and made again exactly; a new one after taking some back starts from there.
        var u = ObjectSelection(width: w, height: h)
        var history: [[UInt8]] = [u.mask]
        u.refine(block(left), adding: CGPoint(x: 0.25, y: 0.5), exclude: false); history.append(u.mask)
        u.paint(across, diameter: 30, subtract: false); history.append(u.mask)
        u.paint([CGPoint(x: 100, y: 100), CGPoint(x: 100, y: 200)], diameter: 24, subtract: true); history.append(u.mask)
        u.clear(); history.append(u.mask)
        var back = true
        for i in stride(from: history.count - 2, through: 0, by: -1) { back = back && u.undo() && u.mask == history[i] }
        let atStart = !u.canUndo && u.isEmpty && u.included.isEmpty && u.marks.isEmpty
        var forward = true
        for i in 1..<history.count { forward = forward && u.redo() && u.mask == history[i] }
        check(back && atStart && forward && !u.canRedo && u.isEmpty, "⌘Z takes back each click, stroke and Clear exactly, and ⇧⌘Z makes them again")
        u.undo(); u.undo()
        u.paint([CGPoint(x: 350, y: 30)], diameter: 20, subtract: false)
        check(!u.canRedo && u.value(x: 350, y: 30) == 255 && u.value(x: 100, y: 100) == 255 && u.included.count == 1,
              "a new step after taking some back goes on from there")
        // Clear: there while a click is still in play (one that left everything out), and it starts over, which
        // ⌘Z takes back too.
        var c = ObjectSelection(width: w, height: h)
        c.take(block(left), subtract: false, at: CGPoint(x: 0.25, y: 0.5))
        c.take(block(left), subtract: true, at: CGPoint(x: 0.25, y: 0.5))
        let inPlay = c.isEmpty && !c.isBlank && !c.startedOver
        c.clear()
        let cleared = c.isBlank && c.startedOver && c.marks.isEmpty
        c.undo()
        check(inPlay && cleared && !c.isBlank && !c.startedOver && c.marks.count == 2,
              "Clear has something to do while clicks are in play, starts the selection over, and is taken back like any step")

        // Showing it: the rest gray and dark with a line around the selection; the selection tinted; or alone.
        func rgba(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        var colors = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) { colors[i * 4] = 200; colors[i * 4 + 1] = UInt8(60 + (i % w) / 4); colors[i * 4 + 2] = 40 }
        var sel = ObjectSelection(width: w, height: h)
        sel.take(block(left), subtract: false, at: CGPoint(x: 0.25, y: 0.5))
        if let ctx = CGContext(data: &colors, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
           let picture = ctx.makeImage(), let mask = sel.image,
           let dimmed = ObjectSelection.shown(picture, mask: mask, look: .dimmed), let tinted = ObjectSelection.shown(picture, mask: mask, look: .tinted),
           let alone = ObjectSelection.shown(picture, mask: mask, look: .alone) {
            let (po, pd, pt, pa) = (rgba(picture), rgba(dimmed), rgba(tinted), rgba(alone))
            func px(_ p: [UInt8], _ x: Int, _ y: Int) -> (Int, Int, Int, Int) { let i = (y * w + x) * 4; return (Int(p[i]), Int(p[i + 1]), Int(p[i + 2]), Int(p[i + 3])) }
            func near(_ a: (Int, Int, Int, Int), _ b: (Int, Int, Int, Int)) -> Bool { abs(a.0 - b.0) <= 3 && abs(a.1 - b.1) <= 3 && abs(a.2 - b.2) <= 3 }
            let inside = (100, 150), outside = (300, 220), edge = (40, 150)
            func oi_g(_ p: [UInt8], _ x: Int, _ y: Int) -> Int { Int(p[(y * w + x) * 4 + 1]) }
            let o = px(pd, outside.0, outside.1), original = px(po, outside.0, outside.1)
            check(near(px(pd, inside.0, inside.1), px(po, inside.0, inside.1)) && abs(o.0 - o.1) <= 3 && abs(o.1 - o.2) <= 3 && o.0 < original.0 * 3 / 4,
                  "Dimmed shows the selection as it is and the rest gray and dark (\(original.0),\(original.1),\(original.2) → \(o.0),\(o.1),\(o.2))")
            // (At this size the line is two pixels of the edge, a little of the picture showing through them.)
            let e0 = px(pd, edge.0, edge.1), e1 = px(pd, edge.0 - 1, edge.1), halo = px(pd, edge.0 - 3, edge.1)
            check(min(e0.0, e0.1, e0.2) > 170 && min(e1.0, e1.1, e1.2) > 170 && halo.0 < o.0 - 8,
                  "with a white line around the selection, dark outside it (\(e1.1) and \(e0.1) on its edge, where the picture is \(oi_g(po, edge.0, edge.1)) and the rest \(o.1); \(halo.1) just outside)")
            let ti = px(pt, inside.0, inside.1), oi = px(po, inside.0, inside.1)
            check(ti.2 > oi.2 + 40 && ti.0 < oi.0 - 20 && near(px(pt, outside.0, outside.1), original), "Tinted tints the selection and leaves the rest as it is")
            let ai = px(pa, inside.0, inside.1)
            check(ai.3 == 255 && near(ai, oi) && px(pa, outside.0, outside.1).3 == 0, "Alone shows the selection and nothing else")
        } else {
            check(false, "show a selection")
        }

        // A selection goes onto the image's own pixels (where a cutout is kept) and back onto the picture as it's
        // shown, to start from when Select Object opens again: turned, flipped, straightened, tilted, cropped.
        if let fox = decodedByName["Red Fox.heic"] {
            let quad = Quad(topLeft: CGPoint(x: 0.04, y: 0.95), topRight: CGPoint(x: 0.92, y: 0.98),
                            bottomRight: CGPoint(x: 0.96, y: 0.06), bottomLeft: CGPoint(x: 0.03, y: 0.02))
            let shapes: [(String, (inout EditState) -> Void)] = [
                ("as taken", { _ in }),
                ("turned right and cropped", { $0.quarterTurns = 1; $0.crop = CGRect(x: 0.05, y: 0.08, width: 0.9, height: 0.8) }),
                ("turned left and flipped", { $0.quarterTurns = 3; $0.flipHorizontal = true }),
                ("straightened and cropped", { $0.straighten = 6; $0.crop = CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.85) }),
                ("tilted", { $0.vertical = 9; $0.horizontal = -6; $0.straighten = 2 }),
                ("corrected and turned over", { $0.perspective = quad; $0.quarterTurns = 2 }),
            ]
            var worst = 1.0, worstName = ""
            for (name, shape) in shapes {
                var e = EditState()
                shape(&e)
                let full = EditRenderer.shared.outputSize(fox, edits: e)
                let scale = 512 / max(full.width, full.height)
                let sw = Int((full.width * scale).rounded()), sh = Int((full.height * scale).rounded())
                // An L in the middle of the picture as shown (so a turn the wrong way shows).
                var shape = ObjectSelection(width: sw, height: sh)
                let a = CGRect(x: Double(sw) * 0.3, y: Double(sh) * 0.25, width: Double(sw) * 0.15, height: Double(sh) * 0.5)
                let b = CGRect(x: Double(sw) * 0.3, y: Double(sh) * 0.6, width: Double(sw) * 0.4, height: Double(sh) * 0.15)
                shape.take((0..<(sw * sh)).map { i in
                    let p = CGPoint(x: Double(i % sw) + 0.5, y: Double(i / sw) + 0.5)
                    return a.contains(p) || b.contains(p) ? 255 : 0
                }, subtract: false, at: .zero)
                guard let mask = shape.image else { continue }
                let source = EditRenderer.shared.sourceMask(mask, shownWith: e, size: fox.pixelSize)
                let again = ObjectSelection.bytes(of: EditRenderer.shared.shownMask(source, shownWith: e, size: fox.pixelSize), width: sw, height: sh)
                var both = 0, either = 0
                for i in 0..<(sw * sh) {
                    let x = shape.mask[i] > 127, y = again[i] > 127
                    if x && y { both += 1 }
                    if x || y { either += 1 }
                }
                let overlap = either > 0 ? Double(both) / Double(either) : 0
                if overlap < worst { worst = overlap; worstName = name }
            }
            check(worst > 0.96, "a selection kept on the image comes back where it was on the picture as shown (at worst \(String(format: "%.3f", worst)) the same\(worstName.isEmpty ? "" : ", " + worstName))")
            // And it's the right way round: what's down the image's left side is along the top of the picture turned right.
            var turnedRight = EditState()
            turnedRight.quarterTurns = 1
            if let strip = ObjectSelection.image(block(CGRect(x: 40, y: 60, width: 80, height: 180)), width: w, height: h) {
                let over = ObjectSelection.bytes(of: EditRenderer.shared.shownMask(strip, shownWith: turnedRight, size: CGSize(width: w, height: h)), width: h, height: w)
                func at(_ x: Double, _ y: Double) -> UInt8 { over[Int(y * Double(w)) * h + Int(x * Double(h))] }
                check(over.count == w * h && at(0.5, 0.2) == 255 && at(0.2, 0.5) == 0 && at(0.5, 0.8) == 0 && at(0.1, 0.2) == 0,
                      "and the right way round on a turned picture")
            }
            // Touching up a selection on a cropped picture keeps what it had outside the crop (a person cut out, the
            // picture cropped to head and shoulders, a strand of hair painted in: the rest of them stays selected).
            let top = CGRect(x: 40, y: 20, width: 120, height: 80), bottom = CGRect(x: 240, y: 200, width: 120, height: 80)
            var halved = EditState()
            halved.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5)
            let size = CGSize(width: w, height: h)
            if let whole = ObjectSelection.image(zip(block(top), block(bottom)).map { max($0, $1) }, width: w, height: h) {
                var seen = ObjectSelection(width: w, height: h / 2,
                                           mask: ObjectSelection.bytes(of: EditRenderer.shared.shownMask(whole, shownWith: halved, size: size), width: w, height: h / 2))
                let shownBefore = seen.coverage
                seen.paint([CGPoint(x: 200, y: 75)], diameter: 30, subtract: false)
                if let touched = seen.image {
                    func source(_ outside: CIImage?) -> [UInt8] {
                        ObjectSelection.bytes(of: EditRenderer.shared.sourceMask(touched, shownWith: halved, size: size, outside: outside), width: w, height: h)
                    }
                    let kept = source(whole), dropped = source(nil)
                    func at(_ p: [UInt8], _ r: CGRect) -> Int { Int(p[Int(r.midY) * w + Int(r.midX)]) }
                    let dot = kept.filter { $0 > 127 }.count - (block(top) + block(bottom)).filter { $0 > 127 }.count
                    check(shownBefore > 0.02 && at(kept, top) == 255 && at(kept, bottom) == 255 && at(dropped, top) + at(dropped, bottom) == 255
                          && dot > 500 && dot < 900,
                          "touching up a selection on a cropped picture keeps what it had outside the crop (and adds the \(dot) pixels painted in)")
                }
            }

            // Really: the fox clicked, part of it painted out (as a click might have missed it) and painted back in.
            let small = VisionServices.downscaledSync(fox.cgImage, maxDimension: 1024)
            if let found = try? await VisionServices.instanceMask(for: small, at: CGPoint(x: 0.75, y: 0.5)) {
                var f = ObjectSelection(width: small.width, height: small.height)
                f.take(ObjectSelection.bytes(of: found, width: small.width, height: small.height), subtract: false, at: CGPoint(x: 0.75, y: 0.5))
                let whole = f.coverage
                let cx = Double(small.width) * 0.75, cy = Double(small.height) * 0.5
                let missed = [CGPoint(x: cx - 30, y: cy), CGPoint(x: cx + 30, y: cy)]
                f.paint(missed, diameter: 60, subtract: true)
                let less = f.coverage
                f.paint(missed, diameter: 64, subtract: false)
                check(whole > 0.05 && whole < 0.7 && less < whole - 0.003 && abs(f.coverage - whole) < 0.002 && f.value(x: Int(cx), y: Int(cy)) == 255,
                      "a part a click missed is painted back in (the fox: \(String(format: "%.3f", whole)) of the picture, \(String(format: "%.3f", less)) with a part missing, \(String(format: "%.3f", f.coverage)) painted back)")

                // Cut out: kept in a file as well, so the picture is still cut out after a relaunch; pending edits drop
                // a cutout whose selection is gone.
                if let mask = f.image {
                    let id = MaskStore.shared.keepObjectMask(EditRenderer.shared.sourceMask(mask, shownWith: EditState(), size: fox.pixelSize), size: fox.pixelSize)
                    var cut = EditState()
                    cut.cutout = .object(id)
                    let kept = SelectionStore.load(SelectionStore.cutoutURL(id).path).map { ObjectSelection.bytes(of: $0, width: small.width, height: small.height) }
                    var differing = 0
                    if let kept { for i in 0..<kept.count where abs(Int(kept[i]) - Int(f.mask[i])) > 40 { differing += 1 } }
                    check(kept != nil && Double(differing) / Double(f.mask.count) < 0.004,
                          "a cutout's selection is kept in a file (\(differing) of \(f.mask.count) pixels differ)")
                    var elsewhere = EditState()
                    elsewhere.cutout = .object(UUID())
                    check(cut.referencedFilesExist && !elsewhere.referencedFilesExist,
                          "a cutout whose selection isn't on this Mac (an edit from another Mac, in Photos) isn't taken for one that can be opened")
                    if let image = EditRenderer.shared.renderSync(fox, edits: cut, maxDimension: 512)?.image {
                        let px = rgba(image)
                        func alpha(_ x: Double, _ y: Double) -> Int { Int(px[(Int(y * Double(image.height)) * image.width + Int(x * Double(image.width))) * 4 + 3]) }
                        check(alpha(0.75, 0.5) == 255 && alpha(0.1, 0.1) == 0, "cutting out keeps the selection and nothing else")
                    }
                    let fm = FileManager.default
                    let file = out.appendingPathComponent("select-pending.heic").standardizedFileURL
                    try? fm.removeItem(at: file)
                    try? fm.copyItem(at: fox.url, to: file)
                    let storeURL = out.appendingPathComponent("SelectPendingEdits.json")
                    try? fm.removeItem(at: storeURL)
                    let store = PendingEdits(fileURL: storeURL)
                    let modDate = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    var pending = cut
                    pending.exposure = 0.25
                    store.set(pending, for: file, modificationDate: modDate)
                    store.flush()
                    let keptPaths = PendingEdits(fileURL: storeURL).selectionPaths
                    let restored = PendingEdits(fileURL: storeURL).restore(in: out, recursive: false, restrictedTo: [file])[file]
                    try? fm.removeItem(at: SelectionStore.cutoutURL(id))
                    let without = PendingEdits(fileURL: storeURL).restore(in: out, recursive: false, restrictedTo: [file])[file]
                    check(restored?.cutout == .object(id) && keptPaths.contains(SelectionStore.cutoutURL(id).path) && without?.cutout == nil && without?.exposure == 0.25,
                          "an object's cutout is still there after a relaunch, and dropped only if its selection is gone")
                    try? fm.removeItem(at: storeURL)
                    try? fm.removeItem(at: file)
                }
            } else {
                check(false, "find the fox under a click")
            }

            // macOS 27: the clicks are worked out together. One to leave part of the fox out changes what Vision
            // found there, and leaves what was painted in and out as it was; ⌘Z takes it back exactly.
            if #available(macOS 27, *) {
                let click = CGPoint(x: 0.75, y: 0.5), legs = CGPoint(x: 0.69, y: 0.22)
                let sw = small.width, sh = small.height
                if let one = try? await VisionServices.objectMask(for: small, included: [click], excluded: []) {
                    var j = ObjectSelection(width: sw, height: sh)
                    j.refine(ObjectSelection.bytes(of: one, width: sw, height: sh), adding: click, exclude: false)
                    let whole = j.coverage
                    j.paint([CGPoint(x: 40, y: 40)], diameter: 40, subtract: false)                                       // in, far from it
                    j.paint([CGPoint(x: Double(sw) * 0.75, y: Double(sh) * 0.5)], diameter: 30, subtract: true)          // out of its middle
                    let before = j.mask
                    if let two = try? await VisionServices.objectMask(for: small, included: [click], excluded: [legs]) {
                        j.refine(ObjectSelection.bytes(of: two, width: sw, height: sh), adding: legs, exclude: true)
                        let after = j.coverage
                        let kept = j.value(x: 40, y: 40) == 255 && j.value(x: Int(Double(sw) * 0.75), y: Int(Double(sh) * 0.5)) == 0
                        let lists = j.included.count == 1 && j.excluded.count == 1 && j.marks.map(\.added) == [true, false]
                        j.undo()
                        check(whole > 0.05 && whole < 0.7 && kept && lists && after < whole + 0.01 && j.mask == before && j.excluded.isEmpty,
                              "on macOS 27 a click to leave part out refines what was found and leaves what was painted alone (the fox \(String(format: "%.3f", whole)) of the picture, then \(String(format: "%.3f", after)))")
                    } else {
                        check(false, "refine a selection with a click to leave out (macOS 27)")
                    }
                } else {
                    print("  • iterative segmentation unavailable: the clicks worked out together aren't checked")
                }
            }
        } else {
            check(false, "Red Fox test image")
        }

        // Adjust Objects' Edit Selection: the object gets another selection and keeps its adjustments; it's a step
        // that ⌘Z takes back; Cancel leaves the selection as it was.
        let fm = FileManager.default
        let folder = out.appendingPathComponent("edit-selection")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("Gray.png").standardizedFileURL
        var gray = [UInt8](repeating: 128, count: w * h * 4)
        for i in 0..<(w * h) { gray[i * 4 + 3] = 255 }
        if let ctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
           let image = ctx.makeImage(),
           (try? ImageWriter.write(image, to: photo, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
           let first = ObjectSelection.image(block(left), width: w, height: h), let second = ObjectSelection.image(block(right), width: w, height: h) {
            let model = ViewerModel()
            model.openFolder(folder, selecting: photo)
            model.select(photo)
            for _ in 0..<100 where model.decoded?.url != photo { try? await Task.sleep(for: .milliseconds(50)) }
            let size = CGSize(width: w, height: h)
            model.beginAdjustingObjects()
            try? model.adjustSelection(first, of: photo, size: size)
            if let target = model.adjustTarget {
                model.changeObjects { $0.setLocalValue(\.exposure, 1, of: target.id, mask: target.mask) }
                model.editSelection(of: target)
                check(model.activeTool == .selectToAdjust && model.selectionEdit == target, "Edit Selection… opens Select Object on the object being adjusted")
                model.cancelSelectingToAdjust()
                check(model.activeTool == .adjustObjects && model.selectionEdit == nil && model.adjustTarget == target, "Cancel there goes back to it as it was")
                model.editSelection(of: target)
                try? model.replaceSelection(of: target, with: second, size: size)
                let now = model.currentEdits.localAdjustments?.first
                check(model.activeTool == .adjustObjects && model.selectionEdit == nil && model.adjustTarget?.id == target.id
                      && now?.id == target.id && now?.exposure == 1 && now?.mask != target.mask && model.adjustTarget?.mask == now?.mask
                      && model.currentEdits.localAdjustments?.count == 1,
                      "Done there gives the object the new selection and keeps its adjustments")
                if let d = model.decoded, let rendered = EditRenderer.shared.renderSync(d, edits: model.currentEdits, maxDimension: nil)?.image, rendered.width == w {
                    let px = rgba(rendered)
                    func green(_ x: Int, _ y: Int) -> Int { Int(px[(y * w + x) * 4 + 1]) }
                    check(green(290, 110) > 160 && abs(green(100, 150) - 128) <= 2, "what's adjusted is what's selected now (\(green(290, 110))), not what was (\(green(100, 150)))")
                }
                model.undoObjectChange()
                let undone = model.currentEdits.localAdjustments?.first?.mask == target.mask && model.adjustTarget?.mask == target.mask
                model.redoObjectChange()
                check(undone && model.currentEdits.localAdjustments?.first?.mask == now?.mask && model.adjustTarget?.mask == now?.mask,
                      "⌘Z takes the new selection back, and ⇧⌘Z gives it again")
                model.cancelAdjustingObjects()
            } else {
                check(false, "select an object to adjust")
            }
        } else {
            check(false, "make the picture for Edit Selection")
        }
    }

    /// The zoom a tool takes from the viewer and hands on (`ViewZoom`): the same picture as large on screen with
    /// the same point of it in the middle, in a view of another size; Fit stays Fit; not onto another shape.
    /// (`AOK_SELFTEST_ONLY=zoom` runs just these.)
    private static func viewZoomChecks() {
        // A 4:3 picture fitted in one tool's view, zoomed in 3× and moved.
        let viewport = CGSize(width: 860, height: 660)
        let fitted = CGRect(x: 30, y: 30, width: 800, height: 600)
        let zoom: CGFloat = 3, pan = CGSize(width: -200, height: 120)
        let carried = ViewZoom(zoom: zoom, pan: pan, fitted: fitted, viewport: viewport)
        let back = carried.zoomAndPan(fitted: fitted, viewport: viewport, maxZoom: 16)
        let same = back.map { abs($0.zoom - zoom) < 1e-9 && abs($0.pan.width - pan.width) < 1e-9 && abs($0.pan.height - pan.height) < 1e-9 } ?? false
        // Where the picture's point under the view's middle is, in the first view (0…1 from its top left).
        let w = fitted.width * zoom, h = fitted.height * zoom
        let minX = fitted.midX - w / 2 + pan.width, minY = fitted.midY - h / 2 + pan.height
        let middle = CGPoint(x: (viewport.width / 2 - minX) / w, y: (viewport.height / 2 - minY) / h)
        // In a wider, lower view the picture fits smaller: it's as wide on screen, and that point is in the middle.
        let other = CGSize(width: 1200, height: 560)
        let otherFitted = CGRect(x: 30 + (1140 - 500 * 4 / 3) / 2, y: 30, width: 500 * 4 / 3, height: 500)
        var there = false
        if let t = carried.zoomAndPan(fitted: otherFitted, viewport: other, maxZoom: 16) {
            let ow = otherFitted.width * t.zoom, oh = otherFitted.height * t.zoom
            let oMinX = otherFitted.midX - ow / 2 + t.pan.width, oMinY = otherFitted.midY - oh / 2 + t.pan.height
            let at = CGPoint(x: oMinX + middle.x * ow, y: oMinY + middle.y * oh)
            there = abs(ow - w) < 1e-6 && abs(at.x - other.width / 2) < 1e-6 && abs(at.y - other.height / 2) < 1e-6
        }
        let fit = ViewZoom(zoom: 1, pan: .zero, fitted: fitted, viewport: viewport)
        let fitBack = fit.zoomAndPan(fitted: otherFitted, viewport: other, maxZoom: 16)
        let fitStays = fit.width == nil && fitBack?.zoom == 1 && fitBack?.pan == .zero
        let otherShape = carried.zoomAndPan(fitted: CGRect(x: 30, y: 30, width: 600, height: 600), viewport: viewport, maxZoom: 16) == nil
        check(same && there && fitStays && otherShape,
              "a zoom handed between the viewer and the tools shows the picture as large on screen with the same point in the middle, in a view of another size; Fit stays Fit, and a picture of another shape isn't zoomed")

        // The viewer's side, on real canvases: one zoomed in on the picture's upper left hands that on; another, of
        // another size, shown it has the same point in its middle at the same size on screen; and the copy a tool's
        // Done shows in the picture's place opens at that zoom, where any other picture opens fitted.
        let pixels = CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        func display(_ name: String, _ revision: Int, width: CGFloat = 1200, height: CGFloat = 900, placeholder: Bool = false) -> DisplayImage {
            DisplayImage(url: URL(fileURLWithPath: "/zoom-check/\(name).png"), image: pixels, logicalSize: CGSize(width: width, height: height),
                         isPlaceholder: placeholder, isHDR: false, hasAlpha: false, animate: false, contentKey: revision, revision: revision)
        }
        var windows: [NSWindow] = []
        func canvas(_ size: CGSize) -> CanvasController {
            let c = CanvasController()
            c.liveTextEnabled = false
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = c.container
            c.container.frame = CGRect(origin: .zero, size: size)
            c.container.layoutSubtreeIfNeeded()
            windows.append(window)
            return c
        }
        let first = canvas(CGSize(width: 1000, height: 700)), second = canvas(CGSize(width: 900, height: 1000))
        first.show(display("a", 1), transition: false)
        first.zoom(byFactor: 3, at: NSPoint(x: 0.3 * 1200, y: 0.7 * 900))   // (the document's y runs up)
        let handed = first.viewZoom()
        second.show(display("a", 2), transition: false)
        let applied = handed.map { second.apply($0) } ?? false
        let shown = second.viewZoom()
        func near(_ a: CGFloat?, _ b: CGFloat?, _ by: CGFloat) -> Bool { a != nil && b != nil && abs(a! - b!) <= by }
        // (Zoomed about a point, the point stays where it was on screen: what's in the middle is up and to the left
        // of the picture's middle, which reads below a half both ways from the top left, and the same on the other.)
        let upperLeft = (handed?.center.x ?? 1) < 0.45 && (handed?.center.y ?? 1) < 0.45
        let canvasesAgree = applied && upperLeft && near(shown?.center.x, handed?.center.x, 0.005)
            && near(shown?.center.y, handed?.center.y, 0.005) && near(shown?.width, handed?.width, 0.5)
        if let handed { second.carriedZoom = (URL(fileURLWithPath: "/zoom-check/copy.png"), handed) }
        second.fit()
        second.show(display("copy", 3), transition: false)
        let copyZoomed = near(second.viewZoom()?.width, handed?.width, 0.5)
        // A copy of a cropped picture is saved whole with the crop as its own edit, so it's first shown (from the
        // file, while it loads) in the whole picture's shape: the zoom waits for the cropped picture.
        if let handed { second.carriedZoom = (URL(fileURLWithPath: "/zoom-check/cropped-copy.png"), handed) }
        second.fit()
        second.show(display("cropped-copy", 5, height: 1300, placeholder: true), transition: false)
        second.show(display("cropped-copy", 6), transition: false)
        let croppedCopyZoomed = near(second.viewZoom()?.width, handed?.width, 0.5)
        // Straightened, the copy keeps the picture's shape but is smaller: what's shown from the file first is the
        // same shape and mustn't take the zoom from it.
        if let handed { second.carriedZoom = (URL(fileURLWithPath: "/zoom-check/straight-copy.png"), handed) }
        second.fit()
        second.show(display("straight-copy", 7, placeholder: true), transition: false)
        second.show(display("straight-copy", 8, width: 1100, height: 825), transition: false)
        let straightCopyZoomed = near(second.viewZoom()?.width, handed?.width, 0.5)
        second.carriedZoom = handed.map { (URL(fileURLWithPath: "/zoom-check/other-copy.png"), $0) }
        second.show(display("unrelated", 4), transition: false)
        let unrelatedFitted = second.isFitMode && second.carriedZoom == nil
        check(canvasesAgree && copyZoomed && croppedCopyZoomed && straightCopyZoomed && unrelatedFitted,
              String(format: "the viewer hands its zoom on and takes one back: the same point in the middle (%.3f, %.3f handed; %.3f, %.3f shown) as large on screen (%.0f, %.0f pt), the copy a tool saves opens at it (%@; of a cropped picture, %@; of a straightened one, %@), another picture fitted (%@)",
                     handed?.center.x ?? -1, handed?.center.y ?? -1, shown?.center.x ?? -1, shown?.center.y ?? -1,
                     handed?.width ?? -1, shown?.width ?? -1, copyZoomed ? "yes" : "no", croppedCopyZoomed ? "yes" : "no", straightCopyZoomed ? "yes" : "no", unrelatedFitted ? "yes" : "no"))
        windows.removeAll()
    }

    /// Crop's Corners and Straighten Document: a rectangle photographed from one side squared up to its true shape,
    /// corners named as the picture shows them whatever its turns and flips.
    private static func cornersChecks(out: URL) async {
        let renderer = EditRenderer.shared
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        /// A rectangle `aspect` wide to 1 tall, turned `yaw` and `pitch` degrees, seen by a camera of `focal` pixels
        /// on a picture `size` big: its corners there (normalized, top-left origin; top left, top right, bottom
        /// right, bottom left).
        func seen(aspect: Double, yaw: Double, pitch: Double, focal: Double, size: CGSize) -> [CGPoint] {
            let a = yaw * .pi / 180, b = pitch * .pi / 180
            let h = 1.0, w = aspect
            return [(-w / 2, -h / 2), (w / 2, -h / 2), (w / 2, h / 2), (-w / 2, h / 2)].map { x, y in
                // Turned about the upright axis, then tilted back, 3.2 heights away.
                let x1 = x * cos(a), z1 = x * sin(a)
                let y2 = y * cos(b) - z1 * sin(b), z2 = y * sin(b) + z1 * cos(b) + 3.2
                return CGPoint(x: (focal * x1 / z2 + Double(size.width) / 2) / Double(size.width),
                               y: (focal * y2 / z2 + Double(size.height) / 2) / Double(size.height))
            }
        }
        func quad(_ c: [CGPoint]) -> Quad {
            Quad(topLeft: CGPoint(x: c[0].x, y: 1 - c[0].y), topRight: CGPoint(x: c[1].x, y: 1 - c[1].y),
                 bottomRight: CGPoint(x: c[2].x, y: 1 - c[2].y), bottomLeft: CGPoint(x: c[3].x, y: 1 - c[3].y))
        }

        // The shape, from the corners and the lens (and without the lens, worked out from the corners).
        do {
            let size = CGSize(width: 1600, height: 1200), focal = 1300.0
            var worstKnown = 0.0, worstGuessed = 0.0, worstLooks = 0.0, unknown = 0, declined = 0
            for aspect in [1.5, 0.7] {
                for (yaw, pitch) in [(35.0, 10.0), (-50, 20), (20, -40), (0, 0), (60, 5), (-25, -25)] {
                    let q = quad(seen(aspect: aspect, yaw: yaw, pitch: pitch, focal: focal, size: size))
                    if let a = q.trueAspect(in: size, focal: focal) { worstKnown = max(worstKnown, abs(a / aspect - 1)) } else { unknown += 1 }
                    if yaw != 0 || pitch != 0 {
                        if let a = q.trueAspect(in: size, focal: nil) { worstGuessed = max(worstGuessed, abs(a / aspect - 1)) } else { declined += 1 }
                    }
                    let p = [q.topLeft, q.topRight, q.bottomLeft, q.bottomRight].map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                    let looks = (hypot(p[0].x - p[1].x, p[0].y - p[1].y) + hypot(p[2].x - p[3].x, p[2].y - p[3].y))
                        / (hypot(p[0].x - p[2].x, p[0].y - p[2].y) + hypot(p[1].x - p[3].x, p[1].y - p[3].y))
                    worstLooks = max(worstLooks, abs(Double(looks) / aspect - 1))
                }
            }
            // Corners off by a few pixels (Vision on a small copy, a hand's drag), lens unknown: the shape it gives is
            // never much further off than how the sides look, slanted one way only (where the lens can't be told
            // from the corners) or both.
            var worseThanLooks = 0.0, seed: UInt64 = 7
            func wobble() -> CGFloat {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return CGFloat(Double(seed >> 33) / Double(1 << 31) * 2 - 1) * 3
            }
            let big = CGSize(width: 4032, height: 3024)
            for (aspect, yaw, pitch) in [(0.707, 0.0, 30.0), (0.707, 25.0, 0.0), (1.5, 0.0, -35.0), (1.5, 30.0, 20.0), (0.707, -40.0, 25.0)] {
                for _ in 0..<12 {
                    let c = seen(aspect: aspect, yaw: yaw, pitch: pitch, focal: 3200, size: big).map {
                        CGPoint(x: $0.x + wobble() / big.width, y: $0.y + wobble() / big.height)
                    }
                    let q = quad(c)
                    let p = [q.topLeft, q.topRight, q.bottomLeft, q.bottomRight].map { CGPoint(x: $0.x * big.width, y: $0.y * big.height) }
                    let looks = Double((hypot(p[0].x - p[1].x, p[0].y - p[1].y) + hypot(p[2].x - p[3].x, p[2].y - p[3].y))
                        / (hypot(p[0].x - p[2].x, p[0].y - p[2].y) + hypot(p[1].x - p[3].x, p[1].y - p[3].y)))
                    let given = q.trueAspect(in: big, focal: nil) ?? looks
                    worseThanLooks = max(worseThanLooks, abs(given / aspect - 1) - abs(looks / aspect - 1))
                }
            }
            // A crop saved with the camera's metadata: its lens isn't used (the camera's size doesn't fit it).
            let camera: [String: Any] = [kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifFocalLenIn35mmFilm as String: 26,
                                                                                    kCGImagePropertyExifPixelXDimension as String: 4032,
                                                                                    kCGImagePropertyExifPixelYDimension as String: 3024]]
            let lensKept = Quad.focal(from: camera, pixels: CGSize(width: 4032, height: 3024)) != nil
                && Quad.focal(from: camera, pixels: CGSize(width: 3024, height: 4032)) != nil
                && Quad.focal(from: camera, pixels: CGSize(width: 2016, height: 1512)) != nil
            let lensDropped = Quad.focal(from: camera, pixels: CGSize(width: 2000, height: 1700)) == nil
            check(worseThanLooks < 0.02 && lensKept && lensDropped,
                  String(format: "corners a few pixels off with no lens known never give a shape much worse than how the sides look (by %.1f%% at most), and a cropped photo's lens isn't used", worseThanLooks * 100))
            check(unknown == 0 && declined < 5 && worstKnown < 0.005 && worstGuessed < 0.03,
                  String(format: "a rectangle seen from one side has its shape worked out from its corners: within %.2f%% with the lens known, %.1f%% without (%d of 10 views too slanted one way only to tell; as its sides look, off by up to %.0f%%)",
                         worstKnown * 100, worstGuessed * 100, declined, worstLooks * 100))
        }

        // A photo of a rectangle taken from one side, the lens in its metadata: squared up to its corners it's the
        // rectangle's shape, its corners where the rectangle's are.
        let folder = out.appendingPathComponent("corners")
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let size = CGSize(width: 1600, height: 1200), focal = 1100.0, aspect = 1.5
            let corners = seen(aspect: aspect, yaw: -50, pitch: 15, focal: focal, size: size)
            // The rectangle: white, a red square at its top left, a blue one at its bottom right.
            let flat = CGRect(x: 0, y: 0, width: 600, height: 400)
            let card = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.95)).cropped(to: flat)
                .composited(over: CIImage(color: .black).cropped(to: flat))
            let marks = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 0, y: 340, width: 60, height: 60))
                .composited(over: CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.9)).cropped(to: CGRect(x: 540, y: 0, width: 60, height: 60)))
                .composited(over: card)
            func v(_ p: CGPoint) -> CIVector { CIVector(x: p.x * size.width, y: (1 - p.y) * size.height) }
            let photo = marks.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": v(corners[0]), "inputTopRight": v(corners[1]), "inputBottomRight": v(corners[2]), "inputBottomLeft": v(corners[3]),
            ]).composited(over: CIImage(color: CIColor(red: 0.35, green: 0.3, blue: 0.25)).cropped(to: CGRect(origin: .zero, size: size)))
            let url = folder.appendingPathComponent("Slanted card.jpg")
            guard let cg = renderer.context.createCGImage(photo, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: sRGB),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { throw RemovalError.failed }
            let f35 = focal / Double(hypot(size.width, size.height)) * 43.27
            CGImageDestinationAddImage(dest, cg, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: Int(f35.rounded())],
                                                  kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            guard CGImageDestinationFinalize(dest), let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false),
                  let q = renderer.sourceQuad(fromShown: corners, orientedBy: EditState(), size: d.pixelSize) else { throw RemovalError.failed }
            func squared(_ q: Quad) -> (aspect: Double, marks: Bool, edge: Int)? {
                var e = EditState()
                e.perspective = q
                guard let image = renderer.renderSync(d, edits: e, maxDimension: nil)?.image else { return nil }
                let w = image.width, h = image.height
                var px = [UInt8](repeating: 0, count: w * h * 4)
                CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGB,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                func at(_ x: Double, _ y: Double) -> (Int, Int, Int) {
                    let i = (Int(y * Double(h - 1)) * w + Int(x * Double(w - 1))) * 4
                    return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
                }
                let red = at(0.05, 0.07), blue = at(0.95, 0.93), white = at(0.5, 0.5)
                // The least opaque pixel round its edge (made larger one way to its shape, it mustn't fade out there).
                var edge = 255
                for x in 0..<w { edge = min(edge, Int(px[x * 4 + 3]), Int(px[((h - 1) * w + x) * 4 + 3])) }
                for y in 0..<h { edge = min(edge, Int(px[(y * w) * 4 + 3]), Int(px[(y * w + w - 1) * 4 + 3])) }
                return (Double(w) / Double(h), red.0 > 150 && red.2 < 90 && blue.2 > 150 && blue.0 < 90 && white.0 > 200 && white.2 > 200, edge)
            }
            let shaped = q.withTrueAspect(in: d.pixelSize, properties: d.properties)
            guard let true_ = squared(shaped), let plain = squared(q) else { throw RemovalError.failed }
            check(shaped.aspect != nil && abs(true_.aspect / aspect - 1) < 0.02 && true_.marks && abs(plain.aspect / aspect - 1) > 0.05 && true_.edge == 255,
                  String(format: "a card photographed from one side, squared up to its corners, is its own shape (%.3f for %.1f; %.3f as its sides look) with its corners where they belong, opaque to its edge (%d)",
                         true_.aspect, aspect, plain.aspect, true_.edge))
        } catch {
            check(false, "make and square up a slanted card")
        }

        // Turned or flipped, the corners put on the picture as it's shown square it up as it's shown: what's at
        // its top left is at the result's top left.
        do {
            let size = CGSize(width: 400, height: 300)
            let colors: [CIColor] = [CIColor(red: 0.9, green: 0.1, blue: 0.1), CIColor(red: 0.1, green: 0.8, blue: 0.1),
                                     CIColor(red: 0.1, green: 0.1, blue: 0.9), CIColor(red: 0.9, green: 0.85, blue: 0.1)]
            // Top left red, top right green, bottom right blue, bottom left yellow (Core Image's y up).
            let rects = [CGRect(x: 0, y: 150, width: 200, height: 150), CGRect(x: 200, y: 150, width: 200, height: 150),
                         CGRect(x: 200, y: 0, width: 200, height: 150), CGRect(x: 0, y: 0, width: 200, height: 150)]
            let picture = zip(colors, rects).map { CIImage(color: $0).cropped(to: $1) }.reduce(CIImage.empty()) { $1.composited(over: $0) }
            let url = folder.appendingPathComponent("Quarters.png")
            guard let cg = renderer.context.createCGImage(picture, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: sRGB),
                  (try? ImageWriter.write(cg, to: url, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)) != nil,
                  let d = try? ImageDecoder.decode(url: url, page: 0, allowHDR: false) else { throw RemovalError.failed }
            func cornerColors(_ e: EditState) -> [Int]? {
                guard let image = renderer.renderSync(d, edits: e, maxDimension: nil)?.image else { return nil }
                let w = image.width, h = image.height
                var px = [UInt8](repeating: 0, count: w * h * 4)
                CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGB,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                // Which of the four colors is at each corner (top left, top right, bottom right, bottom left; rows top-down).
                return [(0.15, 0.15), (0.85, 0.15), (0.85, 0.85), (0.15, 0.85)].map { x, y in
                    let i = (Int(y * Double(h - 1)) * w + Int(x * Double(w - 1))) * 4
                    let c = (Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
                    return colors.indices.min { a, b in
                        let p = colors[a], q = colors[b]
                        return abs(p.red - c.0) + abs(p.green - c.1) + abs(p.blue - c.2) < abs(q.red - c.0) + abs(q.green - c.1) + abs(q.blue - c.2)
                    } ?? -1
                }
            }
            let shown = [CGPoint(x: 0.08, y: 0.1), CGPoint(x: 0.9, y: 0.06), CGPoint(x: 0.94, y: 0.92), CGPoint(x: 0.05, y: 0.88)]
            var wrong: [String] = [], roundTrip = 0.0
            for turns in 0..<4 {
                for (flipH, flipV) in [(false, false), (true, false), (false, true)] {
                    var o = EditState()
                    o.quarterTurns = turns
                    o.flipHorizontal = flipH
                    o.flipVertical = flipV
                    guard let q = renderer.sourceQuad(fromShown: shown, orientedBy: o, size: d.pixelSize) else { wrong.append("\(turns)"); continue }
                    let back = renderer.shownCorners(of: q, orientedBy: o, size: d.pixelSize)
                    roundTrip = max(roundTrip, zip(back, shown).map { Double(hypot($0.x - $1.x, $0.y - $1.y)) }.max() ?? 1)
                    var e = o
                    e.perspective = q
                    let seenThen = cornerColors(o), squaredUp = cornerColors(e)
                    if seenThen == nil || seenThen != squaredUp || !q.isUsable { wrong.append("\(turns) turns\(flipH ? ", flipped across" : "")\(flipV ? ", flipped over" : "")") }
                }
            }
            check(wrong.isEmpty && roundTrip < 1e-6,
                  "corners put on a turned or flipped picture square it up as it's shown (\(wrong.isEmpty ? "all 12 ways" : "wrong: " + wrong.joined(separator: "; ")); there and back within \(roundTrip))")
        } catch {
            check(false, "make the picture in quarters")
        }

        // Kept edits from before the shape was kept still open as they were; crossed corners aren't taken.
        let old = try? JSONDecoder().decode(Quad.self, from: Data(#"{"topLeft":[0.1,0.9],"topRight":[0.9,0.9],"bottomRight":[0.9,0.1],"bottomLeft":[0.1,0.1]}"#.utf8))
        var kept = old
        kept?.aspect = 1.25
        let again = kept.flatMap { try? JSONEncoder().encode($0) }.flatMap { try? JSONDecoder().decode(Quad.self, from: $0) }
        let crossed = Quad(topLeft: CGPoint(x: 0.1, y: 0.9), topRight: CGPoint(x: 0.9, y: 0.1), bottomRight: CGPoint(x: 0.9, y: 0.9), bottomLeft: CGPoint(x: 0.1, y: 0.1))
        let tiny = Quad(topLeft: CGPoint(x: 0.5, y: 0.51), topRight: CGPoint(x: 0.51, y: 0.51), bottomRight: CGPoint(x: 0.51, y: 0.5), bottomLeft: CGPoint(x: 0.5, y: 0.5))
        check(old != nil && old?.aspect == nil && old?.isUsable == true && again?.aspect == 1.25 && !crossed.isUsable && !tiny.isUsable,
              "a squaring up kept before its shape was opens as it was, one with its shape keeps it, and crossed or tiny corners aren't taken")
    }

    /// Crop's Vertical and Horizontal: the tilt is the one Core Image's own perspective filter makes, the way
    /// Photos' sliders go; what's kept is all picture; the picture lands where the tilt says; turning and flipping carry the
    /// tilt along; marks and points map back onto the image; a background covers a tilted picture; the edits keep
    /// and drop the tilt as they do the straightening. (`AOK_SELFTEST_ONLY=tilt` runs just these.)
    private static func tiltChecks(decodedByName: [String: DecodedImage], out: URL) async {
        let renderer = EditRenderer.shared
        func bitmap(_ image: CIImage, _ rect: CGRect) -> [UInt8] {
            let w = Int(rect.width), h = Int(rect.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            renderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return px
        }
        func tilted(_ vertical: Double, _ horizontal: Double, _ straighten: Double = 0) -> EditState {
            var e = EditState()
            e.vertical = vertical
            e.horizontal = horizontal
            e.straighten = straighten
            return e
        }

        // 1. One axis at a time it's Core Image's CIPerspectiveRotate, the other way round (as Photos' sliders go).
        var apple: [String] = []
        for (size, vertical, horizontal, roll) in [(CGSize(width: 600, height: 400), 12.0, 0.0, 0.0), (CGSize(width: 600, height: 400), 0.0, -17.0, 0.0),
                                                    (CGSize(width: 400, height: 600), -25.0, 0.0, 0.0), (CGSize(width: 500, height: 500), 0.0, 30.0, 0.0),
                                                    (CGSize(width: 600, height: 400), 0.0, 0.0, 9.0)] {
            let t = Tilt(size: size, vertical: vertical, horizontal: horizontal, straighten: roll)
            let c = t.corners
            let xs = [c.topLeft.x, c.topRight.x, c.bottomRight.x, c.bottomLeft.x], ys = [c.topLeft.y, c.topRight.y, c.bottomRight.y, c.bottomLeft.y]
            guard let filter = CIFilter(name: "CIPerspectiveRotate") else { apple.append("no filter"); break }
            filter.setValue(CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size)), forKey: kCIInputImageKey)
            filter.setValue(-vertical * .pi / 180, forKey: "inputPitch")
            filter.setValue(-horizontal * .pi / 180, forKey: "inputYaw")
            filter.setValue(roll * .pi / 180, forKey: "inputRoll")
            guard let theirs = filter.outputImage?.extent else { apple.append("no output"); continue }
            let w = xs.max()! - xs.min()!, h = ys.max()! - ys.min()!
            // (Theirs is in whole pixels, rounded outward.) Which end grows is Photos': the bottom for a positive
            // Vertical, the right side for a positive Horizontal.
            let grows = vertical > 0 ? c.topRight.x - c.topLeft.x < c.bottomRight.x - c.bottomLeft.x - 20
                : vertical < 0 ? c.topRight.x - c.topLeft.x > c.bottomRight.x - c.bottomLeft.x + 20
                : horizontal > 0 ? c.topLeft.y - c.bottomLeft.y < c.topRight.y - c.bottomRight.y - 20
                : horizontal < 0 ? c.topLeft.y - c.bottomLeft.y > c.topRight.y - c.bottomRight.y + 20 : true
            if abs(w - theirs.width) > 3 || abs(h - theirs.height) > 3 || !grows {
                apple.append(String(format: "%.0f/%.0f/%.0f on %.0f×%.0f: %.0f×%.0f, theirs %.0f×%.0f", vertical, horizontal, roll, size.width, size.height, w, h, theirs.width, theirs.height))
            }
        }
        check(apple.isEmpty, "a tilt is the one Core Image's perspective filter makes" + (apple.isEmpty ? "" : ": not \(apple.joined(separator: "; "))"))
        // And it goes the way Photos' sliders go, as far. Measured in Photos 10 (macOS 15) on a 1600 × 1000 sign
        // with three lines of lettering: each line's ink, as fractions of the frame from its top left, in the
        // sign itself, at Vertical +12° (left, right, top, bottom) and at Horizontal +12° (left and right only:
        // where a slanted line's top and bottom are depends on its letters).
        var photos: [String] = []
        let sign = CGSize(width: 1600, height: 1000)
        let lettering = [CGRect(x: 0.0775, y: 0.1950, width: 0.6175, height: 0.1010), CGRect(x: 0.0769, y: 0.4180, width: 0.6825, height: 0.0580),
                         CGRect(x: 0.0756, y: 0.5940, width: 0.6769, height: 0.0430)]
        let atVertical = [(0.0611, 0.7031, 0.1782, 0.2806), (0.0437, 0.7787, 0.4100, 0.4740), (0.0313, 0.7802, 0.6067, 0.6557)]
        let atHorizontal = [(0.0597, 0.7394), (0.0597, 0.8261), (0.0582, 0.8159)]
        func tiltedBox(_ line: CGRect, _ t: Tilt) -> CGRect {
            let corners = [CGPoint(x: line.minX, y: line.minY), CGPoint(x: line.maxX, y: line.minY), CGPoint(x: line.maxX, y: line.maxY),
                           CGPoint(x: line.minX, y: line.maxY)].map { p -> CGPoint in
                let k = t.kept(CGPoint(x: p.x * sign.width, y: (1 - p.y) * sign.height))
                return CGPoint(x: k.x / t.keptSize.width, y: 1 - k.y / t.keptSize.height)
            }
            let xs = corners.map(\.x), ys = corners.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
        for (i, line) in lettering.enumerated() {
            let up = tiltedBox(line, Tilt(size: sign, vertical: 12, horizontal: 0, straighten: 0)), theirs = atVertical[i]
            if abs(up.minX - theirs.0) > 0.006 || abs(up.maxX - theirs.1) > 0.006 || abs(up.minY - theirs.2) > 0.004 || abs(up.maxY - theirs.3) > 0.004 {
                photos.append(String(format: "Vertical, line %d: x %.4f...%.4f y %.4f...%.4f", i + 1, up.minX, up.maxX, up.minY, up.maxY))
            }
            let side = tiltedBox(line, Tilt(size: sign, vertical: 0, horizontal: 12, straighten: 0))
            if abs(side.minX - atHorizontal[i].0) > 0.006 || abs(side.maxX - atHorizontal[i].1) > 0.006 {
                photos.append(String(format: "Horizontal, line %d: x %.4f...%.4f", i + 1, side.minX, side.maxX))
            }
        }
        check(photos.isEmpty, "and it goes the way Photos' sliders go, as far" + (photos.isEmpty ? "" : ": not \(photos.joined(separator: "; "))"))

        // 2. What's kept is the picture's own shape, lies inside the tilted picture and reaches its edge.
        var loose: [String] = []
        for size in [CGSize(width: 1200, height: 800), CGSize(width: 800, height: 1200), CGSize(width: 1000, height: 1000), CGSize(width: 2400, height: 600)] {
            for (v, h, r) in [(8.0, 0.0, 0.0), (0.0, -12.0, 0.0), (15.0, 10.0, 0.0), (-30.0, 30.0, 0.0), (30.0, 30.0, 45.0), (-6.0, 4.0, -7.0), (0.3, 0.0, 0.0)] {
                let t = Tilt(size: size, vertical: v, horizontal: h, straighten: r)
                let k = t.keptSize
                let corners = [CGPoint.zero, CGPoint(x: k.width, y: 0), CGPoint(x: k.width, y: k.height), CGPoint(x: 0, y: k.height)].map(t.picture)
                // (A pixel and a half of leeway: what's kept is in whole pixels, rounded outward.)
                let inside = corners.allSatisfy { $0.x > -1.5 && $0.y > -1.5 && $0.x < size.width + 1.5 && $0.y < size.height + 1.5 }
                let nearest = corners.map { min($0.x, $0.y, size.width - $0.x, size.height - $0.y) }.min()!
                let shape = abs(k.width / k.height - size.width / size.height) < 0.01 * size.width / size.height
                let back = t.picture(t.kept(CGPoint(x: size.width * 0.3, y: size.height * 0.7)))
                let roundTrip = hypot(back.x - size.width * 0.3, back.y - size.height * 0.7) < 0.01
                if !inside || nearest > 2.5 || !shape || !roundTrip {
                    loose.append(String(format: "%.0f×%.0f at %.1f/%.1f/%.1f (kept %.0f×%.0f, nearest %.1f)", size.width, size.height, v, h, r, k.width, k.height, nearest))
                }
            }
        }
        check(loose.isEmpty, "what a tilt keeps is the picture's shape, inside the tilted picture and up to its edge" + (loose.isEmpty ? "" : ": not \(loose.joined(separator: "; "))"))
        let slight = Tilt(size: CGSize(width: 1200, height: 800), vertical: 0.3, horizontal: 0, straighten: 0).keptSize
        check(slight.width > 1180 && slight.height > 786, "a slight tilt keeps nearly all of the picture (\(Int(slight.width))×\(Int(slight.height)) of 1200×800)")

        // 3. The picture lands where the tilt says: dots at known places, found again in what's rendered. And
        //    nothing see-through or dark is let in at the edges.
        let dotSize = CGSize(width: 1200, height: 800)
        let spots = [CGPoint(x: 600, y: 400), CGPoint(x: 420, y: 520), CGPoint(x: 800, y: 300), CGPoint(x: 500, y: 250), CGPoint(x: 700, y: 560)]
        func dotPicture(_ at: CGPoint?) -> DecodedImage? {
            var image = CIImage(color: CIColor(red: 0.9, green: 0.9, blue: 0.9)).cropped(to: CGRect(origin: .zero, size: dotSize))
            if let at {
                image = CIImage(color: .black).cropped(to: CGRect(x: at.x - 6, y: at.y - 6, width: 12, height: 12)).composited(over: image)
            }
            guard let cg = renderer.context.createCGImage(image, from: image.extent) else { return nil }
            return DecodedImage(url: out.appendingPathComponent("dots.png"), cgImage: cg, isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0,
                                typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        }
        var misplaced: [String] = []
        var seeThrough = 0
        for e in [tilted(14, 0), tilted(0, -11), tilted(-9, 13, 5)] {
            let t = Tilt(size: dotSize, vertical: e.vertical, horizontal: e.horizontal, straighten: e.straighten)
            if let plain = dotPicture(nil) {
                let shown = renderer.makeImage(plain, edits: e, maxDimension: nil, stage: .full)
                let px = bitmap(shown, shown.extent)
                for i in stride(from: 0, to: px.count, by: 4) where px[i + 3] < 255 || px[i] < 200 { seeThrough += 1 }
                if shown.extent.size != t.keptSize { misplaced.append("size \(shown.extent.size), not \(t.keptSize)") }
            }
            for spot in spots {
                guard let d = dotPicture(spot) else { continue }
                let shown = renderer.makeImage(d, edits: e, maxDimension: nil, stage: .full)
                let px = bitmap(shown, shown.extent)
                let w = Int(shown.extent.width), h = Int(shown.extent.height)
                var sx = 0.0, sy = 0.0, n = 0.0
                for y in 0..<h {
                    for x in 0..<w where px[(y * w + x) * 4] < 110 {
                        sx += Double(x) + 0.5
                        sy += Double(h - y) - 0.5   // (rows come top first; Core Image's y goes up)
                        n += 1
                    }
                }
                let expected = t.kept(spot)
                if n < 20 || hypot(sx / n - expected.x, sy / n - expected.y) > 1.5 {
                    misplaced.append(String(format: "(%.0f, %.0f) at %.0f/%.0f/%.0f: found at (%.1f, %.1f), not (%.1f, %.1f)", spot.x, spot.y,
                                            e.vertical, e.horizontal, e.straighten, n > 0 ? sx / n : -1, n > 0 ? sy / n : -1, expected.x, expected.y))
                }
            }
        }
        check(misplaced.isEmpty, "a tilted picture's points are where the tilt puts them" + (misplaced.isEmpty ? "" : ": not \(misplaced.joined(separator: "; "))"))
        check(seeThrough == 0, "and nothing see-through or dark is let in at its edges" + (seeThrough == 0 ? "" : " (\(seeThrough) pixels)"))

        // 4. On a photo: turning it a quarter turn, or flipping it, carries the tilt and the crop along (the same
        //    picture, turned); a Live Photo's frames get the same shape; and a look at the result.
        if let photo = decodedByName["Harbor Village.heic"] ?? decodedByName.values.first {
            var e = tilted(11, -7, 3)
            e.crop = CGRect(x: 0.08, y: 0.1, width: 0.8, height: 0.75)
            func picture(_ edits: EditState) -> CIImage { renderer.makeImage(photo, edits: edits, maxDimension: 900, stage: .full) }
            func difference(_ a: CIImage, _ b: CIImage) -> Double {
                guard abs(a.extent.width - b.extent.width) <= 2, abs(a.extent.height - b.extent.height) <= 2 else { return 255 }
                let rect = CGRect(x: 4, y: 4, width: min(a.extent.width, b.extent.width) - 8, height: min(a.extent.height, b.extent.height) - 8).integral
                func atOrigin(_ i: CIImage) -> CIImage {
                    // (Softened a little: the two were resampled differently, and edges a pixel apart shouldn't count.)
                    i.transformed(by: CGAffineTransform(translationX: -i.extent.minX, y: -i.extent.minY)).clampedToExtent()
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2]).cropped(to: rect)
                }
                let x = bitmap(atOrigin(a), rect), y = bitmap(atOrigin(b), rect)
                var sum = 0.0
                for i in 0..<x.count { sum += abs(Double(x[i]) - Double(y[i])) }
                return sum / Double(max(x.count, 1))
            }
            let plain = picture(e)
            var right = e
            right.rotate(clockwise: true)
            var left = e
            left.rotate(clockwise: false)
            var mirrored = e
            mirrored.flip(horizontal: true)
            var upsideDown = e
            upsideDown.flip(horizontal: false)
            let differences = [difference(picture(right), plain.oriented(.right)), difference(picture(left), plain.oriented(.left)),
                               difference(picture(mirrored), plain.oriented(.upMirrored)), difference(picture(upsideDown), plain.oriented(.downMirrored))]
            // (And the comparison does tell pictures apart: the tilt left as it was, or turned the wrong way, shows.)
            var stale = right
            (stale.vertical, stale.horizontal) = (e.vertical, e.horizontal)
            var wrongWay = right
            wrongWay.horizontal = -wrongWay.horizontal
            wrongWay.vertical = -wrongWay.vertical
            let others = [difference(picture(stale), plain.oriented(.right)), difference(picture(wrongWay), plain.oriented(.right))]
            check(differences.allSatisfy { $0 < 1.5 } && others.allSatisfy { $0 > 4 },
                  "turning or flipping a tilted, cropped photo shows the same picture turned or flipped"
                  + " (apart by \(differences.map { String(format: "%.2f", $0) }.joined(separator: ", ")) levels;"
                  + " \(others.map { String(format: "%.1f", $0) }.joined(separator: " and ")) with the tilt not carried along)")
            var twice = e
            for _ in 0..<4 { twice.rotate(clockwise: true) }
            var flippedBack = e
            flippedBack.flip(horizontal: true)
            flippedBack.flip(horizontal: true)
            check(twice.vertical == e.vertical && twice.horizontal == e.horizontal && flippedBack.vertical == e.vertical
                  && flippedBack.horizontal == e.horizontal && flippedBack.straighten == e.straighten,
                  "four quarter turns, or two flips, leave the tilt as it was")

            let full = renderer.outputSize(photo, edits: e)
            let frame = renderer.applyToFrame(CIImage(cgImage: photo.cgImage), edits: e, still: photo, renderScale: 1)
            check(abs(frame.extent.width - full.width) <= 1 && abs(frame.extent.height - full.height) <= 1 && full.width < photo.pixelSize.width,
                  "a Live Photo's frames are tilted and cropped as the photo is (\(Int(frame.extent.width))×\(Int(frame.extent.height)), the photo \(Int(full.width))×\(Int(full.height)))")
            let geometry = renderer.makeImage(photo, edits: e, maxDimension: nil, stage: .geometry).extent.size
            let shownSize = renderer.shownGeometry(e, size: photo.pixelSize).shown
            check(abs(shownSize.width - full.width) <= 1 && abs(shownSize.height - full.height) <= 1 && geometry.width > full.width,
                  "the size worked out for a tilted, cropped photo is the size it renders at")
            for (name, edits) in [("vertical", tilted(12, 0)), ("horizontal", tilted(0, 14)), ("both", tilted(-10, 8, 2))] {
                if let cg = renderer.renderSync(photo, edits: edits, maxDimension: 1200)?.image { writeJPEG(cg, to: out.appendingPathComponent("tilt-\(name).jpg")) }
            }
        } else {
            check(false, "a photo to tilt")
        }

        // 5. A mark drawn on the picture as shown lands where it was drawn on the image, and so does a point,
        //    tilted on its own and with everything else.
        let size = CGSize(width: 1200, height: 800)
        let marked = CGRect(x: 520, y: 330, width: 130, height: 90)
        let markImage = CIImage(color: .white).cropped(to: marked).composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
        if let cg = renderer.context.createCGImage(markImage, from: markImage.extent) {
            let d = DecodedImage(url: out.appendingPathComponent("tilt-mark.png"), cgImage: cg, isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0,
                                 typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
            var turned = tilted(10, -8, 4)
            turned.quarterTurns = 1
            turned.flipHorizontal = true
            var everything = turned
            everything.perspective = Quad(topLeft: CGPoint(x: 0.04, y: 0.96), topRight: CGPoint(x: 0.97, y: 0.92),
                                          bottomRight: CGPoint(x: 0.98, y: 0.03), bottomLeft: CGPoint(x: 0.02, y: 0.06))
            everything.crop = CGRect(x: 0.08, y: 0.06, width: 0.86, height: 0.88)
            var extended = tilted(-6, 5)
            extended.crop = CGRect(x: -0.2, y: -0.1, width: 1.4, height: 1.2)
            var wrong: [String] = []
            for (name, e) in [("tilted up", tilted(15, 0)), ("tilted sideways", tilted(0, -18)), ("tilted and straightened", tilted(-12, 9, -6)),
                              ("tilted, turned and flipped", turned), ("tilted with everything else", everything), ("tilted and extended", extended),
                              ("tilted as far as it goes", tilted(30, -30))] {
                let shown = renderer.makeImage(d, edits: e, maxDimension: 1024, stage: .full)
                let back = ObjectRemover.sourceMask(shown, shownWith: e, size: size)
                let tolerance = size.width * 0.012
                guard back.extent == CGRect(origin: .zero, size: size), let b = VisionServices.maskBounds(back, imageSize: size),
                      abs(b.minX - marked.minX) <= tolerance, abs(b.maxX - marked.maxX) <= tolerance,
                      abs(b.minY - marked.minY) <= tolerance, abs(b.maxY - marked.maxY) <= tolerance else {
                    wrong.append("\(name) (mark at \(VisionServices.maskBounds(back, imageSize: size).map { "\($0.integral)" } ?? "nothing"), not \(marked))")
                    continue
                }
                // The mark's own middle, where the picture as shown has it.
                let g = renderer.shownGeometry(e, size: size)
                var middle = CGPoint(x: marked.midX, y: marked.midY)
                if let q = e.perspective {
                    // (Where the document correction puts it isn't worked out here: found in the picture instead.)
                    _ = q
                    guard let m = VisionServices.maskBounds(shown, imageSize: shown.extent.size) else { wrong.append("\(name) (shown)"); continue }
                    middle = CGPoint(x: m.midX, y: m.midY)
                    let p = ObjectRemover.sourcePoint(middle, shownWith: e, shown: shown.extent.size, size: size)
                    if hypot(p.x - marked.midX, p.y - marked.midY) > size.width * 0.02 { wrong.append("\(name) (point)") }
                    continue
                }
                guard let tilt = g.tilt else { wrong.append("\(name) (no tilt)"); continue }
                middle = tilt.kept(middle.applying(g.turned.inverted())).applying(g.affine.inverted())
                let p = ObjectRemover.sourcePoint(middle, shownWith: e, shown: g.shown, size: size)
                if hypot(p.x - marked.midX, p.y - marked.midY) > 0.5 { wrong.append("\(name) (point \(p))") }
                // And the picture as shown has the mark around that point.
                let scale = shown.extent.width / g.shown.width
                if let m = VisionServices.maskBounds(shown, imageSize: shown.extent.size),
                   hypot(m.midX - middle.x * scale, m.midY - middle.y * scale) > shown.extent.width * 0.02 {
                    wrong.append("\(name) (shown at \(m.integral), expected around \(middle.x * scale), \(middle.y * scale))")
                }
            }
            check(wrong.isEmpty, "marks and points on a tilted picture map back onto the image" + (wrong.isEmpty ? "" : ": not \(wrong.joined(separator: ", "))"))

            // A background put behind a tilted picture covers all of the image (drawn out past what was shown).
            let stripes = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 300, height: 200))
            var uncovered: [String] = []
            for e in [tilted(12, 0), tilted(-20, 25, 10), tilted(30, 30, -45)] {
                guard let frame = e.backdropFrame else { uncovered.append("no frame"); continue }
                let placed = renderer.framedBackdrop(stripes, frame: frame, size: size)
                let px = bitmap(placed.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)), CGRect(x: 0, y: 0, width: size.width / 4, height: size.height / 4))
                var clear = 0
                for i in stride(from: 3, to: px.count, by: 4) where px[i] < 250 { clear += 1 }
                if clear > 0 || frame.verticalTilt != e.verticalTilt || frame.horizontalTilt != e.horizontalTilt {
                    uncovered.append(String(format: "%.0f/%.0f/%.0f (%d pixels bare)", e.vertical, e.horizontal, e.straighten, clear))
                }
            }
            check(uncovered.isEmpty, "a background behind a tilted picture covers the whole image" + (uncovered.isEmpty ? "" : ": not \(uncovered.joined(separator: ", "))"))
        }

        // 6. The edits: a tilt is the picture's own, like its straightening.
        var e = tilted(9, -4, 2)
        e.exposure = 0.4
        e.extendFill = ExtendFill(path: "/nowhere.heic", canvas: CGRect(x: -0.1, y: 0, width: 1.2, height: 1))
        var fillKept = e
        fillKept.vertical = 9
        var fillDropped = e
        fillDropped.horizontal = 6
        check(fillKept.extendFill != nil && fillDropped.extendFill == nil, "changing a tilt makes Extend fill again; setting it to what it was doesn't")
        var reset = e
        reset.resetAdjustments()
        var pasted = EditState()
        pasted.vertical = -3
        pasted.takeAdjustments(from: e)
        var geometryReset = e
        geometryReset.resetGeometry()
        check(reset.vertical == 9 && reset.horizontal == -4 && reset.exposure == 0 && !e.adjustments.isTilted && e.adjustments.exposure == 0.4
              && pasted.vertical == -3 && pasted.horizontal == 0 && pasted.exposure == 0.4 && !geometryReset.isTilted && geometryReset.exposure == 0.4
              && !tilted(5, 0).hasAdjustments && tilted(5, 0).hasGeometryChange,
              "Reset Adjustments and Paste Edits keep a picture's own tilt, Copy Edits leaves it out, and the Crop tool's Reset takes it off")
        var quarter = tilted(10, 0)
        quarter.rotate(clockwise: true)
        var mirror = tilted(10, 6, 3)
        mirror.flip(horizontal: true)
        var over = tilted(10, 6, 3)
        over.flip(horizontal: false)
        check(quarter.vertical == 0 && quarter.horizontal == -10 && mirror.vertical == 10 && mirror.horizontal == -6 && mirror.straighten == -3
              && over.vertical == -10 && over.horizontal == 6 && over.straighten == -3,
              "a top pushed back is the right side pushed back after a turn to the right; a flip swaps the side that's forward")
        var faint = EditState()
        faint.vertical = 0.02
        faint.horizontal = -0.03
        var zeroed = tilted(4, 0)
        zeroed.vertical = 0
        check(faint.isIdentity && !tilted(0.2, 0).isIdentity && zeroed == EditState() && zeroed.verticalTilt == nil,
              "a tilt too slight to see isn't an edit, and one set back to zero is no edit at all")
        let encoder = JSONEncoder()
        let old = (try? encoder.encode(EditState())).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let kept = (try? encoder.encode(e)).flatMap { try? JSONDecoder().decode(EditState.self, from: $0) }
        let frame = e.backdropFrame.flatMap { try? encoder.encode($0) }.flatMap { try? JSONDecoder().decode(BackdropFrame.self, from: $0) }
        let earlierFrame = try? JSONDecoder().decode(BackdropFrame.self, from: Data(#"{"quarterTurns":1,"flipHorizontal":false,"flipVertical":false,"straighten":2}"#.utf8))
        check(!old.contains("Tilt") && (try? JSONDecoder().decode(EditState.self, from: Data(old.utf8))) == EditState() && kept == e
              && frame?.verticalTilt == 9 && frame?.horizontalTilt == -4 && earlierFrame?.quarterTurns == 1 && earlierFrame?.verticalTilt == nil,
              "edits saved before there were tilts still open, and tilts are saved with the edits")
        // Past what the sliders allow (an edit written by hand, say), it's held to their range.
        let most = Tilt(size: size, vertical: 80, horizontal: -75, straighten: 0).keptSize
        check(most == Tilt(size: size, vertical: 30, horizontal: -30, straighten: 0).keptSize && most.width > 100, "a tilt past the sliders' range is held to it")
    }

    /// Auto Straighten: a horizon's tilt measured; no false horizon in a photo without lines; a room's receding
    /// lines don't tilt it; uprights leaning apart in perspective still show the camera's tilt; lines converging
    /// in perspective aren't a horizon.
    /// (`AOK_SELFTEST_ONLY=straighten` runs just these.)
    private static func straightenChecks(decodedByName: [String: DecodedImage]) async {
        let w = 900, h = 600
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.55, green: 0.72, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 260, width: w, height: h - 260))
        ctx.setFillColor(CGColor(red: 0.1, green: 0.25, blue: 0.4, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: 260))
        var rng = GaussianNoise(seed: 5)
        for _ in 0..<1500 {   // waves
            let x = CGFloat(abs(rng.next()) * 300).truncatingRemainder(dividingBy: CGFloat(w)), y = CGFloat(abs(rng.next()) * 80).truncatingRemainder(dividingBy: 250)
            ctx.setFillColor(CGColor(red: 0.3, green: 0.45, blue: 0.6, alpha: 0.6)); ctx.fill(CGRect(x: x, y: y, width: 18, height: 2))
        }
        let sea = ctx.makeImage()!
        func turned(_ degrees: Double) -> CGImage {
            let ci = CIImage(cgImage: sea).transformed(by: CGAffineTransform(rotationAngle: degrees * .pi / 180))
            let e = ci.extent
            let r = CGRect(x: (e.midX - 0.36 * CGFloat(w)).rounded(), y: (e.midY - 0.36 * CGFloat(h)).rounded(),
                           width: (0.72 * CGFloat(w)).rounded(), height: (0.72 * CGFloat(h)).rounded())
            return ImageDecoder.ciContext.createCGImage(ci, from: r, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))!
        }
        var results: [String] = []
        var ok = true
        for tilt in [0.0, 0.8, 3.0, -7.0] {
            // Turned counterclockwise by `tilt`, it needs turning clockwise by `tilt` to be level.
            let m = await VisionServices.straightenAngle(turned(tilt))
            results.append(m.map { String(format: "%.1f°→%.1f°", tilt, $0) } ?? String(format: "%.1f°→none", tilt))
            if m == nil || abs(m! - tilt) > 0.5 { ok = false }
        }
        check(ok, "straighten measures a horizon's tilt: " + results.joined(separator: ", "))
        if let bird = decodedByName["Hummingbird.heic"] {
            let turn = await VisionServices.straightenAngle(bird.cgImage)
            check(turn.map { abs($0) < 0.5 } ?? true, "a photo of a bird and flowers isn't turned (\(turn.map { String(format: "%.1f°", $0) } ?? "nothing to go by"))")
        }
        // A room: plumb door frames, and a long counter receding at 7° (perspective, not a tilted camera).
        func room(roll: Double, keystone: Double, counter: Double?) -> CGImage {
            let w = 900, h = 700
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 0.85, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
            ctx.rotate(by: roll * .pi / 180)   // the picture turned counterclockwise by `roll` (y up here)
            ctx.setStrokeColor(CGColor(gray: 0.15, alpha: 1))
            ctx.setLineWidth(6)
            for x in stride(from: -360.0, through: 360, by: 180) {
                // (Uprights lean apart, more the further from the middle: looking up.)
                let lean = keystone * x / 360 * .pi / 180
                ctx.move(to: CGPoint(x: x - 300 * tan(lean), y: -300)); ctx.addLine(to: CGPoint(x: x + 300 * tan(lean), y: 300))
            }
            ctx.strokePath()
            if let counter {
                ctx.setLineWidth(10)
                ctx.move(to: CGPoint(x: -420, y: -120 - 420 * tan(counter * .pi / 180)))
                ctx.addLine(to: CGPoint(x: 420, y: -120 + 420 * tan(counter * .pi / 180)))
                ctx.strokePath()
            }
            return ctx.makeImage()!
        }
        let level = await VisionServices.straightenAngle(room(roll: 0, keystone: 0, counter: 7))
        check(level.map { abs($0) < 0.6 } ?? true, "a room's receding counter doesn't tilt it: its plumb door frames say level (\(String(describing: level)))")
        let rolled = await VisionServices.straightenAngle(room(roll: 2, keystone: 6, counter: nil))
        check(rolled.map { abs($0 - 2) < 0.6 } == true, "uprights leaning apart in perspective still show a 2° tilt (\(String(describing: rolled)))")
        // A quay and a breakwater's waterline converging on a ship (one rising 4°, one falling 4°), a faint
        // level horizon above them, and no uprights: perspective, not a tilted camera.
        let harbor: CGImage = {
            let w = 900, h = 700
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 0.8, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
            ctx.setLineWidth(3)
            ctx.move(to: CGPoint(x: 0, y: 400)); ctx.addLine(to: CGPoint(x: 500, y: 400)); ctx.strokePath()
            ctx.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
            ctx.setLineWidth(10)
            ctx.move(to: CGPoint(x: 0, y: 330)); ctx.addLine(to: CGPoint(x: 900, y: 330 + 900 * tan(4 * Double.pi / 180))); ctx.strokePath()
            ctx.move(to: CGPoint(x: 0, y: 250)); ctx.addLine(to: CGPoint(x: 900, y: 250 - 900 * tan(4 * Double.pi / 180))); ctx.strokePath()
            return ctx.makeImage()!
        }()
        // A street as a camera sees it, turned and looking up or down: two rows of buildings, every edge of them where
        // it falls in perspective. Hardly a line in it is level or plumb in the picture, level as it is or not.
        func street(roll: Double, pitch: Double, yaw: Double, focal: Double = 750) -> CGImage {
            let w = 1000, h = 750
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 0.85, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setStrokeColor(CGColor(gray: 0.2, alpha: 1)); ctx.setLineWidth(3)
            let (r, p, a) = (roll * .pi / 180, pitch * .pi / 180, yaw * .pi / 180)
            // (Right, up and away from the camera, in meters; the picture's own y runs up here.)
            func line(_ from: SIMD3<Double>, _ to: SIMD3<Double>) {
                func seen(_ v: SIMD3<Double>) -> SIMD3<Double> {
                    let x = v.x * cos(a) - v.z * sin(a), z = v.x * sin(a) + v.z * cos(a)
                    let y = v.y * cos(p) + z * sin(p), away = z * cos(p) - v.y * sin(p)
                    return SIMD3(x * cos(r) - y * sin(r), x * sin(r) + y * cos(r), away)
                }
                var one = seen(from), two = seen(to)
                if one.z < 1, two.z < 1 { return }
                if one.z < 1 { one += (two - one) * ((1 - one.z) / (two.z - one.z)) }
                if two.z < 1 { two += (one - two) * ((1 - two.z) / (one.z - two.z)) }
                ctx.move(to: CGPoint(x: 500 + focal * one.x / one.z, y: 375 + focal * one.y / one.z))
                ctx.addLine(to: CGPoint(x: 500 + focal * two.x / two.z, y: 375 + focal * two.y / two.z))
                ctx.strokePath()
            }
            for side in [-6.0, 7] {
                for z in stride(from: 6.0, through: 46, by: 8) { line(SIMD3(side, -1.6, z), SIMD3(side, 10, z)) }
                for y in [-1.6, 2, 5, 8, 10] { line(SIMD3(side, y, 4), SIMD3(side, y, 46)) }
            }
            return ctx.makeImage()!
        }
        var streets: [String] = [], straight = true
        for (roll, pitch, yaw) in [(0.0, 0.0, 25.0), (0, 14, -20), (5, 10, 25), (-9, -12, 15), (3, 20, -30)] {
            let m = await VisionServices.straightenAngle(street(roll: roll, pitch: pitch, yaw: yaw))
            streets.append(m.map { String(format: "%.1f°→%.1f°", roll, $0) } ?? String(format: "%.1f°→none", roll))
            if m == nil || abs(m! - roll) > 0.5 { straight = false }
        }
        check(straight, "a street in perspective is leveled by all its lines together, looking up, down or along it: " + streets.joined(separator: ", "))
        // A very wide lens (an iPhone's 0.5×) looking up: taken for a phone's main camera, its lines say something else.
        let wide = street(roll: 6, pitch: -24, yaw: 50, focal: 380)
        let known = await VisionServices.straightenAngle(wide, focal: 380), guessed = await VisionServices.straightenAngle(wide)
        check(known.map { abs($0 - 6) < 0.5 } == true && guessed.map { abs($0 - 6) < 2 } != true,
              "a very wide lens is reckoned with (6.0°→\(String(describing: known)); taken for an ordinary one: \(String(describing: guessed)))")
        // The lens as a photo says it, in the pixels of the small copy; not said of a picture tilted here.
        if let photo = decodedByName["rotated-exif6.jpg"], let small = await EditRenderer.shared.render(photo, edits: EditState(), maxDimension: 300, stage: .beforeCrop)?.image {
            var said = photo.properties, tilted = EditState()
            tilted.verticalTilt = 5
            var exif = said[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = 24
            exif[kCGImagePropertyExifPixelXDimension as String] = 900
            exif[kCGImagePropertyExifPixelYDimension as String] = 600
            said[kCGImagePropertyExifDictionary as String] = exif
            let d = DecodedImage(url: photo.url, cgImage: photo.cgImage, isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0, typeIdentifier: photo.typeIdentifier,
                                 properties: said, sourceOrientation: photo.sourceOrientation, isVector: false)
            let focal = VisionServices.focal(of: d, edits: EditState(), in: small)
            check(focal.map { abs($0 - 24 / 43.27 * hypot(300, 200)) < 1 } == true && VisionServices.focal(of: d, edits: tilted, in: small) == nil,
                  "the lens is read from the photo, for the small copy it's looked at in (\(String(describing: focal)))")
        }
        // With Pencil Sketch on, turned and cropped already: it's the photo that's looked at, not the drawing.
        let sketched = DecodedImage(url: URL(fileURLWithPath: "/dev/null"), cgImage: street(roll: 5, pitch: 10, yaw: 25), isHDR: false, isAnimated: false, pageCount: 1, pageIndex: 0,
                                    typeIdentifier: nil, properties: [:], sourceOrientation: .up, isVector: false)
        var drawn = EditState()
        drawn.filter = .pencil
        drawn.straighten = -8
        drawn.crop = CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.5)
        let photo = await EditRenderer.shared.render(sketched, edits: drawn.unleveled, maxDimension: 1024, stage: .beforeCrop)?.image
        drawn.straighten = 0
        drawn.crop = nil
        let drawing = await EditRenderer.shared.render(sketched, edits: drawn, maxDimension: 1024, stage: .beforeCrop)?.image
        if let photo, let drawing {
            let right = await VisionServices.straightenAngle(photo), off = await VisionServices.straightenAngle(drawing)
            check(right.map { abs($0 - 5) < 0.3 } == true && photo.width == 1000 && drawn.filter == .pencil && drawn.unleveled.filter == .none,
                  "a sketched picture is leveled by the photo under the sketch (5.0°→\(String(describing: right)); by the drawing: \(String(describing: off)))")
        } else { check(false, "the picture to level didn't render") }
        // A sea at sunset, hazy, with people in front of most of it, and beside them a pool's edge that slants: the
        // horizon levels it. In one it's a little darker than the sky, in the other as bright, and only its color differs.
        func sunset(_ tilt: Double, sky: CGColor, sea: CGColor) -> CGImage {
            let w = 1000, h = 750
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(sky); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.saveGState()
            ctx.translateBy(x: 500, y: 520); ctx.rotate(by: tilt * .pi / 180)
            ctx.setFillColor(sea); ctx.fill(CGRect(x: -900, y: -1200, width: 1800, height: 1200))
            ctx.restoreGState()
            ctx.setFillColor(CGColor(gray: 0.35, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 120, y: -300, width: 330, height: 900)); ctx.fillEllipse(in: CGRect(x: 700, y: -200, width: 60, height: 900))
            ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1)); ctx.setLineWidth(5)
            ctx.move(to: CGPoint(x: 460, y: 300)); ctx.addLine(to: CGPoint(x: 1000, y: 300 + 540 * tan((tilt + 9) * .pi / 180))); ctx.strokePath()
            return ctx.makeImage()!
        }
        let hazy = await VisionServices.straightenAngle(sunset(-3, sky: CGColor(red: 0.86, green: 0.84, blue: 0.82, alpha: 1), sea: CGColor(red: 0.8, green: 0.78, blue: 0.76, alpha: 1)))
        let colored = await VisionServices.straightenAngle(sunset(4, sky: CGColor(red: 1, green: 0.96, blue: 0.62, alpha: 1), sea: CGColor(red: 1, green: 0.925, blue: 0.80, alpha: 1)))
        check(hazy.map { abs($0 + 3) < 0.4 } == true && colored.map { abs($0 - 4) < 0.4 } == true,
              "a sea horizon levels a picture with people in front of it, by brightness (-3.0°→\(String(describing: hazy))) or by color alone (4.0°→\(String(describing: colored)))")
        // Nothing but grain: no answer.
        var grain = RGBABitmap(width: 800, height: 600)
        for i in 0..<(800 * 600) { let v = UInt8(max(0, min(255, 128 + rng.next() * 30))); for k in 0..<3 { grain.pixels[i * 4 + k] = v }; grain.pixels[i * 4 + 3] = 255 }
        if let image = grain.makeImage(space: CGColorSpace(name: CGColorSpace.sRGB)!) {
            let none = await VisionServices.straightenAngle(image)
            check(none == nil, "a picture of nothing but grain is left as it is (\(String(describing: none)))")
        }
        let converging = await VisionServices.straightenAngle(harbor)
        check(converging.map { abs($0) < 0.6 } ?? true, "lines converging in perspective (a quay, a breakwater) don't pass for a tilted horizon (\(String(describing: converging)))")
    }

    // MARK: Live Photos

    /// Live Photos, made here (no one's photos): a still and its motion, a movie whose frames show a red bar moving
    /// across the scene, the still taken when it's half way. Found as a pair (and not with another's identifier);
    /// Save keeps it one, with the edits on its motion, which Photos accepts; a key photo chosen from the motion is
    /// the picture, at the still's size, and saved as one; still-only saves and tools unpair it, the motion going
    /// to the Trash; Trash, Rename, Move and Copy take the motion along. (`AOK_SELFTEST_ONLY=live` runs just these.)
    private static func liveChecks(out: URL) async {
        let fm = FileManager.default
        let folder = out.appendingPathComponent("live").standardizedFileURL
        let trash = out.appendingPathComponent("live-trash").standardizedFileURL
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        Trash.testFolder = trash
        defer { Trash.testFolder = nil }
        Prefs.setBool(false, PrefKey.confirmOverwrite)
        Prefs.setBool(false, PrefKey.trashOriginalOnSave)   // (never the user's Trash)
        let frames = 30, fps: Int32 = 30
        /// The bar's middle, as a fraction of the width, in frame `i` (the still's is frame 15's).
        func barCenter(_ i: Int) -> Double { 0.1 + 0.025 * Double(i) + 0.015 }
        func scene(_ w: Int, _ h: Int, frame i: Int) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [CGColor(red: 0.25, green: 0.35, blue: 0.55, alpha: 1),
                                                                                                      CGColor(red: 0.45, green: 0.5, blue: 0.4, alpha: 1)] as CFArray, locations: nil)!
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: w, y: h), options: [])
            // Blocks to see the alignment by.
            for k in 0..<12 {
                let g = CGFloat(k % 3) * 0.3 + 0.1
                ctx.setFillColor(CGColor(red: g, green: g, blue: 1 - g, alpha: 1))
                ctx.fill(CGRect(x: CGFloat(w) * (0.05 + 0.08 * CGFloat(k)), y: CGFloat(h) * (k % 2 == 0 ? 0.1 : 0.7), width: CGFloat(w) * 0.05, height: CGFloat(h) * 0.12))
            }
            ctx.setFillColor(CGColor(red: 0.9, green: 0.05, blue: 0.05, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(w) * (barCenter(i) - 0.015), y: CGFloat(h) * 0.3, width: CGFloat(w) * 0.03, height: CGFloat(h) * 0.35))
            return ctx.makeImage()!
        }
        /// Where the red bar's middle is, as a fraction of the width (nil: no bar).
        func bar(_ image: CGImage) -> Double? {
            let small = VisionServices.downscaledSync(image, maxDimension: 200)
            let w = small.width, h = small.height
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
            var columns: [Double] = []
            for x in 0..<w {
                var red = 0.0
                for y in 0..<h {
                    let i = (y * w + x) * 4
                    red += Double(px[i]) - (Double(px[i + 1]) + Double(px[i + 2])) / 2
                }
                columns.append(red / Double(h))
            }
            let strong = columns.indices.filter { columns[$0] > 40 }
            guard !strong.isEmpty else { return nil }
            return (Double(strong.reduce(0, +)) / Double(strong.count) + 0.5) / Double(w)
        }
        func brightness(_ image: CGImage) -> Double {
            let small = VisionServices.downscaledSync(image, maxDimension: 64)
            let w = small.width, h = small.height
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
            var sum = 0.0
            for i in stride(from: 0, to: px.count, by: 4) { sum += Double(px[i]) + Double(px[i + 1]) + Double(px[i + 2]) }
            return sum / Double(w * h * 3)
        }
        func cg(_ image: CIImage) -> CGImage? {
            EditRenderer.shared.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        /// Whether Photos takes the two as a Live Photo (nothing is added to the library).
        func photosAccepts(_ still: URL, _ movie: URL) async -> Bool {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let once = OnceFlag()
                PHLivePhoto.request(withResourceFileURLs: [still, movie], placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { live, info in
                    if live == nil || (info[PHLivePhotoInfoIsDegradedKey] as? Bool) != true {
                        if once.claim() { continuation.resume(returning: live != nil) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if once.claim() { continuation.resume(returning: false) } }
            }
        }
        /// A Live Photo named `name` in `dir`: its still (1200×900) and its movie (640×480).
        func makePair(_ name: String, in dir: URL, identifier: String = UUID().uuidString, movieIdentifier: String? = nil) async throws -> (still: URL, movie: URL) {
            let still = dir.appendingPathComponent(name).appendingPathExtension("HEIC")
            try ImageWriter.write(scene(1200, 900, frame: 15), to: still, format: .heic, quality: 0.9, sourceProperties: [:], metadata: .keepAll,
                                  extraProperties: LivePhoto.pairing([:], identifier: identifier))
            // The frames, then the movie made a Live Photo's (its identifier, and when the still was taken).
            let raw = out.appendingPathComponent("\(name)-raw-\(UUID().uuidString.prefix(4)).mov")
            let writer = try AVAssetWriter(outputURL: raw, fileType: .mov)
            // (Its colors said, as a camera's are: P3, with video's tone curve.)
            let tags: [String: Any] = [kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_P3_D65,
                                       kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_709_2,
                                       kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_601_4]
            let space = CVImageBufferCreateColorSpaceFromAttachments(tags as CFDictionary)!.takeRetainedValue()
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 480,
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_601_4]])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 480])
            writer.add(input)
            writer.startWriting()
            writer.startSession(atSourceTime: .zero)
            for i in 0..<frames {
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                guard let buffer else { throw LivePhoto.Failure.notWritten("buffer") }
                CVBufferSetAttachments(buffer, tags as CFDictionary, .shouldPropagate)
                CVPixelBufferLockBaseAddress(buffer, [])
                let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 480, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                ctx.draw(scene(640, 480, frame: i), in: CGRect(x: 0, y: 0, width: 640, height: 480))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? LivePhoto.Failure.notWritten("frames") }
            let m = try await LivePhoto.motion(at: raw)
            let movie = dir.appendingPathComponent(name).appendingPathExtension("MOV")
            let framing = LivePhoto.Framing(orientation: .up, stillSize: CGSize(width: 1200, height: 900), edit: { $0 }, maxDimension: 640)
            try await LivePhoto.writeEdited(m, to: movie, identifier: movieIdentifier ?? identifier,
                                            keyTime: CMTime(value: 15, timescale: fps), framing: framing)
            try? fm.removeItem(at: raw)
            return (still, movie)
        }
        func decoded(_ url: URL) -> DecodedImage? { try? ImageDecoder.decode(url: url, page: 0, allowHDR: true) }

        do {
            // Found, and not found.
            let pair = try await makePair("Pair", in: folder)
            let stranger = try await makePair("Stranger", in: folder, movieIdentifier: UUID().uuidString)
            let found = await LivePhoto.motionFile(for: pair.still)
            let notFound = await LivePhoto.motionFile(for: stranger.still)
            let accepted = await photosAccepts(pair.still, pair.movie), refused = await photosAccepts(stranger.still, stranger.movie)
            check(found?.standardizedFileURL == pair.movie.standardizedFileURL && LiveFiles.shared.looksLive(pair.still) && notFound == nil && accepted && !refused,
                  "a still and the movie with its name and identifier are a Live Photo (Photos takes them: \(accepted)); a movie with another identifier isn't (\(refused ? "taken" : "refused"))")
            let model = ViewerModel()
            model.openFolder(folder, selecting: pair.still)
            for _ in 0..<100 where model.decoded?.url != pair.still.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            guard let d = model.decoded, d.url == pair.still.standardizedFileURL else { throw LivePhoto.Failure.unreadable("the still didn't open") }
            check(model.currentIsLive && model.canChooseKeyPhoto && model.items.count == 2,
                  "it shows as a Live Photo, a key photo can be chosen, and the movies aren't listed (\(model.items.count) pictures)")

            // What plays: the motion with the edits on it, the picture's shape.
            var e = EditState()
            e.crop = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.7)
            e.exposure = 0.7
            let aspect = (0.6 * 1200) / (0.7 * 900)
            if let preview = try await LivePreviews.shared.movie(still: d, edits: e, maxDimension: 640) {
                let pm = try await LivePhoto.motion(at: preview)
                let size = pm.shownSize
                check(max(size.width, size.height) <= 640 && abs(size.width / size.height - aspect) < 0.02,
                      String(format: "what plays is the motion cropped as the picture is (%.0f×%.0f)", size.width, size.height))
            } else {
                check(false, "what plays: no movie")
            }

            // Making it stops when it's no longer wanted (another picture, a tool), and leaves nothing behind.
            var sketched = EditState()
            sketched.filter = .pencil
            let (wanted, pencil) = (d, sketched)
            func unfinished() -> Int {
                ((try? fm.contentsOfDirectory(atPath: LivePreviews.folder.path)) ?? []).filter { $0.hasPrefix(".") && $0.hasSuffix(".mov") }.count
            }
            let making = Task.detached { try await LivePreviews.shared.movie(still: wanted, edits: pencil, maxDimension: 640) }
            try await Task.sleep(for: .seconds(1))
            let begun = unfinished(), leftAt = Date()
            making.cancel()
            let outcome = await making.result
            let wait = Date().timeIntervalSince(leftAt)
            var gaveUp = false
            if case .failure(let error) = outcome { gaveUp = error is CancellationError }
            check(begun == 1 && gaveUp && wait < 2 && unfinished() == 0, String(format: "a sketched motion that's no longer wanted stops being made (%d begun, stopped in %.1f s, %d left)", begun, wait, unfinished()))

            // A key photo chosen from the motion: frame 6, at the still's size.
            var keyed = EditState()
            keyed.keyPhoto = 0.2
            try await MaskStore.shared.prepare(keyed, for: d)
            let keyRender = EditRenderer.shared.renderSync(d, edits: keyed, maxDimension: nil)?.image
            let keyBar = keyRender.flatMap(bar), stillBar = bar(d.cgImage)
            check(keyRender?.width == 1200 && keyRender?.height == 900 && abs((keyBar ?? 0) - barCenter(6)) < 0.02 && abs((stillBar ?? 0) - barCenter(15)) < 0.02,
                  String(format: "a key photo 0.2 s in is that moment, at the still's size (the bar at %.3f; frame 6's %.3f, the still's %.3f)",
                         keyBar ?? -1, barCenter(6), stillBar ?? -1))
            // Its frame let go of (only ten are kept): a render gets it again, and doesn't make do with the still.
            KeyPhotos.shared.forget(d.url)
            let againBar = (await EditRenderer.shared.render(d, edits: keyed, maxDimension: nil)?.image).flatMap(bar)
            KeyPhotos.shared.forget(d.url)
            let shapeBar = (await EditRenderer.shared.render(d, edits: keyed, maxDimension: 800, stage: .beforeCrop)?.image).flatMap(bar)
            check(abs((againBar ?? 9) - barCenter(6)) < 0.02 && abs((shapeBar ?? 9) - barCenter(6)) < 0.02,
                  String(format: "a key photo whose frame was let go of is taken from the motion again (the bar at %.3f, and at %.3f before the crop; frame 6's %.3f, the still's %.3f)",
                         againBar ?? -1, shapeBar ?? -1, barCenter(6), stillBar ?? -1))
            try await MaskStore.shared.prepare(keyed, for: d)
            // With a key photo, the subject's found on the key photo, and kept apart from the camera's still's.
            let keyPicture = EditRenderer.shared.picture(d, keyPhoto: 0.2)
            let pictureBar = keyPicture.flatMap(bar)
            check(abs((pictureBar ?? 9) - barCenter(6)) < 0.02 && MaskStore.subjectKey(d.url, keyPhoto: 0.2) != MaskStore.subjectKey(d.url, keyPhoto: nil)
                  && MaskStore.subjectKey(d.url, keyPhoto: nil) == d.url,
                  String(format: "with a key photo, the subject's looked for on it (the bar at %.3f; frame 6's %.3f), its mask kept apart", pictureBar ?? -1, barCenter(6)))

            await keyPhotoToolChecks(d, model: model, time: 0.2, bar: barCenter(6), stillBar: barCenter(15))

            // Save: still and motion together, the edits on both, and Photos takes them.
            let originalBrightness = brightness(d.cgImage.cropping(to: CGRect(x: 120, y: 180, width: 720, height: 630))!)
            try await model.writeOver(url: d.url, decoded: d, edits: e, format: .heic)
            let savedStill = decoded(pair.still)
            let saved = try await LivePhoto.motion(at: pair.movie)
            let (stored, _) = try await LivePhoto.frame(of: saved, at: saved.stillTime)
            let frame = cg(stored)
            let stillID = LivePhoto.identifier(ofStill: pair.still)
            let takes = await photosAccepts(pair.still, pair.movie)
            let frameBar = frame.flatMap(bar), savedBar = savedStill.flatMap { bar($0.cgImage) }
            let expectedBar = (barCenter(15) - 0.1) / 0.6
            let frameLight = frame.map(brightness) ?? 0, stillLight = savedStill.map { brightness($0.cgImage) } ?? 0
            check(stillID != nil && stillID == saved.identifier && takes && abs(saved.stillTime.seconds - 0.5) < 0.02
                  && abs(saved.shownSize.width / saved.shownSize.height - aspect) < 0.02,
                  String(format: "Save keeps a Live Photo one: the same identifier in both (%@), its moment kept (%.2f s), the motion cropped as the still (%.0f×%.0f), and Photos takes them: %@",
                         stillID == saved.identifier ? "yes" : "no", saved.stillTime.seconds, saved.shownSize.width, saved.shownSize.height, takes ? "yes" : "no"))
            check(abs((frameBar ?? 9) - expectedBar) < 0.03 && abs((savedBar ?? 9) - expectedBar) < 0.03 && abs(frameLight - stillLight) < 8 && stillLight - originalBrightness > 15,
                  String(format: "its motion has the edits on it: at its moment it's the saved still (the bar at %.3f and %.3f, %.3f expected; brightness %.0f and %.0f, %.0f before)",
                         frameBar ?? -1, savedBar ?? -1, expectedBar, frameLight, stillLight, originalBrightness))

            // Save with a key photo: it's the still, and the motion's moment.
            let keyPair = try await makePair("Keyed", in: folder)
            if let k = decoded(keyPair.still) {
                try await model.writeOver(url: k.url, decoded: k, edits: keyed, format: .heic)
                let km = try await LivePhoto.motion(at: keyPair.movie)
                let kBar = decoded(keyPair.still).flatMap { bar($0.cgImage) }
                let kTakes = await photosAccepts(keyPair.still, keyPair.movie)
                check(abs(km.stillTime.seconds - 0.2) < 0.02 && abs((kBar ?? 9) - barCenter(6)) < 0.025 && kTakes,
                      String(format: "saved with a key photo, the still is that moment (the bar at %.3f) and so is the motion's (%.2f s); Photos takes them: %@",
                             kBar ?? -1, km.stillTime.seconds, kTakes ? "yes" : "no"))
            }

            // A tool's still-only result: the motion goes to the Trash, and the still is unpaired.
            let alone = try await makePair("Alone", in: folder)
            if let a = decoded(alone.still) {
                try await model.writeOver(url: a.url, decoded: a, edits: e, format: .heic, transform: { $0 })
                let trashed = (fm.enumerator(at: trash, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).contains { $0.lastPathComponent == "Alone.MOV" }
                LiveFiles.shared.forget(alone.still)
                check(!fm.fileExists(atPath: alone.movie.path) && trashed && LivePhoto.identifier(ofStill: alone.still) == nil && !LiveFiles.shared.looksLive(alone.still),
                      "a still-only result is saved unpaired, its motion moved to the Trash (\(trashed ? "there" : "not there"))")
            }

            // Rename, Copy, Move to Trash take the motion along.
            if let item = model.allItems.first(where: { $0.url == pair.still.standardizedFileURL }) {
                let renamed = model.rename(item, to: "Renamed")
                let newStill = folder.appendingPathComponent("Renamed.HEIC"), newMovie = folder.appendingPathComponent("Renamed.MOV")
                let paired = await LivePhoto.motionFile(for: newStill)
                check(renamed && fm.fileExists(atPath: newMovie.path) && !fm.fileExists(atPath: pair.movie.path) && paired != nil,
                      "Rename renames the motion too, and they're still a pair")
                let other = out.appendingPathComponent("live-other")
                try? fm.createDirectory(at: other, withIntermediateDirectories: true)
                try? fm.copyItem(at: newMovie, to: other.appendingPathComponent("Renamed.MOV"))   // (a movie in the way)
                let copied = model.moveOrCopy([newStill.standardizedFileURL], to: other, copy: true)
                let copyStill = other.appendingPathComponent("Renamed 2.HEIC")
                let copyPaired = await LivePhoto.motionFile(for: copyStill)
                check(copied.count == 1 && copyPaired?.lastPathComponent == "Renamed 2.MOV" && fm.fileExists(atPath: newMovie.path),
                      "Copy copies the motion too, under the still's name (a movie in the way: “\(copyPaired?.lastPathComponent ?? "none")”)")
                model.moveToTrash([newStill.standardizedFileURL])
                let inTrash = (fm.enumerator(at: trash, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).map(\.lastPathComponent)
                check(!fm.fileExists(atPath: newStill.path) && !fm.fileExists(atPath: newMovie.path) && inTrash.contains("Renamed.MOV") && inTrash.contains("Renamed.HEIC"),
                      "Move to Trash takes the motion too")
            } else {
                check(false, "rename: the Live Photo isn't listed")
            }
            // A movie with the still's name but another identifier isn't its motion: no badge, and it stays put.
            let strangerLive = LiveFiles.shared.looksLive(stranger.still)
            model.moveToTrash([stranger.still.standardizedFileURL])
            check(!strangerLive && !fm.fileExists(atPath: stranger.still.path) && fm.fileExists(atPath: stranger.movie.path),
                  "a movie with another identifier isn't shown as the still's motion (\(strangerLive ? "shown" : "not shown")), and stays when the still goes to the Trash")

            // Two stills with one name: the movie is neither's.
            let twin = try await makePair("Twin", in: folder)
            let twinLiveAlone = LiveFiles.shared.looksLive(twin.still)
            try ImageWriter.write(scene(400, 300, frame: 0), to: folder.appendingPathComponent("Twin.JPG"), format: .jpeg, quality: 0.9, sourceProperties: [:], metadata: .keepAll)
            LiveFiles.shared.forget(twin.still)
            let twinLive = LiveFiles.shared.looksLive(twin.still), twinMotion = await LivePhoto.motionFile(for: twin.still)
            check(twinLiveAlone && !twinLive && twinMotion == nil,
                  "a movie two stills share a name with (Twin.HEIC, Twin.JPG) is neither's (\(twinLive ? "taken" : "not taken"); alone, \(twinLiveAlone ? "taken" : "not taken"))")

            // A movie that comes after the still was looked at is found.
            let late = try await makePair("Late", in: folder)
            let aside = out.appendingPathComponent("Late-aside.MOV")
            try fm.moveItem(at: late.movie, to: aside)
            let beforeMovie = LiveFiles.shared.looksLive(late.still)
            try fm.moveItem(at: aside, to: late.movie)
            let afterMovie = LiveFiles.shared.looksLive(late.still)
            check(!beforeMovie && afterMovie, "a movie that arrives after its still was looked at is found (before: \(beforeMovie), after: \(afterMovie))")

        } catch {
            check(false, "Live Photos: \(error.localizedDescription)")
        }
    }

    /// With a key photo chosen, the tools work on it, not on the camera's still (until 1.17.2 their patches were made from
    /// the still, and showed its moment on the key photo). On `liveChecks`' scene: the red bar's middle is at `bar` in the
    /// key photo and at `stillBar` in the still, 0...1 of the width; it's 0.03 wide.
    private static func keyPhotoToolChecks(_ d: DecodedImage, model: ViewerModel, time: Double, bar: Double, stillBar: Double) async {
        let w = Int(d.pixelSize.width), h = Int(d.pixelSize.height), rows = Int(0.4 * Double(h))..<Int(0.6 * Double(h))
        var keyed = EditState()
        keyed.keyPhoto = time
        func pixels(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return px
        }
        /// The key photo with `removals` on it.
        func shown(_ removals: [Removal]?) throws -> [UInt8] {
            var e = keyed
            e.removals = removals
            guard let image = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image else { throw RemovalError.failed }
            return pixels(image)
        }
        /// The average color from `x0` to `x1` (0...1 of the width), in the bar's rows.
        func color(_ px: [UInt8], _ x0: Double, _ x1: Double) -> (r: Double, g: Double, b: Double) {
            var sum = (r: 0.0, g: 0.0, b: 0.0), n = 0.0
            for y in rows {
                for x in Int(x0 * Double(w))..<Int(x1 * Double(w)) {
                    let i = (y * w + x) * 4
                    sum.r += Double(px[i]); sum.g += Double(px[i + 1]); sum.b += Double(px[i + 2]); n += 1
                }
            }
            return (sum.r / n, sum.g / n, sum.b / n)
        }
        func red(_ px: [UInt8], _ x0: Double, _ x1: Double) -> Double { let c = color(px, x0, x1); return c.r - (c.g + c.b) / 2 }
        /// Painted from `x0` to `x1`, over the bar's rows and a little past them.
        func painted(_ x0: Double, _ x1: Double) -> CIImage {
            CIImage(color: .white).cropped(to: CGRect(x: x0 * Double(w), y: 0.27 * Double(h), width: (x1 - x0) * Double(w), height: 0.41 * Double(h)))
                .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: w, height: h)))
        }
        do {
            let before = try shown(nil)
            let bare = red(before, stillBar - 0.03, stillBar + 0.03), onBar = red(before, bar - 0.008, bar + 0.008)

            // Beside where the still's bar is: nothing of it comes along.
            let beside = try await ObjectRemover.remove(d, after: [], keyPhoto: time, mask: painted(stillBar - 0.09, stillBar), grow: 6, method: .match, seed: 7)
            let filled = red(try shown([beside]), stillBar - 0.03, stillBar + 0.03)
            check(abs(filled - bare) < 6, String(format: "Remove Objects on a key photo fills from it, not from the still (red where only the still has the bar: %.0f, %.0f before)", filled, bare))

            // Copied from the key photo's bar.
            let to = 0.75
            let copy = try await ObjectRemover.clone(d, after: [], keyPhoto: time, mask: painted(to - 0.012, to + 0.012), offset: CGVector(dx: (bar - to) * Double(w), dy: 0), heal: false)
            let copied = red(try shown([copy]), to - 0.008, to + 0.008)
            check(onBar > 100 && copied > 0.9 * onBar, String(format: "Clone & Heal on a key photo copies what's in it (the bar's red %.0f, copied %.0f)", onBar, copied))

            // Made green where only the still has the bar: an even green, without the bar's outline in it.
            let recolored = try await ObjectRemover.recolor(d, after: [], keyPhoto: time, mask: painted(stillBar - 0.05, stillBar + 0.05), color: ChangeRequest.colors["green"]!)
            let after = try shown([recolored])
            let here = color(after, stillBar - 0.012, stillBar + 0.012), aside = color(after, stillBar + 0.022, stillBar + 0.04)
            check(here.g > here.r + 20 && abs(here.r - aside.r) + abs(here.g - aside.g) + abs(here.b - aside.b) < 6,
                  String(format: "Change Objects on a key photo changes what's in it (green %.0f %.0f %.0f where only the still has the bar, %.0f %.0f %.0f beside it)",
                         here.r, here.g, here.b, aside.r, aside.g, aside.b))

            // Selected as a reflection there: there's next to nothing to take off, and the still's bar isn't put there.
            let lifted = try await ObjectRemover.liftReflection(d, after: [], keyPhoto: time, mask: painted(stillBar - 0.03, stillBar + 0.03))
            let left = red(try shown([lifted]), stillBar - 0.012, stillBar + 0.012)
            check(abs(left - bare) < 10, String(format: "a reflection selected on a key photo is taken off it (red where only the still has the bar: %.0f, %.0f before)", left, bare))
            if ReflectionModel.isInstalled {
                let removal = try await ObjectRemover.removeReflections(d, after: [], keyPhoto: time, mask: painted(stillBar - 0.03, stillBar + 0.03))
                let there = red(try shown([removal]), stillBar - 0.012, stillBar + 0.012)
                check(abs(there - bare) < 25, String(format: "Remove Reflections on a key photo works on it (red where only the still has the bar: %.0f, %.0f before)", there, bare))
            }

            // Generate a Background: the key photo, and what's cut out of it.
            model.updateEdits("Key Photo") { $0.keyPhoto = time }
            MaskStore.shared.setSubjectMask(painted(bar - 0.015, bar + 0.015).composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))),
                                            for: MaskStore.subjectKey(d.url, keyPhoto: time))
            model.updateEdits("Remove Background") { $0.cutout = .subject }
            let source = await model.backgroundSource()
            let photo = source.map { pixels($0.photo) }
            let there = photo.map { red($0, bar - 0.008, bar + 0.008) } ?? -1, stillThere = photo.map { red($0, stillBar - 0.008, stillBar + 0.008) } ?? -1
            check(there > 0.9 * onBar && stillThere < 20, String(format: "Generate a Background on a key photo is given that moment (the bar's red %.0f where it is in it, %.0f where the still has it)", there, stillThere))
            model.updateEdits("Undo") { $0 = EditState() }
        } catch {
            check(false, "tools on a key photo: \(error.localizedDescription)")
        }
    }

    /// Real Live Photos (`AOK_LIVE_PAIRS`: stills, separated by `:`), copied into `AOK_LIVE_OUT` with their movies
    /// (only read where they are) and saved there: cropped and lightened, then with a key photo half a second before
    /// the camera's. Each saved movie's frame at its moment is written beside its still, to look at; Photos must take
    /// each pair, and the frame must be the still, near enough.
    private static func liveRealChecks(_ stills: [URL], into folder: URL) async {
        let fm = FileManager.default
        Prefs.setBool(false, PrefKey.confirmOverwrite)
        Prefs.setBool(false, PrefKey.trashOriginalOnSave)
        Trash.testFolder = folder.appendingPathComponent("trash")
        defer { Trash.testFolder = nil }
        func small(_ image: CGImage, _ w: Int = 96) -> [Double] {
            let h = max(1, Int((Double(image.height) / Double(image.width) * Double(w)).rounded()))
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return stride(from: 0, to: px.count, by: 4).map { (Double(px[$0]) + Double(px[$0 + 1]) + Double(px[$0 + 2])) / 3 }
        }
        func difference(_ a: CGImage, _ b: CGImage) -> Double {
            let x = small(a), y = small(b)
            guard x.count == y.count else { return 999 }
            return zip(x, y).map { abs($0 - $1) }.reduce(0, +) / Double(x.count)
        }
        func shown(_ movie: URL, at time: CMTime) async -> CGImage? {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
            g.appliesPreferredTrackTransform = true
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
            return try? await g.image(at: time).image
        }
        func accepted(_ still: URL, _ movie: URL) async -> Bool {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let once = OnceFlag()
                PHLivePhoto.request(withResourceFileURLs: [still, movie], placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { live, info in
                    if live == nil || (info[PHLivePhotoInfoIsDegradedKey] as? Bool) != true {
                        if once.claim() { continuation.resume(returning: live != nil) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if once.claim() { continuation.resume(returning: false) } }
            }
        }
        let model = ViewerModel()
        /// Mean of the picture in sRGB, as Core Image draws it (clipped, nothing tone mapped).
        func light(_ image: CGImage) -> Double {
            let ci = CIImage(cgImage: image)
            let k = 96 / ci.extent.width
            let s = ci.transformed(by: CGAffineTransform(scaleX: k, y: k))
            let w = Int(s.extent.width), h = Int(s.extent.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            EditRenderer.shared.context.render(s, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8,
                                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return stride(from: 0, to: px.count, by: 4).map { (Double(px[$0]) + Double(px[$0 + 1]) + Double(px[$0 + 2])) / 3 }.reduce(0, +) / Double(w * h)
        }
        for (n, source) in stills.enumerated() {
            guard let sourceMovie = LivePhoto.companion(of: source) else { check(false, "pair \(n + 1): no movie"); continue }
            if let d = try? ImageDecoder.decode(url: source, page: 0, allowHDR: true), let m = try? await LiveFiles.shared.motion(for: source) {
                var keyed = EditState()
                keyed.keyPhoto = m.stillTime.seconds + 0.001
                try? await MaskStore.shared.prepare(keyed, for: d)
                let plain = EditRenderer.shared.renderSync(d, edits: EditState(), maxDimension: 1024)?.image
                let key = EditRenderer.shared.renderSync(d, edits: keyed, maxDimension: 1024)?.image
                print(String(format: "  • pair %d (%@): the still renders at %.1f, its own moment as a key photo at %.1f", n + 1, d.isHDR ? "HDR" : "SDR",
                             plain.map(light) ?? -1, key.map(light) ?? -1))
            }
            for (k, keyed) in [false, true].enumerated() {
                let still = folder.appendingPathComponent("pair\(n + 1)-\(k)").appendingPathExtension(source.pathExtension)
                let movie = still.deletingPathExtension().appendingPathExtension(sourceMovie.pathExtension)
                try? fm.removeItem(at: still); try? fm.removeItem(at: movie)
                do {
                    try fm.copyItem(at: source, to: still)
                    try fm.copyItem(at: sourceMovie, to: movie)
                    let d = try ImageDecoder.decode(url: still, page: 0, allowHDR: true)
                    guard let m = try await LiveFiles.shared.motion(for: still) else { check(false, "pair \(n + 1): not found as a pair"); continue }
                    var e = EditState()
                    if keyed {
                        e.keyPhoto = max(0, m.stillTime.seconds - 0.5)
                    } else {
                        e.crop = CGRect(x: 0.1, y: 0.15, width: 0.7, height: 0.6)
                        e.exposure = 0.3
                    }
                    let t0 = Date()
                    try await model.writeOver(url: d.url, decoded: d, edits: e, format: .heic)
                    let took = Date().timeIntervalSince(t0)
                    let saved = try await LivePhoto.motion(at: movie)
                    let savedStill = try ImageDecoder.decode(url: still, page: 0, allowHDR: false).cgImage
                    let frame = await shown(movie, at: saved.stillTime)
                    if let frame { writeJPEG(frame, to: still.deletingPathExtension().appendingPathExtension("frame.jpg")) }
                    writeJPEG(savedStill, to: still.deletingPathExtension().appendingPathExtension("still.jpg"))
                    let diff = frame.map { difference($0, savedStill) } ?? 999
                    let takes = await accepted(still, movie)
                    // (A key photo is in the still's light: the original's, as shown, HDR and all.)
                    let lightBefore = light(d.cgImage), lightAfter = (try? ImageDecoder.decode(url: still, page: 0, allowHDR: true)).map { light($0.cgImage) } ?? -1
                    check(takes && LivePhoto.identifier(ofStill: still) == saved.identifier && diff < 16 && (!keyed || abs(lightAfter - lightBefore) < 8),
                          String(format: "pair %d %@: saved in %.1f s; Photos takes it: %@; its moment (%.2f s) differs from the still by %.1f (of 255); %.0f×%.0f; the still's light %.1f, %.1f before",
                                 n + 1, keyed ? "with a key photo" : "cropped and lightened", took, takes ? "yes" : "no", saved.stillTime.seconds, diff,
                                 saved.shownSize.width, saved.shownSize.height, lightAfter, lightBefore))
                } catch {
                    check(false, "pair \(n + 1): \(error.localizedDescription)")
                }
            }
        }
    }

    static func run() async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-selfTest"), i + 1 < args.count else {
            print("usage: -selfTest <folder>")
            exit(2)
        }
        // The test changes preferences as it goes, and is only there to put them back if it gets to the end: never
        // in the installed app's. (Debug builds have a bundle ID of their own for this.)
        guard Bundle.main.bundleIdentifier != Updater.releasedID else {
            print("The self-test doesn't run under \(Updater.releasedID): it would change the installed app's settings.")
            exit(2)
        }
        let folder = URL(fileURLWithPath: args[i + 1]).standardizedFileURL
        // The test drives real models, which save preferences; put them back afterwards, so each run starts alike.
        let touchedKeys = [PrefKey.sortKey, PrefKey.sortAscending, PrefKey.recentFolders, PrefKey.lastViewedFiles,
                           PrefKey.includeSubfolders, PrefKey.gridThumbnailSize, PrefKey.showFilmstrip, PrefKey.stackCopies, PrefKey.stacksByOriginal,
                           CopyOperation.blackAndWhite.key, CopyOperation.removeObjects.key, CopyOperation.changeObjects.key, CopyOperation.cloneHeal.key, CopyOperation.removeShadows.key, CopyOperation.adjustObjects.key, PrefKey.cloneHeals, PrefKey.confirmOverwrite,
                           PrefKey.trashOriginalOnSave, PrefKey.blackAndWhite, PrefKey.extendMethod, PrefKey.removalMethod,
                           PrefKey.removalBrush, PrefKey.fixBlur, CopyOperation.fixBlur.key, PrefKey.stackFronts]
        // From the defaults: a run that's interrupted leaves its settings behind (in the Debug build's own domain),
        // and they'd fail this run's checks and leave a Debug copy that overwrites originals.
        for key in touchedKeys { UserDefaults.standard.removeObject(forKey: key) }
        let savedPrefs = touchedKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("ImageViewerSelfTest-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        print("Self-test on \(folder.path)\nOutput: \(out.path)")

        // 1. Scan & decode everything.
        print("\n[Scan & decode]")
        let items = FolderScanner.sort((try? FolderScanner.scan(folder: folder, recursive: false, showHidden: false)) ?? [], by: .name, ascending: true)
        check(!items.isEmpty, "scanned \(items.count) images")
        var decodedByName: [String: DecodedImage] = [:]
        for item in items {
            let t0 = Date()
            do {
                let d = try ImageDecoder.decode(url: item.url, page: 0, allowHDR: true)
                decodedByName[item.name] = d
                let thumb = ImageDecoder.thumbnail(url: item.url, maxPixelSize: 160)
                print(String(format: "  ✓ %-22@ %5.0f×%-5.0f %@%@%@ thumb:%@ %.0f ms", item.name as NSString, d.pixelSize.width, d.pixelSize.height,
                             d.isAnimated ? "anim " : "", d.pageCount > 1 ? "\(d.pageCount)pp " : "", d.hasAlpha ? "alpha " : "",
                             thumb == nil ? "NO" : "ok", Date().timeIntervalSince(t0) * 1000))
            } catch {
                check(false, "\(item.name): \(error.localizedDescription)")
            }
        }
        // `AOK_SELFTEST_ONLY=download` (with AOK_MODELS_URL and a scratch AOK_MODELS_DIR): the object removal, Fix Blur
        // and reflection removal models' archives download, match their checksums and install.
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "download" {
            print("\n[Model download]")
            for model in [DownloadableModel.removal, .fixBlur, .restoreFaces, .reflections] {
                let started = Date()
                ModelDownloads.shared.start(model)
                for _ in 0..<3000 where ModelDownloads.shared.status[model.id] != nil { try? await Task.sleep(for: .milliseconds(100)) }
                check(model.isInstalled() && ModelDownloads.shared.failure[model.id] == nil,
                      "\(model.archives[0].file) downloads, matches its checksum and installs in \(Int(Date().timeIntervalSince(started))) s"
                      + (ModelDownloads.shared.failure[model.id].map { " (\($0))" } ?? ""))
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "fixes" {
            print("\n[Model fixes]")
            await modelFixChecks(decodedByName["Harbor Village.heic"])
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "quality" {
            print("\n[Shot quality with stacks]")
            await shotQualityChecks(folder: folder, out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "blur", let harbor = decodedByName["Harbor Village.heic"] {
            print("\n[Fix Blur]")
            await fixBlurChecks(harbor, bird: decodedByName["Hummingbird.heic"], out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"]?.hasPrefix("photos") == true {
            print("\n[The Photos library as a folder]")
            if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "photos" { await photosFolderChecks(folder: folder, out: out) }
            await photosFolderSizeCheck(folder: folder)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "watch" {
            print("\n[Pictures added by another app]")
            await folderWatchChecks(folder: folder, out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "places" {
            print("\n[Places]")
            await placesChecks(decodedByName: decodedByName)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "hdr" {
            print("\n[HDR pictures]")
            if let path = ProcessInfo.processInfo.environment["AOK_DETAIL_LAB"] {
                await detailLab(URL(fileURLWithPath: path), out: out)
                try? FileManager.default.removeItem(at: AppStorageLocation.support)
                exit(0)
            }
            if ProcessInfo.processInfo.environment["AOK_HDR_LAB"] != nil {
                await hdrSaveLab(out: out)
                try? FileManager.default.removeItem(at: AppStorageLocation.support)
                exit(0)
            }
            await hdrBufferChecks(out: out)
            await hdrLightChecks(out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "extendtexture" {
            print("\n[Extend's texture]")
            await extendTextureChecks(out: out)
        driftBlendChecks()
            await extendSampleChecks(out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "extendhdr" {
            print("\n[Extend on an HDR photo]")
            await extendHDRChecks(out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "shadow" {
            print("\n[Remove Shadows]")
            await shadowChecks(out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "reflection" {
            print("\n[Remove Reflections]")
            await reflectionChecks(decodedByName: decodedByName, out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "select" {
            print("\n[Select Object]")
            await selectionChecks(decodedByName: decodedByName, out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "live" {
            print("\n[Live Photos]")
            if let pairs = ProcessInfo.processInfo.environment["AOK_LIVE_PAIRS"], let into = ProcessInfo.processInfo.environment["AOK_LIVE_OUT"] {
                await liveRealChecks(pairs.split(separator: ":").map { URL(fileURLWithPath: String($0)) }, into: URL(fileURLWithPath: into))
            } else {
                await liveChecks(out: out)
            }
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "zoom" {
            print("\n[Zoom carried between views]")
            viewZoomChecks()
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "corners" {
            print("\n[Corners]")
            await cornersChecks(out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "tilt" {
            print("\n[Vertical and Horizontal]")
            await tiltChecks(decodedByName: decodedByName, out: out)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "straighten" {
            print("\n[Straighten]")
            await straightenChecks(decodedByName: decodedByName)
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ["clone", "wb", "colors", "newimage", "tags", "combine", "stitch", "local", "presets", "fullscreen", "smartcrop", "detail", "sketch"].contains(ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"]) {
            if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "sketch" {
                print("\n[Pencil Sketch]")
                await pencilSketchChecks(out: out)
                whiteOnlySaveChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "detail" {
                print("\n[Sharpness and Noise Reduction]")
                await detailChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "smartcrop" {
                print("\n[Smart Crop]")
                await smartCropChecks(folder: folder)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "colors" {
                print("\n[Colors changed on their own]")
                await colorMixChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "stitch" {
                print("\n[Stitch Pictures]")
                await stitchChecks(folder: folder, out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "presets" {
                print("\n[Presets]")
                await presetChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "fullscreen" {
                print("\n[Full screen]")
                await fullScreenChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "local" {
                print("\n[Objects adjusted on their own]")
                await localAdjustmentChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "combine" {
                print("\n[Combine Pictures]")
                await combineChecks(folder: folder, out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "tags" {
                print("\n[Ratings, captions, Copy Edits]")
                await tagsChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "clone" {
                print("\n[Clone & Heal]")
                await cloneHealChecks(out: out)
            } else if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "newimage" {
                print("\n[New Image]")
                await newImageChecks(out: out)
            } else {
                print("\n[White Balance]")
                await whiteBalanceChecks(out: out)
            }
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        if ["remove", "change"].contains(ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"]), let boat = decodedByName["Sailboat.heic"] {
            if ProcessInfo.processInfo.environment["AOK_SELFTEST_ONLY"] == "remove" {
                print("\n[Remove Objects]")
                await removeObjectsChecks(boat, out: out)
            }
            print("\n[Change Objects]")
            await changeObjectsChecks(boat, out: out)
            for (key, value) in savedPrefs {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
            try? FileManager.default.removeItem(at: AppStorageLocation.support)
            exit(failures == 0 ? 0 : 1)
        }
        // Edits that can't show don't count as edits (an image isn't "edited" with nothing to see or undo).
        do {
            var faint = EditState()
            faint.temperature = 0.003
            faint.straighten = 0.02
            faint.removals = []
            faint.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
            faint.extendPrompt = "a beach"
            var real = faint
            real.exposure = 0.2
            check(faint.isIdentity && !real.isIdentity, "edits that don't show (a slider a hair off zero, an empty list, a whole-picture crop) aren't edits")
        }
        if let rot = decodedByName["rotated-exif6.jpg"] {
            check(rot.pixelSize == CGSize(width: 600, height: 900), "EXIF orientation 6 displays as 600×900 portrait")
        }

        // 2. Edit rendering geometry.
        print("\n[Edit rendering]")
        if let d = decodedByName["sale-sign.jpg"] {
            var e = EditState()
            e.rotate(clockwise: true)
            check(EditRenderer.shared.outputSize(d, edits: e) == CGSize(width: 1000, height: 1600), "rotate right swaps dimensions")
            e = EditState()
            e.crop = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            check(EditRenderer.shared.outputSize(d, edits: e) == CGSize(width: 800, height: 500), "crop to center half → 800×500")
            e = EditState()
            e.straighten = 10
            let s = EditRenderer.shared.outputSize(d, edits: e)
            check(s.width < 1600 && abs(s.width / s.height - 1.6) < 0.02, String(format: "straighten 10° keeps aspect, inscribed %.0f×%.0f", s.width, s.height))
            e = EditState()
            e.exposure = 1
            e.filter = .noir
            e.vignette = 0.5
            e.autoEnhance = true
            let proxy = EditRenderer.shared.renderSync(d, edits: e, maxDimension: 800)
            check(proxy?.image.width == 800 && proxy?.fullSize == CGSize(width: 1600, height: 1000), "proxy render 800 px wide, logical size 1600×1000")
        }

        // 3. Export with metadata stripping.
        print("\n[Vertical and Horizontal]")
        await tiltChecks(decodedByName: decodedByName, out: out)
        print("\n[Corners]")
        await cornersChecks(out: out)
        print("\n[Zoom carried between views]")
        viewZoomChecks()

        print("\n[Export]")
        if let d = decodedByName["rotated-exif6.jpg"], let rendered = EditRenderer.shared.renderSync(d, edits: EditState(), maxDimension: 300) {
            for format in [ExportFormat.jpeg, .heic, .avif, .png, .tiff] where ExportFormat.writable.contains(format) {
                let url = out.appendingPathComponent("export.\(format.fileExtension)")
                do {
                    try ImageWriter.write(rendered.image, to: url, format: format, quality: 0.8, sourceProperties: d.properties, metadata: .removeLocation)
                    let src = CGImageSourceCreateWithURL(url as CFURL, nil)
                    let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
                    let gps = props[kCGImagePropertyGPSDictionary as String] != nil
                    let w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0
                    let orient = props[kCGImagePropertyOrientation as String] as? Int ?? 1
                    check(!gps && w == 200 && orient == 1, "\(format.displayName): \(w) px wide, orientation \(orient), GPS \(gps ? "present" : "removed")")
                } catch {
                    check(false, "\(format.displayName): \(error.localizedDescription)")
                }
            }
            let keep = out.appendingPathComponent("keep.jpg")
            try? ImageWriter.write(rendered.image, to: keep, format: .jpeg, quality: 0.8, sourceProperties: d.properties, metadata: .keepAll)
            let kp = CGImageSourceCreateWithURL(keep as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
            check(MetadataFormatting.gpsCoordinate(kp) != nil && MetadataFormatting.cameraName(kp) == "Apple iPhone 17 Pro", "keep-all preserves GPS and camera")
        }

        // 3b. What a written file keeps: XMP and places (or not), HDR as a gain map, whole-number 16-bit TIFFs.
        print("\n[Writing]")
        do {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            let plain = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            plain.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
            plain.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            let image = plain.makeImage()!
            // A source with XMP (a label, a panorama tag, a city), IPTC places and GPS.
            let source = out.appendingPathComponent("xmp-source.jpg")
            let xmp = CGImageMetadataCreateMutable()
            _ = CGImageMetadataRegisterNamespaceForPrefix(xmp, "http://ns.google.com/photos/1.0/panorama/" as CFString, "GPano" as CFString, nil)
            CGImageMetadataSetValueWithPath(xmp, nil, "GPano:ProjectionType" as CFString, "equirectangular" as CFString)
            CGImageMetadataSetValueWithPath(xmp, nil, "xmp:Label" as CFString, "Red" as CFString)
            CGImageMetadataSetValueWithPath(xmp, nil, "photoshop:City" as CFString, "Springfield" as CFString)
            if let d = CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImageAndMetadata(d, image, xmp, [
                    kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.0, kCGImagePropertyGPSLatitudeRef: "N"],
                    kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Springfield", kCGImagePropertyIPTCCountryPrimaryLocationName: "Freedonia"],
                ] as CFDictionary)
                _ = CGImageDestinationFinalize(d)
            }
            let props = (CGImageSourceCreateWithURL(source as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }) ?? [:]
            func read(_ url: URL) -> (props: [String: Any], xmp: (String) -> String?) {
                let src = CGImageSourceCreateWithURL(url as CFURL, nil)
                let p = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
                let m = src.flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
                return (p, { path in m.flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, path as CFString) as String? } })
            }
            for policy in [MetadataPolicy.keepAll, .removeLocation] {
                let url = out.appendingPathComponent("xmp-\(policy.rawValue).jpg")
                try? ImageWriter.write(image, to: url, format: .jpeg, quality: 0.9, sourceProperties: props, metadata: policy, source: source)
                let r = read(url)
                let city = (r.props[kCGImagePropertyIPTCDictionary as String] as? [String: Any])?[kCGImagePropertyIPTCCity as String] as? String
                let gps = r.props[kCGImagePropertyGPSDictionary as String] != nil
                let kept = r.xmp("xmp:Label") == "Red" && r.xmp("GPano:ProjectionType") == "equirectangular"
                if policy == .keepAll {
                    check(kept && gps && city == "Springfield" && r.xmp("photoshop:City") == "Springfield", "Keep All carries XMP (label, panorama), places and GPS")
                } else {
                    check(kept && !gps && city == nil && r.xmp("photoshop:City") == nil, "Remove Location also removes IPTC and XMP places, keeping the rest")
                }
            }
            // HDR (PQ) → a gain map in HEIC, SDR in PNG.
            let bright = CIImage(color: CIColor(red: 3, green: 3, blue: 3, alpha: 1, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
            if let hdr = ImageDecoder.ciContext.createCGImage(bright, from: bright.extent, format: .RGBAh,
                                                             colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!) {
                let heic = out.appendingPathComponent("hdr.heic"), png = out.appendingPathComponent("hdr.png")
                try? ImageWriter.write(hdr, to: heic, format: .heic, quality: 0.9, sourceProperties: [:], metadata: .removeAll)
                try? ImageWriter.write(hdr, to: png, format: .png, quality: 1, sourceProperties: [:], metadata: .removeAll)
                let gainMap = CGImageSourceCreateWithURL(heic as CFURL, nil).flatMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeISOGainMap) } != nil
                let pngImage = CGImageSourceCreateWithURL(png as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                check(gainMap && pngImage.map { !ImageDecoder.isHDR($0) } == true, "HDR is written as a gain map (HEIC), tone mapped to SDR (PNG)")
            }
            whiteOnlySaveChecks(out: out)
            // 8 bits in an HDR photo's PQ space, as Remove Objects' patches and Extend's fills are made for one:
            // pavement gray, and sunlit water at three times white, fading out at the right (a patch's edge).
            let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
            let water = CIImage(color: CIColor(red: 3, green: 3, blue: 3, alpha: 1, colorSpace: linear)!).cropped(to: CGRect(x: 32, y: 0, width: 32, height: 48))
            let ground = CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 48))
            let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
            if let opaque = ImageDecoder.ciContext.createCGImage(water.composited(over: ground), from: CGRect(x: 0, y: 0, width: 64, height: 48), format: .RGBA8, colorSpace: pq),
               let faded = ImageDecoder.ciContext.createCGImage(water.composited(over: ground).cropped(to: CGRect(x: 0, y: 0, width: 56, height: 48)),
                                                                from: CGRect(x: 0, y: 0, width: 64, height: 48), format: .RGBA8, colorSpace: pq) {
                func level(_ image: CGImage?, x: Int) -> Float {
                    guard let image else { return -1 }
                    var px = [Float](repeating: 0, count: 4)
                    ImageDecoder.ciContext.render(CIImage(cgImage: image), toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: 24, width: 1, height: 1),
                                                  format: .RGBAf, colorSpace: linear)
                    return px[1]
                }
                let heic = out.appendingPathComponent("hdr8.heic")
                let saved = (try? ImageWriter.write(opaque, to: heic, format: .heic, quality: 0.9, sourceProperties: [:], metadata: .removeAll)) != nil
                let gainMap = CGImageSourceCreateWithURL(heic as CFURL, nil).flatMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeISOGainMap) } != nil
                check(saved && gainMap, "an 8-bit picture in an HDR space is written as a gain map (HEIC)")
                // Stored and read back as the renderer reads them: both at full size.
                let patch = (try? RemovalStore.save(faded)).flatMap { CGImageSourceCreateWithURL(URL(fileURLWithPath: $0) as CFURL, nil) }
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                let fill = (try? ExtendFillStore.save(opaque)).flatMap { CGImageSourceCreateWithURL(URL(fileURLWithPath: $0) as CFURL, nil) }
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                let kept = [level(patch, x: 10), level(patch, x: 44), level(fill, x: 10), level(fill, x: 44)]
                let clear = patch.map { ImageDecoder.containsTransparency($0) } == true
                check(abs(kept[0] - 0.18) < 0.03 && abs(kept[1] - 3) < 0.3 && abs(kept[2] - 0.18) < 0.03 && abs(kept[3] - 3) < 0.3 && clear,
                      "Remove Objects' patches and Extend's fills keep an HDR photo's highlights (\(kept.map { String(format: "%.2f", $0) }))")
            }
            // A deep image → a 16-bit whole-number TIFF without an alpha channel.
            let deep = ImageDecoder.ciContext.createCGImage(CIImage(cgImage: image), from: CGRect(x: 0, y: 0, width: 64, height: 48),
                                                            format: .RGBAh, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
            if let deep {
                let tiff = out.appendingPathComponent("deep.tiff")
                try? ImageWriter.write(deep, to: tiff, format: .tiff, quality: 1, sourceProperties: [:], metadata: .removeAll)
                let r = read(tiff).props
                check(r[kCGImagePropertyDepth as String] as? Int == 16 && r[kCGImagePropertyIsFloat as String] as? Bool != true
                      && r[kCGImagePropertyHasAlpha as String] as? Bool != true, "a 16-bit TIFF stays whole-number 16-bit, without an alpha channel")
            }
            let scaled = VisionServices.downscaledSync(CGContext(data: nil, width: 1001, height: 667, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!, maxDimension: 300)
            check(!ImageDecoder.containsTransparency(scaled), "a reduced copy has no see-through edges (\(scaled.width)×\(scaled.height))")
        }

        // 4. Safe in-place save.
        print("\n[Save in place]")
        if let src = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
            let copy = out.appendingPathComponent("save-test.jpg")
            try? FileManager.default.copyItem(at: src, to: copy)
            do {
                let d = try ImageDecoder.decode(url: copy, page: 0, allowHDR: false)
                var e = EditState()
                e.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
                let r = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)!
                try ImageWriter.replace(original: copy, with: r.image, format: .jpeg, quality: 0.93, sourceProperties: d.properties, trashOriginal: false)
                let w = ImageDecoder.header(url: copy)?.pixelSize.width
                check(w == 800, "saved file is now 800 px wide")
            } catch {
                check(false, "save: \(error.localizedDescription)")
            }
        }

        // 4b. Stacks: copies stack on their original, newest on top, by attribute or by the names copies get.
        print("\n[Stacks]")
        if let src = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
            check(ImageStacks.sourceStem(fromName: "Beach (Colorized)") == "Beach"
                  && ImageStacks.sourceStem(fromName: "Beach (2×) 3") == "Beach"
                  && ImageStacks.sourceStem(fromName: "Beach (Black & White)") == "Beach"
                  && ImageStacks.sourceStem(fromName: "Beach (Shadows Removed) 2") == "Beach"
                  && ImageStacks.sourceStem(fromName: "Unknown (1)") == nil, "copy names are recognized, and only those")
            let fm = FileManager.default
            let folder = out.appendingPathComponent("stacks")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let beach = folder.appendingPathComponent("Beach.jpg")
            let colorized = folder.appendingPathComponent("Beach (Colorized).jpg")
            let upscaled = folder.appendingPathComponent("Beach (Colorized) (2×).jpg")
            let holiday = folder.appendingPathComponent("Holiday.jpg")
            let other = folder.appendingPathComponent("Other.jpg")
            for (i, url) in [beach, colorized, upscaled, holiday, other].enumerated() {
                try? fm.copyItem(at: src, to: url)
                try? fm.setAttributes([.creationDate: Date(timeIntervalSinceNow: Double(i * 60 - 3600))], ofItemAtPath: url.path)
            }
            ImageStacks.markDerived(colorized, from: beach)
            ImageStacks.markDerived(holiday, from: beach)    // e.g. exported beside it under another name
            check(ImageStacks.source(of: holiday) == "Beach.jpg", "a copy records what it was made from")
            let scanned = (try? FolderScanner.scan(folder: folder, recursive: false, showHidden: false)) ?? []
            let stacks = ImageStacks.stacks(scanned)
            let order = stacks.values.first?.map(\.name) ?? []
            check(stacks.count == 1 && order == ["Holiday.jpg", "Beach (Colorized) (2×).jpg", "Beach (Colorized).jpg", "Beach.jpg"],
                  "one stack, newest copy on top, original at the bottom (\(order.joined(separator: ", ")))")
            check(scanned.allSatisfy { $0.dateAdded != nil }, "files' dates added to their folder are read")
            if let n = FolderScanner.pixelCount(for: beach), let d = try? ImageDecoder.decode(url: beach, page: 0, allowHDR: false) {
                check(n == Int(d.pixelSize.width * d.pixelSize.height), "a file's size in pixels is read from its header (\(n))")
            }
            // An old photo edited just now: newest first, its stack stays with the original's date.
            let now = Date()
            func listed(_ name: String, created: TimeInterval) -> ImageItem {
                ImageItem(url: folder.appendingPathComponent("byoriginal").appendingPathComponent(name), name: name, contentType: .jpeg, fileSize: 1,
                          creationDate: now.addingTimeInterval(created), modificationDate: nil, flag: .none, dateTaken: nil, source: nil)
            }
            let newestFirst = FolderScanner.sort([listed("Old.jpg", created: -86_400 * 400), listed("Old (Colorized).jpg", created: -60),
                                                  listed("Recent.jpg", created: -86_400)], by: .dateCreated, ascending: false)
            let byDate = ViewerModel()
            byDate.stacksEnabled = true
            byDate.stacksByOriginal = true
            let byOriginal = byDate.stacked(newestFirst, keeping: nil).items.map(\.name)
            byDate.stacksByOriginal = false
            let byCopy = byDate.stacked(newestFirst, keeping: nil).items.map(\.name)
            check(byOriginal == ["Recent.jpg", "Old (Colorized).jpg"] && byCopy == ["Old (Colorized).jpg", "Recent.jpg"],
                  "a stack sorts by its original (\(byOriginal)), or by its newest copy (\(byCopy))")

            let model = ViewerModel()
            model.stacksEnabled = true
            model.openFolder(folder, selecting: other)
            for _ in 0..<100 where model.items.count != 2 || model.currentURL != other.standardizedFileURL {
                try? await Task.sleep(for: .milliseconds(50))
            }
            check(model.items.map(\.name).sorted() == ["Holiday.jpg", "Other.jpg"], "the list shows the stack once, by its newest copy")
            model.select(holiday.standardizedFileURL)
            model.stepInStack(1)
            model.stepInStack(1)
            check(model.currentItem?.name == "Beach (Colorized).jpg" && model.items.count == 2, "⌥→ steps down the stack in place")
            model.toggleStack(model.currentURL!)
            check(model.items.count == 5 && model.currentItem?.name == "Beach (Colorized).jpg", "a stack spreads out, staying on the same copy")
            model.toggleStack(model.currentURL!)
            check(model.items.count == 2 && model.currentItem?.name == "Beach (Colorized).jpg", "and closes again, showing that copy")
            // The copy last viewed is still the one shown when the folder is opened again.
            let again = ViewerModel()
            again.stacksEnabled = true
            again.openFolder(folder, selecting: other)
            for _ in 0..<100 where again.items.count != 2 { try? await Task.sleep(for: .milliseconds(50)) }
            check(again.items.map(\.name).sorted() == ["Beach (Colorized).jpg", "Other.jpg"],
                  "a stack still shows the copy last viewed when its folder is opened again (\(again.items.map(\.name)))")
            // A copy made while another picture is shown goes on top of its stack.
            model.select(other.standardizedFileURL)
            let made = folder.appendingPathComponent("Beach (Sharpened).jpg")
            try? FileManager.default.copyItem(at: beach, to: made)
            ImageStacks.markDerived(made, from: beach)
            model.copySaved(made, from: beach.standardizedFileURL)
            check(model.items.map(\.name).sorted() == ["Beach (Sharpened).jpg", "Other.jpg"] && model.currentURL == other.standardizedFileURL,
                  "a copy made while another picture is shown goes on top of its stack (\(model.items.map(\.name)))")
            try? FileManager.default.removeItem(at: made)
            model.rescan()
            for _ in 0..<50 where model.allItems.contains(where: { $0.name == "Beach (Sharpened).jpg" }) { try? await Task.sleep(for: .milliseconds(50)) }
            if let original = model.allItems.first(where: { $0.name == "Beach.jpg" }) {
                model.rename(original, to: "Shore")
                check(ImageStacks.source(of: holiday) == "Shore.jpg" && ImageStacks.source(of: colorized) == "Shore.jpg"
                      && model.stacks.count == 1 && model.stacks.values.first?.count == 4, "renaming an original keeps its copies stacked on it")
            }
            model.stacksEnabled = false
            check(model.items.count == 5, "stacking can be turned off")
            model.select(model.items[4].url)   // the last of five…
            model.stacksEnabled = true          // …then down to two
            model.gridClick(model.items[0].url, modifiers: .shift)
            check(model.selection.count <= 2, "a shift-click after the list got shorter stays within it")
            if let elsewhere = FolderScanner.item(for: src) {
                model.insertItem(elsewhere, select: true)
                check(!model.items.contains { $0.url == elsewhere.url }, "a copy saved in another folder isn't added to this one")
            }
            let copyName = ImageStacks.source(of: holiday)
            try? ImageWriter.replace(original: holiday, with: EditRenderer.shared.renderSync(try! ImageDecoder.decode(url: holiday, page: 0, allowHDR: false),
                                                                                          edits: .identity, maxDimension: 200)!.image,
                                     format: .jpeg, quality: 0.9, sourceProperties: [:], trashOriginal: false)
            // (Saving moves the original to the Trash and the new file into its place, without the attribute;
            // Save records it again. Here the original is replaced in place, not trashed.)
            if let copyName { ImageStacks.setSource(copyName, of: holiday) }
            check(copyName == "Shore.jpg" && ImageStacks.source(of: holiday) == copyName, "a saved copy still records its source")
        }

        // 4c. Updates: which GitHub release is an update, and who may replace the app.
        print("\n[Updates]")
        do {
            func release(_ tag: String, prerelease: Bool = false, assets: [String]) -> Data {
                let list = assets.map { #"{"name": "\#($0)", "browser_download_url": "https://example.com/\#($0)"}"# }.joined(separator: ",")
                return Data(#"{"tag_name": "\#(tag)", "draft": false, "prerelease": \#(prerelease), "html_url": "https://example.com/r", "body": "Notes", "assets": [\#(list)]}"#.utf8)
            }
            let parsed = ReleaseInfo.parse(release("v1.2.0", assets: ["AOK-ImageTool.dmg", "AOK-ImageTool-1.2.0.dmg"]))
            check(parsed?.version == "1.2.0" && parsed?.dmg.lastPathComponent == "AOK-ImageTool-1.2.0.dmg", "a release's version and numbered DMG are read")
            check(ReleaseInfo.parse(release("models-1", prerelease: true, assets: ["AOK-DDColor.zip"])) == nil
                  && ReleaseInfo.parse(release("v1.3.0", assets: ["notes.txt"])) == nil, "the models release, and a release without a DMG, aren't updates")
            check(Versions.isNewer("1.10.0", than: "1.9.2") && !Versions.isNewer("1.0", than: "1.0.0") && Versions.isNewer("1.0.1", than: "1.0"),
                  "versions compare by number")
            var requirement: SecRequirement?
            check(SecRequirementCreateWithString(Updater.requirement as CFString, [], &requirement) == errSecSuccess,
                  "the update signature requirement is valid")
            check(!Updater.shared.isUpdatable, "test runs never update themselves")
        }

        // 4d. Photos' Edit With, simulated with a file inside a ".photoslibrary" folder (never the user's library).
        print("\n[Photos round trip]")
        if let src = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
            final class Added { var names: [String] = [] }
            let added = Added()
            let fm = FileManager.default
            let session = out.appendingPathComponent("Test.photoslibrary/private/com.apple.Photos/ExternalEditSessions/A1B2")
            try? fm.createDirectory(at: session, withIntermediateDirectories: true)
            let photo = session.appendingPathComponent("IMG_0001.jpg")
            try? fm.copyItem(at: src, to: photo)
            PhotosRoundTrip.addForTesting = { file in
                added.names.append(file.lastPathComponent)
                try? FileManager.default.removeItem(at: file)
            }
            defer { PhotosRoundTrip.addForTesting = nil }
            func sessionFiles() -> [String] { ((try? fm.contentsOfDirectory(atPath: session.path)) ?? []).sorted() }
            let model = ViewerModel()
            model.open([photo])
            for _ in 0..<100 where model.decoded?.url != photo.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            check(model.items.count == 1 && model.windowSubtitle.contains("From Photos") && !RecentFolders.all.contains(where: { $0.path.contains(".photoslibrary") }),
                  "a photo from Photos opens by itself, marked From Photos, and stays out of Recent Folders")
            model.updateEdits("Crop") { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
            model.save()   // (no question: Photos keeps the original)
            for _ in 0..<100 where model.edits[photo.standardizedFileURL] != nil { try? await Task.sleep(for: .milliseconds(50)) }
            check(ImageDecoder.header(url: photo)?.pixelSize.width == 800 && sessionFiles() == ["IMG_0001.jpg"],
                  "Save writes the edit into Photos' file where it is, and leaves nothing else there")
            for _ in 0..<40 where model.decoded?.pixelSize.width != 800 { try? await Task.sleep(for: .milliseconds(50)) }
            model.saveBlackAndWhite(BlackAndWhite())
            for _ in 0..<100 where added.names.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            check(added.names == ["IMG_0001 (Black & White).jpg"] && sessionFiles() == ["IMG_0001.jpg"],
                  "a copy is added to Photos, not written into its library (\(added.names))")
            model.moveToTrash([photo.standardizedFileURL])
            check(fm.fileExists(atPath: photo.path) && model.alert != nil, "Photos' file can't be moved to the Trash from here")
        }

        // 4e. Photos library (Open from Photos): what can be checked without the user's library.
        print("\n[Photos library]")
        if let fox = decodedByName["Red Fox.heic"] {
            // A Live Photo's frame through the frame renderer looks like the still through the full one.
            var e = EditState()
            e.crop = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
            e.exposure = 0.6
            e.quarterTurns = 1
            e.filter = .warm
            let still = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil)?.image
            let framed = EditRenderer.shared.applyToFrame(CIImage(cgImage: fox.cgImage), edits: e, still: fox, renderScale: 1)
            let frame = ImageDecoder.ciContext.createCGImage(framed, from: framed.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            if let still, let frame {
                let a = rgbaPixels(VisionServices.downscaledSync(still, maxDimension: 64)), b = rgbaPixels(VisionServices.downscaledSync(frame, maxDimension: 64))
                let diff = a.count == b.count ? zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / max(a.count, 1) : 999
                check(still.width == frame.width && still.height == frame.height && diff < 4,
                      "a Live Photo frame gets the same edit as the still (\(frame.width)×\(frame.height), difference \(diff))")
            } else {
                check(false, "frame rendering")
            }
            // Frames come in the camera's orientation: upright for editing, then back.
            let tile = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
                .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 3, height: 2)))
            func corner(_ image: CIImage) -> [UInt8] {
                var px = [UInt8](repeating: 0, count: 4)
                ImageDecoder.ciContext.render(image, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: image.extent.minX, y: image.extent.minY, width: 1, height: 1),
                                              format: .RGBA8, colorSpace: nil)
                return px
            }
            let orientations: [CGImagePropertyOrientation] = [.up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left]
            check(orientations.allSatisfy { o in
                let back = tile.oriented(o).oriented(PhotosLibrary.inverse(o))
                return back.extent.size == tile.extent.size && corner(back) == corner(tile)
            }, "each of the 8 orientations is undone after editing")
        }
        do {
            var e = EditState()
            e.exposure = 0.4
            e.crop = CGRect(x: 0, y: 0, width: 0.8, height: 1)
            let data = PHAdjustmentData(formatIdentifier: PhotosLibrary.formatIdentifier, formatVersion: PhotosLibrary.formatVersion,
                                        data: (try? JSONEncoder().encode(e)) ?? Data())
            let other = PHAdjustmentData(formatIdentifier: "com.apple.photo", formatVersion: "1", data: Data([1, 2, 3]))
            check(PhotosLibrary.edits(from: data) == e && PhotosLibrary.edits(from: other) == nil,
                  "an edit's settings come back from Photos; other apps' edits aren't taken for ours")
            // Saved or not, for a photo from the library (registered as if opened from Photos).
            if let src = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
                let folder = PhotosLibrary.folder.appendingPathComponent("selftest-\(UUID().uuidString.prefix(6))")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appendingPathComponent("IMG_0002.jpg")
                try? FileManager.default.copyItem(at: src, to: file)
                PhotosLibrary.shared.registerForTesting(file, isLive: true, savedEdits: e)
                let model = ViewerModel()
                model.setEditsDictionary(file.standardizedFileURL, e)
                model.openFolder(folder, selecting: file, restrictedTo: [file.standardizedFileURL])
                for _ in 0..<100 where model.decoded?.url != file.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
                let reopened = !model.hasUnsavedEdits
                model.updateEdits("Exposure") { $0.exposure = 0.9 }
                let changed = model.hasUnsavedEdits
                model.updateEdits("Revert") { $0 = .identity }
                let reverted = model.hasUnsavedEdits && model.unsavedURLs == [file.standardizedFileURL]
                check(reopened && changed && reverted && model.windowSubtitle.contains("Live Photo from Photos"),
                      "a reopened photo's saved edit isn't unsaved; changing it, or taking it off (a revert in Photos), is")
                check(PhotosLibrary.stillOnly({ var c = EditState(); c.cutout = .subject; return c }()) && !PhotosLibrary.stillOnly(e),
                      "a cutout makes a Live Photo save as a still; light and crop don't")
            }
        }

        await photosFolderChecks(folder: folder, out: out)
        await photosFolderSizeCheck(folder: folder)

        // 4f. Paste: a picture on the clipboard becomes a new image in the folder (a private pasteboard, never the user's).
        print("\n[Paste]")
        if let src = items.first(where: { $0.name == "transparent.png" })?.url, let jpeg = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
            let folder = out.appendingPathComponent("paste")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let seed = folder.appendingPathComponent("seed.png")
            try? FileManager.default.copyItem(at: src, to: seed)
            let model = ViewerModel()
            model.openFolder(folder, selecting: seed)
            for _ in 0..<100 where model.decoded?.url != seed.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            // Generate a Background on a transparent picture: its subject is what isn't transparent, in a mask the picture's size.
            let source = await model.backgroundSource()
            let found = source.flatMap { VisionServices.maskBounds($0.subject, imageSize: CGSize(width: $0.photo.width, height: $0.photo.height)) }
            check(source?.subject.extent == source.map { CGRect(x: 0, y: 0, width: $0.photo.width, height: $0.photo.height) } && found?.isEmpty == false,
                  "a transparent picture's own transparency says what a background goes behind (\(found.map { "\($0)" } ?? "no subject"))")
            // Turned and cropped, it's painted around the picture as it's shown, and put behind that.
            model.updateEdits("Crop") {
                $0.rotate(clockwise: true)
                $0.crop = CGRect(x: 0.1, y: 0.05, width: 0.6, height: 0.9)
            }
            if let turned = await model.backgroundSource(), let size = model.decoded?.pixelSize {
                let shown = EditRenderer.shared.shownGeometry(model.currentEdits, size: size).shown
                let (ratio, expected) = (Double(turned.photo.width) / Double(turned.photo.height), shown.width / shown.height)
                check(abs(ratio - expected) < 0.02 && turned.frame == model.currentEdits.backdropFrame && turned.frame != nil
                      && turned.subject.extent == CGRect(x: 0, y: 0, width: turned.photo.width, height: turned.photo.height)
                      && turned.cutout.map { $0.width == turned.photo.width } == true,
                      String(format: "Generate a Background paints around the picture as it's shown, turned and cropped (%d×%d for %.0f×%.0f)",
                             turned.photo.width, turned.photo.height, shown.width, shown.height))
            } else {
                check(false, "Generate a Background on a turned, cropped picture")
            }
            model.updateEdits("Revert") { $0 = .identity }
            let pb = NSPasteboard(name: NSPasteboard.Name("AOK-ImageTool self-test"))
            defer { pb.releaseGlobally() }
            // A picture (here TIFF data, as many apps copy): a PNG with its transparency.
            pb.clearContents()
            pb.writeObjects([NSImage(contentsOf: src)!])
            model.pasteImage(from: pb)
            let pasted = model.items.first { $0.name.hasPrefix("Pasted Image") }
            let png = pasted.flatMap { try? ImageDecoder.decode(url: $0.url, page: 0, allowHDR: false) }
            check(pasted?.url.pathExtension == "png" && png?.hasTransparentPixels == true && model.currentURL == pasted?.url,
                  "a copied picture is pasted as a new PNG in the folder, transparency kept, and shown (\(pasted?.name ?? "none"))")
            // A JPEG as copied: kept byte for byte.
            pb.clearContents()
            pb.setData(try? Data(contentsOf: jpeg), forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
            model.pasteImage(from: pb)
            let asJPEG = model.items.first { $0.name.hasPrefix("Pasted Image") && $0.url.pathExtension == "jpg" }
            check(asJPEG.flatMap { try? Data(contentsOf: $0.url) } == (try? Data(contentsOf: jpeg)), "a copied JPEG is pasted as it was, not re-encoded")
            // Image files copied in Finder: copied in, under their names.
            pb.clearContents()
            pb.writeObjects([jpeg as NSURL])
            model.pasteImage(from: pb)
            check(model.items.contains { $0.name == "sale-sign.jpg" }, "image files copied in Finder are pasted in under their own names")
            pb.clearContents()
            pb.setString("just text", forType: .string)
            check(!ViewerModel.clipboardHasImage(pb), "text on the clipboard isn't taken for a picture")
        }

        // 4g. Copies or not (Settings ▸ Editing ▸ Copies): Extend makes a copy; Black & White switched off replaces the image.
        print("\n[Copies or in place]")
        if let src = items.first(where: { $0.name == "Mountain Lake.heic" })?.url {
            let fm = FileManager.default
            let folder = out.appendingPathComponent("copies")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let lake = folder.appendingPathComponent("Lake.heic")
            try? fm.copyItem(at: src, to: lake)
            let before = try? Data(contentsOf: lake)
            let model = ViewerModel()
            model.stacksEnabled = true
            model.openFolder(folder, selecting: lake)
            for _ in 0..<100 where model.decoded?.url != lake.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            if let d = model.decoded {
                var e = EditState()
                e.crop = CGRect(x: -0.15, y: 0, width: 1.3, height: 1)
                e.extendSeed = 5
                model.saveExtendedCopy(url: lake.standardizedFileURL, decoded: d, edits: e)
                let extended = folder.appendingPathComponent("Lake (Extended).heic")
                for _ in 0..<600 where !fm.fileExists(atPath: extended.path) || model.items.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
                let width = ImageDecoder.header(url: extended)?.pixelSize.width ?? 0
                check(abs(width - d.pixelSize.width * 1.3) < 3 && (try? Data(contentsOf: lake)) == before && model.edits[lake.standardizedFileURL] == nil
                      && ImageStacks.source(of: extended) == "Lake.heic",
                      "Extend makes a copy (\(Int(width)) px wide), stacked; the original stays as it was")
            }
            // Extend after a crop starts from the crop: the cropped picture is saved first, and Extend opens on it.
            model.select(lake.standardizedFileURL)
            for _ in 0..<100 where model.decoded?.url != lake.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            if let d = model.decoded {
                model.updateEdits("Crop") { $0.crop = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5) }
                model.beginExtend(.match)
                let cropped = folder.appendingPathComponent("Lake (Cropped).heic").standardizedFileURL
                for _ in 0..<300 where model.activeTool != .crop || model.currentURL != cropped { try? await Task.sleep(for: .milliseconds(100)) }
                let size = ImageDecoder.header(url: cropped)?.pixelSize ?? .zero
                check(abs(size.width - d.pixelSize.width * 0.6) < 3 && abs(size.height - d.pixelSize.height * 0.5) < 3
                      && model.currentURL == cropped && model.activeTool == .crop && ImageStacks.source(of: cropped) == "Lake.heic"
                      && model.edits[lake.standardizedFileURL]?.crop != nil,
                      "Extend after a crop saves “Lake (Cropped)” (\(Int(size.width))×\(Int(size.height))) and extends that")
                model.activeTool = nil
                model.select(lake.standardizedFileURL)
                model.updateEdits("Uncrop") { $0.crop = nil }
            }
            // Black & White in place.
            Prefs.setBool(false, CopyOperation.blackAndWhite.key)
            Prefs.setBool(false, PrefKey.confirmOverwrite)
            Prefs.setBool(false, PrefKey.trashOriginalOnSave)   // (never the user's Trash)
            model.select(lake.standardizedFileURL)   // (the original, under its extended copy in a closed stack)
            for _ in 0..<100 where model.decoded?.url != lake.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
            check(model.currentURL == lake.standardizedFileURL && model.items.count == 1, "a picture in a closed stack can be gone to")
            model.saveBlackAndWhite(BlackAndWhite())
            for _ in 0..<200 where (try? Data(contentsOf: lake)) == before { try? await Task.sleep(for: .milliseconds(100)) }
            for _ in 0..<50 where model.savingURLs.contains(lake.standardizedFileURL) { try? await Task.sleep(for: .milliseconds(100)) }
            let gray: Bool = {
                guard let image = try? ImageDecoder.decode(url: lake, page: 0, allowHDR: false) else { return false }
                let px = rgbaPixels(VisionServices.downscaledSync(image.cgImage, maxDimension: 64))
                return stride(from: 0, to: px.count, by: 4).allSatisfy { abs(Int(px[$0]) - Int(px[$0 + 2])) < 6 }
            }()
            check(gray && !fm.fileExists(atPath: folder.appendingPathComponent("Lake (Black & White).heic").path),
                  "with copies off, Black & White makes the image itself black and white\(model.alert.map { " (alert: \($0.title): \($0.message))" } ?? "")")
        }

        // 5. Pending edits survive a relaunch, but not a change to the file.
        print("\n[Pending edits]")
        if let src = items.first(where: { $0.name == "sale-sign.jpg" })?.url {
            let fm = FileManager.default
            let edited = out.appendingPathComponent("pending.jpg").standardizedFileURL
            let selected = out.appendingPathComponent("pending-object.jpg").standardizedFileURL
            try? fm.copyItem(at: src, to: edited)
            try? fm.copyItem(at: src, to: selected)
            func modDate(_ url: URL) -> Date? {
                try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            var e = EditState()
            e.exposure = 0.5
            e.cutout = .subject
            e.background = .blur(amount: 0.3)
            var objectOnly = EditState()
            objectOnly.cutout = .object(UUID())
            let storeURL = out.appendingPathComponent("PendingEdits.json")
            let store = PendingEdits(fileURL: storeURL)
            store.set(e, for: edited, modificationDate: modDate(edited))
            store.set(objectOnly, for: selected, modificationDate: modDate(selected))
            store.flush()
            let restored = PendingEdits(fileURL: storeURL).restore(in: out, recursive: false, restrictedTo: nil)
            check(restored == [edited: e], "edits restored from disk; an object's cutout whose selection is gone is dropped")
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: edited.path)
            let reloaded = PendingEdits(fileURL: storeURL)
            check(reloaded.restore(in: out, recursive: false, restrictedTo: nil).isEmpty, "edits dropped once the file changes")
            reloaded.flush()
            check(!fm.fileExists(atPath: storeURL.path), "empty store removes its file")
        }
        if let fox = decodedByName["Red Fox.heic"] {
            var e = EditState()
            e.cutout = .subject
            MaskStore.shared.forget(fox.url)
            try? await MaskStore.shared.prepare(e, for: fox)
            check(MaskStore.shared.subjectMask(for: fox.url) != nil, "restored background removal recomputes its subject mask")
        }

        // 6. Backgrounds behind a cutout.
        print("\n[Backgrounds]")
        if let fox = decodedByName["Red Fox.heic"] {
            /// RGBA (sRGB) of the pixel at (x, y), counted from the top left.
            func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
                var px = [UInt8](repeating: 0, count: 4)
                let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
                return px
            }
            func corner(_ background: Backdrop?) -> [UInt8] {
                var e = EditState()
                e.cutout = .subject
                e.background = background
                guard let out = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil) else { return [] }
                return pixel(out.image, 2, 2)
            }
            try? await MaskStore.shared.prepare({ var e = EditState(); e.cutout = .subject; return e }(), for: fox)
            check(corner(nil).last == 0, "cutout alone leaves the corner transparent")
            let red = corner(.color(red: 1, green: 0, blue: 0, alpha: 1))
            check(red.count == 4 && red[0] > 235 && red[1] < 25 && red[2] < 25 && red[3] == 255, "color background shows red, opaque \(red)")
            check(corner(.blur(amount: 0.5)).last == 255, "blurred background is opaque")
            let picture = out.appendingPathComponent("backdrop.png")
            let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            try? ImageWriter.write(ctx.makeImage()!, to: picture, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
            let blue = corner(.image(path: picture.path))
            check(blue.count == 4 && blue[2] > 235 && blue[0] < 25 && blue[3] == 255, "picture background fills the frame \(blue)")

            // A background put behind a turned, flipped, straightened, corrected or cropped picture fills what's shown,
            // upright; one painted for it (Generate a Background) lies exactly under the subject it was painted around.
            check(EditState().backdropFrame == nil && { var e = EditState(); e.crop = CGRect(x: 0, y: 0, width: 1, height: 1); return e }().backdropFrame == nil,
                  "a picture shown as it was taken gives a background no frame (it fills the image, as before)")
            func drawn(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage? {
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                draw(ctx)
                return ctx.makeImage()
            }
            func rgba(_ image: CGImage) -> [UInt8] {
                var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
                let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return px
            }
            // A see-through picture with an off-center, lopsided subject (so a turn or flip the wrong way shows), and a
            // background picture with a different color in each quarter (top left red, top right green, bottom left
            // blue, bottom right yellow; Core Graphics counts from the bottom).
            let subjectFile = out.appendingPathComponent("framed-subject.png"), quarters = out.appendingPathComponent("framed-quarters.png")
            if let subject = drawn(300, 200, { ctx in
                   ctx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)); ctx.fill(CGRect(x: 60, y: 100, width: 90, height: 60))
                   ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.1, blue: 0.3, alpha: 1)); ctx.fill(CGRect(x: 200, y: 30, width: 30, height: 40))
               }), let picture = drawn(64, 48, { ctx in
                   for (rect, c) in [(CGRect(x: 0, y: 24, width: 32, height: 24), (1.0, 0.0, 0.0)), (CGRect(x: 32, y: 24, width: 32, height: 24), (0, 1, 0)),
                                     (CGRect(x: 0, y: 0, width: 32, height: 24), (0, 0, 1)), (CGRect(x: 32, y: 0, width: 32, height: 24), (1, 1, 0))] {
                       ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
                       ctx.fill(rect)
                   }
               }),
               (try? ImageWriter.write(subject, to: subjectFile, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
               (try? ImageWriter.write(picture, to: quarters, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil,
               let d = try? ImageDecoder.decode(url: subjectFile, page: 0, allowHDR: false) {
                func color(_ p: [UInt8]) -> String {
                    guard p.count == 4, p[3] > 240 else { return "clear" }
                    switch (p[0] > 200, p[1] > 200, p[2] > 200, p[0] < 60, p[1] < 60, p[2] < 60) {
                    case (true, _, _, _, true, true): return "red"
                    case (_, true, _, true, _, true): return "green"
                    case (_, _, true, true, true, _): return "blue"
                    case (true, true, _, _, _, true): return "yellow"
                    default: return "\(p)"
                    }
                }
                let quad = Quad(topLeft: CGPoint(x: 0.05, y: 0.95), topRight: CGPoint(x: 0.9, y: 0.97),
                                bottomRight: CGPoint(x: 0.95, y: 0.08), bottomLeft: CGPoint(x: 0.02, y: 0.03))
                let shapes: [(String, (inout EditState) -> Void)] = [
                    ("turned right and cropped", { $0.quarterTurns = 1; $0.crop = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.8) }),
                    ("turned left, flipped and cropped", { $0.quarterTurns = 3; $0.flipHorizontal = true; $0.crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.85) }),
                    ("straightened and cropped", { $0.straighten = 8; $0.crop = CGRect(x: 0.05, y: 0.1, width: 0.85, height: 0.8) }),
                    ("corrected, turned over and cropped", { $0.perspective = quad; $0.quarterTurns = 2; $0.crop = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9) }),
                ]
                for (index, (name, shape)) in shapes.enumerated() {
                    var e = EditState()
                    shape(&e)
                    e.background = .image(path: quarters.path, frame: e.backdropFrame)
                    if let shown = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil)?.image {
                        let (w, h) = (shown.width - 4, shown.height - 4)
                        let corners = [pixel(shown, 3, 3), pixel(shown, w, 3), pixel(shown, 3, h), pixel(shown, w, h)].map(color)
                        check(corners == ["red", "green", "blue", "yellow"], "a picture behind a picture \(name) is upright and fills it \(corners)")
                    } else {
                        check(false, "render a background behind a picture \(name)")
                    }
                    // A painted background keeps a copy of the subject where it was shown; it must sit exactly under it.
                    var bare = EditState()
                    shape(&bare)
                    let painted = out.appendingPathComponent("framed-painted-\(index).png")   // (pictures are kept by path)
                    guard let cut = EditRenderer.shared.renderSync(d, edits: bare, maxDimension: nil)?.image,
                          let fake = drawn(cut.width, cut.height, { ctx in
                              ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.8, blue: 0.3, alpha: 1))
                              ctx.fill(CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
                              ctx.draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
                          }),
                          (try? ImageWriter.write(fake, to: painted, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)) != nil
                    else { check(false, "paint a stand-in background for a picture \(name)"); continue }
                    var placed = bare
                    placed.background = .image(path: painted.path, frame: bare.backdropFrame)
                    if let result = EditRenderer.shared.renderSync(d, edits: placed, maxDimension: nil)?.image,
                       result.width == fake.width, result.height == fake.height {
                        let (a, b) = (rgba(result), rgba(fake))
                        var off = 0
                        for i in stride(from: 0, to: a.count, by: 4) where (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 40 }) { off += 1 }
                        let fraction = Double(off) / Double(a.count / 4)
                        check(fraction < 0.005, String(format: "a background painted for a picture \(name) lies under its subject (%.2f%% of pixels off)", fraction * 100))
                    } else {
                        check(false, "render a painted background behind a picture \(name)")
                    }
                }
                // Without a frame (backgrounds from before), a picture fills the image as it was taken and turns with it.
                var old = EditState()
                old.quarterTurns = 1
                old.background = .image(path: quarters.path)
                if let shown = EditRenderer.shared.renderSync(d, edits: old, maxDimension: nil)?.image {
                    let corners = [pixel(shown, 3, 3), pixel(shown, shown.width - 4, 3)].map(color)
                    check(corners == ["blue", "red"], "a background without a frame still turns with the picture \(corners)")
                }
            } else {
                check(false, "make the pictures for framed backgrounds")
            }

            var opaque = EditState()
            opaque.cutout = .subject
            opaque.background = .color(red: 1, green: 1, blue: 1, alpha: 1)
            check(!opaque.hasTransparency, "opaque background means no transparency (JPEG can save in place)")

            // Transparency baked into a file (a saved cutout or an upscaled copy of one): backgrounds use its alpha.
            if let baked = EditRenderer.shared.renderSync(fox, edits: { var e = EditState(); e.cutout = .subject; return e }(), maxDimension: nil)?.image {
                let file = out.appendingPathComponent("baked-cutout.png")
                try? ImageWriter.write(baked, to: file, format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
                if let reopened = try? ImageDecoder.decode(url: file, page: 0, allowHDR: false) {
                    check(reopened.hasTransparentPixels, "a saved cutout reopens with transparent pixels")
                    var e = EditState()
                    e.background = .color(red: 1, green: 0, blue: 0, alpha: 1)
                    if let filled = EditRenderer.shared.renderSync(reopened, edits: e, maxDimension: nil)?.image {
                        let c = pixel(filled, 2, 2)
                        check(c.count == 4 && c[0] > 235 && c[1] < 25 && c[3] == 255, "background fills a file's own transparency, no cutout needed \(c)")
                        let (cx, cy) = (Int(0.72 * Double(baked.width)), Int(0.42 * Double(baked.height)))   // the fox's chest
                        let face = (pixel(filled, cx, cy), pixel(baked, cx, cy))
                        check(zip(face.0, face.1).allSatisfy { abs(Int($0) - Int($1)) <= 3 }, "the subject itself is unchanged \(face.0) vs \(face.1)")
                    } else {
                        check(false, "render a background behind baked transparency")
                    }
                }
            }
            if let sign = decodedByName["sale-sign.jpg"], let png = decodedByName["transparent.png"] {
                check(!sign.hasTransparentPixels && png.hasTransparentPixels, "transparency detection: JPEG opaque, transparent PNG see-through")
            }

            // Matching the subject's light to a dark, stormy picture pulls its brightness toward the picture's.
            if let storm = decodedByName["Rainy Street.heic"] {
                func brightness(_ image: CGImage, _ rect: CGRect) -> Double {
                    let w = Int(rect.width), h = Int(rect.height)
                    var px = [UInt8](repeating: 0, count: w * h * 4)
                    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(image, in: CGRect(x: -rect.minX, y: rect.maxY - CGFloat(image.height), width: CGFloat(image.width), height: CGFloat(image.height)))
                    var sum = 0
                    for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
                    return Double(sum) / Double(w * h * 3)
                }
                var e = EditState()
                e.cutout = .subject
                e.background = .image(path: storm.url.path)
                let plain = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil)?.image
                e.matchLighting = 1
                let matched = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil)?.image
                if let plain, let matched {
                    let w = CGFloat(plain.width), h = CGFloat(plain.height)
                    let center = CGRect(x: 0.62 * w, y: 0.32 * h, width: 0.18 * w, height: 0.16 * h)   // the fox's chest
                    let (before, after, sky) = (brightness(plain, center), brightness(matched, center), brightness(plain, CGRect(x: 0, y: 0, width: 40, height: 40)))
                    check(abs(after - sky) < abs(before - sky),
                          String(format: "matched lighting moves the subject toward the background (%.0f → %.0f, background %.0f)", before, after, sky))
                    try? ImageWriter.write(plain, to: out.appendingPathComponent("lighting-off.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
                    try? ImageWriter.write(matched, to: out.appendingPathComponent("lighting-on.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
                } else {
                    check(false, "render with matched lighting")
                }
            }
        }

        // 6b. Extend: content-aware fill beyond the image's edges.
        print("\n[Extend]")
        func rgbaPixels(_ image: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return px
        }
        /// Mean absolute RGB difference between columns x and x+1.
        func columnStep(_ px: [UInt8], width: Int, height: Int, at x: Int) -> Double {
            var sum = 0
            for y in 0..<height {
                let a = (y * width + x) * 4, b = a + 4
                for c in 0..<3 { sum += abs(Int(px[a + c]) - Int(px[b + c])) }
            }
            return Double(sum) / Double(height * 3)
        }
        for name in ["Mountain Lake.heic", "Desert Canyon.heic", "Sunflowers.heic"] {
            guard let d = decodedByName[name] else { continue }
            let src: CGImage = {
                // At 768 px, opaque.
                let w = 768, h = 768 * d.cgImage.height / d.cgImage.width
                let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                ctx.interpolationQuality = .high
                ctx.draw(d.cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return ctx.makeImage()!
            }()
            let pad = src.width * 3 / 10
            let t0 = Date()
            guard let out = try? ContentAwareFill.extend(src, width: src.width + 2 * pad, height: src.height,
                                                         origin: CGPoint(x: pad, y: 0), avoid: nil, seed: 7) else {
                check(false, "\(name): extend failed")
                continue
            }
            let ms = Date().timeIntervalSince(t0) * 1000
            try? ImageWriter.write(out, to: out_(name), format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
            let a = rgbaPixels(out), o = rgbaPixels(src)
            var unchanged = true
            for y in stride(from: 0, to: src.height, by: 7) {
                for x in stride(from: 0, to: src.width, by: 7) {
                    let i = (y * src.width + x) * 4, j = (y * out.width + x + pad) * 4
                    if abs(Int(a[j]) - Int(o[i])) > 1 || abs(Int(a[j + 1]) - Int(o[i + 1])) > 1 { unchanged = false }
                }
            }
            let opaque = stride(from: 3, to: a.count, by: 4).allSatisfy { a[$0] == 255 }
            // The join with the original should look like any other pair of neighboring columns.
            let interior = (columnStep(a, width: out.width, height: out.height, at: pad + 10)
                          + columnStep(a, width: out.width, height: out.height, at: pad + src.width / 2)) / 2
            let seam = (columnStep(a, width: out.width, height: out.height, at: pad - 1)
                      + columnStep(a, width: out.width, height: out.height, at: pad + src.width - 1)) / 2
            check(unchanged && opaque && seam < max(interior * 2.2, 4),
                  String(format: "%@ widened 60%% in %.0f ms: original untouched %@, seam step %.1f vs interior %.1f",
                         name, ms, unchanged ? "yes" : "NO", seam, interior))
        }
        func out_(_ name: String) -> URL { out.appendingPathComponent("extend-" + name.replacingOccurrences(of: ".heic", with: ".png")) }

        if let fox = decodedByName["Red Fox.heic"] {
            var e = EditState()
            e.crop = CGRect(x: -0.2, y: 0, width: 1.4, height: 1)
            e.extendSeed = 42
            check(e.cropExtendsBeyondImage && e.needsExtendFill, "a crop past the edges needs a fill")
            let extendedSize = EditRenderer.shared.outputSize(fox, edits: e)
            check(abs(extendedSize.width - fox.pixelSize.width * 1.4) <= 2 && extendedSize.height == fox.pixelSize.height,
                  "extended output is 1.4× wide (\(Int(extendedSize.width))×\(Int(extendedSize.height)))")
            if let unfilled = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil)?.image {
                check(rgbaPixels(unfilled)[3] == 0, "until it's filled, the new area is transparent")
            }
            do {
                let made = try await ExtendRenderer.makeFill(fox, edits: e)
                e.extendFill = made.extendFill(try ExtendFillStore.save(made.fill))
                check(!e.needsExtendFill, "the fill covers the crop")
                if let filled = EditRenderer.shared.renderSync(fox, edits: e, maxDimension: nil)?.image,
                   let plain = EditRenderer.shared.renderSync(fox, edits: EditState(), maxDimension: nil)?.image {
                    let f = rgbaPixels(filled), p = rgbaPixels(plain)
                    let (cx, cy) = (plain.width / 2, plain.height / 2)
                    let i = (cy * filled.width + (filled.width - plain.width) / 2 + cx) * 4, j = (cy * plain.width + cx) * 4
                    check(f[3] == 255 && f[f.count - 1] == 255, "filled corners are opaque")
                    check(abs(Int(f[i]) - Int(p[j])) <= 2 && abs(Int(f[i + 1]) - Int(p[j + 1])) <= 2, "the original sits unchanged in the middle")
                    try? ImageWriter.write(filled, to: out.appendingPathComponent("extend-fox.png"), format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
                }
                var brighter = e
                brighter.exposure = 0.7
                check(!brighter.needsExtendFill, "adjustments after Extend reuse the fill (applied to the fill too)")
                var rotated = e
                rotated.rotate(clockwise: true)
                var tilted = e
                tilted.straighten = 3
                check(rotated.extendFill == nil && tilted.extendFill == nil && rotated.needsExtendFill && tilted.needsExtendFill,
                      "rotating or straightening asks for a new fill")
                var smaller = e
                smaller.crop = CGRect(x: -0.1, y: 0.1, width: 1.1, height: 0.8)
                check(!smaller.needsExtendFill, "a smaller frame inside the filled canvas reuses the fill")
                let roundTrip = try? JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(e))
                check(roundTrip == e, "Extend edits survive encoding (pending edits)")
            } catch {
                check(false, "extend fox: \(error.localizedDescription)")
            }

            // Through the model: applying an extended crop makes the fill in the background.
            let model = ViewerModel()
            model.openFolder(folder, selecting: fox.url)
            for _ in 0..<100 where model.decoded?.url != fox.url { try? await Task.sleep(for: .milliseconds(50)) }
            var extended = EditState()
            extended.crop = CGRect(x: 0, y: -0.25, width: 1, height: 1.5)
            extended.extendSeed = 9
            model.applyEdits(extended, to: fox.url, undoName: nil, previous: .identity)
            for _ in 0..<200 where model.edits[fox.url]?.needsExtendFill == true { try? await Task.sleep(for: .milliseconds(50)) }
            check(model.edits[fox.url]?.extendFill != nil && model.extendProgress == nil, "the model fills an Extend edit by itself")
            model.applyEdits(.identity, to: fox.url, undoName: nil, previous: extended)
        }

        // 6a2. Black and white: gray, filters that change which colors are light, and toning.
        do {
            // Red, green and blue thirds.
            let stripes = CGContext(data: nil, width: 240, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for (i, c) in [(0.85, 0.1, 0.1), (0.1, 0.7, 0.15), (0.1, 0.2, 0.85)].enumerated() {
                stripes.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
                stripes.fill(CGRect(x: i * 80, y: 0, width: 80, height: 120))
            }
            let color = stripes.makeImage()
            func mean(_ bw: BlackAndWhite) -> (r: Double, g: Double, b: Double)? {
                guard let color, let image = EditRenderer.shared.blackAndWhite(color, bw) else { return nil }
                let px = rgbaPixels(image)
                var sum = (r: 0.0, g: 0.0, b: 0.0)
                // The red third.
                for y in (image.height / 3)..<(image.height * 2 / 3) {
                    for x in 0..<(image.width / 3) {
                        let i = (y * image.width + x) * 4
                        sum.r += Double(px[i]); sum.g += Double(px[i + 1]); sum.b += Double(px[i + 2])
                    }
                }
                let n = Double((image.height / 3) * (image.width / 3))
                return (sum.r / n, sum.g / n, sum.b / n)
            }
            let neutral = mean(BlackAndWhite())
            let red = mean(BlackAndWhite(filter: .red))
            let green = mean(BlackAndWhite(filter: .green))
            let sepia = mean(BlackAndWhite(filter: .neutral, toning: .sepia, toningAmount: 1))
            if let neutral, let red, let green, let sepia {
                check(abs(neutral.r - neutral.b) < 1.5 && abs(neutral.g - neutral.b) < 1.5, "black & white is gray")
                check(red.r > green.r + 20, String(format: "a red filter lightens reds (%.0f vs %.0f with green)", red.r, green.r))
                check(sepia.r > sepia.b + 10, "sepia toning warms the grays")
            } else {
                check(false, "black & white renders")
            }
        }

        // 6a3. Colorize (when its model is installed): color from the model, light and detail kept.
        if Colorizer.isInstalled, let fruit = decodedByName["Fruit Bowl.heic"] {
            if let color = EditRenderer.shared.renderSync(fruit, edits: .identity, maxDimension: 512)?.image,
               let bw = EditRenderer.shared.blackAndWhite(color, BlackAndWhite()) {
                do {
                    let t0 = Date()
                    let colored = try await Colorizer.colorize(bw)
                    let a = rgbaPixels(colored), g = rgbaPixels(bw)
                    var chroma = 0.0, lightError = 0.0
                    for i in stride(from: 0, to: a.count, by: 4) {
                        let r = Double(a[i]), gg = Double(a[i + 1]), b = Double(a[i + 2])
                        chroma += max(r, gg, b) - min(r, gg, b)
                        let y = 0.2126 * r + 0.7152 * gg + 0.0722 * b
                        lightError += abs(y - Double(g[i]))
                    }
                    let n = Double(a.count / 4)
                    try? ImageWriter.write(colored, to: out.appendingPathComponent("colorized-fruit.png"), format: .png, quality: 1,
                                           sourceProperties: [:], metadata: .keepAll)
                    check(colored.width == bw.width && chroma / n > 25 && lightError / n < 12,
                          String(format: "colorized a black and white photo in %.1f s: color %.0f, lightness kept within %.1f levels",
                                 Date().timeIntervalSince(t0), chroma / n, lightError / n))
                } catch {
                    check(false, "colorize: \(error.localizedDescription)")
                }
            }
        }

        // 6b2. A scanned print's border: Extend continues the picture inside it; a document's margin is left alone.
        if let lighthouse = decodedByName["Lighthouse.heic"] {
            let w = 600, h = 760
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.98, green: 0.97, blue: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(lighthouse.cgImage, in: CGRect(x: 30, y: 60, width: 540, height: 670))   // a wider margin at the bottom, like a print
            let print = ctx.makeImage()!
            let found = PhotoBorder.content(of: print)
            check(found.map { abs($0.minX - 0.05) < 0.02 && abs($0.minY - 30.0 / 760) < 0.02 && abs($0.maxY - 700.0 / 760) < 0.02 } == true,
                  "a print's border is found: picture \(found.map { String(format: "%.3f %.3f %.3f %.3f", $0.minX, $0.minY, $0.width, $0.height) } ?? "none")")
            if let sign = decodedByName["sale-sign.jpg"] {
                check(PhotoBorder.content(of: sign.cgImage) == nil, "a document's margin isn't taken for a print border")
            }
        }

        // 6c. Generative fill: the scheduler and tokenizer always; a real generation when the model is installed.
        print("\n[Model fixes]")
        await modelFixChecks(decodedByName["Harbor Village.heic"])

        print("\n[Generative fill]")
        // A subject named from the image classifier's labels, where Apple Intelligence can't describe it.
        check(ImageDescriber.subjectName(fromLabels: ["animal", "canine", "fox", "mammal"]) == "a fox"
              && ImageDescriber.subjectName(fromLabels: ["adult", "people"]) == "a person"
              && ImageDescriber.subjectName(fromLabels: ["tableware", "utensil", "cup", "coffee"]) == "a cup"
              && ImageDescriber.subjectName(fromLabels: ["animal"]) == "an animal"
              && ImageDescriber.subjectName(fromLabels: ["shoes"]) == "shoes"
              && ImageDescriber.subjectName(fromLabels: []) == nil, "a subject is named from the image classifier's labels")
        do {
            var scheduler = DPMSolverMultistepScheduler(steps: 20)
            check(scheduler.timesteps.count == 20 && scheduler.timesteps.first == 999 && scheduler.timesteps.last == 50,
                  "DPM-Solver++ timesteps \(scheduler.timesteps.first ?? -1)…\(scheduler.timesteps.last ?? -1)")
            // With a perfect noise prediction every step, the solver lands exactly on the clean sample.
            var rng = GaussianNoise(seed: 3)
            let clean = (0..<256).map { _ in rng.next() * 0.5 }
            let noise = (0..<256).map { _ in rng.next() }
            var x = scheduler.noised(clean, noise: noise, index: 0)
            for i in scheduler.timesteps.indices {
                let t = scheduler.timesteps[i]
                var product = 1.0
                for k in 0...t {
                    let b = sqrt(0.00085) + (sqrt(0.012) - sqrt(0.00085)) * Double(k) / 999
                    product *= 1 - b * b
                }
                let a = Float(sqrt(product)), s = Float(sqrt(1 - product))
                let eps = (0..<x.count).map { (x[$0] - a * clean[$0]) / s }
                x = scheduler.step(noise: eps, index: i, sample: x)
            }
            let error = zip(x, clean).map { abs($0 - $1) }.max() ?? 1
            check(error < 1e-3, String(format: "solver recovers the clean sample (max error %.1e)", error))
            var gauss = GaussianNoise(seed: 11)
            let samples = (0..<20000).map { _ in Double(gauss.next()) }
            let mean = samples.reduce(0, +) / Double(samples.count)
            let variance = samples.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(samples.count)
            var again = GaussianNoise(seed: 11)
            check(abs(mean) < 0.03 && abs(variance - 1) < 0.05 && again.next() == Float(samples[0]),
                  String(format: "seeded noise: mean %.3f, variance %.3f, reproducible", mean, variance))
            var e = EditState()
            e.crop = CGRect(x: -0.2, y: 0, width: 1.4, height: 1)
            e.extendFill = ExtendFill(path: "/tmp/x.heic", canvas: e.crop!)
            var generated = e
            generated.extendMethod = .generate
            var prompted = generated
            prompted.extendPrompt = "a beach"
            check(generated.extendFill == nil && prompted.extendSourceKey != generated.extendSourceKey && e.extendSourceKey != generated.extendSourceKey,
                  "changing the fill method or prompt asks for a new fill")
            var brighter = prompted
            brighter.exposure = 1
            check(brighter.extendSourceKey == prompted.extendSourceKey, "adjustments don't change what a generated fill is made from")
        }
        if GenerativeModel.isInstalled, let lighthouse = decodedByName["Lighthouse.heic"] {
            do {
                let dir = GenerativeModel.directory
                let tokenizer = try CLIPTokenizer(vocabulary: dir.appendingPathComponent("vocab.json"), merges: dir.appendingPathComponent("merges.txt"))
                let ids = tokenizer.encode("a photo of a sunny beach, palm trees")
                check(Array(ids.prefix(11)) == [49406, 320, 1125, 539, 320, 5438, 2117, 267, 8612, 4682, 49407] && ids.count == 77,
                      "CLIP tokenizer matches the reference ids")

                var e = EditState()
                e.crop = CGRect(x: -0.25, y: 0, width: 1.5, height: 1)
                e.extendSeed = 42
                e.extendMethod = .generate
                let t0 = Date()
                let made = try await ExtendRenderer.makeFill(lighthouse, edits: e)
                let seconds = Date().timeIntervalSince(t0)
                let fill = made.fill
                try? ImageWriter.write(fill, to: out.appendingPathComponent("generate-" + lighthouse.url.deletingPathExtension().lastPathComponent + ".png"),
                                       format: .png, quality: 1, sourceProperties: [:], metadata: .keepAll)
                let px = rgbaPixels(fill)
                let pad = Int((0.25 * CGFloat(fill.width) / 1.5).rounded())
                let opaque = stride(from: 3, to: px.count, by: 4).allSatisfy { px[$0] == 255 }
                let interior = (columnStep(px, width: fill.width, height: fill.height, at: pad / 2)
                              + columnStep(px, width: fill.width, height: fill.height, at: fill.width / 2)) / 2
                let seam = (columnStep(px, width: fill.width, height: fill.height, at: pad - 1)
                          + columnStep(px, width: fill.width, height: fill.height, at: fill.width - pad - 1)) / 2
                check(opaque && made.canvas == e.crop && seam < max(interior * 2.5, 5),
                      String(format: "generated a %d×%d fill in %.1f s: seam step %.1f vs interior %.1f", fill.width, fill.height, seconds, seam, interior))
                let t1 = Date()
                _ = try await ExtendRenderer.makeFill(lighthouse, edits: e)
                // (Against the time the first took, not a number of seconds: on a busy Mac both take longer. Reused, it's under a
                // tenth of it, up to a sixth with a large build running beside it.)
                let again = Date().timeIntervalSince(t1)
                check(again < seconds / 3, String(format: "the same edits reuse the generation (%.2f s, %.0f%% of the %.1f s it took to make)", again, 100 * again / seconds, seconds))
                check(made.feather != nil, "the photo cross-fades into a generated fill")

                // Through the model: a draft shows first, then the final fill replaces it.
                let model = ViewerModel()
                model.openFolder(folder, selecting: lighthouse.url)
                for _ in 0..<100 where model.decoded?.url != lighthouse.url { try? await Task.sleep(for: .milliseconds(50)) }
                var other = e
                other.extendSeed = 77
                model.applyEdits(other, to: lighthouse.url, undoName: nil, previous: .identity)
                var sawDraft = false
                // (Up to 15 minutes: a virtual machine has no GPU for it.)
                for _ in 0..<9000 where model.edits[lighthouse.url]?.needsExtendFill == true {
                    if model.edits[lighthouse.url]?.extendFill?.isDraft == true { sawDraft = true }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let final = model.edits[lighthouse.url]?.extendFill
                check(sawDraft && final != nil && final?.isDraft == nil && final?.feather != nil,
                      "a draft shows while the final generated fill is made, then the final replaces it")
                model.applyEdits(.identity, to: lighthouse.url, undoName: nil, previous: other)

                // A background painted around a cut-out subject, at the photo's proportions.
                if let fox = decodedByName["Red Fox.heic"], let mask = try? await VisionServices.subjectMask(for: fox.cgImage) {
                    let t2 = Date()
                    let scene = try await GenerativeImage.background(fox.cgImage, subject: mask, scene: "a forest at dusk",
                                                                     subjectDescription: "a red fox", seed: 3)
                    try? ImageWriter.write(scene, to: out.appendingPathComponent("generated-background-fox.png"), format: .png, quality: 1,
                                           sourceProperties: [:], metadata: .keepAll)
                    let ratio = Double(scene.width) / Double(scene.height), expected = Double(fox.cgImage.width) / Double(fox.cgImage.height)
                    check(abs(ratio - expected) < 0.01, String(format: "generated a background around the subject: %d×%d in %.1f s",
                                                               scene.width, scene.height, Date().timeIntervalSince(t2)))
                    check(GenerativeImage.backgroundPrompt(scene: "a beach", subject: "an fox") == "a high quality photo of an fox, a beach in the background",
                          "the background prompt names the subject and the scene")
                    // The scene asked for, not the photo's own setting: painted straight around the fox (in snow), this
                    // seed's "soft gray studio backdrop" was snowy woods and the fox grew a second body (color 47–48).
                    let t3 = Date()
                    let gray = try await GenerativeImage.paintBackground(fox.cgImage, subject: mask, scene: "a soft gray studio backdrop",
                                                                         subjectDescription: "a red fox", seed: 2, sceneFirst: true,
                                                                         redraw: GenerativeImage.sceneRedraw)
                    if let image = gray.canvas.makeImage(space: CGColorSpace(name: CGColorSpace.sRGB)!) {
                        try? ImageWriter.write(image, to: out.appendingPathComponent("generated-background-gray.png"), format: .png, quality: 1,
                                               sourceProperties: [:], metadata: .keepAll)
                        let m = ExtendLab.backgroundMeasures(image, known: gray.known)
                        check(m.chroma < 25, String(format: "a soft gray backdrop comes out gray (color %.1f, under 25) in %.1f s",
                                                    m.chroma, Date().timeIntervalSince(t3)))
                    } else {
                        check(false, "paint a soft gray backdrop")
                    }
                }
            } catch {
                check(false, "generative fill: \(error.localizedDescription)")
            }
        } else {
            print("  • generative model not installed; skipping generation")
        }

        // 6d. Remove Objects.
        print("\n[Remove Objects]")
        if let boat = decodedByName["Sailboat.heic"] { await removeObjectsChecks(boat, out: out) }
        print("\n[Change Objects]")
        if let boat = decodedByName["Sailboat.heic"] { await changeObjectsChecks(boat, out: out) }
        print("\n[Clone & Heal]")
        await cloneHealChecks(out: out)
        print("\n[White Balance]")
        await whiteBalanceChecks(out: out)
        print("\n[Colors changed on their own]")
        await colorMixChecks(out: out)
        print("\n[Objects adjusted on their own]")
        await localAdjustmentChecks(out: out)
        print("\n[Select Object]")
        await selectionChecks(decodedByName: decodedByName, out: out)
        print("\n[Remove Shadows]")
        await shadowChecks(out: out)
        print("\n[Remove Reflections]")
        await reflectionChecks(decodedByName: decodedByName, out: out)
        print("\n[HDR pictures]")
        await hdrBufferChecks(out: out)
        await hdrLightChecks(out: out)
        await extendHDRChecks(out: out)
        print("\n[Extend's texture and sample area]")
        await extendTextureChecks(out: out)
        driftBlendChecks()
        await extendSampleChecks(out: out)
        print("\n[Sharpness and Noise Reduction]")
        await detailChecks(out: out)
        print("\n[Pencil Sketch]")
        await pencilSketchChecks(out: out)
        print("\n[New Image]")
        await newImageChecks(out: out)
        print("\n[Ratings, captions, Copy Edits]")
        await tagsChecks(out: out)
        print("\n[Presets]")
        await presetChecks(out: out)
        print("\n[Full screen]")
        await fullScreenChecks(out: out)
        print("\n[Combine Pictures]")
        await combineChecks(folder: folder, out: out)
        print("\n[Stitch Pictures]")
        await stitchChecks(folder: folder, out: out)
        print("\n[Pictures added by another app]")
        await folderWatchChecks(folder: folder, out: out)

        // 6e. Fix Blur.
        print("\n[Fix Blur]")
        if let harbor = decodedByName["Harbor Village.heic"] { await fixBlurChecks(harbor, bird: decodedByName["Hummingbird.heic"], out: out) }

        // 7. Vision.
        print("\n[Vision]")
        if let lake = decodedByName["Mountain Lake.heic"] {
            // What the system's analyzers get: a plain 8-bit copy of their own, even of a floating-point picture.
            let rect = CGRect(x: 0, y: 0, width: lake.cgImage.width, height: lake.cgImage.height)
            if let float = ImageDecoder.ciContext.createCGImage(CIImage(cgImage: lake.cgImage), from: rect, format: .RGBAf,
                                                                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) {
                let copy = VisionServices.plainCopySync(float, maxDimension: 1024)
                let same = VisionServices.plainCopySync(lake.cgImage)
                check(copy.bitsPerComponent == 8 && max(copy.width, copy.height) == 1024 && copy.colorSpace?.name == CGColorSpace.sRGB
                      && same.width == lake.cgImage.width && same !== lake.cgImage,
                      "Live Text and Vision get a plain 8-bit copy of their own (\(float.bitsPerComponent)-bit float → \(copy.bitsPerComponent)-bit)")
            }
        }
        if let fox = decodedByName["Red Fox.heic"] {
            do {
                let mask = try await VisionServices.subjectMask(for: fox.cgImage)
                let bounds = VisionServices.maskBounds(mask, imageSize: fox.pixelSize)
                check(bounds != nil, "subject mask \(Int(mask.extent.width))×\(Int(mask.extent.height)), bounds \(bounds.map { "\($0.integral)" } ?? "none")")
                let png = try await IntelligenceModel().cutoutPNG(of: fox, mask: mask)
                check(png.count > 1000, "cutout PNG \(png.count / 1024) KB")
            } catch {
                check(false, "subject mask: \(error.localizedDescription)")
            }
            let small = VisionServices.downscaledSync(fox.cgImage, maxDimension: 512)
            if #available(macOS 27, *), let obj = try? await VisionServices.objectMask(for: small, included: [CGPoint(x: 0.75, y: 0.5)], excluded: []) {
                check(true, "click-to-select (iterative segmentation) mask \(Int(obj.extent.width))×\(Int(obj.extent.height))")
            } else {
                print("  • iterative segmentation unavailable; trying the instance fallback")
            }
            // The macOS 15/26 path: pick the foreground instance under the click.
            let inst = try? await VisionServices.instanceMask(for: small, at: CGPoint(x: 0.75, y: 0.5))
            check(inst != nil, "click-to-select fallback (foreground instance under the click)")
        }
        var prints: [(URL, Data)] = []
        for name in ["sale-sign.jpg", "Sailboat.heic", "Sailboat-dup.jpg", "Red Fox.heic", "Hummingbird.heic"] {
            guard let item = items.first(where: { $0.name == name }), let thumb = ImageDecoder.thumbnail(url: item.url, maxPixelSize: 768) else { continue }
            let r = await VisionServices.analyzeForIndex(thumb)
            if let fp = r.featurePrint { prints.append((item.url, fp)) }
            print("  • \(name): labels [\(r.labels.prefix(5).joined(separator: ", "))] score \(r.score.map { String(format: "%.2f", $0) } ?? "-") utility \(r.isUtility.map { "\($0)" } ?? "-") text “\(r.text.prefix(40).replacingOccurrences(of: "\n", with: " / "))”")
            if name == "sale-sign.jpg" { check(r.text.localizedCaseInsensitiveContains("Grand Opening"), "OCR reads the sign") }
            if name == "Red Fox.heic" { check(r.labels.contains { $0.contains("fox") || $0.contains("canine") }, "classifier recognizes the fox") }
        }
        if let boat = prints.first(where: { $0.0.lastPathComponent == "Sailboat.heic" }) {
            let d = VisionServices.distances(from: boat.1, to: prints)
            for (url, dist) in d.sorted(by: { $0.value < $1.value }) { print(String(format: "  • distance Sailboat → %@: %.3f", url.lastPathComponent, dist)) }
            let groups = VisionServices.clusterDuplicates(prints, threshold: 0.3)
            check(groups.contains { Set($0.map(\.lastPathComponent)) == ["Sailboat.heic", "Sailboat-dup.jpg"] }, "duplicate detection groups the sailboat copies only")
        }
        print("\n[Smart Crop]")
        await smartCropChecks(folder: folder)
        // Straightening: a sea horizon turned by known angles should be measured back, and a picture with
        // no straight lines (lightning) should get no answer rather than a wrong one.
        await straightenChecks(decodedByName: decodedByName)
        print("  • query expansion puppy → \(QueryExpander.shared.variants(of: "puppy"))")

        // 8. Folder index → content search, best-shot ranking, duplicates (through the real model).
        print("\n[Search & ranking]")
        let model = ViewerModel()
        model.stacksEnabled = false    // every match by itself, copies too
        model.openFolder(folder, selecting: nil)
        for _ in 0..<100 where model.isScanning || model.allItems.count < items.count {
            try? await Task.sleep(for: .milliseconds(100))
        }
        model.intelligence.ensureIndexed(reason: .search)
        let t0 = Date()
        for _ in 0..<600 where model.intelligence.isIndexing {
            try? await Task.sleep(for: .milliseconds(200))
        }
        print(String(format: "  • indexed %d images in %.1f s", model.intelligence.indexedCount, Date().timeIntervalSince(t0)))
        func search(_ q: String) -> Set<String> {
            model.searchText = q
            return Set(model.items.map(\.name))
        }
        let foxes = search("fox")
        check(foxes == ["Red Fox.heic"], "“fox” → \(foxes.sorted())")
        let sign = search("grand opening")
        check(sign == ["sale-sign.jpg"], "“grand opening” (text in image) → \(sign.sorted())")
        let birds = search("bird")
        check(birds.contains("Hummingbird.heic"), "“bird” → \(birds.sorted())")
        let kitten = search("kitten")
        check(kitten.contains("Sleeping Cat.heic"), "“kitten” (expanded to cat) → \(kitten.sorted())")
        model.searchText = ""
        model.sortKey = .quality
        print("  • best shots: \(model.items.prefix(4).map(\.name))")
        check(model.items.last.map { $0.name == "sale-sign.jpg" || $0.name == "brochure.pdf" || $0.name == "pages.tiff" } ?? false,
              "utility images rank last (\(model.items.suffix(2).map(\.name)))")
        model.sortKey = .name
        await shotQualityChecks(folder: folder, out: out)
        model.intelligence.computeDuplicates()
        for _ in 0..<50 where model.intelligence.isFindingDuplicates { try? await Task.sleep(for: .milliseconds(100)) }
        print("  • duplicate groups: \(model.intelligence.duplicateGroups.map { $0.urls.map(\.lastPathComponent) })")

        // 9. Apple Intelligence.
        print("\n[Apple Intelligence]")
        print("  • support: \(ImageDescriber.support)")
        check(SuperResolution.fits(width: 1920, height: 1920) && !SuperResolution.fits(width: 1921, height: 10)
              && SuperResolution.canUpscale(width: 4000, height: 3000, scale: 4) && !SuperResolution.canUpscale(width: 5000, height: 10, scale: 4),
              "AI upscaling: one pass up to 1920 px, tiles beyond, results up to 16384 px")
        let upscaling = SuperResolution.modelState
        print("  • AI upscaling model: \(upscaling)")
        if upscaling == .ready, let d = decodedByName["rotated-exif6.jpg"], let png = decodedByName["transparent.png"] {
            let small = VisionServices.downscaledSync(d.cgImage, maxDimension: 300)
            do {
                let t0 = Date()
                let big = try await SuperResolution.upscale(small)
                check(big.width == small.width * 4 && big.height == small.height * 4,
                      String(format: "upscaled %d×%d → %d×%d in %.0f ms", small.width, small.height, big.width, big.height, Date().timeIntervalSince(t0) * 1000))
                for scale in [2, 3] {
                    let out = try await SuperResolution.upscale(small, scale: CGFloat(scale))
                    check(out.width == small.width * scale && out.height == small.height * scale, "\(scale)× upscale → \(out.width)×\(out.height)")
                }
                let clear = try await SuperResolution.upscale(VisionServices.downscaledSync(png.cgImage, maxDimension: 200))
                check(!(clear.alphaInfo == .none || clear.alphaInfo == .noneSkipLast || clear.alphaInfo == .noneSkipFirst), "transparent image keeps its alpha when upscaled")
                // An animation, every frame, keeping its timing and looping (GIF and animated PNG).
                if let spinner = items.first(where: { $0.name == "spinner.gif" }), let animation = Animation(url: spinner.url) {
                    for container in Animation.Container.allCases {
                        let url = out.appendingPathComponent("spinner-2x.\(container.fileExtension)")
                        let t2 = Date()
                        let writer = try Animation.Writer(url: url, container: container, delays: animation.delays, loopCount: animation.loopCount)
                        try await SuperResolution.upscaleFrames(count: animation.count, width: animation.width, height: animation.height, scale: 2,
                                                                frame: { i in
                            guard let frame = animation.frame(i) else { throw SuperResolution.Failure.failed }
                            return frame
                        }, emit: { writer.add($0) }, progress: { _ in false })
                        try writer.finish()
                        let made = Animation(url: url)
                        let firstFrames = made.flatMap { m in m.frame(0).flatMap { a in m.frame(6).map { (a, $0) } } }
                        let moved = firstFrames.map { rgbaPixels($0.0) != rgbaPixels($0.1) } ?? false
                        check(made?.count == animation.count && made?.width == animation.width * 2 && made?.height == animation.height * 2
                              && made?.loopCount == animation.loopCount
                              && zip(made?.delays ?? [], animation.delays).allSatisfy { abs($0 - $1) < 0.005 } && moved,
                              String(format: "%@: %d frames upscaled to %d×%d in %.1f s, timing and looping kept", container.title,
                                     made?.count ?? 0, made?.width ?? 0, made?.height ?? 0, Date().timeIntervalSince(t2)))
                    }
                    // Through the app: a cropped animation, upscaled, saved beside it and stacked on it.
                    let folder = out.appendingPathComponent("animation")
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copy = folder.appendingPathComponent("spinner.gif")
                    try? FileManager.default.copyItem(at: spinner.url, to: copy)
                    let model = ViewerModel()
                    model.stacksEnabled = true
                    model.openFolder(folder, selecting: copy)
                    for _ in 0..<100 where model.decoded?.url != copy.standardizedFileURL { try? await Task.sleep(for: .milliseconds(50)) }
                    model.updateEdits("Crop") { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
                    model.upscaleCurrent(by: 2)
                    let made = folder.appendingPathComponent("spinner (2×).gif")
                    for _ in 0..<600 where !FileManager.default.fileExists(atPath: made.path) || model.items.count < 2 {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    let result = Animation(url: made)
                    check(result?.count == animation.count && result?.width == animation.width && result?.height == animation.height * 2
                          && ImageStacks.source(of: made) == "spinner.gif" && model.stacks.count == 1,
                          "Upscale with AI on a cropped animation: \(result?.count ?? 0) frames, \(result?.width ?? 0)×\(result?.height ?? 0), stacked on the original")
                    let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".") }
                    check(leftovers.isEmpty, "the file appears whole (no temporary left)")
                    // A copy's thumbnail is made from the picture just made (the cache may let it go later, under memory pressure).
                    if let frame = Animation(url: made)?.frame(0) {
                        let probe = folder.appendingPathComponent("probe.gif")
                        ThumbnailCache.shared.seed(frame, for: probe)
                        check(ThumbnailCache.shared.cached(probe, tier: .small).map { max($0.width, $0.height) } == 160
                              && ThumbnailCache.shared.cached(probe, tier: .large) != nil, "a copy's thumbnails are ready without reading it back")
                    }
                    // Limits: a 57-frame 480 × 480 animation, like a typical GIF from the web.
                    let gif2 = Animation.upscaleEstimate(frames: 57, width: 480, height: 480, scale: 2, as: .gif)
                    let gif3 = Animation.upscaleEstimate(frames: 57, width: 480, height: 480, scale: 3, as: .gif)
                    let png2 = Animation.upscaleEstimate(frames: 57, width: 480, height: 480, scale: 2, as: .png)
                    let small = Animation.upscaleEstimate(frames: animation.count, width: CGFloat(animation.width), height: CGFloat(animation.height),
                                                          scale: 4, as: .png)
                    check(gif2.allowed && !gif3.allowed && !png2.allowed && small.allowed,
                          "animated upscales are limited: 57 frames of 480 × 480 can go 2× as GIF (about \(gif2.bytes / 1_000_000) MB), not 3×, nor as animated PNG")
                }
                // Bigger than one pass: tiles, joined where both had context.
                if let large = decodedByName.values.first(where: { $0.cgImage.width > SuperResolution.maxSide })?.cgImage {
                    let t1 = Date()
                    let tiled = try await SuperResolution.upscale(large, scale: 2)
                    let px = rgbaPixels(tiled)
                    // Joins sit midway through each overlap of 1024-px tiles that overlap by 64.
                    let count = Int((Double(large.width - 1024) / 960).rounded(.up)) + 1
                    let starts = (0..<count).map { min($0 * 960, large.width - 1024) }
                    let joins = (1..<count).map { 2 * ((starts[$0] + starts[$0 - 1] + 1024) / 2) - 1 }
                    let joinStep = joins.map { columnStep(px, width: tiled.width, height: tiled.height, at: $0) }.max() ?? 0
                    let interior = columnStep(px, width: tiled.width, height: tiled.height, at: 501)
                    check(tiled.width == large.width * 2 && tiled.height == large.height * 2 && joinStep < max(interior * 2.5, 4),
                          String(format: "tiled 2× upscale %d×%d → %d×%d in %.1f s: join step %.1f vs interior %.1f",
                                 large.width, large.height, tiled.width, tiled.height, Date().timeIntervalSince(t1), joinStep, interior))
                }
            } catch {
                check(false, "AI upscale: \(error.localizedDescription)")
            }
        }
        print("\n[Places]")
        await placesChecks(decodedByName: decodedByName)
        if ImageDescriber.support.isAvailable, let lighthouse = decodedByName["Lighthouse.heic"] {
            let small = VisionServices.downscaledSync(lighthouse.cgImage, maxDimension: 1024)
            let labels = ImageDescriber.support == .vision ? [] : await VisionServices.classify(small)
            let setting = await ImageDescriber.describeSetting(small, labels: labels)
            check(!(setting ?? "").isEmpty, "Extend's setting description: \(setting ?? "none")")
        }
        if ImageDescriber.support.isAvailable, let animal = decodedByName["Red Fox.heic"] {
            do {
                let small = VisionServices.downscaledSync(animal.cgImage, maxDimension: 1024)
                let labels = await VisionServices.classify(small)
                let t0 = Date()
                let desc = try await ImageDescriber.describe(small, labels: labels, text: "")
                print(String(format: "  • %.1f s", Date().timeIntervalSince(t0)))
                print("  • title: \(desc.title)\n  • caption: \(desc.caption)\n  • keywords: \(desc.keywords)\n  • file name: \(desc.fileName)")
                check(desc.caption.localizedCaseInsensitiveContains("fox") || desc.title.localizedCaseInsensitiveContains("fox"), "description mentions the fox")
            } catch {
                check(false, "describe: \(ImageDescriber.friendlyError(error))")
            }
        }

        print("\n[Live Photos]")
        await liveChecks(out: out)

        for (key, value) in savedPrefs {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }

        print("\n\(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")")
        try? FileManager.default.removeItem(at: AppStorageLocation.support)   // this run's isolated storage
        exit(failures == 0 ? 0 : 1)
    }
}

/// Lets one of several callbacks through.
nonisolated final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
#endif
