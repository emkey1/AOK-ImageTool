import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A Live Photo kept as files: the still (HEIC or JPEG) and, beside it with the same name, the motion (a
/// QuickTime movie, as Photos exports one and as the iPhone stores one). The two are tied by an identifier in
/// each: the still's Apple maker note 17 and the movie's `com.apple.quicktime.content.identifier`. Photos takes
/// such a pair as one Live Photo when both are imported together.
///
/// The motion doesn't show quite what the still shows: its frames (1920 × 1440 or so as stored, less as shown,
/// for stabilizing) are lined up on the still by a perspective transform carried in the movie's timed metadata
/// (`live-photo-still-image-transform`), and it can be turned by its track's transform where the still is turned
/// by its EXIF orientation. `stillSpace` puts a frame where it belongs on the still, so the still's edits (a
/// crop, a straightening, a tilt) can be laid on it as they are on the still. Measured on two iPhone pairs: the
/// frame at the still's moment lands within about 5 pixels in 1920 of the still that way; laid on it as it is,
/// one was 48 pixels off.
nonisolated enum LivePhoto {
    /// The still's maker note key that holds the pairing identifier.
    static let makerNoteKey = "17"
    static let contentIdentifierKey = "com.apple.quicktime.content.identifier"
    static let stillImageTimeKey = "com.apple.quicktime.still-image-time"
    static let stillImageTransformKey = "com.apple.quicktime.live-photo-still-image-transform"
    static let referenceDimensionsKey = "com.apple.quicktime.live-photo-still-image-transform-reference-dimensions"
    static let videoOrientationKey = "com.apple.quicktime.video-orientation"

    enum Failure: LocalizedError {
        case noVideo, unreadable(String), notWritten(String)

        var errorDescription: String? {
            switch self {
            case .noVideo: "The Live Photo's movie has no video in it."
            case .unreadable(let why): "The Live Photo's movie couldn't be read (\(why))."
            case .notWritten(let why): "The Live Photo's movie couldn't be written (\(why))."
            }
        }
    }

    // MARK: Finding the pair

    /// The movie beside `still` with its name (Name.MOV or Name.mov), if there is one. Not checked to be its
    /// motion: see `motionFile`.
    static func companion(of still: URL) -> URL? {
        let stillExtensions = ["heic", "heif", "jpg", "jpeg"]
        let ext = still.pathExtension.lowercased()
        guard stillExtensions.contains(ext) else { return nil }
        let stem = still.deletingPathExtension()
        let fm = FileManager.default
        // Another still with the same name (IMG_1.HEIC and IMG_1.JPG) could be the movie's as well: it's neither's,
        // so nothing done to one takes the other's motion.
        let own = still.standardizedFileURL.path.lowercased()
        for other in stillExtensions where other != ext {
            for candidate in [stem.appendingPathExtension(other), stem.appendingPathExtension(other.uppercased())]
            where fm.fileExists(atPath: candidate.path) {
                let real = (try? candidate.resourceValues(forKeys: [.nameKey]).name).map { candidate.deletingLastPathComponent().appendingPathComponent($0) } ?? candidate
                if real.standardizedFileURL.path.lowercased() != own { return nil }
            }
        }
        for movExt in ["MOV", "mov"] {
            let candidate = stem.appendingPathExtension(movExt)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                // (On a volume that ignores case, the name as it really is.)
                if let name = try? candidate.resourceValues(forKeys: [.nameKey]).name {
                    return candidate.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL
                }
                return candidate.standardizedFileURL
            }
        }
        return nil
    }

    /// The pairing identifier in a still's properties (as ImageIO reads them).
    static func identifier(inStill properties: [String: Any]) -> String? {
        let maker = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]
        return (maker?[makerNoteKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func identifier(ofStill url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [String: Any]
        else { return nil }
        return identifier(inStill: props)
    }

    /// The movie that is `still`'s motion: beside it, with its name, and carrying the same identifier.
    @concurrent
    static func motionFile(for still: URL) async -> URL? {
        guard let mov = companion(of: still), let id = identifier(ofStill: still) else { return nil }
        return await identifier(ofMovie: mov) == id ? mov : nil
    }

    /// `identifier(ofMovie:)`, waited for (a local movie's metadata is read in a few milliseconds).
    static func identifierNow(ofMovie url: URL) -> String? {
        let found = LockedValue<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            found.set(await identifier(ofMovie: url))
            done.signal()
        }
        done.wait()
        return found.get()
    }

    static func identifier(ofMovie url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.metadata) else { return nil }
        for item in items where item.identifier?.rawValue.hasSuffix(contentIdentifierKey) == true {
            if let s = try? await item.load(.stringValue) { return s }
        }
        return nil
    }

    /// Gives the movie `url` the pairing `identifier`, copying it as it is (nothing re-encoded) and putting the
    /// copy in its place.
    @concurrent
    static func retag(_ url: URL, identifier: String) async throws {
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.unreadable(url.lastPathComponent)
        }
        var items = try await asset.load(.metadata).filter { $0.identifier?.rawValue.hasSuffix(contentIdentifierKey) != true }
        let id = AVMutableMetadataItem()
        id.keySpace = .quickTimeMetadata
        id.key = contentIdentifierKey as NSString
        id.value = identifier as NSString
        id.dataType = kCMMetadataBaseDataType_UTF8 as String
        items.append(id)
        export.metadata = items
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mov")
        do {
            try await export.export(to: temp, as: .mov)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    // MARK: The motion

    struct Motion: @unchecked Sendable {
        let url: URL
        let asset: AVURLAsset
        let identifier: String?
        /// When the still was taken, in the movie's time.
        let stillTime: CMTime
        let duration: CMTime
        /// The frames as stored (before the track's transform), and as shown (the clean aperture, centered in them).
        let encodedSize: CGSize
        let shownSize: CGSize
        let frameRate: Float
        /// Row-major 3 × 3, from the frame (stored, `referenceSize` big, y up) to the still (stored, as big as
        /// `referenceSize`, y up). Nil: the frame is laid on the still as it is.
        let stillTransform: [Double]?
        let referenceSize: CGSize
        let hasAudio: Bool
        /// Ten-bit or HDR frames.
        let isDeep: Bool
        let colorProperties: [String: Any]
    }

    @concurrent
    static func motion(at url: URL) async throws -> Motion {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let (encoded, rate, formats, range) = try await video.load(.naturalSize, .nominalFrameRate, .formatDescriptions, .timeRange)
        var stored = encoded
        var colors: [String: Any] = [:]
        var deep = false
        if let fd = formats.first {
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            stored = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
            let ext = (CMFormatDescriptionGetExtensions(fd) as? [String: Any]) ?? [:]
            for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] {
                if let v = ext[key as String] { colors[key as String] = v }
            }
            let bits = (ext["BitsPerComponent"] as? Int) ?? 8
            let tf = ext[kCVImageBufferTransferFunctionKey as String] as? String
            deep = bits > 8 || tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
                || tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        }
        var identifier: String?
        for item in try await asset.load(.metadata) where item.identifier?.rawValue.hasSuffix(contentIdentifierKey) == true {
            identifier = try? await item.load(.stringValue)
        }
        var stillTime: CMTime?
        var transform: [Double]?
        var reference: CGSize?
        for track in try await asset.loadTracks(withMediaType: .metadata) {
            let formats = try await track.load(.formatDescriptions)
            let ids = formats.flatMap { (CMMetadataFormatDescriptionGetIdentifiers($0) as? [String]) ?? [] }
            guard ids.contains(where: { $0.hasSuffix(stillImageTimeKey) }) else { continue }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            reader.add(output)
            guard reader.startReading() else { continue }
            while let group = adaptor.nextTimedMetadataGroup() {
                for item in group.items {
                    let key = item.identifier?.rawValue ?? ""
                    if key.hasSuffix(stillImageTimeKey), stillTime == nil { stillTime = group.timeRange.start }
                    if key.hasSuffix(stillImageTransformKey), let v = try? await item.load(.value) as? [NSNumber], v.count == 9 {
                        transform = v.map(\.doubleValue)
                    }
                    if key.hasSuffix(referenceDimensionsKey), let v = try? await item.load(.value) as? NSValue {
                        reference = v.sizeValue
                    }
                }
            }
            reader.cancelReading()
        }
        let audio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        let duration = range.duration.isValid && range.duration > .zero ? range.duration : try await asset.load(.duration)
        return Motion(url: url, asset: asset, identifier: identifier,
                      stillTime: stillTime ?? CMTime(seconds: duration.seconds / 2, preferredTimescale: 600),
                      duration: duration, encodedSize: stored, shownSize: encoded, frameRate: rate,
                      stillTransform: transform, referenceSize: reference ?? stored, hasAudio: audio, isDeep: deep,
                      colorProperties: colors)
    }

    // MARK: Lining the motion up on the still

    /// `frame` (as stored: `motion.encodedSize`, at the origin) on the still: turned as the still is turned by
    /// `orientation`, and as big as the still `stillSize` (upright) would be at the motion's size, so that the
    /// still's edits (which go by fractions of the picture) fall on the same places. What the frame doesn't
    /// reach is filled with its edge.
    static func stillSpace(_ frame: CIImage, _ m: Motion, orientation: CGImagePropertyOrientation, stillSize: CGSize) -> CIImage {
        let ref = m.referenceSize
        // As stored: the frame at the reference size, then carried onto the still.
        var img = frame.transformed(by: CGAffineTransform(scaleX: ref.width / max(m.encodedSize.width, 1),
                                                          y: ref.height / max(m.encodedSize.height, 1)))
        if let h = m.stillTransform {
            let w = ref.width, hgt = ref.height
            func p(_ x: CGFloat, _ y: CGFloat) -> CIVector { CIVector(cgPoint: apply(h, CGPoint(x: x, y: y))) }
            img = img.clampedToExtent().cropped(to: CGRect(x: -2, y: -2, width: w + 4, height: hgt + 4))
                .applyingFilter("CIPerspectiveTransform", parameters: [
                    "inputTopLeft": p(-2, hgt + 2), "inputTopRight": p(w + 2, hgt + 2),
                    "inputBottomRight": p(w + 2, -2), "inputBottomLeft": p(-2, -2),
                ])
        }
        img = img.clampedToExtent().cropped(to: CGRect(origin: .zero, size: ref))
        img = img.oriented(orientation)
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        // The still's shape exactly (the reference size is the still's, scaled, give or take a pixel).
        let upright = img.extent.size
        let scale = upright.width / max(stillSize.width, 1)
        let target = CGSize(width: stillSize.width * scale, height: stillSize.height * scale)
        if abs(target.height - upright.height) > 0.5 {
            img = img.transformed(by: CGAffineTransform(scaleX: 1, y: target.height / upright.height))
        }
        return img.cropped(to: CGRect(origin: .zero, size: target))
    }

    /// The part of the still (fractions of it, upright, from the top left) that the motion's frames cover, give
    /// or take its edge: what's outside it is only the frames' edge drawn out.
    static func coverage(_ m: Motion, orientation: CGImagePropertyOrientation) -> CGRect {
        let ref = m.referenceSize
        guard ref.width > 0, ref.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        // The frames' corners as stored (an inch in, for their soft edge), on the still, y up.
        let inset: CGFloat = 2
        var corners = [CGPoint(x: inset, y: inset), CGPoint(x: ref.width - inset, y: inset),
                       CGPoint(x: ref.width - inset, y: ref.height - inset), CGPoint(x: inset, y: ref.height - inset)]
        if let h = m.stillTransform { corners = corners.map { apply(h, $0) } }
        // The largest upright rectangle within them: between the inner of each side's two corners.
        let left = max(corners[0].x, corners[3].x), right = min(corners[1].x, corners[2].x)
        let bottom = max(corners[0].y, corners[1].y), top = min(corners[2].y, corners[3].y)
        var r = CGRect(x: max(left, 0) / ref.width, y: max(bottom, 0) / ref.height,
                       width: (min(right, ref.width) - max(left, 0)) / ref.width,
                       height: (min(top, ref.height) - max(bottom, 0)) / ref.height)   // y up, stored
        guard r.width > 0.5, r.height > 0.5 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        r = CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)       // top left, stored
        return oriented(r, orientation)
    }

    /// A rectangle of fractions, from the top left, on a picture stored that way, where it is once the picture
    /// is turned upright by `o`.
    static func oriented(_ r: CGRect, _ o: CGImagePropertyOrientation) -> CGRect {
        func map(_ p: CGPoint) -> CGPoint {
            switch o {
            case .up: p
            case .upMirrored: CGPoint(x: 1 - p.x, y: p.y)
            case .down: CGPoint(x: 1 - p.x, y: 1 - p.y)
            case .downMirrored: CGPoint(x: p.x, y: 1 - p.y)
            case .leftMirrored: CGPoint(x: p.y, y: p.x)
            case .right: CGPoint(x: 1 - p.y, y: p.x)
            case .rightMirrored: CGPoint(x: 1 - p.y, y: 1 - p.x)
            case .left: CGPoint(x: p.y, y: 1 - p.x)
            }
        }
        let a = map(r.origin), b = map(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    static func apply(_ h: [Double], _ p: CGPoint) -> CGPoint {
        let x = Double(p.x), y = Double(p.y)
        let w = h[6] * x + h[7] * y + h[8]
        guard abs(w) > 1e-9 else { return p }
        return CGPoint(x: (h[0] * x + h[1] * y + h[2]) / w, y: (h[3] * x + h[4] * y + h[5]) / w)
    }

    // MARK: Frames

    /// The frame shown at `time` (as stored, at the origin), and when it's shown.
    @concurrent
    static func frame(of m: Motion, at time: CMTime) async throws -> (image: CIImage, time: CMTime) {
        let generator = AVAssetImageGenerator(asset: m.asset)
        generator.appliesPreferredTrackTransform = false
        generator.apertureMode = .encodedPixels
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if m.isDeep {
            generator.dynamicRangePolicy = .matchSource
        }
        let (cg, actual) = try await generator.image(at: time)
        return (CIImage(cgImage: cg), actual)
    }

    /// When each frame is shown, in order.
    @concurrent
    static func frameTimes(of m: Motion) async throws -> [CMTime] {
        guard let video = try await m.asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let reader = try AVAssetReader(asset: m.asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw Failure.unreadable(reader.error?.localizedDescription ?? "?") }
        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sample)) }
        }
        return times.sorted()
    }

    // MARK: Writing an edited motion

    /// Writes `m` again to `dest` with each frame as `framing` makes it (the frame on the still, through the
    /// still's edits). The sound (unless `sound` is false) and the Live Photo's own metadata are kept, with
    /// `identifier` (the still's) and the still's moment at `keyTime`; what fits only the frames as they were
    /// (the camera's maps for its styles, the frames' alignment and turn) is left out, as it's in the frames now.
    /// `stopsWithTask`: gives up when the task it's for is cancelled (a movie only to look at, not one being saved).
    @concurrent
    static func writeEdited(_ m: Motion, to dest: URL, identifier: String, keyTime: CMTime, framing: Framing,
                            sound: Bool = true, stopsWithTask: Bool = false) async throws {
        let asset = m.asset
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let audio = sound ? try await asset.loadTracks(withMediaType: .audio).first : nil
        let size = framing.outputSize(m)
        let width = max(2, Int((size.width / 2).rounded()) * 2), height = max(2, Int((size.height / 2).rounded()) * 2)
        let outSize = CGSize(width: width, height: height)

        let reader = try AVAssetReader(asset: asset)
        let pixelFormat = m.isDeep ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        var audioOut: AVAssetReaderTrackOutput?
        if let audio {
            let o = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
            o.alwaysCopiesSampleData = false
            if reader.canAdd(o) { reader.add(o); audioOut = o }
        }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(2_000_000, Int(Double(width * height) * Double(max(m.frameRate, 15)) * 0.2)),
                AVVideoExpectedSourceFrameRateKey: Int(max(m.frameRate, 1).rounded()),
            ] as [String: Any],
        ]
        // The source's colors, or (when it doesn't say) a camera's: always said, so the movie is read as it's written.
        var tags: [String: Any] = [:]
        for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] {
            if let v = m.colorProperties[key as String] { tags[key as String] = v }
        }
        if tags.count < 3 {
            tags = m.isDeep
                ? [kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_2020,
                   kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                   kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_2020]
                : [kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_P3_D65,
                   kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_709_2,
                   kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_709_2]
        }
        settings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: tags[kCVImageBufferColorPrimariesKey as String]!,
            AVVideoTransferFunctionKey: tags[kCVImageBufferTransferFunctionKey as String]!,
            AVVideoYCbCrMatrixKey: tags[kCVImageBufferYCbCrMatrixKey as String]!,
        ]
        if m.isDeep {
            var compression = settings[AVVideoCompressionPropertiesKey] as! [String: Any]
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            settings[AVVideoCompressionPropertiesKey] = compression
        }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(videoIn) else { throw Failure.notWritten("video") }
        writer.add(videoIn)

        var audioIn: AVAssetWriterInput?
        if let audio, audioOut != nil {
            let hint = try await audio.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) { writer.add(input); audioIn = input }
        }

        // The still's moment, and that the frames now line up with it as they are.
        let stillSpecs: [[String: Any]] = [
            [kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/" + stillImageTimeKey,
             kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String],
        ]
        var stillFormat: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
                                                                    metadataSpecifications: stillSpecs as CFArray, formatDescriptionOut: &stillFormat)
        let stillIn = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: stillFormat)
        let stillAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: stillIn)
        guard writer.canAdd(stillIn) else { throw Failure.notWritten("metadata") }
        writer.add(stillIn)

        // The movie's own metadata: the identifier, the camera, the place, Live Photo settings. Not the styles,
        // whose maps aren't kept.
        var top: [AVMetadataItem] = []
        var hasIdentifier = false
        for item in try await asset.load(.metadata) {
            let key = item.identifier?.rawValue ?? ""
            if key.contains("smartstyle") { continue }
            if key.hasSuffix(contentIdentifierKey) {
                hasIdentifier = true
                top.append(Self.item(key: contentIdentifierKey, value: identifier as NSString))
            } else {
                top.append(item)
            }
        }
        if !hasIdentifier { top.append(Self.item(key: contentIdentifierKey, value: identifier as NSString)) }
        writer.metadata = top

        guard reader.startReading() else { throw Failure.unreadable(reader.error?.localizedDescription ?? "?") }
        guard writer.startWriting() else { throw Failure.notWritten(writer.error?.localizedDescription ?? "?") }
        writer.startSession(atSourceTime: .zero)

        let context = CIContext(options: [.cacheIntermediates: false, .name: "LivePhoto"])
        let attachments = tags as CFDictionary
        let space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
            ?? CGColorSpace(name: m.isDeep ? CGColorSpace.itur_2100_HLG : CGColorSpace.displayP3)!
        let stillAt = CMTimeClampToRange(keyTime, range: CMTimeRange(start: .zero, duration: m.duration))
        let failure = LockedError()

        // (Every input stops once one fails, or the writer does: a failed writer may never ask the others for more.)
        let writerBox = UncheckedBox(writer)
        let stop: @Sendable () -> Bool = { failure.error != nil || writerBox.value.status == .failed }
        await withTaskCancellationHandler { await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await pump(videoIn, stop: stop) {
                    guard failure.error == nil, let sample = videoOut.copyNextSampleBuffer() else { return false }
                    guard let source = CMSampleBufferGetImageBuffer(sample) else { return true }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    let frame = CIImage(cvPixelBuffer: source)
                    var edited = framing.frame(frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY)), m)
                    edited = edited.transformed(by: CGAffineTransform(translationX: -edited.extent.minX, y: -edited.extent.minY))
                    edited = edited.transformed(by: CGAffineTransform(scaleX: outSize.width / max(edited.extent.width, 1),
                                                                      y: outSize.height / max(edited.extent.height, 1)))
                    guard let pool = adaptor.pixelBufferPool else { failure.set(Failure.notWritten("no buffers")); return false }
                    var out: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                    guard let out else { failure.set(Failure.notWritten("no buffer")); return false }
                    CVBufferSetAttachments(out, attachments, .shouldPropagate)
                    context.render(edited.cropped(to: CGRect(origin: .zero, size: outSize)), to: out, bounds: CGRect(origin: .zero, size: outSize),
                                   colorSpace: space)
                    if !adaptor.append(out, withPresentationTime: time) {
                        failure.set(writer.error ?? Failure.notWritten("frame"))
                        return false
                    }
                    return true
                }
            }
            if let audioIn, let audioOut {
                group.addTask {
                    await pump(audioIn, stop: stop) {
                        guard failure.error == nil, let sample = audioOut.copyNextSampleBuffer() else { return false }
                        if !audioIn.append(sample) { failure.set(writer.error ?? Failure.notWritten("sound")); return false }
                        return true
                    }
                }
            }
            group.addTask {
                var sent = false
                await pump(stillIn, stop: stop) {
                    guard !sent else { return false }
                    sent = true
                    let value = AVMutableMetadataItem()
                    value.identifier = AVMetadataIdentifier(rawValue: "mdta/" + stillImageTimeKey)
                    value.dataType = kCMMetadataBaseDataType_SInt8 as String
                    value.value = NSNumber(value: Int8(-1))
                    let group = AVTimedMetadataGroup(items: [value], timeRange: CMTimeRange(start: stillAt, duration: CMTime(value: 1, timescale: 600)))
                    if !stillAdaptor.append(group) { failure.set(writer.error ?? Failure.notWritten("metadata")) }
                    return false
                }
            }
        } } onCancel: { if stopsWithTask { failure.set(CancellationError()) } }
        if let error = failure.error {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        if reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            throw Failure.unreadable(reader.error?.localizedDescription ?? "?")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw Failure.notWritten(writer.error?.localizedDescription ?? "?")
        }
    }

    private static func item(key: String, value: NSCopying & NSObjectProtocol) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = key as NSString
        item.identifier = AVMetadataIdentifier(rawValue: "mdta/" + key)
        item.value = value
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item
    }

    /// Feeds `input` from `next` (true: one more given, keep going; false: done) as fast as it takes them, then
    /// marks it finished.
    /// Feeds `input` from `next` until it says there's no more, or `stop` says to give up (looked at twice a second).
    private static func pump(_ input: AVAssetWriterInput, stop: @escaping @Sendable () -> Bool, _ next: @escaping () -> Bool) async {
        let queue = DispatchQueue(label: "com.oneopa.AOK-ImageTool.live-photo.\(input.mediaType.rawValue)")
        let box = UncheckedBox(input)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var finished = false
            let timer = DispatchSource.makeTimerSource(queue: queue)
            // (On `queue`, as the requests are.)
            func finish(markFinished: Bool) {
                guard !finished else { return }
                finished = true
                timer.cancel()
                if markFinished { box.value.markAsFinished() }
                done.resume()
            }
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { if stop() { finish(markFinished: false) } }
            timer.resume()
            box.value.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while box.value.isReadyForMoreMediaData {
                    if !next() { return finish(markFinished: !stop()) }
                }
            }
        }
    }

    // MARK: Frames as the edited still shows them

    /// How the motion's frames become the edited picture's: put on the still (`stillSpace`), then through `edit`,
    /// and no larger than `maxDimension`.
    struct Framing: @unchecked Sendable {
        let orientation: CGImagePropertyOrientation
        /// The still, upright, in pixels.
        let stillSize: CGSize
        /// From a frame on the still to the frame as the edited still shows it.
        let edit: @Sendable (CIImage) -> CIImage
        var maxDimension: CGFloat?
        /// The part of the edited picture the frames show (fractions, from the top left).
        var shown = CGRect(x: 0, y: 0, width: 1, height: 1)

        /// `stored` (a frame as stored, at the origin) as the edited picture shows it, at the origin.
        func frame(_ stored: CIImage, _ m: Motion) -> CIImage {
            var img = edit(stillSpace(stored, m, orientation: orientation, stillSize: stillSize))
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            if let maxDimension {
                let longest = max(img.extent.width, img.extent.height)
                if longest > maxDimension {
                    let k = maxDimension / longest
                    img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
                }
            }
            return img
        }

        func outputSize(_ m: Motion) -> CGSize {
            let blank = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(origin: .zero, size: m.encodedSize))
            return frame(blank, m).extent.integral.size
        }
    }

    /// The part of `coverage` (fractions of the still, from the top left) a key photo shows: as much of it as has
    /// the still's shape, about its middle, so the key photo is the still's shape and only what the frames really
    /// show (a few percent closer in than the still).
    static func keyFraming(_ coverage: CGRect) -> CGRect {
        let side = min(coverage.width, coverage.height)
        return CGRect(x: coverage.midX - side / 2, y: coverage.midY - side / 2, width: side, height: side)
    }

    /// `img` (a picture at the origin) brought in to `r` (fractions, from the top left) and enlarged back to its size.
    static func zoomed(_ img: CIImage, to r: CGRect) -> CIImage {
        let e = img.extent
        let rect = CGRect(x: e.minX + r.minX * e.width, y: e.minY + (1 - r.maxY) * e.height, width: r.width * e.width, height: r.height * e.height)
        guard rect.width >= 1, rect.height >= 1 else { return img }
        return img.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: CGAffineTransform(scaleX: e.width / rect.width, y: e.height / rect.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    // MARK: Writing a still that pairs with a motion

    /// `properties` with the pairing identifier put in, for ImageIO to write with a still.
    static func pairing(_ properties: [CFString: Any], identifier: String) -> [CFString: Any] {
        var out = properties
        out[kCGImagePropertyMakerAppleDictionary] = [makerNoteKey: identifier]
        return out
    }
}

nonisolated private final class LockedError: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var error: Error? { lock.withLock { stored } }
    func set(_ e: Error) { lock.withLock { if stored == nil { stored = e } } }
}

nonisolated private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

nonisolated private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.withLock { value = new } }
    func get() -> T { lock.withLock { value } }
}
