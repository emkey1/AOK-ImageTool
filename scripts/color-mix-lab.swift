// The Adjust panel's color kernel (ImageViewer/Imaging/ColorMix.metal) on its own: checks of what it must hold to,
// on made colors; charts of every hue before and after; and a photo before and after. The app's self-test
// (AOK_SELFTEST_ONLY=colors) checks the kernel as the app runs it; this is for working on the kernel itself, where a
// change shows in seconds and over far more colors. Build and run from the repository:
//
//   xcrun metal -c -fcikernel -mmacosx-version-min=15.0 ImageViewer/Imaging/ColorMix.metal -o /tmp/ColorMix.air
//   xcrun metal -fcikernel -mmacosx-version-min=15.0 /tmp/ColorMix.air -o /tmp/ColorMix.metallib
//   swiftc -O scripts/color-mix-lab.swift -o /tmp/color-mix-lab
//
//   /tmp/color-mix-lab /tmp/ColorMix.metallib                     the checks (seed=<n> for other random settings)
//   /tmp/color-mix-lab /tmp/ColorMix.metallib charts <folder>     every hue across, more colorful downward: before over after
//   /tmp/color-mix-lab /tmp/ColorMix.metallib folds               which of saturation, brightness and hue folds hues over, if any does
//   /tmp/color-mix-lab /tmp/ColorMix.metallib look <picture> <out.jpg> blue.sat=0.6,blue.bri=-0.3,green.hue=1
//                                                                  a picture before (left) and after (right); settings -1...1
//   /tmp/color-mix-lab /tmp/ColorMix.metallib colors "30,90,255 31,90,255" blue.sat=1 [in=p3|adobe|2020|prophoto]
//                                                                  what some colors become (8-bit, or linear sRGB as 0.03,0.1,1.0)
//
// What the checks are there for: every one of them failed at some point. Taking saturation out by mixing toward
// gray in linear RGB moved the hue (orange by 22 degrees) and the lightness; limiting a boost only where a
// component reached zero let a bright sky go to 1.8 times white, which clips to a flat patch; limiting it at the
// first place outside the gamut tore strong blues apart (check 9: add "each" to see every setting's worst pair);
// and Brightness up, given all the lightness it asked for at the cost of chroma, left a yellow one step under full
// strength as it was and made the one at full strength pale. A second review then found what the checks of the day
// let by: a boost whose room was measured over a stretch that grew with the slider gave a strong blue less at +100
// than at +64 (check 10); a chroma found by halving along one hue jumped between one pale yellow and the next,
// where the gamut's top runs along that line, and had two answers in a ProPhoto picture (check 9, which now goes
// through five color spaces, by 8-bit neighbors as well as by hundredths of a degree). What the kernel does at
// each of those places now crosses the gamut's faces squarely (a plain scale; a straight line in linear light
// toward the gray of that lightness) and puts the hue back after. A third review found what none of this looked
// at: the colors the app really hands the kernel. Contrast and Saturation come before it and leave components
// below zero, numbers that are often no color at all (a negative cone response, where OKLab's cube root is
// infinitely steep; ProPhoto's blue corner holds such numbers by itself). The kernel had left those as they were,
// so a dark red stayed red while the picture round it went gray, and this lab had skipped them, and more: every
// color with an LMS under a twentieth of its greatest, where the kernel treated from a fiftieth up. Now the
// kernel first takes each pixel as the color the picture can hold (`taken` here is that step in float64), the
// lab skips nothing the kernel treats, and check 12 gives it colors as those stages leave them. Two rules from
// that: test a stage with what the stages before it hand over, and let a check skip only what the code skips.
// A fourth review looked the other way, at what the kernel hands on: taking every pixel once any slider was off
// zero changed the numbers of pixels no slider reached (nothing to see by itself, but Sharpness, a filter and
// the rest worked from them, so the first touch of one color's slider shifted the whole picture: up to 138 of
// 255 in the app's own check). The colors now run before Contrast, Saturation and Vibrance, fed by Warmth and
// Tint; a pixel no slider reaches comes back to the bit as it came; one that's reached keeps a share of what
// was taken off it that fades out over the first tenth of a slider's travel. Check 12 holds all of that, with
// colors as Warmth and Tint leave them (the app's) and as Contrast and Saturation would (harsher than the app
// is now, kept as the hard case). The rule from this one: test a stage with what comes after it too, and a
// claim that the rest is left alone needs the rest of the panel switched on.
// And the old one: a check is only worth having once it has failed on the kernel that had the defect. Keep the
// library from before a change and run the new check on it.

import CoreImage
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count > 1, let lib = try? Data(contentsOf: URL(fileURLWithPath: args[1])),
      let kernel = try? CIColorKernel(functionName: "colorMix", fromMetalLibraryData: lib) else {
    print("usage: color-mix-lab <ColorMix.metallib> [charts <folder> | folds | look <picture> <out.jpg> <settings> | colors <colors> <settings>] [seed=<n>]")
    exit(2)
}
let mode = args.count > 2 && !args[2].hasPrefix("seed=") ? args[2] : "check"
let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: linear])
// The colors' centers, as ColorMix.Band.center and the kernel have them.
let centers: [Double] = [25, 62, 103, 140, 192, 253, 300, 335]
let names = ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"]

struct Mix { var sat = [Double](repeating: 0, count: 8), bri = [Double](repeating: 0, count: 8), hue = [Double](repeating: 0, count: 8) }

func vec(_ v: ArraySlice<Double>) -> CIVector { let a = Array(v); return CIVector(x: a[0], y: a[1], z: a[2], w: a[3]) }

/// Rows of the matrix from the working space into `of` in linear light, as `ColorMix.rows(into:)`.
func gamutRows(_ of: CGColorSpace) -> [CIVector] {
    let space = CGColorSpaceCreateExtendedLinearized(of)!
    var cols: [[CGFloat]] = []
    for c in [[1.0, 0, 0], [0, 1.0, 0], [0, 0, 1.0]] {
        let color = CGColor(colorSpace: linear, components: [CGFloat(c[0]), CGFloat(c[1]), CGFloat(c[2]), 1])!
        let to = color.converted(to: space, intent: .relativeColorimetric, options: nil)!
        cols.append(Array(to.components!.prefix(3)))
    }
    return (0..<3).map { r in CIVector(x: cols[0][r], y: cols[1][r], z: cols[2][r]) }
}
let srgbRows = [CIVector(x: 1, y: 0, z: 0), CIVector(x: 0, y: 1, z: 0), CIVector(x: 0, y: 0, z: 1)]

func apply(_ image: CIImage, _ m: Mix, rows: [CIVector] = srgbRows, floor: [CIVector]? = nil, ceiling: Double = 1) -> CIImage {
    let floor = floor ?? rows   // the gamut a pixel is brought into first: the picture's own, unless it's kept in an extended range
    let k = m.sat.map { $0 < 0 ? 1 + $0 : 1 + 1.5 * $0 }
    let stops = m.bri
    let shift = (0..<8).map { i -> Double in
        let next = (centers[(i + 1) % 8] - centers[i] + 360).truncatingRemainder(dividingBy: 360)
        let prev = (centers[i] - centers[(i + 7) % 8] + 360).truncatingRemainder(dividingBy: 360)
        return m.hue[i] * (m.hue[i] >= 0 ? next : prev) * 0.3   // ColorMix.hueReach
    }
    return kernel.apply(extent: image.extent, arguments: [image, vec(k[0..<4]), vec(k[4..<8]), vec(stops[0..<4]), vec(stops[4..<8]),
                                                           vec(shift[0..<4]), vec(shift[4..<8]), rows[0], rows[1], rows[2],
                                                           floor[0], floor[1], floor[2], ceiling])!
}

// Pixels (linear sRGB, premultiplied RGBA floats) in and out.
func image(_ px: [Float], _ w: Int, _ h: Int) -> CIImage {
    CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linear)
}
func pixels(_ img: CIImage) -> [Float] {
    let w = Int(img.extent.width), h = Int(img.extent.height)
    var out = [Float](repeating: 0, count: w * h * 4)
    out.withUnsafeMutableBytes { context.render(img, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: img.extent, format: .RGBAf, colorSpace: linear) }
    return out
}
func run(_ colors: [[Double]], _ m: Mix, rows: [CIVector] = srgbRows, floor: [CIVector]? = nil, ceiling: Double = 1, alpha: Double = 1) -> [[Double]] {
    let w = min(colors.count, 4096), h = (colors.count + w - 1) / w
    var px = [Float](repeating: 0, count: w * h * 4)
    for (i, c) in colors.enumerated() { px[i * 4] = Float(c[0] * alpha); px[i * 4 + 1] = Float(c[1] * alpha); px[i * 4 + 2] = Float(c[2] * alpha); px[i * 4 + 3] = Float(alpha) }
    let out = pixels(apply(image(px, w, h), m, rows: rows, floor: floor, ceiling: ceiling))
    return (0..<colors.count).map { i in (0..<3).map { Double(out[i * 4 + $0]) / max(Double(out[i * 4 + 3]), 1e-9) } }
}

func oklab(_ c: [Double]) -> (L: Double, a: Double, b: Double) {
    let l = cbrt(0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2])
    let m = cbrt(0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2])
    let s = cbrt(0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2])
    return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
}
func lch(_ c: [Double]) -> (L: Double, C: Double, h: Double) {
    let o = oklab(c); var h = atan2(o.b, o.a) * 180 / .pi; if h < 0 { h += 360 }
    return (o.L, hypot(o.a, o.b), h)
}
func rgb(L: Double, C: Double, h: Double) -> [Double] {
    let a = C * cos(h * .pi / 180), b = C * sin(h * .pi / 180)
    let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3), s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
    return [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s]
}
func inGamut(_ c: [Double], _ slack: Double = 0) -> Bool { c.allSatisfy { $0 >= -slack && $0 <= 1 + slack } }
/// OKLab's LMS of a color, before the cube root.
func lms(_ c: [Double]) -> [Double] {
    [0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2], 0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2],
     0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2]]
}
/// A color there is, as the kernel has it: each of its LMS at least a fiftieth of its greatest. (ProPhoto's blue
/// corner isn't; nor is much of what Contrast leaves below zero.)
func real(_ c: [Double]) -> Bool { let v = lms(c); return v.min()! >= 0.02 * v.max()! }
/// The inverse of a matrix given by its rows.
func inverse(_ rows: [CIVector]) -> [[Double]] {
    let m = rows.map { [Double($0.x), Double($0.y), Double($0.z)] }
    let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
    var back = [[Double]](repeating: [0, 0, 0], count: 3)
    for i in 0..<3 { for j in 0..<3 {
        let a = (j + 1) % 3, b = (j + 2) % 3, c = (i + 1) % 3, d = (i + 2) % 3
        back[i][j] = (m[a][c] * m[b][d] - m[a][d] * m[b][c]) / det
    } }
    return back
}
/// A color as the kernel takes it before it changes anything (its first step, here in float64): a part below zero
/// in the gamut is zero, as on the screen, and a number that is no color is the nearest color there is. Where a
/// check asks how far apart two colors were to begin with, this is what it asks of: OKLab says nothing of a number
/// that is no color.
func taken(_ color: [Double], rows: [CIVector] = srgbRows, back: [[Double]]? = nil) -> [Double] {
    var c = color
    let own = rows.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] }
    if own.min()! < 0 {
        let v = own.map { max($0, 0) }, inv = back ?? inverse(rows)
        c = inv.map { $0[0] * v[0] + $0[1] * v[1] + $0[2] * v[2] }
    }
    let v = lms(c), most = v.max()!, least = v.min()!
    if least < 0.02 * most {
        guard most > 0 else { return [0, 0, 0] }
        let t = 0.98 * most / (most - least)
        c = c.map { most + t * ($0 - most) }
    }
    return c
}
func srgb8(_ v: Double) -> UInt8 { let x = min(max(v, 0), 1); return UInt8((x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055) * 255 + 0.5) }
func lin8(_ v: Int) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func hex(_ r: Int, _ g: Int, _ b: Int) -> [Double] { [lin8(r), lin8(g), lin8(b)] }

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print((ok ? "ok   " : "FAIL ") + what) }
func maxDiff(_ a: [[Double]], _ b: [[Double]]) -> Double { zip(a, b).map { zip($0, $1).map { abs($0 - $1) }.max()! }.max() ?? 0 }

// The same settings every run (SplitMix64), so a failure can be had again.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
var rng = Seeded(state: args.compactMap { $0.hasPrefix("seed=") ? UInt64($0.dropFirst(5)) : nil }.first ?? 1)
func randomMix(extreme: Bool = false) -> Mix {
    var m = Mix()
    for i in 0..<8 {
        m.sat[i] = extreme ? [-1.0, 1.0].randomElement(using: &rng)! : Double.random(in: -1...1, using: &rng)
        m.bri[i] = extreme ? [-1.0, 1.0].randomElement(using: &rng)! : Double.random(in: -1...1, using: &rng)
        m.hue[i] = extreme ? [-1.0, 1.0].randomElement(using: &rng)! : Double.random(in: -1...1, using: &rng)
    }
    return m
}

/// Settings as `blue.sat=0.6,green.hue=1` (each -1...1), and back.
func settings(_ text: String) -> Mix {
    var m = Mix()
    for part in text.split(separator: ",") {
        let kv = part.split(separator: "="), key = kv[0].split(separator: ".")
        guard kv.count == 2, key.count == 2, let i = names.firstIndex(of: String(key[0])), let v = Double(kv[1]) else { print("not a setting: \(part)"); exit(2) }
        switch key[1] { case "sat": m.sat[i] = v; case "bri": m.bri[i] = v; default: m.hue[i] = v }
    }
    return m
}
func text(_ m: Mix) -> String {
    var parts: [String] = []
    for i in 0..<8 {
        for (part, v) in [("sat", m.sat[i]), ("bri", m.bri[i]), ("hue", m.hue[i])] where v != 0 { parts.append(String(format: "%@.%@=%.4g", names[i], part, v)) }
    }
    return parts.joined(separator: ",")
}

// A photo before and after.
if mode == "look" {
    guard args.count > 5, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[3]) as CFURL, nil),
          let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1100,
                                                                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else {
        print("look <picture> <out.jpg> blue.sat=0.6,…")
        exit(2)
    }
    let m = settings(args[5])
    let image = CIImage(cgImage: cg)
    let after = apply(image, m, rows: gamutRows(cg.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!))
    let both = after.transformed(by: CGAffineTransform(translationX: image.extent.width + 8, y: 0)).composited(over: image)
        .composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: image.extent.width * 2 + 8, height: image.extent.height)))
    let out = context.createCGImage(both, from: both.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[4]) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    CGImageDestinationFinalize(dest)
    exit(0)
}

// Some colors (linear sRGB, or 8-bit sRGB when all are whole numbers above 1) through some settings.
if mode == "colors" {
    guard args.count > 4 else { print("colors \"0.03,0.03,0.56 47,51,196\" blue.sat=1,… [in=p3|adobe|2020|prophoto]"); exit(2) }
    let m = settings(args[4])
    // In another space: whole numbers are its own 8-bit values, others are still linear sRGB.
    let spaces: [String: (String, CFString)] = ["in=p3": ("Display P3", CGColorSpace.displayP3), "in=adobe": ("Adobe RGB", CGColorSpace.adobeRGB1998),
                                                 "in=2020": ("Rec. 2020", CGColorSpace.itur_2020), "in=prophoto": ("ProPhoto", CGColorSpace.rommrgb)]
    let g = args.count > 5 ? spaces[args[5]].map { gamut($0.0, $0.1) } : nil
    for word in args[3].split(separator: " ") {
        let v = word.split(separator: ",").compactMap { Double($0) }
        guard v.count == 3 else { print("not a color: \(word)"); exit(2) }
        let bytes = v.allSatisfy { $0 == $0.rounded() } && v.max()! > 1
        let c = bytes ? (g?.color(Int(v[0]), Int(v[1]), Int(v[2])) ?? hex(Int(v[0]), Int(v[1]), Int(v[2]))) : v
        let o = run([c], m, rows: g?.rows ?? srgbRows)[0], a = lch(taken(c, rows: g?.rows ?? srgbRows)), b = lch(o)
        print(String(format: "%.4f %.4f %.4f (%3d %3d %3d; L %.3f C %.3f h %.2f) → %.4f %.4f %.4f (%3d %3d %3d; L %.3f C %.3f h %.2f)",
                     c[0], c[1], c[2], srgb8(c[0]), srgb8(c[1]), srgb8(c[2]), a.L, a.C, a.h, o[0], o[1], o[2], srgb8(o[0]), srgb8(o[1]), srgb8(o[2]), b.L, b.C, b.h))
    }
    exit(0)
}

// 1. Grays never change.
let grays = stride(from: 0.0, through: 1.0, by: 0.05).map { [$0, $0, $0] } + [[2.5, 2.5, 2.5]]
var worst = 0.0
for _ in 0..<20 { worst = max(worst, maxDiff(run(grays, randomMix(extreme: true)), grays)) }
check(worst < 1e-4, "grays unchanged by any setting (worst \(worst))")

// 2. A color changed alone leaves the others' own colors as they were.
let named: [(String, [Double])] = [("red", hex(255, 0, 0)), ("orange", hex(255, 140, 0)), ("yellow", hex(250, 240, 60)), ("green", hex(40, 160, 50)),
                                   ("aqua", hex(0, 200, 200)), ("blue", hex(40, 90, 200)), ("purple", hex(128, 40, 220)), ("magenta", hex(220, 40, 200))]
for (name, c) in named { let l = lch(c); print(String(format: "     %@: hue %.0f, C/L %.2f", name, l.h, l.C / l.L)) }
for band in 0..<8 {
    var m = Mix(); m.sat[band] = 1; m.bri[band] = -1; m.hue[band] = 1
    let out = run(named.map(\.1), m)
    let moved = (0..<8).map { maxDiff([out[$0]], [named[$0].1]) }
    let far = (0..<8).filter { d in let gap = min((d - band + 8) % 8, (band - d + 8) % 8); return gap >= 2 }
    check(moved[band] > 0.02 && far.allSatisfy { moved[$0] < 2e-3 },
          "\(named[band].0) alone: itself moved \(String(format: "%.3f", moved[band])), those two or more away at most \(String(format: "%.4f", far.map { moved[$0] }.max()!))")
}

// 3. Over every hue: no folding (hue out rises with hue in), nothing outside the gamut, nothing odd.
func sweep(L: Double, rel: Double) -> [[Double]] { stride(from: 0.0, to: 360.0, by: 0.5).map { rgb(L: L, C: rel * L, h: $0) } }
var folds = 0, outside = 0.0, above = 0.0, odd = 0, tried = 0
for trial in 0..<60 {
    let m = randomMix(extreme: trial < 30)
    for L in [0.35, 0.6, 0.85] {
        for rel in [0.04, 0.1, 0.2, 0.3] {
            let colors = sweep(L: L, rel: rel)
            let out = run(colors, m)
            var last = -1e9, lastIn = -1e9
            for (i, o) in out.enumerated() where inGamut(colors[i]) {
                tried += 1
                if !o.allSatisfy(\.isFinite) { odd += 1; continue }
                outside = max(outside, -o.min()!)
                above = max(above, o.max()! - 1)
                if lch(o).C < 0.02 { continue }   // made gray: no hue to compare
                var h = lch(o).h
                let hin = Double(i) * 0.5
                if hin - lastIn > 0.75 { last = -1e9 }   // a gap in the gamut: start again
                while h < last - 180 { h += 360 }
                while h > last + 180, last > -1e8 { h -= 360 }
                if last > -1e8, h < last - 0.3, lch(o).C > 0.02 { folds += 1 }
                last = max(last, h); lastIn = hin
            }
        }
    }
}
check(folds == 0, "hue order kept over \(tried) colors and 60 settings (\(folds) folds)")
check(outside < 2e-3, "results stay in the gamut (furthest below zero: \(outside))")
check(above < 2e-3, "and under white (furthest above: \(above))")
check(odd == 0, "no NaN or infinity (\(odd))")

// 4. Saturation: all the way down is gray at the same lightness; up, more saturated but in order of how saturated it was.
var down = Mix(); down.sat = [Double](repeating: -1, count: 8)
let somecolors = named.map(\.1) + [hex(224, 172, 105), hex(135, 206, 235), hex(90, 140, 50)]
let grayed = run(somecolors, down)
check(zip(grayed, somecolors).allSatisfy { lch($0).C < 0.003 && abs(lch($0).L - lch($1).L) < 0.003 }, "saturation all the way down: gray, same lightness")
var up = Mix(); up.sat = [Double](repeating: 1, count: 8)
var orderKept = true, gained = 0.0, lightnessDrift = 0.0
for h in stride(from: 0.0, to: 360.0, by: 15) {
    let ramp = stride(from: 0.01, through: 0.4, by: 0.01).map { rgb(L: 0.65, C: $0 * 0.65, h: h) }.filter { inGamut($0) }
    let out = run(ramp, up)
    for i in 1..<out.count where lch(out[i]).C < lch(out[i - 1]).C - 1e-3 { orderKept = false }
    for (o, c) in zip(out, ramp) { if lch(o).C < lch(c).C - 1e-3 { orderKept = false }; lightnessDrift = max(lightnessDrift, abs(lch(o).L - lch(c).L)) }
    gained += lch(out[4]).C / lch(ramp[4]).C / 24
}
check(orderKept, "saturation up: never less than before, and in the order it was")
print(String(format: "     a pale color (C/L 0.05) gains %.2fx on average; lightness drifts at most %.3f", gained, lightnessDrift))

// 4b. Light colors, with no room to get more colorful at the same lightness: under white, the same hue, more saturated.
let lights: [(String, [Double], Int)] = [("a sky at full blue", [0.25, 0.45, 1.0], 5), ("a light yellow", [1.0, 1.0, 0.32], 2), ("a pale yellow", [1.0, 0.98, 0.6], 2),
                                         ("a light skin", hex(250, 215, 190), 1), ("a pink", hex(255, 170, 200), 7), ("a bright aqua", [0.3, 1.0, 0.95], 4)]
for (name, c, band) in lights {
    var m = Mix(); m.sat[band] = 1; m.sat[(band + 1) % 8] = 1; m.sat[(band + 7) % 8] = 1
    let o = run([c], m)[0], a = lch(c), b = lch(o)
    var dh = abs(b.h - a.h); if dh > 180 { dh = 360 - dh }
    check(o.max()! <= 1.002 && o.min()! >= -2e-3 && dh < 0.5 && b.C / b.L > a.C / a.L * 1.05,
          String(format: "%@ boosted: top %.3f, hue off %.2f°, saturation %.3f → %.3f, lightness %.3f → %.3f", name, o.max()!, dh, a.C / a.L, b.C / b.L, a.L, b.L))
}
// A ramp of sky blues up to full blue, boosted: still in order (no flat patch, no step).
do {
    var m = Mix(); m.sat[5] = 1
    let ramp = stride(from: 0.4, through: 1.0, by: 0.01).map { [0.25 * $0, 0.45 * $0, $0] }
    let o = run(ramp, m)
    let lum = o.map { 0.2126 * $0[0] + 0.7152 * $0[1] + 0.0722 * $0[2] }
    let steps = zip(lum, lum.dropFirst()).map { $1 - $0 }
    check(steps.allSatisfy { $0 > 0 } && o.allSatisfy { $0.max()! <= 1.002 },
          String(format: "a sky ramp boosted stays in order of lightness (steps %.4f…%.4f; top at most %.3f)", steps.min()!, steps.max()!, o.map { $0.max()! }.max()!))
}

// 5. Brightness: down halves; up never passes the ceiling, and keeps the order.
var dark = Mix(); dark.bri = [Double](repeating: -1, count: 8)
let darker = run(somecolors, dark)
check(zip(darker, somecolors).allSatisfy { o, c in zip(o, c).allSatisfy { abs($0 - $1 * 0.5) < 2e-3 } }, "brightness all the way down: half the light (colorful things)")
var bright = Mix(); bright.bri = [Double](repeating: 1, count: 8)
let ramp = stride(from: 0.02, through: 1.0, by: 0.02).map { [$0, $0 * 0.6, $0 * 0.2] }
let lifted = run(ramp, bright)
check(lifted.allSatisfy { $0.max()! <= 1.002 } && zip(lifted, lifted.dropFirst()).allSatisfy { $0.max()! <= $1.max()! + 1e-4 }
      && zip(lifted, ramp).allSatisfy { $0[0] >= $1[0] - 1e-4 }, "brightness up: lighter, in order, never past 1")
print(String(format: "     0.25 -> %.3f, 0.5 -> %.3f, 0.9 -> %.3f (red channel)", lifted[12][0], lifted[24][0], lifted[44][0]))
let hues = zip(lifted, ramp).map { abs(lch($0).h - lch($1).h) }.max()!
check(hues < 0.6, "brightness keeps the hue (off by at most \(String(format: "%.2f", hues))°)")

// 5b. Brightness up on a color that's as strong as it can be: lighter by being paler, at the same hue, under white.
do {
    let fulls: [(String, [Double], Int)] = [("a sky at full blue", hex(137, 180, 255), 5), ("a full yellow", hex(255, 255, 0), 2), ("pure blue", hex(0, 0, 255), 5),
                                            ("pure red", hex(255, 0, 0), 0), ("pure green", hex(0, 255, 0), 3)]
    for (name, c, band) in fulls {
        var m = Mix(); m.bri[band] = 1; m.bri[(band + 1) % 8] = 1; m.bri[(band + 7) % 8] = 1
        let o = run([c], m)[0], a = lch(c), b = lch(o)
        var dh = abs(b.h - a.h); if dh > 180 { dh = 360 - dh }
        // (Lighter by a hundredth, or where white is nearer than that, by a twelfth of the way to it: a full yellow
        // is 0.03 from white, and the nearer white a color is, the less of its chroma it's asked to give up.)
        check(b.L > a.L + min(0.01, (1 - a.L) / 12) && b.C / b.L < 0.97 * a.C / a.L && dh < 0.5 && o.max()! <= 1.002 && o.min()! >= -2e-3,
              String(format: "%@ made lighter: lightness %.3f → %.3f, saturation %.3f → %.3f, hue off %.2f°, top %.3f", name, a.L, b.L, a.C / a.L, b.C / b.L, dh, o.max()!))
    }
    // And with a little asked for, a little given: a quarter of the slider on a full yellow takes some of its
    // chroma, and under half of what the whole slider takes. (A limit on the blue it gains alone let by a
    // quarter that gave as much as the whole.)
    var m = Mix(); m.bri[2] = 0.25; m.bri[3] = 0.25
    var whole = Mix(); whole.bri[2] = 1; whole.bri[3] = 1
    let was = lch(hex(255, 255, 0)).C, quarter = was - lch(run([hex(255, 255, 0)], m)[0]).C, all = was - lch(run([hex(255, 255, 0)], whole)[0]).C
    check(quarter > 0.002 && quarter < 0.5 * all && all > 0.02,
          String(format: "a full yellow a quarter lighter is a little paler (chroma down %.3f, against %.3f with the whole slider)", quarter, all))
}

// 6. HDR: untouched colors pass through exactly; saturation and hue don't depend on how bright a color is.
var blueOnly = Mix(); blueOnly.sat[5] = 0.6; blueOnly.hue[5] = -0.5
let hdr = [[3.0, 0.3, 0.2], [2.0, 1.6, 0.2], [0.6, 2.4, 0.5]]
check(maxDiff(run(hdr, blueOnly), hdr) < 1e-5, "HDR colors of other hues pass through a blue change exactly")
var all = Mix(); all.sat = [0.5, -0.4, 0.8, -0.7, 0.3, 0.6, -0.2, 0.9]; all.hue = [0.5, -0.5, 1, -1, 0.3, 0.6, -0.4, 0.2]
let base = somecolors.map { $0.map { $0 * 0.25 } }
let lo = run(base, all), hi = run(base.map { $0.map { $0 * 12 } }, all)
check(zip(lo, hi).allSatisfy { a, b in zip(a, b).allSatisfy { abs($0 * 12 - $1) < 0.02 * max(abs($1), 0.05) } }, "saturation and hue are the same at 12 times the light")

// 7. See-through pixels: same color, same alpha.
let half = run(somecolors, all, alpha: 0.5), full = run(somecolors, all)
check(maxDiff(half, full) < 4e-3, "a half see-through pixel gets the same color (differs \(maxDiff(half, full)))")

// 8. Wide gamut: a Display P3 red beyond sRGB passes through other colors' changes; boosted, it stays in P3.
let p3 = gamutRows(CGColorSpace(name: CGColorSpace.displayP3)!)
print("     P3 rows:", p3.map { String(format: "%.4f %.4f %.4f", $0.x, $0.y, $0.z) })
let p3red = [1.2249, -0.0420, -0.0196]
check(maxDiff(run([p3red], blueOnly, rows: p3), [p3red]) < 1e-5, "a P3 red passes through a blue change exactly")
var redUp = Mix(); redUp.sat[0] = 1
let boosted = run([p3red, [0.9, 0.05, 0.04], [0.6, 0.2, 0.15]], redUp, rows: p3)
func inP3(_ c: [Double]) -> [Double] { p3.map { $0.x * c[0] + $0.y * c[1] + $0.z * c[2] } }
check(boosted.allSatisfy { inP3($0).min()! > -2e-3 }, "reds boosted in a P3 picture stay inside P3 (\(boosted.map { String(format: "%.3f", inP3($0).min()!) }))")
let boostedS = run([[0.9, 0.05, 0.04], [0.6, 0.2, 0.15]], redUp)
check(boostedS.allSatisfy { $0.min()! > -2e-3 }, "reds boosted in an sRGB picture stay inside sRGB (\(boostedS.map { String(format: "%.3f", $0.min()!) }))")

// The spaces a picture may be in (the kernel is handed the rows of the picture's own), with their 8-bit values.
struct Gamut {
    let name: String, rows: [CIVector], back: [[Double]], decode: [Double]
    /// A color given by the space's own 8-bit values, in the working space.
    func color(_ r: Int, _ g: Int, _ b: Int) -> [Double] {
        let v = [decode[r], decode[g], decode[b]]
        return back.map { $0[0] * v[0] + $0[1] * v[1] + $0[2] * v[2] }
    }
    /// A working-space color's components in the space, linear.
    func components(_ c: [Double]) -> [Double] { rows.map { Double($0.x) * c[0] + Double($0.y) * c[1] + Double($0.z) * c[2] } }
    func holds(_ c: [Double]) -> Bool { components(c).allSatisfy { $0 >= 0 && $0 <= 1 } }
}
func gamut(_ name: String, _ id: CFString) -> Gamut {
    let space = CGColorSpace(name: id)!, rows = gamutRows(space)
    let back = inverse(rows)
    let own = CGColorSpaceCreateExtendedLinearized(space)!
    let decode = (0...255).map { v -> Double in
        let c = CGColor(colorSpace: space, components: [CGFloat(v) / 255, CGFloat(v) / 255, CGFloat(v) / 255, 1])!
        return Double(c.converted(to: own, intent: .relativeColorimetric, options: nil)!.components![0])
    }
    return Gamut(name: name, rows: rows, back: back, decode: decode)
}
let gamuts = [gamut("sRGB", CGColorSpace.sRGB), gamut("Display P3", CGColorSpace.displayP3), gamut("Adobe RGB", CGColorSpace.adobeRGB1998),
              gamut("Rec. 2020", CGColorSpace.itur_2020), gamut("ProPhoto", CGColorSpace.rommrgb)]

// 9. No tears: two colors a hair apart come out a hair apart. (The gamut's edge, followed at one hue and lightness,
// folds back on itself at pure blue; a limit found that way jumped between one blue and the next, and a boosted
// sky tore along a line. Half a degree between samples, as in 3, steps right over it: this goes by hundredths.
// The same at the gamut's top: near yellow, colors of one hue and lightness run along its side there, and a
// chroma found by halving jumped between one pale yellow and the next; in ProPhoto it had two answers.)
func apart(_ a: [Double], _ b: [Double]) -> Double { let x = oklab(a), y = oklab(b); return sqrt(pow(x.L - y.L, 2) + pow(x.a - y.a, 2) + pow(x.b - y.b, 2)) }
/// How far apart neighbors end up: as a multiple of how far apart they started, the most among those that end far
/// enough apart to show at all (`ratio`, and `by` how far that is); and the furthest of those that started a hair
/// apart, under 0.0005 (`step`, with `from` what). Neighbors are `colors[i]` and `colors[i + 1]`, except across a `nil`.
/// Pairs with a number that was no color to begin with (ProPhoto's blue corner; what Contrast leaves) are counted
/// apart, as `far`: the kernel takes them as the nearest color there is, which is on the very edge of the colors
/// there are, where everything is at its steepest.
func tear(_ colors: [[Double]?], _ m: Mix, rows: [CIVector] = srgbRows, back: [[Double]]? = nil, hairsApart: Bool = false)
    -> (ratio: Double, by: Double, at: String, step: Double, from: String, far: Double, farBy: Double, farAt: String) {
    let out = run(colors.map { $0 ?? [0.5, 0.5, 0.5] }, m, rows: rows)
    let inv = back ?? inverse(rows)
    var worst = (ratio: 0.0, by: 0.0, at: "", step: 0.0, from: "", far: 0.0, farBy: 0.0, farAt: "")
    for i in 1..<colors.count {
        guard let a = colors[i - 1], let b = colors[i] else { continue }
        // (What shows: a pixel the settings don't reach comes back with its numbers as they came, which may be
        // none the picture can hold.)
        let before = apart(taken(a, rows: rows, back: inv), taken(b, rows: rows, back: inv))
        let after = apart(taken(out[i - 1], rows: rows, back: inv), taken(out[i], rows: rows, back: inv))
        func pair() -> String {
            String(format: "%.5f %.5f %.5f → %.4f %.4f %.4f | %.5f %.5f %.5f → %.4f %.4f %.4f", a[0], a[1], a[2], out[i - 1][0], out[i - 1][1], out[i - 1][2], b[0], b[1], b[2], out[i][0], out[i][1], out[i][2])
        }
        if before < 0.0005, after > worst.step { worst.step = after; worst.from = pair() }
        // (`hairsApart`: those are judged by `step` alone. Two colors that Contrast or Warmth left with different
        // parts below zero showed as the same color, and a multiple of nothing says nothing.)
        if hairsApart, before < 0.0005 { continue }
        // Under 0.004 nothing shows, whatever the ratio (a just-visible step in a smooth area is about 0.01).
        guard after > 0.004 else { continue }
        let ratio = after / max(before, 1e-6)
        if real(a) && real(b) {
            if ratio > worst.ratio { worst.ratio = ratio; worst.by = after; worst.at = pair() }
        } else if ratio > worst.far {
            worst.far = ratio; worst.farBy = after; worst.farAt = pair()
        }
    }
    return worst
}
/// How saturated (chroma over lightness) a hue can be at a lightness in a gamut: where a component first runs out,
/// under zero or over one, or the color stops being one.
func room(_ h: Double, _ L: Double, _ g: Gamut) -> Double {
    func inside(_ s: Double) -> Bool { let c = rgb(L: L, C: s * L, h: h); return g.holds(c) && real(c) }
    var s = 0.0
    while s < 3, inside(s + 0.004) { s += 0.004 }
    return s
}
do {
    // The settings. One control: each control of each color at its end, and each control of all the colors alike.
    // One color: its three controls at their ends. Everything: all of it at once.
    var mixes: [(String, Mix, Int)] = []
    for band in 0..<8 {
        var m = Mix(); m.sat[band] = 1; mixes.append(("\(names[band]) saturation +100", m, 0))
        m = Mix(); m.sat[band] = 0.25; mixes.append(("\(names[band]) saturation +25", m, 0))
        m = Mix(); m.bri[band] = 1; mixes.append(("\(names[band]) brightness +100", m, 0))
        m = Mix(); m.bri[band] = -1; mixes.append(("\(names[band]) brightness -100", m, 0))
        m = Mix(); m.hue[band] = 1; mixes.append(("\(names[band]) hue +100", m, 0))
        m = Mix(); m.hue[band] = -1; mixes.append(("\(names[band]) hue -100", m, 0))
    }
    for v in [0.3, 1.0] {
        var m = Mix(); m.bri = [Double](repeating: v, count: 8); mixes.append((String(format: "every brightness %+.0f", v * 100), m, 0))
        m = Mix(); m.sat = [Double](repeating: v, count: 8); mixes.append((String(format: "every saturation %+.0f", v * 100), m, 0))
    }
    for band in 0..<8 { for turn in [-1.0, 1.0] {
        var m = Mix(); m.sat[band] = 1; m.bri[band] = 1; m.hue[band] = turn
        mixes.append((String(format: "%@ saturation, brightness +100, hue %+.0f", names[band], turn * 100), m, 1))
    } }
    for i in 0..<6 { let m = randomMix(extreme: i < 3); mixes.append((text(m), m, 2)) }
    let kinds = ["one control at a time", "one color's three controls", "everything at once"]

    // How many times as far apart 8-bit neighbors may end, by kind of setting. What's measured (seeds 1 to 5):
    // sRGB 9.1, 13.6 and 17; Display P3, Adobe RGB and Rec. 2020 under that; ProPhoto 11.9, 19.7 and 18.8, at
    // cyan-blues no screen shows, where its gamut's edge is nearly along the lines of one hue.
    func limits(_ g: Gamut) -> [Double] { g.name == "ProPhoto" ? [14, 24, 24] : [11, 16, 24] }
    // And for ProPhoto's numbers that are no color (its blue corner, 2.8% of its 8-bit values: nothing a camera
    // sees, though a profile can give them for a blue light), which are taken as the nearest color there is:
    // 41 times as far apart at worst (seeds 1 to 5), with one color's three controls at their ends or everything
    // at once, and far enough to see (0.059 in OKLab at 34 times). One control at a time, 8, like the rest.
    let limitFar = 48.0
    var steepest = [Double](repeating: 0, count: 3), furthest = 0.0, over: [String] = [], farthest = 0.0, fine: [String] = []
    for g in gamuts {
        // Every hue by hundredths of a degree, from pale out to the gamut's edge, light and dark.
        let hues = stride(from: 0.0, to: 360.0, by: 0.01).map { $0 }
        var lines: [[Double]?] = []
        for L in [0.3, 0.55, 0.8] {
            let most = hues.map { room($0, L, g) }
            for part in [0.3, 0.6, 0.85, 0.97, 1.0] {
                lines += zip(hues, most).map { h, s in rgb(L: L, C: part * s * L, h: h) }
                lines.append(nil)
            }
        }
        var jump = (step: 0.0, name: "", from: "")
        for (name, m, _) in mixes { let t = tear(lines, m, rows: g.rows, back: g.back); if t.step > jump.step { jump = (t.step, name, t.from) } }
        furthest = max(furthest, jump.step)
        // (Half of what would show; in ProPhoto, where the lines run out to the edge of the colors there are,
        // a little more: 0.0040 was measured there, with everything set at once.)
        let hair = g.name == "ProPhoto" ? 0.006 : 0.004
        if jump.step >= hair { fine.append(String(format: "%@: %.5f (limit %.3f)", g.name, jump.step, hair)) }
        print(String(format: "     %@: hues a hundredth of a degree apart (about 0.00004) end at most %.5f apart (%@)%@", g.name, jump.step, String(jump.name.prefix(70)),
                     args.contains("where") ? "\n       " + jump.from : ""))

        // The 8-bit colors a picture really has, and their neighbors one step away: every strong blue, every
        // light yellow, and a sample of the rest.
        var steps: [[Double]?] = []
        for r in stride(from: 0, through: 120, by: 1) { for gr in stride(from: 0, through: 200, by: 10) { for b in [160, 255] {
            steps += [g.color(r, gr, b), g.color(r + 1, gr, b), nil, g.color(r, gr, b), g.color(r, gr + 1, b), nil]
        } } }
        for r in 228...254 { for gr in 228...254 { for b in stride(from: 0, through: 198, by: 18) {
            steps += [g.color(r, gr, b), g.color(r + 1, gr, b), nil, g.color(r, gr, b), g.color(r, gr + 1, b), nil]
        } } }
        for _ in 0..<30_000 {
            let c = (0..<3).map { _ in Int.random(in: 0...254, using: &rng) }, k = Int.random(in: 0..<3, using: &rng)
            var d = c; d[k] += 1
            steps += [g.color(c[0], c[1], c[2]), g.color(d[0], d[1], d[2]), nil]
        }
        var worst = Array(repeating: (ratio: 0.0, by: 0.0, at: "", name: ""), count: 3)
        var far = Array(repeating: (ratio: 0.0, by: 0.0, at: "", name: ""), count: 3)
        for (name, m, kind) in mixes {
            let t = tear(steps, m, rows: g.rows, back: g.back)
            if t.ratio > worst[kind].ratio { worst[kind] = (t.ratio, t.by, t.at, name) }
            if t.far > far[kind].ratio { far[kind] = (t.far, t.farBy, t.farAt, name) }
            if args.contains("each") { print(String(format: "       %5.1f  %.4f  %@  [%@]", t.ratio, t.by, String(name.prefix(60)), t.at)) }
        }
        for kind in 0..<3 {
            steepest[kind] = max(steepest[kind], worst[kind].ratio)
            if worst[kind].ratio >= limits(g)[kind] { over.append(String(format: "%@, %@: %.1f (limit %.0f)", g.name, kinds[kind], worst[kind].ratio, limits(g)[kind])) }
            print(String(format: "     %@: 8-bit neighbors, %@: at worst %.1f times as far apart (%.4f, with %@)%@", g.name, kinds[kind], worst[kind].ratio, worst[kind].by,
                         String(worst[kind].name.prefix(70)), args.contains("where") ? "\n       " + worst[kind].at : ""))
            guard far[kind].ratio > 0 else { continue }
            farthest = max(farthest, far[kind].ratio)
            if far[kind].ratio >= limitFar { over.append(String(format: "%@, numbers that were no color, %@: %.1f (limit %.0f)", g.name, kinds[kind], far[kind].ratio, limitFar)) }
            print(String(format: "     %@: the same for numbers that were no color, %@: at worst %.1f times as far apart (%.4f, with %@)%@", g.name, kinds[kind], far[kind].ratio, far[kind].by,
                         String(far[kind].name.prefix(70)), args.contains("where") ? "\n       " + far[kind].at : ""))
        }
    }
    check(fine.isEmpty, String(format: "hues a hundredth of a degree apart stay together in every space (at most %.5f apart)%@", furthest, fine.isEmpty ? "" : ": " + fine.joined(separator: "; ")))
    check(over.isEmpty, String(format: "8-bit colors one step apart stay together in every space (at worst %.1f times as far apart with one control, %.1f with one color's three, %.1f with everything; %.1f for numbers that were no color)%@",
                               steepest[0], steepest[1], steepest[2], farthest, over.isEmpty ? "" : ": " + over.joined(separator: "; ")))
}

// 10. More is more: a higher Saturation never leaves a color less saturated than a lower one did, and of two colors
// of one hue and lightness the more saturated stays so. (The room for a boost was measured over a stretch that
// grew with the slider, in twelve steps: where the gamut's edge is flat and then steep, strong blues, a longer
// stretch found the edge sooner, and +100 gave less than +64.)
do {
    var fell = 0, most = 0.0, at = "", swapped = 0, swap = 0.0, swapAt = ""
    for g in gamuts {
        let fellBefore = fell, swappedBefore = swapped
        var colors: [[Double]] = []
        for r in stride(from: 0, through: 120, by: 6) { for gr in stride(from: 0, through: 200, by: 20) { for b in [124, 129, 160, 255] { colors.append(g.color(r, gr, b)) } } }
        for _ in 0..<4000 { colors.append(g.color(Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng))) }
        colors = colors.filter { let l = lch($0); return l.L > 0.05 && l.C / l.L > 0.03 && real($0) }
        var best = [Double](repeating: 0, count: colors.count)
        for s in stride(from: 0.04, through: 1.0001, by: 0.04) {
            var m = Mix(); m.sat = [Double](repeating: s, count: 8)
            for (i, o) in run(colors, m, rows: g.rows).enumerated() {
                let l = lch(o), v = l.C / l.L
                if v < best[i] - 0.003 { fell += 1 }
                if best[i] - v > most { most = best[i] - v; at = String(format: "%@ %.4f %.4f %.4f at %+.0f", g.name, colors[i][0], colors[i][1], colors[i][2], s * 100) }
                best[i] = max(best[i], v)
            }
        }
        // Along one hue and lightness, from pale to the gamut's edge.
        for s in [0.25, 0.5, 1.0] {
            var m = Mix(); m.sat = [Double](repeating: s, count: 8)
            var ramps: [[Double]] = [], ends: [Int] = []
            for h in stride(from: 0.0, to: 360.0, by: 0.5) { for L in [0.3, 0.5, 0.7, 0.85] {
                for rel in stride(from: 0.03, through: 0.9, by: 0.004) {
                    let c = rgb(L: L, C: rel * L, h: h)
                    guard g.holds(c), real(c) else { break }
                    ramps.append(c)
                }
                ends.append(ramps.count)
            } }
            let out = run(ramps, m, rows: g.rows)
            var from = 0
            for end in ends {
                var top = 0.0
                for i in from..<end {
                    let l = lch(out[i]), v = l.C / l.L
                    if v < top - 0.003 { swapped += 1 }
                    if top - v > swap { swap = top - v; let a = lch(ramps[i]); swapAt = String(format: "%@ L %.2f hue %.1f C/L %.3f at %+.0f", g.name, a.L, a.h, a.C / a.L, s * 100) }
                    top = max(top, v)
                }
                from = end
            }
        }
        if args.contains("each") { print("       \(g.name): \(fell - fellBefore) fell, \(swapped - swappedBefore) out of order") }
    }
    // (Chroma over lightness; 0.003 of it is far under anything seen, and the measuring has that much grain.)
    check(fell == 0, "a higher Saturation is never less saturated than a lower one, in every space (the most any fell: \(String(format: "%.4f", most)) of C/L, \(at))")
    check(swapped == 0, "colors of one hue and lightness stay in order of saturation when boosted (the most any is out of order: \(String(format: "%.4f", swap)), \(swapAt))")
}

// The same of Brightness: a higher slider never leaves a color darker than a lower one did.
do {
    var most = 0.0, at = ""
    for g in gamuts {
        var colors: [[Double]] = []
        for r in stride(from: 0, through: 255, by: 15) { for gr in stride(from: 0, through: 255, by: 15) { for b in [0, 86, 180, 255] { colors.append(g.color(r, gr, b)) } } }
        for r in 240...255 { for gr in 240...255 { for b in [0, 60, 120] { colors.append(g.color(r, gr, b)) } } }
        for _ in 0..<3000 { colors.append(g.color(Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng))) }
        colors = colors.filter { let l = lch($0); return l.L > 0.05 && l.C / l.L > 0.03 && real($0) }
        var best = colors.map { lch($0).L }
        for s in stride(from: 0.04, through: 1.0001, by: 0.04) {
            var m = Mix(); m.bri = [Double](repeating: s, count: 8)
            for (i, o) in run(colors, m, rows: g.rows).enumerated() {
                let v = lch(o).L
                if best[i] - v > most { most = best[i] - v; at = String(format: "%@ %.4f %.4f %.4f at %+.0f", g.name, colors[i][0], colors[i][1], colors[i][2], s * 100) }
                best[i] = max(best[i], v)
            }
        }
    }
    check(most < 0.0005, "a higher Brightness is never darker than a lower one, in every space (the most any fell: \(String(format: "%.5f", most)) of lightness\(most > 0 ? ", " + at : ""))")
}

// The sliders together, and Brightness across colors. Each slider alone keeps what check 10 asks of one color
// (more is more). Two things it doesn't keep, which are the gamut's own and are measured and held to what was
// measured, so they can't grow unseen:
// - Of two colors of one hue and lightness, the richer can end the paler under Brightness. A color that's
//   already as strong as it can be has only paler to go when it's made lighter; one with room is made lighter
//   as it is. (Both end at the gamut's top, the richer a little higher up it.) With Saturation raised as well
//   it's large, and only printed: the one with room gets richer first.
// - With Brightness and Hue set, more Saturation can leave a little less of it: the richer color meets the
//   gamut's top sooner.
// In the two wide spaces the most is at colors no screen shows (ProPhoto: cyans at C/L 0.8, next to the numbers
// that are no color); what the colors Display P3 holds do there is measured apart.
do {
    // What's measured (seeds 1 to 5), and the limit: Brightness alone, Saturation with the others set. (ProPhoto's
    // second is not held to: it's 0.22 on most seeds and 0.40 on one, by which of its strongest cyans the random
    // sample holds. What Display P3 holds of it is held to, below.)
    let limits: [String: (alone: Double, fell: Double)] = ["sRGB": (0.018, 0.015), "Display P3": (0.023, 0.019), "Adobe RGB": (0.019, 0.015),
                                                             "Rec. 2020": (0.044, 0.028), "ProPhoto": (0.16, .infinity)]
    let p3 = gamuts.first { $0.name == "Display P3" }!
    var both = 0.0, bothAt = "", over: [String] = [], screen = (alone: 0.0, fell: 0.0)
    for g in gamuts {
        var ramps: [[Double]] = [], ends: [Int] = []
        for h in stride(from: 0.0, to: 360.0, by: 1.0) { for L in [0.3, 0.45, 0.6, 0.75, 0.88] {
            for rel in stride(from: 0.03, through: 0.9, by: 0.004) {
                let c = rgb(L: L, C: rel * L, h: h)
                guard g.holds(c), real(c) else { break }
                ramps.append(c)
            }
            ends.append(ramps.count)
        } }
        let shown = ramps.map { p3.holds($0) }
        func order(_ m: Mix) -> (by: Double, at: String, shown: Double) {
            let out = run(ramps, m, rows: g.rows)
            var worst = (by: 0.0, at: "", shown: 0.0), from = 0
            for end in ends {
                var top = 0.0
                for i in from..<end {
                    let l = lch(out[i]), v = l.C / l.L
                    if top - v > worst.by { let a = lch(ramps[i]); worst.by = top - v; worst.at = String(format: "L %.2f hue %.0f C/L %.3f", a.L, a.h, a.C / a.L) }
                    if shown[i] { worst.shown = max(worst.shown, top - v) }
                    top = max(top, v)
                }
                from = end
            }
            return worst
        }
        var here = (alone: 0.0, aloneAt: "", both: 0.0, fell: 0.0, fellAt: "", aloneShown: 0.0, fellShown: 0.0)
        for b in [0.25, 0.5, 1.0] {
            var m = Mix(); m.bri = [Double](repeating: b, count: 8)
            let o = order(m)
            if o.by > here.alone { here.alone = o.by; here.aloneAt = o.at + String(format: " at Brightness %+.0f", b * 100) }
            here.aloneShown = max(here.aloneShown, o.shown)
            m.sat = [Double](repeating: 1, count: 8)
            let p = order(m)
            here.both = max(here.both, p.by)
            if p.by > both { both = p.by; bothAt = g.name + " " + p.at + String(format: " at Brightness %+.0f, Saturation +100", b * 100) }
        }
        // Saturation step by step, with the other two set.
        var colors: [[Double]] = []
        for r in stride(from: 0, through: 255, by: 15) { for gr in stride(from: 0, through: 255, by: 15) { for b in [0, 60, 120, 190, 255] { colors.append(g.color(r, gr, b)) } } }
        for _ in 0..<3000 { colors.append(g.color(Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng), Int.random(in: 0...255, using: &rng))) }
        colors = colors.filter { let l = lch($0); return l.L > 0.05 && l.C / l.L > 0.03 && real($0) }
        let seen = colors.map { p3.holds($0) }
        for (bri, hue) in [(1.0, 0.0), (1.0, 1.0), (1.0, -1.0), (0.5, 0.5), (0.5, -0.5), (0.0, 1.0), (0.0, -1.0), (-1.0, 1.0)] {
            var best = [Double](repeating: 0, count: colors.count)
            for step in 0...20 {
                var m = Mix(); m.sat = [Double](repeating: Double(step) / 20, count: 8)
                m.bri = [Double](repeating: bri, count: 8); m.hue = [Double](repeating: hue, count: 8)
                for (i, o) in run(colors, m, rows: g.rows).enumerated() {
                    let l = lch(o), v = l.C / l.L
                    if seen[i] { here.fellShown = max(here.fellShown, best[i] - v) }
                    if best[i] - v > here.fell {
                        here.fell = best[i] - v
                        here.fellAt = String(format: "%.4f %.4f %.4f at Saturation %+.0f with Brightness %+.0f, Hue %+.0f", colors[i][0], colors[i][1], colors[i][2], Double(step) * 5, bri * 100, hue * 100)
                    }
                    best[i] = max(best[i], v)
                }
            }
        }
        let wide = g.name == "Rec. 2020" || g.name == "ProPhoto"
        print(String(format: "     %@: richer ends paler by at most %.4f of C/L under Brightness alone, %.4f with Saturation +100 as well; more Saturation less by at most %.4f with the others set%@",
                     g.name, here.alone, here.both, here.fell, wide ? String(format: " (of what Display P3 holds: %.4f and %.4f)", here.aloneShown, here.fellShown) : ""))
        if args.contains("where") { print("       \(here.aloneAt) | \(here.fellAt)") }
        let limit = limits[g.name]!
        if here.alone >= limit.alone { over.append(String(format: "%@, Brightness alone: %.4f (limit %.3f)", g.name, here.alone, limit.alone)) }
        if here.fell >= limit.fell { over.append(String(format: "%@, Saturation with the others set: %.4f (limit %.3f)", g.name, here.fell, limit.fell)) }
        if wide { screen.alone = max(screen.alone, here.aloneShown); screen.fell = max(screen.fell, here.fellShown) }
    }
    print("     Saturation and Brightness together: of two colors of one hue and lightness the richer ends the paler by up to \(String(format: "%.3f", both)) of C/L (\(bothAt))")
    check(over.isEmpty, "across colors and sliders, order is kept to within what each gamut's top costs" + (over.isEmpty ? "" : ": " + over.joined(separator: "; ")))
    check(screen.alone < 0.023 && screen.fell < 0.026, String(format: "in the two wide spaces, the colors Display P3 holds keep it about as well as in Display P3 (Brightness alone %.4f, Saturation with the others set %.4f)", screen.alone, screen.fell))
}

// 11. Around a gamut's own edge, where its colors are as strong as can be (the six edges of its cube, from red
// through yellow, green, aqua, blue and magenta back to red, and the same a little way in): the hues in order
// under the Hue sliders. Check 3 goes round at one lightness and never reaches the corners, where the edge turns
// sharply and bringing a turned color back inside (toward gray, in linear light, which itself moves a blue's hue)
// costs one neighbor more of its turn than the next. What's there is measured and held to: with Blue's hue turned
// toward purple and Purple's toward blue, which leaves a tenth of the difference between two hues there, the
// blues from 0,0,255 to 23,8,255 come out up to 1.7° out of order in sRGB (1.3° in Display P3, 0.5° in Adobe
// RGB, 1.6° in ProPhoto); under a hundredth in OKLab, spread over twenty 8-bit steps. In Rec. 2020, whose blue
// corner is a single wavelength (the edge of the colors there are, and of the gamut, at once), it's 6.0°, with
// Aqua's and Blue's hues both at +100. (An earlier lab said none in the wide two: it skipped every color with an
// LMS under a twentieth of its greatest, where the kernel treats from a fiftieth up, so it never looked there.)
do {
    var mixes: [(String, Mix)] = []
    for band in 0..<8 {
        for turn in [-1.0, 1.0] { var m = Mix(); m.hue[band] = turn; mixes.append((String(format: "%@ hue %+.0f", names[band], turn * 100), m)) }
        var m = Mix(); m.hue[band] = 1; m.hue[(band + 1) % 8] = -1; mixes.append(("\(names[band]) and \(names[(band + 1) % 8]) hues toward each other", m))
        m = Mix(); m.hue[band] = -1; m.hue[(band + 1) % 8] = 1; mixes.append(("\(names[band]) and \(names[(band + 1) % 8]) hues apart", m))
        m = Mix(); m.hue[band] = 1; m.hue[(band + 1) % 8] = 1; mixes.append(("\(names[band]) and \(names[(band + 1) % 8]) hues +100", m))
        m = Mix(); m.hue[band] = -1; m.hue[(band + 1) % 8] = -1; mixes.append(("\(names[band]) and \(names[(band + 1) % 8]) hues -100", m))
    }
    var widest = 0.0, over: [String] = []
    for g in gamuts {
        var most = 0.0, at = ""
        for inset in [0, 8, 24] {
            let lo = inset, hi = 255
            var path: [[Int]] = []
            for v in lo..<hi { path.append([hi, v, lo]) }
            for v in lo..<hi { path.append([hi + lo - v, hi, lo]) }
            for v in lo..<hi { path.append([lo, hi, v]) }
            for v in lo..<hi { path.append([lo, hi + lo - v, hi]) }
            for v in lo..<hi { path.append([v, lo, hi]) }
            for v in lo..<hi { path.append([hi, lo, hi + lo - v]) }
            let colors = path.map { g.color($0[0], $0[1], $0[2]) }
            for (name, m) in mixes {
                let out = run(colors, m, rows: g.rows)
                var top = -1e9
                for (i, o) in out.enumerated() {
                    guard real(colors[i]), lch(o).C > 0.02 else { top = -1e9; continue }
                    var h = lch(o).h
                    if top > -1e8 { while h < top - 180 { h += 360 }; while h > top + 180 { h -= 360 } }
                    if top - h > most { most = top - h; at = "\(path[i][0]),\(path[i][1]),\(path[i][2]) with \(name)" }
                    top = max(top, h)
                }
            }
        }
        widest = max(widest, most)
        print(String(format: "     %@: around the gamut's own edge, hues at most %.2f° out of order (%@)", g.name, most, at))
        let limit = g.name == "Rec. 2020" ? 7.0 : 2.0
        if most >= limit { over.append(String(format: "%@: %.2f° (limit %.0f°)", g.name, most, limit)) }
    }
    check(over.isEmpty, String(format: "around each gamut's own edge the Hue sliders keep the hues in order, to within what its corners cost (at most %.2f° out of order)%@", widest,
                               over.isEmpty ? "" : ": " + over.joined(separator: "; ")))
}

// 12. What comes before the kernel, and after it. The kernel is handed colors the picture can't hold: with a
// component below zero, often no color at all. In the app that is Warmth and Tint pushed far (the real filter
// is run here), and it was Contrast and Saturation while the colors were changed after those two (CIColorControls,
// in linear light, nothing clamped: `fed`, kept as the harsher case). The kernel judges and changes each pixel as
// the color the picture can hold (what's below zero is zero, as on the screen). (A third review found the kernel
// before did not: it left what was no color untouched, so a dark red stayed red with every Saturation at -100
// once Contrast was up, and it jumped where a color's luminance crossed zero: two values a ten-thousandth apart
// came out 89,0,89 and 40,0,40. Every check here had only ever given it colors inside the gamut.)
//
// What it hands on matters too, to what comes after it (Contrast, Saturation, Sharpness, a filter), which works
// from the numbers, below zero or not. (A fourth review found that: the kernel returned every pixel as the color
// the picture can hold once any slider was off zero, so the first touch of any color's slider changed what those
// stages got for the whole picture. No check had asked what a pixel no slider reaches comes back as.) So: a pixel
// no slider reaches comes back as it came, to the bit; one that's changed comes back as the change to the color
// the picture can hold, plus a share of what the picture couldn't hold (all of it for no change, none from a
// tenth of a slider's travel on).
do {
    func fed(_ c: [Double], contrast: Double, saturation: Double) -> [Double] {
        let y = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        return c.map { ((y + ($0 - y) * saturation) - 0.5) * contrast + 0.5 }
    }
    /// Colors as the app's Warmth and Tint (each -1…1) leave them: WhiteBalance.apply's filter.
    func warmed(_ colors: [[Double]], _ warmth: Double, _ tint: Double) -> [[Double]] {
        let w = min(colors.count, 4096), h = (colors.count + w - 1) / w
        var px = [Float](repeating: 0, count: w * h * 4)
        for (i, c) in colors.enumerated() { px[i * 4] = Float(c[0]); px[i * 4 + 1] = Float(c[1]); px[i * 4 + 2] = Float(c[2]); px[i * 4 + 3] = 1 }
        let out = pixels(image(px, w, h).applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500 + warmth * (warmth > 0 ? 4000 : 2500), y: tint * 60), "inputTargetNeutral": CIVector(x: 6500, y: 0)]))
        return (0..<colors.count).map { i in (0..<3).map { Double(out[i * 4 + $0]) } }
    }
    /// Whether a setting reaches a color (the picture's, as it can hold it): it has a hue, and one of the two
    /// colors its hue lies between is set.
    func reached(_ held: [Double], _ m: Mix) -> Bool {
        let l = lch(held)
        guard l.L > 1e-4, l.C > 1e-6 else { return false }
        var h = l.h
        if h < centers[0] { h += 360 }
        let i = centers.lastIndex { h >= $0 } ?? 0, j = (i + 1) % 8
        return [i, j].contains { m.sat[$0] != 0 || m.bri[$0] != 0 || m.hue[$0] != 0 }
    }
    // The settings: each with whether every color's slider is well past a tenth of its travel.
    var gray = Mix(); gray.sat = [Double](repeating: -1, count: 8)
    var mixes: [(name: String, mix: Mix, whole: Bool)] = [("every saturation -100", gray, true)]
    for band in 0..<8 {
        var m = Mix(); m.sat[band] = 1; mixes.append(("\(names[band]) saturation +100", m, false))
        m = Mix(); m.bri[band] = 1; mixes.append(("\(names[band]) brightness +100", m, false))
        m = Mix(); m.hue[band] = 1; mixes.append(("\(names[band]) hue +100", m, false))
        m = Mix(); m.sat[band] = -0.5; m.bri[band] = -1; m.hue[band] = -1; mixes.append(("\(names[band]) saturation -50, brightness and hue -100", m, false))
    }
    for (name, value, whole) in [("-25", -0.25, true), ("+100", 1.0, true), ("-10", -0.1, false), ("+10", 0.1, false), ("-3", -0.03, false)] {
        var m = Mix(); m.sat = [Double](repeating: value, count: 8); mixes.append(("every saturation \(name)", m, whole))
        m = Mix(); m.bri = [Double](repeating: value, count: 8); mixes.append(("every brightness \(name)", m, whole))
        m = Mix(); m.hue = [Double](repeating: value, count: 8); mixes.append(("every hue \(name)", m, whole && abs(value) >= 1))
    }
    for (band, value) in [(0, -0.1), (5, -0.1), (3, 0.15), (7, -0.2)] {
        var m = Mix(); m.sat[band] = value; m.bri[band] = -value; mixes.append(("\(names[band]) saturation \(Int(value * 100)), brightness \(Int(-value * 100))", m, false))
    }
    var colorful = 0.0, colorfulAt = "", off = 0.0, offAt = "", under = 0.0, outside = 0, count = 0
    var least = 0.0, most = 0.0, kept = 0.0, came = 0.0, cameAt = "", asCame = 0, partly = 0, warm = 0, warmOutside = 0
    // Told apart by what handed the colors over: Warmth and Tint (the app), Contrast and Saturation (harsher).
    struct Together { var steepest = 0.0, steepAt = "", steepestFar = 0.0, steepFarAt = "", hair = 0.0, hairAt = "", late = 0.0, lateAt = "" }
    var together = [Together(), Together()]
    var lateIn: [String: Double] = [:], back = 0.0, backAt = "", swept = 0, backIn: [String: Double] = [:]
    var steepIn: [String: Double] = [:]
    for g in gamuts {
        // 8-bit colors of the space and a neighbor of each, as the stages before leave them: as Contrast and
        // Saturation would,
        var harsh: [[Double]?] = []
        for (k, sat) in [(1.1, 1.0), (1.2, 1.0), (1.4, 1.0), (1.0, 2.0), (1.4, 2.0), (0.6, 1.5)] {
            for r in stride(from: 0, through: 255, by: 17) { for gr in stride(from: 0, through: 255, by: 17) { for b in stride(from: 0, through: 255, by: 17) {
                harsh += [fed(g.color(r, gr, b), contrast: k, saturation: sat), fed(g.color(min(r + 1, 255), gr, b), contrast: k, saturation: sat), nil]
            } } }
            for _ in 0..<2000 {
                let c = (0..<3).map { _ in Int.random(in: 0...254, using: &rng) }, i = Int.random(in: 0..<3, using: &rng)
                var d = c; d[i] += 1
                harsh += [fed(g.color(c[0], c[1], c[2]), contrast: k, saturation: sat), fed(g.color(d[0], d[1], d[2]), contrast: k, saturation: sat), nil]
            }
        }
        // and as Warmth and Tint leave them, which is what the app hands the kernel.
        var pairs: [[Double]] = [], app: [[Double]?] = []
        for r in stride(from: 0, through: 255, by: 17) { for gr in stride(from: 0, through: 255, by: 17) { for b in stride(from: 0, through: 255, by: 17) {
            pairs += [g.color(r, gr, b), g.color(min(r + 1, 255), gr, b)]
        } } }
        for _ in 0..<2000 {
            let c = (0..<3).map { _ in Int.random(in: 0...254, using: &rng) }, i = Int.random(in: 0..<3, using: &rng)
            var d = c; d[i] += 1
            pairs += [g.color(c[0], c[1], c[2]), g.color(d[0], d[1], d[2])]
        }
        for (warmth, tint) in [(1.0, 0.0), (-1.0, 0.0), (1.0, 1.0), (1.0, -1.0), (-1.0, 1.0), (-1.0, -1.0), (0.5, -0.5)] {
            let out = warmed(pairs, warmth, tint)
            warm += out.count
            warmOutside += out.filter { c in g.components(c).contains { $0 < 0 } }.count
            for i in stride(from: 0, to: out.count, by: 2) { app += [out[i], out[i + 1], nil] }
        }
        // More of a slider is never less of what it does, through the part of its travel where a share is kept:
        // of the colors Warmth and Tint left outside the gamut, what shows, slider step by slider step.
        do {
            let colors = app.compactMap { $0 }.filter { c in g.components(c).contains { $0 < -0.002 } }.enumerated().filter { $0.offset % 7 == 0 }.map(\.element)
            swept += colors.count
            let steps = stride(from: 0.0, through: 0.32, by: 0.02).map { $0 }
            for (what, sign) in [("saturation", -1.0), ("saturation", 1.0), ("brightness", -1.0), ("brightness", 1.0)] {
                var last: [Double] = []
                for v in steps {
                    var m = Mix()
                    if what == "saturation" { m.sat = [Double](repeating: sign * v, count: 8) } else { m.bri = [Double](repeating: sign * v, count: 8) }
                    let shown = run(colors, m, rows: g.rows).map { lch(taken($0, rows: g.rows, back: g.back)) }
                    // Saturation: how saturated (chroma over lightness, which a deeper color keeps). Brightness: how light.
                    let now = shown.map { what == "saturation" ? $0.C / max($0.L, 1e-6) : $0.L }
                    if !last.isEmpty {
                        for i in 0..<now.count where shown[i].L > 0.05 {
                            let wrong = sign * (last[i] - now[i])
                            backIn[g.name] = max(backIn[g.name] ?? 0, wrong)
                            if wrong > back { back = wrong; backAt = String(format: "%@ %.4f %.4f %.4f, every %@ %+.0f", g.name, colors[i][0], colors[i][1], colors[i][2], what, sign * v * 100) }
                        }
                    }
                    last = now
                }
            }
        }
        for (family, given) in [app, harsh].enumerated() {
            let colors = given.compactMap { $0 }
            outside += colors.filter { c in g.components(c).contains { $0 < 0 } }.count; count += colors.count
            let held = colors.map { taken($0, rows: g.rows, back: g.back) }
            for (name, m, whole) in mixes {
                let out = run(colors, m, rows: g.rows), same = run(held, m, rows: g.rows)
                for (i, o) in out.enumerated() {
                    let scale = max(1, held[i].max()!)
                    func place() -> String { String(format: "%@ %.4f %.4f %.4f with %@", g.name, colors[i][0], colors[i][1], colors[i][2], name) }
                    // A pixel no slider reaches: as it came.
                    if !reached(held[i], m) {
                        asCame += 1
                        let d = (0..<3).map { abs(o[$0] - Double(Float(colors[i][$0]))) }.max()!
                        if d > came { came = d; cameAt = place() }
                        continue
                    }
                    // One that's reached: the change to the color the picture can hold, plus a share (none to
                    // all) of what the picture couldn't hold.
                    let r = (0..<3).map { colors[i][$0] - held[i][$0] }, d = (0..<3).map { o[$0] - same[i][$0] }
                    let rr = r.map { $0 * $0 }.reduce(0, +)
                    let share = rr > 1e-8 ? zip(d, r).map(*).reduce(0, +) / rr : 0
                    let miss = (0..<3).map { abs(d[$0] - share * r[$0]) }.max()! / scale
                    if miss > off { off = miss; offAt = place() }
                    if rr > 1e-5 {
                        least = min(least, share); most = max(most, share)
                        if share > 0.05 && share < 0.95 { partly += 1 }
                        // With every color's slider well past a tenth of the way: none of it. Nothing below zero.
                        if whole {
                            kept = max(kept, abs(share))
                            under = max(under, -g.components(o).min()!)
                        }
                    }
                    // How far what shows is from the change alone, where a share is kept.
                    let seen = apart(taken(o, rows: g.rows, back: g.back), taken(same[i], rows: g.rows, back: g.back))
                    if seen > together[family].late { together[family].late = seen; together[family].lateAt = place() }
                    if family == 0 { lateIn[g.name] = max(lateIn[g.name] ?? 0, seen) }
                }
                if name == "every saturation -100" {
                    for (i, o) in out.enumerated() {
                        let l = lch(o)
                        if l.L > 0.02, l.C > colorful { colorful = l.C; colorfulAt = String(format: "%@ %.4f %.4f %.4f", g.name, colors[i][0], colors[i][1], colors[i][2]) }
                    }
                }
                let t = tear(given, m, rows: g.rows, back: g.back, hairsApart: true), detail = args.contains("where")
                if t.ratio > together[family].steepest { together[family].steepest = t.ratio; together[family].steepAt = "\(g.name), \(name)" + (detail ? " [\(t.at)]" : "") }
                if family == 0 { steepIn[g.name] = max(steepIn[g.name] ?? 0, t.ratio) }
                if t.far > together[family].steepestFar {
                    together[family].steepestFar = t.far
                    together[family].steepFarAt = String(format: "%.4f, %@, %@", t.farBy, g.name, name) + (detail ? " [\(t.farAt)]" : "")
                }
                if t.step > together[family].hair { together[family].hair = t.step; together[family].hairAt = "\(g.name), \(name)" + (detail ? " [\(t.from)]" : "") }
            }
        }
    }
    print(String(format: "     colors as Warmth and Tint leave them: %.1f%% have a component below zero; with those as Contrast and Saturation would: %.0f%%",
                 100 * Double(warmOutside) / Double(warm), 100 * Double(outside) / Double(count)))
    check(colorful < 0.004, String(format: "with every Saturation at -100 they're all gray (the most chroma left: %.4f%@)", colorful, colorful > 0 ? ", " + colorfulAt : ""))
    check(came < 1e-9 && asCame > 100_000, String(format: "a pixel no slider reaches comes back as it came, to the bit (%d of them; at most %.6f off%@)", asCame, came, came > 0 ? ", " + cameAt : ""))
    check(off < 0.0005 && least > -0.005 && most < 1.005 && partly > 1000,
          String(format: "one that's reached comes back as the change to the color the picture can hold, plus a share of what it couldn't hold (%.3f to %.3f of it, %d in between; at most %.5f off that%@)", least, most, partly, off, off > 0.0001 ? ", " + offAt : ""))
    check(kept < 0.002 && under < 0.0005, String(format: "with every color's slider well past a tenth of the way, none of it: the change alone, nothing below zero (share at most %.4f, below zero at most %.5f)", kept, under))
    print("     what shows, from the change alone, as Warmth and Tint leave them: " + gamuts.map { String(format: "%@ %.4f", $0.name, lateIn[$0.name] ?? 0) }.joined(separator: ", "))
    check(gamuts.allSatisfy { (lateIn[$0.name] ?? 1) < ($0.name == "ProPhoto" ? 0.08 : 0.05) }, "   which is under 0.05 (ProPhoto: 0.08)")
    print("     the wrong way, step by step: " + gamuts.map { String(format: "%@ %.4f", $0.name, backIn[$0.name] ?? 0) }.joined(separator: ", "))
    let backElsewhere = gamuts.filter { $0.name != "ProPhoto" }.map { backIn[$0.name] ?? 0 }.max() ?? 0
    // (ProPhoto's numbers that are no color, as everywhere here: its figure is measured, not a promise.)
    check(backElsewhere < 0.004 && back < 0.08 && swept > 5000, String(format: "through the part of a slider's travel where a share is kept, more of it is never less of what it does (%d colors Warmth and Tint left outside; at most %.4f the wrong way: %@)", swept, back, backAt))
    print("     8-bit neighbors as Warmth and Tint leave them, at worst this many times as far apart: " + gamuts.map { String(format: "%@ %.1f", $0.name, steepIn[$0.name] ?? 0) }.joined(separator: ", "))
    for (family, t) in together.enumerated() {
        let whose = family == 0 ? "as Warmth and Tint leave them" : "as Contrast and Saturation would"
        let limits = family == 0 ? (ratio: 18.0, far: 48.0, hair: 0.01, late: 0.08) : (ratio: 24.0, far: 48.0, hair: 0.03, late: 0.16)
        check(t.steepest < limits.ratio && t.steepestFar < limits.far,
              String(format: "%@, 8-bit neighbors stay together (at worst %.1f times as far apart, %@; of those that were no color %.1f: %@)", whose, t.steepest, t.steepAt, t.steepestFar, t.steepFarAt))
        check(t.hair < limits.hair, String(format: "   two that showed as the same color, with different parts below zero, end at most %.4f apart (%@)", t.hair, t.hairAt))
        check(t.late < limits.late, String(format: "   and where a share is kept, what shows is at most %.4f from the change alone (%@)", t.late, t.lateAt))
    }
    // The same for pictures brighter than white, as the app runs them: an HDR photo (Display P3, a ceiling of 5),
    // and a picture kept in an extended range (sRGB's primaries, floor Rec. 2020's), with colors up to three
    // times white going in.
    let p3 = gamuts.first { $0.name == "Display P3" }!, wide = gamuts.first { $0.name == "Rec. 2020" }!, own = gamuts[0]
    var brightColorful = 0.0, brightOff = 0.0, finite = true, dimmed = 0.0, brightCame = 0.0
    for (g, floor, ceiling) in [(p3, p3, 5.0), (own, wide, 4.0)] {
        var colors: [[Double]] = []
        for (k, sat) in [(1.2, 1.0), (1.4, 1.0), (1.0, 2.0), (1.4, 2.0)] { for lift in [1.0, 1.7, 3.0] {
            for r in stride(from: 0, through: 255, by: 51) { for gr in stride(from: 0, through: 255, by: 51) { for b in stride(from: 0, through: 255, by: 51) {
                colors.append(fed(g.color(r, gr, b).map { $0 * lift }, contrast: k, saturation: sat))
            } } }
        } }
        for (warmth, tint) in [(1.0, 1.0), (-1.0, -1.0)] { for lift in [1.0, 3.0] {
            var plain: [[Double]] = []
            for r in stride(from: 0, through: 255, by: 51) { for gr in stride(from: 0, through: 255, by: 51) { for b in stride(from: 0, through: 255, by: 51) {
                plain.append(g.color(r, gr, b).map { $0 * lift })
            } } }
            colors += warmed(plain, warmth, tint)
        } }
        let held = colors.map { taken($0, rows: floor.rows, back: floor.back) }
        for (name, m, _) in mixes {
            let out = run(colors, m, rows: g.rows, floor: floor.rows, ceiling: ceiling), same = run(held, m, rows: g.rows, floor: floor.rows, ceiling: ceiling)
            for (i, o) in out.enumerated() {
                if !o.allSatisfy(\.isFinite) { finite = false }
                if !reached(held[i], m) {
                    brightCame = max(brightCame, (0..<3).map { abs(o[$0] - Double(Float(colors[i][$0]))) }.max()!)
                    continue
                }
                let r = (0..<3).map { colors[i][$0] - held[i][$0] }, d = (0..<3).map { o[$0] - same[i][$0] }
                let rr = r.map { $0 * $0 }.reduce(0, +)
                let share = rr > 1e-8 ? zip(d, r).map(*).reduce(0, +) / rr : 0
                brightOff = max(brightOff, (0..<3).map { abs(d[$0] - share * r[$0]) }.max()! / max(1, held[i].max()!))
                if rr > 1e-5, share < -0.002 || share > 1.002 { finite = false }
                guard name == "every saturation -100" else { continue }
                let l = lch(o), was = lch(held[i])
                if l.L > 0.02 { brightColorful = max(brightColorful, l.C) }
                dimmed = max(dimmed, abs(l.L - was.L))
            }
        }
    }
    check(finite && brightColorful < 0.004 && brightOff < 0.0005 && dimmed < 0.002 && brightCame < 1e-9,
          String(format: "the same in an HDR photo and in an extended-range picture, with colors up to three times white: all gray (%.4f), as light as they were (%.4f), the change to the color the picture can hold plus a share of the rest (%.5f off), untouched as it came (%.6f)", brightColorful, dimmed, brightOff, brightCame))
    // The two the review gave: a ten-thousandth apart across zero luminance, and a dark red that stayed red.
    let pair = run([[0.1, -0.0398, 0.1], [0.1, -0.0399, 0.1], [0.5934, -0.0843, -0.0751]], gray)
    check(apart(pair[0], pair[1]) < 0.001 && lch(pair[2]).C < 0.004,
          String(format: "no jump where luminance crosses zero, and a red Contrast left out of range goes gray (%.4f apart, chroma %.4f)", apart(pair[0], pair[1]), lch(pair[2]).C))
}

// Charts: hue across, saturation down, before over after, at one lightness.
func chart(_ name: String, _ m: Mix, L: Double = 0.7) {
    let w = 720, rows = 60, h = rows * 2 + 4
    var px = [Float](repeating: 0, count: w * rows * 4)
    for y in 0..<rows { for x in 0..<w {
        var c = rgb(L: L, C: Double(y) / Double(rows) * 0.32 * L, h: Double(x) / 2)
        if !inGamut(c) { c = [0.2, 0.2, 0.2] }
        for k in 0..<3 { px[(y * w + x) * 4 + k] = Float(c[k]) }; px[(y * w + x) * 4 + 3] = 1
    } }
    let out = pixels(apply(image(px, w, rows), m))
    var bytes = [UInt8](repeating: 255, count: w * h * 4)
    for y in 0..<rows { for x in 0..<w { for k in 0..<3 {
        bytes[(y * w + x) * 4 + k] = srgb8(Double(px[(y * w + x) * 4 + k]))
        bytes[((y + rows + 4) * w + x) * 4 + k] = srgb8(Double(out[(y * w + x) * 4 + k]))
    } } }
    let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(bytes) as CFData)!,
                     decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil); CGImageDestinationFinalize(dest)
}
if mode == "charts" {
    let folder = args.count > 3 ? args[3] : "."
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    FileManager.default.changeCurrentDirectoryPath(folder)
    var m = Mix(); m.sat[5] = 1; chart("chart-blue-sat-up.png", m)
    m = Mix(); m.sat[1] = -1; chart("chart-orange-sat-down.png", m)
    m = Mix(); m.bri[5] = -1; chart("chart-blue-darker.png", m)
    m = Mix(); m.bri[2] = 1; chart("chart-yellow-lighter.png", m, L: 0.6)
    m = Mix(); m.hue[3] = 1; m.hue[4] = -1; chart("chart-green-up-aqua-down-hue.png", m)
    m = Mix(); m.sat = [Double](repeating: 1, count: 8); chart("chart-all-sat-up.png", m)
}

if mode == "folds" {
    // Which part folds hues: hue alone, saturation alone, brightness alone.
    func folds(_ make: () -> Mix, _ label: String) {
        var n = 0, total = 0, example = ""
        for _ in 0..<30 {
            let m = make()
            for L in [0.35, 0.6, 0.85] { for rel in [0.04, 0.1, 0.2, 0.3] {
                let colors = sweep(L: L, rel: rel)
                let out = run(colors, m)
                var last = -1e9, lastIn = -1e9
                for (i, o) in out.enumerated() where inGamut(colors[i]) {
                    total += 1
                    if lch(o).C < 0.02 { continue }
                    var h = lch(o).h
                    let hin = Double(i) * 0.5
                    if hin - lastIn > 0.75 { last = -1e9 }
                    while h < last - 180 { h += 360 }
                    while h > last + 180, last > -1e8 { h -= 360 }
                    if last > -1e8, h < last - 0.3, lch(o).C > 0.02 {
                        n += 1
                        if example.isEmpty { example = String(format: "L %.2f rel %.2f hue in %.1f: out %.1f after %.1f (C %.3f)", L, rel, hin, h, last, lch(o).C) }
                    }
                    last = max(last, h); lastIn = hin
                }
            } }
        }
        print(String(format: "%@: %d folds of %d  %@", label, n, total, example))
    }
    folds({ var m = Mix(); m.hue = (0..<8).map { _ in [-1.0, 1.0].randomElement(using: &rng)! }; return m }, "hue only, extremes")
    folds({ var m = Mix(); m.sat = (0..<8).map { _ in [-1.0, 1.0].randomElement(using: &rng)! }; return m }, "saturation only, extremes")
    folds({ var m = Mix(); m.sat = (0..<8).map { _ in Double.random(in: 0...1, using: &rng) }; return m }, "saturation up only")
    folds({ var m = Mix(); m.sat = (0..<8).map { _ in Double.random(in: -0.9...0, using: &rng) }; return m }, "saturation down only")
    folds({ var m = Mix(); m.bri = (0..<8).map { _ in [-1.0, 1.0].randomElement(using: &rng)! }; return m }, "brightness only, extremes")
    // Saturation up along chroma, per hue: where it goes wrong.
    for h in stride(from: 0.0, to: 360.0, by: 30) {
        let ramp = stride(from: 0.02, through: 0.4, by: 0.02).map { rgb(L: 0.65, C: $0 * 0.65, h: h) }.filter { inGamut($0) }
        let out = run(ramp, up)
        print(String(format: "h %3.0f:", h), zip(ramp, out).map { String(format: "%.3f>%.3f(L%+.3f,h%+.1f)", lch($0).C, lch($1).C, lch($1).L - lch($0).L, lch($1).h - lch($0).h) }.joined(separator: " "))
    }
}
print(failures == 0 ? "ALL OK" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
