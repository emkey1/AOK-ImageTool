import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum MetadataPolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case keepAll, removeLocation, removeAll

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keepAll: "Keep All Metadata"
        case .removeLocation: "Remove Location"
        case .removeAll: "Remove All Metadata"
        }
    }
}

nonisolated enum ImageWriteError: LocalizedError {
    case cannotCreateDestination(String)
    case finalizeFailed

    var errorDescription: String? {
        switch self {
        case .cannotCreateDestination(let type): "Can't write \(type) files."
        case .finalizeFailed: "The image couldn't be written."
        }
    }
}

nonisolated enum ImageWriter {
    /// Writes `image` with the metadata of the file it came from: `sourceProperties`, and the XMP of `source`
    /// (keywords, labels, panorama tags…), as `metadata` allows.
    /// `extraProperties` are written as they are, whatever `metadata` says (a Live Photo's pairing). With
    /// `unpair`, nothing of `source`'s says it's a Live Photo's still (it's carried in its metadata, out of sight).
    static func write(_ image: CGImage, to url: URL, format: ExportFormat, quality: Double,
                      sourceProperties: [String: Any], metadata: MetadataPolicy, source: URL? = nil,
                      extraProperties: [CFString: Any] = [:], unpair: Bool = false) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.utType.identifier as CFString, 1, nil) else {
            throw ImageWriteError.cannotCreateDestination(format.displayName)
        }
        var props: [CFString: Any] = metadata == .removeAll ? [:] : sanitized(sourceProperties, removeLocation: metadata == .removeLocation)
        props.merge(extraProperties) { _, new in new }
        props[kCGImagePropertyOrientation] = 1
        if format.supportsQuality {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        let (output, gainMap) = prepared(image, for: format)
        if gainMap {
            // An SDR picture with an ISO gain map, as cameras write HDR photos: it looks right everywhere.
            props[kCGImageDestinationEncodeRequest] = kCGImageDestinationEncodeToISOGainmap
        }
        if metadata != .removeAll, let source, let xmp = carriedXMP(from: source, removeLocation: metadata == .removeLocation, rebuilt: unpair) {
            CGImageDestinationAddImageAndMetadata(dest, output, xmp, props as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, output, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw ImageWriteError.finalizeFailed }
    }

    /// The image as `format` should store it: HDR as a gain map (HEIC, JPEG) or tone mapped to SDR (the
    /// rest); whole numbers rather than half floats; an alpha channel only for real transparency; and
    /// flattened onto white for formats without alpha. `gainMap`: write it with an ISO gain map.
    ///
    /// An HDR picture with nothing in it brighter than white (an HDR photo in black and white, as a pencil sketch, or
    /// one without highlights) is written as an ordinary picture. As a gain map its white came out a light gray
    /// (0.73) wherever the gain map isn't applied, in apps and on screens that show standard range only: ImageIO's
    /// encoder leaves room in the picture underneath for highlights there aren't any of. Tone mapping it for the
    /// other formats would dim it the same way.
    static func prepared(_ image: CGImage, for format: ExportFormat) -> (image: CGImage, gainMap: Bool) {
        var output = image
        var gainMap = false
        if ImageDecoder.isHDR(image) {
            if !reachesPastWhite(image) {
                output = standardRange(image) ?? image
            } else if format == .heic || format == .jpeg {
                gainMap = true
                // (Its encoder takes floating point only: not an 8-bit picture in an HDR space, say.)
                if !output.bitmapInfo.contains(.floatComponents) { output = halfFloats(output) ?? output }
            } else {
                output = toneMappedToSDR(image) ?? image
            }
        }
        return (fitted(output, for: format, gainMap: gainMap), gainMap)
    }

    /// Whole numbers rather than half floats (unless it's for a gain map), an alpha channel only for real
    /// transparency, and flattened onto white for formats without alpha.
    private static func fitted(_ image: CGImage, for format: ExportFormat, gainMap: Bool) -> CGImage {
        var output = image
        let transparent = hasAlpha(output) && ImageDecoder.containsTransparency(output)
        if transparent {
            if !format.supportsAlpha { output = flattened(output) ?? output }
            else if !gainMap, output.bitmapInfo.contains(.floatComponents) { output = wholeNumbers(output, alpha: true) ?? output }
        } else if !gainMap {
            output = wholeNumbers(output, alpha: false) ?? output
        }
        return output
    }

    /// Writes `image` as it is, for the app's own files (Remove Objects' patches, Extend's fills): its pixels in
    /// its own color space, so an HDR photo's come back as they were, not tone mapped to SDR (or failing as a
    /// gain map, which can't be made from 8 bits). No metadata.
    static func writeAsIs(_ image: CGImage, to url: URL, format: ExportFormat, quality: Double) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.utType.identifier as CFString, 1, nil) else {
            throw ImageWriteError.cannotCreateDestination(format.displayName)
        }
        let props: [CFString: Any] = format.supportsQuality ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
        CGImageDestinationAddImage(dest, fitted(image, for: format, gainMap: false), props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageWriteError.finalizeFailed }
    }

    /// The same picture as half floats, in its own color space.
    static func halfFloats(_ image: CGImage) -> CGImage? {
        guard let space = image.colorSpace else { return nil }
        return ImageDecoder.ciContext.createCGImage(CIImage(cgImage: image), from: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                    format: .RGBAh, colorSpace: space)
    }

    /// Whether anything in the picture is brighter than white. Measured in extended linear Rec. 2020, so that a
    /// color counts by its brightness and not by being outside sRGB: Display P3's red is over 1 in sRGB. (Converted
    /// before the maximum is taken: `CIAreaMaximum` takes each channel's in Core Image's working space, sRGB.)
    static func reachesPastWhite(_ image: CGImage) -> Bool {
        guard let ci = CIImage(cgImage: image).matchedFromWorkingSpace(to: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!) else { return true }
        let top = ci.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
        var px = [Float](repeating: 0, count: 4)
        ImageDecoder.ciContext.render(top, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                      format: .RGBAf, colorSpace: nil)
        return max(px[0], px[1], px[2]) > 1.01
    }

    /// An HDR picture that has nothing brighter than white, as an ordinary one (Display P3, 16 bits), not tone
    /// mapped: its white stays white. (Colors outside Display P3 are clipped to it.) Core Image tone maps a picture in
    /// an HDR space (PQ) that it draws into a standard-range one, whatever headroom it's told the picture has (white
    /// came out 0.90), so it goes by way of extended linear Display P3, and from there as a picture with no headroom.
    static func standardRange(_ image: CGImage) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let linear = ImageDecoder.ciContext.createCGImage(CIImage(cgImage: image), from: rect, format: .RGBAh,
                                                                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!) else { return nil }
        return ImageDecoder.ciContext.createCGImage(CIImage(cgImage: linear, options: [.contentHeadroom: 1.0]), from: rect, format: .RGBA16,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
    }

    /// HDR brought down to SDR (Display P3, 16 bits) for formats that can't hold it.
    static func toneMappedToSDR(_ image: CGImage) -> CGImage? {
        var ci = CIImage(cgImage: image)
        if let tone = CIFilter(name: "CIToneMapHeadroom") {
            tone.setValue(ci, forKey: kCIInputImageKey)
            tone.setValue(1.0, forKey: "inputTargetHeadroom")
            if let out = tone.outputImage { ci = out }
        }
        return ImageDecoder.ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                    format: .RGBA16, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
    }

    /// 8 or 16 bits per channel as whole numbers (ImageIO writes half floats to TIFF as floating point,
    /// which many apps can't open), in a standard-range color space, with or without alpha.
    static func wholeNumbers(_ image: CGImage, alpha: Bool) -> CGImage? {
        let deep = image.bitsPerComponent > 8
        var space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        space = CGColorSpaceCreateCopyWithStandardRange(space)
        let info = (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
            | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: deep ? 16 : 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: info) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    /// The XMP of `source` that still holds for the new image: not its orientation or size (the pixels are
    /// upright and may be cropped), and with `removeLocation`, no place. `rebuilt`: made of its tags alone, without
    /// what a copy carries out of sight (Apple's maker note, with a Live Photo's identifier).
    static func carriedXMP(from source: URL, removeLocation: Bool, rebuilt: Bool = false) -> CGImageMetadata? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let original = CGImageSourceCopyMetadataAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil),
              let xmp = rebuilt ? CGImageMetadataCreateMutable() : CGImageMetadataCreateMutableCopy(original) else { return nil }
        if rebuilt {
            CGImageMetadataEnumerateTagsUsingBlock(original, nil, nil) { path, tag in
                CGImageMetadataSetTagWithPath(xmp, nil, path, tag)
                return true
            }
        }
        let location = ["exif:gps", "photoshop:city", "photoshop:state", "photoshop:country", "iptc4xmpcore:location",
                        "iptc4xmpcore:countrycode", "iptc4xmpext:locationshown", "iptc4xmpext:locationcreated"]
        var paths: [String] = []
        CGImageMetadataEnumerateTagsUsingBlock(original, nil, nil) { path, _ in
            paths.append(path as String)
            return true
        }
        for path in paths {
            let p = path.lowercased()
            let stale = p.hasPrefix("tiff:orientation") || p.hasPrefix("exif:pixelxdimension") || p.hasPrefix("exif:pixelydimension")
                || p.hasPrefix("exif:subjectarea")
            if stale || (removeLocation && location.contains(where: p.hasPrefix)) {
                CGImageMetadataRemoveTagWithPath(xmp, nil, path as CFString)
            }
        }
        return xmp
    }

    /// Overwrites `original` atomically. When `trashOriginal` is set the previous version goes to the
    /// Trash (so it can be recovered) instead of being destroyed.
    static func replace(original: URL, with image: CGImage, format: ExportFormat, quality: Double,
                        sourceProperties: [String: Any], trashOriginal: Bool, extraProperties: [CFString: Any] = [:],
                        unpair: Bool = false) throws {
        let temp = original.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)")
            .appendingPathExtension(original.pathExtension)
        try write(image, to: temp, format: format, quality: quality, sourceProperties: sourceProperties, metadata: .keepAll,
                  source: original, extraProperties: extraProperties, unpair: unpair)
        try replace(original, with: temp, trashOriginal: trashOriginal)
    }

    /// Puts the finished file `temp` (beside `original`) in `original`'s place, the original going to the Trash
    /// with `trashOriginal`, keeping its Finder color label. `temp` is removed if it can't be.
    static func replace(_ original: URL, with temp: URL, trashOriginal: Bool) throws {
        let fm = FileManager.default
        let label = (try? original.resourceValues(forKeys: [.labelNumberKey]))?.labelNumber
        var trashed: URL?
        do {
            if trashOriginal {
                trashed = try Trash.move(original)
                try fm.moveItem(at: temp, to: original)
            } else {
                _ = try fm.replaceItemAt(original, withItemAt: temp)
            }
        } catch {
            // (The original back from the Trash, if it went there and the new file couldn't take its place.)
            if let trashed, !fm.fileExists(atPath: original.path) { try? fm.moveItem(at: trashed, to: original) }
            try? fm.removeItem(at: temp)
            throw error
        }
        if let label, label != 0 {
            var values = URLResourceValues()
            values.labelNumber = label
            var u = original
            try? u.setResourceValues(values)
        }
    }

    /// Writes over `original` where it is, the same file, for one another app is watching (Photos' Edit With
    /// session). It's made in full elsewhere first, so failing to make it leaves the original as it was; only
    /// failing to write the finished file (a full disk) could leave the original part rewritten.
    static func overwrite(original: URL, with image: CGImage, format: ExportFormat, quality: Double,
                          sourceProperties: [String: Any]) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(original.pathExtension)
        defer { try? FileManager.default.removeItem(at: temp) }
        try write(image, to: temp, format: format, quality: quality, sourceProperties: sourceProperties, metadata: .keepAll, source: original)
        let data = try Data(contentsOf: temp)
        let handle = try FileHandle(forWritingTo: original)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
    }

    static func sanitized(_ props: [String: Any], removeLocation: Bool) -> [CFString: Any] {
        let keep: [CFString] = [
            kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary,
            kCGImagePropertyGPSDictionary, kCGImagePropertyExifAuxDictionary, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight,
        ]
        var out: [CFString: Any] = [:]
        for key in keep {
            if let v = props[key as String] { out[key] = v }
        }
        if removeLocation {
            out[kCGImagePropertyGPSDictionary] = nil
            if var iptc = out[kCGImagePropertyIPTCDictionary] as? [String: Any] {
                for key in [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
                            kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCCountryPrimaryLocationCode] {
                    iptc[key as String] = nil
                }
                out[kCGImagePropertyIPTCDictionary] = iptc
            }
        }
        if var exif = out[kCGImagePropertyExifDictionary] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = nil
            exif[kCGImagePropertyExifPixelYDimension as String] = nil
            exif[kCGImagePropertyExifSubjectArea as String] = nil
            out[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = out[kCGImagePropertyTIFFDictionary] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            out[kCGImagePropertyTIFFDictionary] = tiff
        }
        return out
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// Composites over white for formats without an alpha channel (JPEG, BMP), keeping the image's depth
    /// and color space (an HDR picture stays HDR).
    static func flattened(_ image: CGImage) -> CGImage? {
        let cs = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ci = CIImage(cgImage: image)
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: ci.extent)
        return ImageDecoder.ciContext.createCGImage(ci.composited(over: white), from: ci.extent,
                                                    format: image.bitsPerComponent > 8 ? .RGBAh : .RGBA8, colorSpace: cs)
    }

    /// A non-colliding URL next to `url`, e.g. "Photo (Edited).jpg", "Photo (Edited 2).jpg".
    /// `alsoFree`: other extensions the name must be free with too (a Live Photo's movie).
    static func uniqueURL(in folder: URL, baseName: String, ext: String, alsoFree: [String] = []) -> URL {
        let fm = FileManager.default
        func taken(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.path) || alsoFree.contains { fm.fileExists(atPath: url.deletingPathExtension().appendingPathExtension($0).path) }
        }
        var candidate = folder.appendingPathComponent(baseName).appendingPathExtension(ext)
        var n = 2
        while taken(candidate) {
            candidate = folder.appendingPathComponent("\(baseName) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }
}

/// Moving files to the Trash. (A self-test points it at a folder of its own: never the user's Trash.)
nonisolated enum Trash {
    #if DEBUG
    nonisolated(unsafe) static var testFolder: URL?
    #endif

    /// Moves `url` to the Trash, giving where it is now.
    @discardableResult
    static func move(_ url: URL) throws -> URL? {
        #if DEBUG
        if let folder = testFolder {
            let dest = folder.appendingPathComponent(UUID().uuidString).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
        #endif
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }
}
