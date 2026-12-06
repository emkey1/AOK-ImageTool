// Clone & Heal's healing brush (ImageViewer/Imaging/Fill/Heal.c) on its own, beside the routine as it was before a
// change: made pictures with known answers, and dabs at random over real photos, to see how often the two differ
// and to look at where they do. The app's self-test checks the brush as the app runs it; this is for working on
// the routine itself. Build and run from the repository (the routine before: any commit's, here 1.10.0's):
//
//   git show v1.10.0:ImageViewer/Imaging/Fill/Heal.c > /tmp/Heal-before.c
//   clang -O2 -c ImageViewer/Imaging/Fill/Heal.c -o /tmp/heal.o
//   clang -O2 -Div_heal=iv_heal_before -Div_heal_as_seen=iv_heal_as_seen_before -IImageViewer/Imaging/Fill -c /tmp/Heal-before.c -o /tmp/heal-before.o
//   printf '#include "Heal.h"\nint iv_heal_before(uint8_t *, const uint8_t *, const uint8_t *, int, int);\n' > /tmp/heal-lab.h
//   swiftc -O -import-objc-header /tmp/heal-lab.h -Xcc -IImageViewer/Imaging/Fill scripts/heal-lab.swift /tmp/heal.o /tmp/heal-before.o -o /tmp/heal-lab
//
//   /tmp/heal-lab                                   the checks on made pictures (seed=<n> for other grain)
//   /tmp/heal-lab photos <folder> <out folder> [n=300] [seed=1]
//                                                   dabs at random over the folder's pictures: how many come out
//                                                   differently, each of those written as before | as it was | now
//   /tmp/heal-lab dab <picture> <out.png> <from x> <from y> <to x> <to y> <radius>
//                                                   one dab (normalized, top-left origin; radius a part of the width)
//   /tmp/heal-lab raw <dump> <out.png>              what the app itself handed the routine, run again: a build
//                                                   with -DIV_HEAL_TRACE writes it to the file IV_HEAL_DUMP names
//
// What it's for. Healing carries the difference between the picture and what's copied across the stroke from
// just outside it, so the copy takes on the color and light of where it goes. In December 2026 the user painted
// lit shirt over a bright patch beside a dark jacket and got a dark smear, "the shadow back": part of the stroke's
// rim lay on the jacket, and the membrane carried the jacket's dark across the shirt. The routine now leaves out
// what's another thing altogether near the stroke (leaveOutStrangers: it has an edge, and it's under less than
// half the rim), and paints less where the brush's soft edge lies over it. The checks hold it to both sides of
// that: the stranger left out and left alone (a dark thing, a bright patch, a rim like the real one), and
// everything else healed exactly as before, to the byte (a gradient, a soft shadow, a stroke wholly in shade,
// a thing under half the rim, heavy grain).
//
// IV_HEAL_TRACE (-DIV_HEAL_TRACE on Heal.c) prints what was left out of each dab, and with IV_HEAL_MAP=1 in the
// environment a map of the cells: that map is what showed why two earlier tries passed every made case here and
// did nothing on the real picture (its rim had a soft way round the jacket's edge, and the made ones didn't).

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct Picture {
    var w: Int, h: Int
    var px: [UInt8]   // RGBA, rows top to bottom
    init(w: Int, h: Int) { self.w = w; self.h = h; px = [UInt8](repeating: 255, count: w * h * 4) }
    init?(url: URL, longest: Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: longest] as CFDictionary) else { return nil }
        w = cg.width; h = cg.height
        px = [UInt8](repeating: 255, count: w * h * 4)
        let ok = px.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { return nil }
    }
    func write(_ url: URL) {
        var copy = px
        let cg = copy.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }
    func cropped(_ r: (x: Int, y: Int, w: Int, h: Int)) -> Picture {
        var out = Picture(w: r.w, h: r.h)
        for y in 0..<r.h { for x in 0..<(r.w * 4) { out.px[y * r.w * 4 + x] = px[(r.y + y) * w * 4 + r.x * 4 + x] } }
        return out
    }
}

struct Random {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
    mutating func normal() -> Double { (-2 * log(max(next(), 1e-12))).squareRoot() * cos(2 * .pi * next()) }
}

/// A dab as the app makes one: the rectangle round it, the picture there (`here`), what's copied (`there`), the
/// soft brush (`cover`), healed by `heal` and laid over the picture. Returns the picture after, and the rectangle.
typealias Heal = (UnsafeMutablePointer<UInt8>, UnsafePointer<UInt8>, UnsafePointer<UInt8>, Int32, Int32) -> Int32
func dab(_ p: Picture, to: (x: Double, y: Double), from: (x: Double, y: Double), radius: Double, heal: Heal?) -> (Picture, (x: Int, y: Int, w: Int, h: Int), [UInt8]) {
    let soft = max(1, 2 * radius * 0.08) * 2   // (about where the app's Gaussian of that sigma fades out)
    let reach = radius + soft
    let margin = max(8, 0.004 * Double(max(p.w, p.h)), 0.35 * 2 * reach).rounded()
    let x0 = max(0, Int(to.x - reach - margin)), y0 = max(0, Int(to.y - reach - margin))
    let x1 = min(p.w, Int(to.x + reach + margin) + 1), y1 = min(p.h, Int(to.y + reach + margin) + 1)
    let w = x1 - x0, h = y1 - y0
    let dx = Int((from.x - to.x).rounded()), dy = Int((from.y - to.y).rounded())
    var here = [UInt8](repeating: 255, count: w * h * 4), there = here, cover = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let sx = min(max(x0 + x + dx, 0), p.w - 1), sy = min(max(y0 + y + dy, 0), p.h - 1)
            for c in 0..<3 {
                here[(y * w + x) * 4 + c] = p.px[((y0 + y) * p.w + x0 + x) * 4 + c]
                there[(y * w + x) * 4 + c] = p.px[(sy * p.w + sx) * 4 + c]
            }
            let d = ((Double(x0 + x) - to.x) * (Double(x0 + x) - to.x) + (Double(y0 + y) - to.y) * (Double(y0 + y) - to.y)).squareRoot()
            let a = min(max((reach - d) / (2 * soft), 0), 1)
            cover[y * w + x] = UInt8((a * a * (3 - 2 * a) * 255).rounded())
        }
    }
    var painted = there
    if let heal {
        var healed = here
        if heal(&healed, there, cover, Int32(w), Int32(h)) != 0 { painted = healed }
    }
    var out = p
    for y in 0..<h {
        for x in 0..<w {
            let a = Double(cover[y * w + x]) / 255
            for c in 0..<3 {
                let i = ((y0 + y) * p.w + x0 + x) * 4 + c
                out.px[i] = UInt8((Double(painted[(y * w + x) * 4 + c]) * a + Double(p.px[i]) * (1 - a)).rounded())
            }
        }
    }
    return (out, (x0, y0, w, h), cover)
}

func luma(_ p: Picture, _ x: Int, _ y: Int) -> Double {
    let i = (y * p.w + x) * 4
    return 0.299 * Double(p.px[i]) + 0.587 * Double(p.px[i + 1]) + 0.114 * Double(p.px[i + 2])
}

setvbuf(stdout, nil, _IOLBF, 0)   // (so the routine's trace, when it's built in, falls between the right lines)
let args = CommandLine.arguments
func value(_ key: String) -> String? { args.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } }
let seed = UInt64(value("seed") ?? "1") ?? 1

// MARK: One dab on a picture

if let i = args.firstIndex(of: "dab"), i + 7 < args.count {
    let v = args[(i + 3)...(i + 7)].compactMap { Double($0) }
    guard v.count == 5, let p = Picture(url: URL(fileURLWithPath: args[i + 1]), longest: 8000) else { print("couldn't open it"); exit(1) }
    let W = Double(p.w), H = Double(p.h)
    let to = (x: v[2] * W, y: v[3] * H), from = (x: v[0] * W, y: v[1] * H), r = v[4] * W
    let (was, rect, _) = dab(p, to: to, from: from, radius: r, heal: iv_heal_before)
    let (now, _, _) = dab(p, to: to, from: from, radius: r, heal: iv_heal)
    let pad = Int(2 * r)
    let view = (x: max(0, rect.x - pad), y: max(0, rect.y - pad), w: min(p.w, rect.x + rect.w + pad) - max(0, rect.x - pad), h: min(p.h, rect.y + rect.h + pad) - max(0, rect.y - pad))
    var sheet = Picture(w: view.w * 3 + 16, h: view.h)
    for (k, q) in [p, was, now].enumerated() {
        let c = q.cropped(view)
        for y in 0..<view.h { for x in 0..<(view.w * 4) { sheet.px[y * sheet.w * 4 + k * (view.w + 8) * 4 + x] = c.px[y * view.w * 4 + x] } }
    }
    sheet.write(URL(fileURLWithPath: args[i + 2]))
    print("before | as it was | now:", args[i + 2], was.px == now.px ? "(the same)" : "(they differ)")
    exit(0)
}

// MARK: What the app handed the routine (a traced build's IV_HEAL_DUMP), run again

if let i = args.firstIndex(of: "raw"), i + 2 < args.count {
    guard let data = FileManager.default.contents(atPath: args[i + 1]), data.count >= 12 else { print("couldn't open it"); exit(1) }
    let head = (0..<3).map { k in Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: k * 4, as: Int32.self) }) }
    let w = head[0], h = head[1], seen = head[2] != 0, n = w * h
    guard w > 0, h > 0, data.count == 12 + n * (seen ? 17 : 9) else { print("not a dump"); exit(1) }
    func part(_ from: Int, _ count: Int) -> [UInt8] { [UInt8](data[(12 + from)..<(12 + from + count)]) }
    let here = part(0, n * 4), there = part(n * 4, n * 4), cover = part(n * 8, n)
    // (As the eye has it: the same pixels in sRGB, when the app's own weren't.)
    let seenHere = seen ? part(n * 9, n * 4) : here, seenThere = seen ? part(n * 13, n * 4) : there
    var was = here, now = here
    _ = iv_heal_before(&was, there, cover, Int32(w), Int32(h))
    _ = seen ? iv_heal_as_seen(&now, there, cover, Int32(w), Int32(h), seenHere, seenThere) : iv_heal(&now, there, cover, Int32(w), Int32(h))
    var sheet = Picture(w: w * 5 + 32, h: h)
    for (k, q) in [here, was, now, seenHere].enumerated() {
        for y in 0..<h {
            for x in 0..<w {
                let a = k == 0 || k == 3 ? 0 : Double(cover[y * w + x]) / 255
                let under = k == 3 ? seenHere : here
                for c in 0..<3 { sheet.px[(y * sheet.w + k * (w + 8) + x) * 4 + c] = UInt8((Double(q[(y * w + x) * 4 + c]) * a + Double(under[(y * w + x) * 4 + c]) * (1 - a)).rounded()) }
            }
        }
    }
    for y in 0..<h { for x in 0..<w { for c in 0..<3 { sheet.px[(y * sheet.w + 4 * (w + 8) + x) * 4 + c] = cover[y * w + x] } } }
    sheet.write(URL(fileURLWithPath: args[i + 2]))
    print("\(w)×\(h): before | as it was | now (all in the picture's own numbers) | before, in sRGB | the mask:", args[i + 2], was == now ? "(the same)" : "(they differ)")
    exit(0)
}

// MARK: Dabs at random over real photos

if let i = args.firstIndex(of: "photos"), i + 2 < args.count {
    let folder = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let n = Int(value("n") ?? "300") ?? 300
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
        .filter { ["heic", "jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
    let pictures = files.compactMap { url in Picture(url: url, longest: 1600).map { (url.deletingPathExtension().lastPathComponent, $0) } }
    guard !pictures.isEmpty else { print("no pictures there"); exit(1) }
    var random = Random(state: seed &* 7919 &+ 17)
    var differ = 0
    for k in 0..<n {
        let (name, p) = pictures[k % pictures.count]
        let W = Double(p.w), H = Double(p.h)
        let r = (0.012 + 0.03 * random.next()) * W
        let to = (x: (0.1 + 0.8 * random.next()) * W, y: (0.1 + 0.8 * random.next()) * H)
        // From somewhere near that's like where it goes, as a retoucher takes it: of 24 places one to four brush
        // widths away, the one most like the dab's surroundings (by the middle difference round its rim, so a
        // place that suits most of the rim is taken though part of the rim lies on something else).
        var from = to, best = Double.infinity
        for _ in 0..<24 {
            let far = (2 + 6 * random.next()) * r, angle = 2 * Double.pi * random.next()
            let f = (x: to.x + far * cos(angle), y: to.y + far * sin(angle))
            guard f.x > r, f.y > r, f.x < W - r, f.y < H - r else { continue }
            var diffs: [Double] = []
            for step in 0..<48 {
                let a = 2 * Double.pi * Double(step) / 48
                let x = Int(to.x + 1.35 * r * cos(a)), y = Int(to.y + 1.35 * r * sin(a))
                let sx = Int(f.x + 1.35 * r * cos(a)), sy = Int(f.y + 1.35 * r * sin(a))
                guard x >= 0, y >= 0, x < p.w, y < p.h, sx >= 0, sy >= 0, sx < p.w, sy < p.h else { continue }
                var d = 0.0
                for c in 0..<3 { d += abs(Double(p.px[(y * p.w + x) * 4 + c]) - Double(p.px[(sy * p.w + sx) * 4 + c])) }
                diffs.append(d)
            }
            guard diffs.count >= 24 else { continue }
            diffs.sort()
            if diffs[diffs.count / 2] < best { best = diffs[diffs.count / 2]; from = f }
        }
        guard best.isFinite else { continue }
        let (was, rect, _) = dab(p, to: to, from: from, radius: r, heal: iv_heal_before)
        let (now, _, _) = dab(p, to: to, from: from, radius: r, heal: iv_heal)
        guard was.px != now.px else { continue }
        differ += 1
        let pad = Int(2 * r)
        let view = (x: max(0, rect.x - pad), y: max(0, rect.y - pad), w: min(p.w, rect.x + rect.w + pad) - max(0, rect.x - pad), h: min(p.h, rect.y + rect.h + pad) - max(0, rect.y - pad))
        var sheet = Picture(w: view.w * 3 + 16, h: view.h)
        for (j, q) in [p, was, now].enumerated() {
            let c = q.cropped(view)
            for y in 0..<view.h { for x in 0..<(view.w * 4) { sheet.px[y * sheet.w * 4 + j * (view.w + 8) * 4 + x] = c.px[y * view.w * 4 + x] } }
        }
        sheet.write(out.appendingPathComponent(String(format: "%03d %@.png", k, name)))
    }
    print("\(differ) of \(n) dabs over \(pictures.count) pictures come out differently (written to \(out.path): before | as it was | now)")
    exit(0)
}

// MARK: The checks

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   " : "  FAIL ", what)
    if !ok { failures += 1 }
}

/// A cloth: tan, with grain and a few soft folds.
func cloth(_ w: Int, _ h: Int, grain: Double, _ random: inout Random) -> Picture {
    var p = Picture(w: w, h: h)
    for y in 0..<h {
        for x in 0..<w {
            let fold = 5 * sin(Double(x) * 0.021 + Double(y) * 0.008) + 3 * sin(Double(y) * 0.034)
            let g = grain * random.normal()
            for (c, base) in [178.0, 149.0, 109.0].enumerated() { p.px[(y * w + x) * 4 + c] = UInt8(min(max(base + fold + g, 0), 255)) }
        }
    }
    return p
}

/// How far off the cloth's own light the dab came out, where it lies on cloth (not on `other`, 1 where that is):
/// the mean of after − what was copied, in luma, over the dab's solid part.
func off(_ after: Picture, _ before: Picture, to: (x: Double, y: Double), from: (x: Double, y: Double), radius: Double, other: (Int, Int) -> Bool) -> Double {
    var sum = 0.0, n = 0.0
    let dx = Int((from.x - to.x).rounded()), dy = Int((from.y - to.y).rounded())
    for y in max(0, Int(to.y - radius))..<min(after.h, Int(to.y + radius)) {
        for x in max(0, Int(to.x - radius))..<min(after.w, Int(to.x + radius)) {
            let d = ((Double(x) - to.x) * (Double(x) - to.x) + (Double(y) - to.y) * (Double(y) - to.y)).squareRoot()
            guard d < radius * 0.8, !other(x, y) else { continue }
            sum += luma(after, x, y) - luma(before, x + dx, y + dy)
            n += 1
        }
    }
    return n > 0 ? sum / n : 0
}

var random = Random(state: seed &* 2654435761 &+ 99)
let W = 640, H = 420
let to = (x: 240.0, y: 210.0), from = (x: 470.0, y: 230.0), r = 46.0

/// The dab's cloth against the same dab on the cloth alone (`plain`, healed as before): 0 when the stranger made
/// no difference to it.
print("A dark thing beside the cloth, under part of the stroke's rim (a jacket beside a shirt)")
let none: (Int, Int) -> Bool = { _, _ in false }
/// The mean of `what` over the pixels of the dab that `where_` takes (by place, and distance from its middle).
func mean(_ what: (Int, Int) -> Double, where_: (Int, Int, Double) -> Bool) -> Double {
    var sum = 0.0, n = 0.0
    for y in Int(to.y - 1.4 * r)..<Int(to.y + 1.4 * r) {
        for x in Int(to.x - 1.4 * r)..<Int(to.x + 1.4 * r) {
            let d = ((Double(x) - to.x) * (Double(x) - to.x) + (Double(y) - to.y) * (Double(y) - to.y)).squareRoot()
            guard where_(x, y, d) else { continue }
            sum += what(x, y)
            n += 1
        }
    }
    return n > 0 ? sum / n : 0
}
for edge in [200.0, 212.0, 222.0, 240.0] {
    let plain = cloth(W, H, grain: 9, &random)
    var p = plain
    for y in 0..<H { for x in 0..<Int(edge) { for (c, base) in [70.0, 62.0, 64.0].enumerated() { p.px[(y * W + x) * 4 + c] = UInt8(min(max(base + 5 * random.normal(), 0), 255)) } } }
    let other: (Int, Int) -> Bool = { x, _ in Double(x) < edge + 4 }
    let before = dab(p, to: to, from: from, radius: r, heal: iv_heal_before).0, after = dab(p, to: to, from: from, radius: r, heal: iv_heal).0
    let base = off(dab(plain, to: to, from: from, radius: r, heal: iv_heal_before).0, plain, to: to, from: from, radius: r, other: other)
    let was = off(before, p, to: to, from: from, radius: r, other: other) - base
    let now = off(after, p, to: to, from: from, radius: r, other: other) - base
    let covered = edge - (to.x - r)
    if edge < to.x {
        check(abs(now) < 3 && was < -8, String(format: "the dark thing under %.0f of the dab's %.0f px: the cloth in the dab is %+.1f off its own light (was %+.1f)", covered, 2 * r, now, was))
        // The thing itself, where only the brush's soft edge is over it (outside the ring): left as it was.
        let onIt: (Int, Int, Double) -> Bool = { x, _, d in Double(x) < edge - 4 && d > r }
        // (Before, it was painted with the copy darkened to match, which came to much the same over a plain
        // thing. Left out of the light and painted all the same, it would turn to cloth: some 20 of 255 here.)
        let moved = mean({ x, y in abs(luma(after, x, y) - luma(p, x, y)) }, where_: onIt), movedBefore = mean({ x, y in abs(luma(before, x, y) - luma(p, x, y)) }, where_: onIt)
        check(moved < 0.5, String(format: "  and the dark thing under the brush's soft edge is left alone: changed by %.1f of 255 there (was %.1f)", moved, movedBefore))
        // Where the brush is whole it paints, the dark thing too.
        if edge > to.x - 0.6 * r + 8 {
            let painted = mean({ x, y in luma(after, x, y) }, where_: { x, _, d in Double(x) < edge - 4 && d < 0.6 * r })
            check(painted > 130, String(format: "  and where the brush is whole it paints over it: luma %.0f there (the thing 65, the cloth 150)", painted))
        }
    } else {
        check(after.px == before.px, String(format: "the dark thing under half the dab: as before, %+.1f (which side is the stroke for?)", now))
    }
}

print("A bright patch the stroke covers only part of")
for shift in [38.0, 48.0, 58.0] {
    let plain = cloth(W, H, grain: 9, &random)
    var p = plain
    let cx = to.x - shift, cy = to.y
    let inPatch: (Int, Int) -> Bool = { x, y in ((Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)).squareRoot() < 44 }
    for y in 0..<H { for x in 0..<W where inPatch(x, y) { for c in 0..<3 { p.px[(y * W + x) * 4 + c] = UInt8(min(Double(p.px[(y * W + x) * 4 + c]) + 60, 255)) } } }
    let base = off(dab(plain, to: to, from: from, radius: r, heal: iv_heal_before).0, plain, to: to, from: from, radius: r, other: none)
    let was = off(dab(p, to: to, from: from, radius: r, heal: iv_heal_before).0, p, to: to, from: from, radius: r, other: none) - base
    let now = off(dab(p, to: to, from: from, radius: r, heal: iv_heal).0, p, to: to, from: from, radius: r, other: none) - base
    check(abs(now) < 3 && was > 6, String(format: "the patch's middle %.0f px from the dab's: the dab is %+.1f off the cloth's light (was %+.1f)", shift, now, was))
}

// The rim the user's stroke had: coarse-grained cloth; a jacket with folds and a lighter band along its edge (a
// zipper), edged all the way; a thin dark line across the rim (what was left of a shadow's outline); a soft bright
// patch on the other side. Against the same dab with the jacket and the line taken away (both are other things),
// the patch left in (it fades into the cloth: light).
/// The cloth with what's on it but the jacket; and with the jacket. `shade`: how much the cloth darkens toward
/// the jacket lower down (0.3 at its edge: by then the cloth is as dark as the zipper and there's no edge).
/// `faint`: how dark the line is. (At 35 of 255, which is about what counts as an edge in grain this coarse, the
/// line joined to the jacket is a way round its edge often enough to matter: 3 of 30 such rims healed as before.)
func realRim(lean: Double, shade: Double, faint: Double = 50, _ random: inout Random) -> (bare: Picture, with: Picture, edgeAt: (Int) -> Double) {
    var without = cloth(W, H, grain: 14, &random), bare = without
    let edgeAt: (Int) -> Double = { y in 208 + lean * Double(y - 210) + 5 * sin(Double(y) * 0.03) }
    for y in 0..<H { for x in 0..<W {
        let low = min(max((Double(y) - 215) / 40, 0), 1), near = min(max(1 - (Double(x) - edgeAt(y)) / 80, 0), 1)
        let px = Double(x) - 300, py = Double(y) - 200, patch = 28 * exp(-(px * px + py * py) / (2 * 30 * 30))
        let line = abs(Double(y) - 150 - 0.5 * (Double(x) - 240)) < 2 ? -faint : 0
        for c in 0..<3 {
            let lit = Double(without.px[(y * W + x) * 4 + c]) * (1 - shade * low * near * near) + patch
            bare.px[(y * W + x) * 4 + c] = UInt8(min(max(lit, 0), 255))
            without.px[(y * W + x) * 4 + c] = UInt8(min(max(lit + line, 0), 255))
        }
    } }
    var p = without
    for y in 0..<H { for x in 0..<W where Double(x) < edgeAt(y) {
        let inZip = Double(x) > edgeAt(y) - 12, fold = 18 * sin(Double(x) * 0.05 + Double(y) * 0.02)
        for (c, base) in (inZip ? [118.0, 100.0, 92.0] : [56.0, 50.0, 52.0]).enumerated() { p.px[(y * W + x) * 4 + c] = UInt8(min(max(base + fold + 6 * random.normal(), 0), 255)) }
    } }
    return (bare, p, edgeAt)
}
print("A rim like the real one: a jacket with folds and a zipper, a dark line, a bright patch, coarse grain")
// With `shade`, the cloth darkens toward the jacket lower down until it's as dark as the zipper and there's no edge
// between them: the shade is the cloth in other light and is kept, as far as the next edge (the zipper's other
// side), and the jacket beyond it is left out.
for (lean, shade) in [(0.0, 0.0), (0.12, 0.0), (-0.1, 0.0), (0.0, 0.3), (0.1, 0.3)] {
    let (bare, p, edgeAt) = realRim(lean: lean, shade: shade, &random)
    let other: (Int, Int) -> Bool = { x, y in Double(x) < edgeAt(y) + 4 || abs(Double(y) - 150 - 0.5 * (Double(x) - 240)) < 6 }
    let base = off(dab(bare, to: to, from: from, radius: r, heal: iv_heal_before).0, bare, to: to, from: from, radius: r, other: other)
    let was = off(dab(p, to: to, from: from, radius: r, heal: iv_heal_before).0, p, to: to, from: from, radius: r, other: other) - base
    let now = off(dab(p, to: to, from: from, radius: r, heal: iv_heal).0, p, to: to, from: from, radius: r, other: other) - base
    check(abs(now) < 5 && was < -8, String(format: "the jacket's edge leaning %+.2f%@: the cloth in the dab is %+.1f off what it is without the jacket and the line (was %+.1f)",
                                               lean, shade > 0 ? ", the cloth shading into it" : "", now, was))
}

// A wire through the stroke is for the stroke to take away: under its middle it's gone, as before.
print("A wire across the stroke")
do {
    let plain = cloth(W, H, grain: 9, &random)
    var p = plain
    for y in 0..<H { for x in 0..<W where abs(Double(y) - to.y - 0.2 * (Double(x) - to.x)) < 3 { for (c, base) in [50.0, 48.0, 52.0].enumerated() { p.px[(y * W + x) * 4 + c] = UInt8(base) } } }
    let onWire: (Int, Int, Double) -> Bool = { x, y, d in abs(Double(y) - to.y - 0.2 * (Double(x) - to.x)) < 2 && d < 0.6 * r }
    let before = dab(p, to: to, from: from, radius: r, heal: iv_heal_before).0, after = dab(p, to: to, from: from, radius: r, heal: iv_heal).0
    let was = mean({ x, y in luma(before, x, y) }, where_: onWire), now = mean({ x, y in luma(after, x, y) }, where_: onWire)
    check(now > 140 && abs(now - was) < 5, String(format: "where the brush is whole the wire is gone: luma %.0f there (was %.0f; the wire 49, the cloth 150)", now, was))
}

print("What must heal exactly as before")
func same(_ p: Picture, _ what: String, to: (x: Double, y: Double) = to, from: (x: Double, y: Double) = from, radius: Double = r) {
    let was = dab(p, to: to, from: from, radius: radius, heal: iv_heal_before).0, now = dab(p, to: to, from: from, radius: radius, heal: iv_heal).0
    var worst = 0
    for i in 0..<was.px.count { worst = max(worst, abs(Int(was.px[i]) - Int(now.px[i]))) }
    check(worst == 0, what + (worst == 0 ? "" : " (differs by up to \(worst) of 255)"))
}
do {
    let plain = cloth(W, H, grain: 9, &random)
    same(plain, "plain cloth")
    var ramp = plain
    for y in 0..<H { for x in 0..<W { for c in 0..<3 { ramp.px[(y * W + x) * 4 + c] = UInt8(min(max(Double(ramp.px[(y * W + x) * 4 + c]) + (Double(x) - 240) * 0.3, 0), 255)) } } }
    same(ramp, "light that changes by degrees across the stroke (40 of 255 from side to side)")
    for width in [40.0, 60.0, 80.0, 140.0] {
        var shade = plain
        for y in 0..<H { for x in 0..<W {
            let t = 1 / (1 + exp((Double(x) - 215) / (width / 4.4)))   // (10% to 90% over `width`)
            for c in 0..<3 { shade.px[(y * W + x) * 4 + c] = UInt8(min(max(Double(shade.px[(y * W + x) * 4 + c]) * (1 - 0.4 * t), 0), 255)) }
        } }
        same(shade, String(format: "a soft shadow's edge through the stroke, %.0f px wide", width))
    }
    var allShade = plain
    for y in 0..<H { for x in 0..<360 { for c in 0..<3 { allShade.px[(y * W + x) * 4 + c] = UInt8(Double(allShade.px[(y * W + x) * 4 + c]) * 0.55) } } }
    same(allShade, "a stroke wholly in shade, copied from the sun")
    var rough = Picture(w: W, h: H)
    for i in 0..<(W * H) { for c in 0..<3 { rough.px[i * 4 + c] = UInt8(min(max(128 + 30 * random.normal(), 0), 255)) } }
    var alarms = 0
    for _ in 0..<60 {
        let t = (x: 80 + 480 * random.next(), y: 80 + 260 * random.next()), f = (x: 80 + 480 * random.next(), y: 80 + 260 * random.next())
        let rr = 12 + 40 * random.next()
        if dab(rough, to: t, from: f, radius: rr, heal: iv_heal_before).0.px != dab(rough, to: t, from: f, radius: rr, heal: iv_heal).0.px { alarms += 1 }
    }
    check(alarms == 0, "heavy grain and nothing else, 60 dabs: \(alarms) changed")
}

print(failures == 0 ? "\nAll held." : "\n\(failures) failed.")
exit(failures == 0 ? 0 : 1)
