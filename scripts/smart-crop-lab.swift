// Smart Crop (ImageViewer/Intelligence/SmartCrop.swift) on its own: what Vision sees in each picture given, the
// crop that comes of it, and a picture of both to look at. Build and run from the repository:
//
//   swiftc -O -parse-as-library scripts/smart-crop-lab.swift ImageViewer/Intelligence/SmartCrop.swift -o /tmp/smart-crop-lab
//
//   /tmp/smart-crop-lab <out folder> <picture>… [aspect=<width>:<height>] [ref=<x0>,<y0>,<x1>,<y1>]
//
// For each picture it prints what was seen (attention, subjects) and the answer, and writes
// "<out folder>/<name>.jpg": the picture with attention's boxes in red, the subjects' in yellow and the crop in
// white (the rest dimmed), and beside it the picture cropped. `ref` is a crop made by hand (normalized, origin
// at the top left), drawn in green and compared: the part the two share, of what they cover between them.
//
// What it's for. In December 2026 Smart Crop answered "already well framed" for 24 of 26 photos tried, a small
// bird low in a pen among them, which its owner had cropped by hand to x 0.071–0.881, y 0.074–0.929. Rules for
// what a crop should keep are easy to make for one picture and wrong for the next: this runs a rule over a
// folder, to be looked at, before it goes into the app. (The app's self-test holds the rule to made cases with
// known answers; `-extendTest -smartcrop <picture>` prints what the app itself answers for a file.)

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main
struct Lab {
    static func main() async {
        let args = CommandLine.arguments
        func value(_ key: String) -> String? { args.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } }
        let paths = args.dropFirst(2).filter { !$0.contains("=") }
        guard args.count > 2, !paths.isEmpty else { print("usage: smart-crop-lab <out folder> <picture>… [aspect=w:h] [ref=x0,y0,x1,y1]"); return }
        let out = URL(fileURLWithPath: args[1])
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let aspect: CGFloat? = value("aspect").flatMap { s in
            let p = s.split(separator: ":").compactMap { Double($0) }
            return p.count == 2 && p[1] > 0 ? CGFloat(p[0] / p[1]) : nil
        }
        let ref: CGRect? = value("ref").flatMap { s in
            let p = s.split(separator: ",").compactMap { Double($0) }
            return p.count == 4 ? CGRect(x: p[0], y: p[1], width: p[2] - p[0], height: p[3] - p[1]) : nil
        }
        func text(_ r: CGRect) -> String { String(format: "x %.3f–%.3f, y %.3f–%.3f (%.0f%% of the picture)", r.minX, r.maxX, r.minY, r.maxY, r.width * r.height * 100) }
        var crops = 0, framed = 0, nothing = 0
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: 1024] as CFDictionary) else { print("couldn't open", path); continue }
            let seen = await SmartCrop.see(image)
            let size = CGSize(width: image.width, height: image.height)
            let answer = SmartCrop.answer(seen, size: size, aspect: aspect)
            print("\(url.deletingPathExtension().lastPathComponent)  (\(image.width)×\(image.height))")
            for r in seen.attention { print("   attention", text(r)) }
            for r in seen.subjects { print("   subject  ", text(r)) }
            var crop: CGRect?
            switch answer {
            case .crop(let r): crop = r; crops += 1; print("   crop     ", text(r), String(format: "shape %.2f, was %.2f", r.width * size.width / (r.height * size.height), size.width / size.height))
            case .wellFramed: framed += 1; print("   well framed")
            case .nothingToFrame: nothing += 1; print("   nothing to frame")
            }
            if let ref, let crop {
                let both = ref.intersection(crop), shared = both.isNull ? 0 : both.width * both.height
                print(String(format: "   by hand   %@: the two share %.0f%% of what they cover", text(ref), shared / (ref.width * ref.height + crop.width * crop.height - shared) * 100))
            }
            // The picture with the boxes on it, and cropped beside it.
            let w = image.width, h = image.height
            guard let ctx = CGContext(data: nil, width: w * 2 + 8, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
            ctx.setFillColor(CGColor(gray: 0.15, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w * 2 + 8, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            // (Core Graphics has its origin at the bottom left.)
            func rect(_ r: CGRect) -> CGRect { CGRect(x: r.minX * CGFloat(w), y: (1 - r.maxY) * CGFloat(h), width: r.width * CGFloat(w), height: r.height * CGFloat(h)) }
            if let crop {
                ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
                ctx.addRect(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.addRect(rect(crop))
                ctx.fillPath(using: .evenOdd)
            }
            func stroke(_ r: CGRect, _ c: CGColor, _ width: CGFloat) { ctx.setStrokeColor(c); ctx.setLineWidth(width); ctx.stroke(rect(r)) }
            for r in seen.attention { stroke(r, CGColor(red: 1, green: 0.2, blue: 0.1, alpha: 1), 2) }
            for r in seen.subjects { stroke(r, CGColor(red: 1, green: 0.9, blue: 0, alpha: 1), 2) }
            if let ref { stroke(ref, CGColor(red: 0.1, green: 1, blue: 0.2, alpha: 1), 3) }
            if let crop {
                stroke(crop, CGColor(gray: 1, alpha: 1), 3)
                let c = CGRect(x: crop.minX * CGFloat(w), y: crop.minY * CGFloat(h), width: crop.width * CGFloat(w), height: crop.height * CGFloat(h)).integral
                if let part = image.cropping(to: c) {
                    let s = min(CGFloat(w) / c.width, CGFloat(h) / c.height)
                    ctx.draw(part, in: CGRect(x: CGFloat(w + 8) + (CGFloat(w) - c.width * s) / 2, y: (CGFloat(h) - c.height * s) / 2, width: c.width * s, height: c.height * s))
                }
            }
            if let made = ctx.makeImage(),
               let dest = CGImageDestinationCreateWithURL(out.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, made, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
        }
        print("\(paths.count) pictures: \(crops) get a crop, \(framed) are well framed, \(nothing) have nothing to frame")
    }
}
