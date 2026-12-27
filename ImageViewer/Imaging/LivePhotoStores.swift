import AVFoundation
import CoreImage
import Foundation
import ImageIO

/// Which pictures are Live Photos, and their motions: a still with a movie beside it with its name, the two
/// carrying the same identifier (`LivePhoto`), or a photo opened from the Photos library as a Live Photo, whose
/// motion is put beside its working file (`trust`).
nonisolated final class LiveFiles: @unchecked Sendable {
    static let shared = LiveFiles()

    private let lock = NSLock()
    /// Stills whose motion is known without looking (Photos' working files).
    private var trusted: [URL: URL] = [:]
    /// What looking found: the movie, or nil for none (with the movie beside it then, if any, and its date).
    private var checked: [URL: (movie: URL?, beside: String)] = [:]
    private var motions: [URL: (date: Date?, motion: LivePhoto.Motion)] = [:]

    func trust(still: URL, movie: URL) {
        lock.withLock { trusted[still.standardizedFileURL] = movie.standardizedFileURL }
    }

    /// The movie with `still`'s name, and when it changed: what a "none" was found with.
    private static func beside(_ still: URL) -> String {
        guard let mov = LivePhoto.companion(of: still) else { return "" }
        let date = (try? mov.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return mov.path + "|" + (date.map { "\($0.timeIntervalSinceReferenceDate)" } ?? "")
    }

    /// What was found, if it still holds: a movie that's still there, or none while no other movie has come
    /// (the folder's watched for pictures, not movies). `.none` to look again.
    private func known(_ url: URL) -> URL?? {
        guard let hit = lock.withLock({ checked[url] }) else { return .none }
        if let movie = hit.movie { return FileManager.default.fileExists(atPath: movie.path) ? .some(movie) : .none }
        return Self.beside(url) == hit.beside ? .some(nil) : .none
    }

    /// Forgets what was found for `still` (written over, renamed, moved, put back).
    func forget(_ still: URL) {
        let url = still.standardizedFileURL
        lock.withLock {
            checked[url] = nil
            if let movie = LivePhoto.companion(of: url) { motions[movie] = nil }
        }
    }

    /// Whether `still` is a Live Photo, found at once: for its badge, its menu items, and what goes with it when
    /// it's renamed, moved or put in the Trash. The movie beside it must carry the still's identifier (it's read
    /// once, in a few milliseconds).
    func looksLive(_ still: URL) -> Bool {
        let url = still.standardizedFileURL
        if lock.withLock({ trusted[url] }) != nil { return true }
        if case .some(let hit) = known(url) { return hit != nil }
        var movie: URL?
        if let mov = LivePhoto.companion(of: url), let id = LivePhoto.identifier(ofStill: url), LivePhoto.identifierNow(ofMovie: mov) == id {
            movie = mov
        }
        let found = movie, beside = Self.beside(url)
        lock.withLock { checked[url] = (found, beside) }
        return found != nil
    }

    /// The movie that is `still`'s motion, if it has one.
    @concurrent
    func movie(for still: URL) async -> URL? {
        let url = still.standardizedFileURL
        if let known = lock.withLock({ trusted[url] }) { return FileManager.default.fileExists(atPath: known.path) ? known : nil }
        if case .some(let hit) = known(url) { return hit }
        let found = await LivePhoto.motionFile(for: url), beside = Self.beside(url)
        lock.withLock { checked[url] = (found, beside) }
        return found
    }

    /// `still`'s motion, read once (again when its movie changes).
    @concurrent
    func motion(for still: URL) async throws -> LivePhoto.Motion? {
        guard let movie = await movie(for: still) else { return nil }
        let date = (try? movie.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let hit = lock.withLock({ motions[movie] }), hit.date == date { return hit.motion }
        let m = try await LivePhoto.motion(at: movie)
        lock.withLock {
            if motions.count > 16 { motions.removeAll() }
            motions[movie] = (date, m)
        }
        return m
    }
}

extension LivePhoto {
    /// How the frames of `m` show once the still's edits `e` are on them, the still being `d`: lined up on the
    /// still, then the edits that hold for every frame (the shape, light, color, filter, vignette). Without a key
    /// photo the crop is kept to what the frames cover, so their drawn-out edge never shows (when the picture is
    /// only cropped, turned or flipped: straightening and tilting crop in anyway); with one, the frames are
    /// brought in as the key photo is (`keyFraming`), so the motion ends on it.
    static func framing(for e: EditState, still d: DecodedImage, motion m: Motion, maxDimension: CGFloat? = nil) -> Framing {
        let o = d.sourceOrientation
        let cover = coverage(m, orientation: o)
        var frameEdits = e
        frameEdits.keyPhoto = nil
        var zoom: CGRect?
        var shown = CGRect(x: 0, y: 0, width: 1, height: 1)
        let s = e.shown
        if e.keyPhoto != nil {
            zoom = keyFraming(cover)
        } else if s.straighten == 0, !s.isTilted, s.perspective == nil {
            frameEdits.crop = cropWithin(cover, e)
            // (Of the picture as cropped.)
            let own = e.crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            if let kept = frameEdits.crop, own.width > 0, own.height > 0 {
                shown = CGRect(x: (kept.minX - own.minX) / own.width, y: (kept.minY - own.minY) / own.height,
                               width: kept.width / own.width, height: kept.height / own.height)
            }
        }
        let edits = frameEdits
        var framing = Framing(orientation: o, stillSize: d.pixelSize, edit: { onStill in
            var img = onStill
            if let zoom { img = zoomed(img, to: zoom) }
            return EditRenderer.shared.applyToFrame(img, edits: edits, still: d, renderScale: 1)
        }, maxDimension: maxDimension)
        framing.shown = shown
        return framing
    }

    /// `e`'s crop (the whole picture when it has none) kept within `cover` (fractions of the still as it was
    /// taken), turned and flipped as `e` turns and flips the picture. `e`'s own crop when they don't meet.
    static func cropWithin(_ cover: CGRect, _ e: EditState) -> CGRect? {
        var probe = EditState()
        probe.crop = cover
        // As the picture is shaped: flipped as it was taken, then turned.
        if e.flipHorizontal { probe.flip(horizontal: true) }
        if e.flipVertical { probe.flip(horizontal: false) }
        for _ in 0..<(((e.quarterTurns % 4) + 4) % 4) { probe.rotate(clockwise: true) }
        guard let shown = probe.crop else { return e.crop }
        let own = e.crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let kept = own.intersection(shown)
        guard !kept.isNull, kept.width > 0.05, kept.height > 0.05 else { return e.crop }
        return kept
    }
}

/// Key photos chosen from Live Photos' motions (`EditState.keyPhoto`): each frame lined up on its still, brought
/// in to what the frames cover (`LivePhoto.keyFraming`), at the motion's own size; the renderer enlarges it to
/// the still's size in the still's place. Made before a render needs it (`prepare`), as subject masks are.
nonisolated final class KeyPhotos: @unchecked Sendable {
    static let shared = KeyPhotos()

    private let lock = NSLock()
    private var frames: [(key: String, image: CGImage)] = []

    /// (HDR or not: the frame's made in the still's light, which differs.)
    private func key(_ url: URL, _ time: Double, hdr: Bool) -> String { "\(url.standardizedFileURL.path)|\(Int((time * 1000).rounded()))|\(hdr)" }

    func frame(for url: URL, at time: Double, hdr: Bool) -> CGImage? {
        let k = key(url, time, hdr: hdr)
        return lock.withLock { frames.first { $0.key == k }?.image }
    }

    func forget(_ url: URL) {
        let prefix = url.standardizedFileURL.path + "|"
        lock.withLock { frames.removeAll { $0.key.hasPrefix(prefix) } }
    }

    enum Failure: LocalizedError {
        case notLive
        var errorDescription: String? { "The Live Photo's motion isn't beside it any more, so its key photo can't be shown." }
    }

    /// Makes the frame `time` seconds into `d`'s motion ready for the renderer.
    @concurrent
    func prepare(_ d: DecodedImage, time: Double) async throws {
        guard frame(for: d.url, at: time, hdr: d.isHDR) == nil else { return }
        guard let m = try await LiveFiles.shared.motion(for: d.url) else { throw Failure.notLive }
        let image = try await Self.render(m, still: d, time: time)
        let k = key(d.url, time, hdr: d.isHDR)
        lock.withLock {
            frames.removeAll { $0.key == k }
            frames.insert((k, image), at: 0)
            if frames.count > 10 { frames.removeLast() }
        }
    }

    /// The frame at `time`, lined up on the still `d`, brought in as a key photo is, and in the still's light
    /// (`lightGain`).
    @concurrent
    static func render(_ m: LivePhoto.Motion, still d: DecodedImage, time: Double) async throws -> CGImage {
        let (stored, _) = try await LivePhoto.frame(of: m, at: CMTime(seconds: time, preferredTimescale: 600))
        let o = d.sourceOrientation
        let onStill = LivePhoto.stillSpace(stored, m, orientation: o, stillSize: d.pixelSize)
        var keyed = LivePhoto.zoomed(onStill, to: LivePhoto.keyFraming(LivePhoto.coverage(m, orientation: o)))
        let gain = try await lightGain(m, still: d)
        if abs(gain - 1) > 0.005 {
            keyed = keyed.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
            ])
        }
        // (Deep when the still is HDR or the frame's brought up past white, else it'd be clipped.)
        let deep = m.isDeep || d.isHDR || gain > 1.005
        guard let cg = EditRenderer.shared.context.createCGImage(keyed, from: keyed.extent, format: deep ? .RGBAh : .RGBA8,
                                                                  colorSpace: CGColorSpace(name: deep ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3)!)
        else { throw LivePhoto.Failure.unreadable("frame") }
        return cg
    }

    /// How much brighter the still is than its motion, in linear light: the gain that makes the frame at the
    /// still's moment look most like the still, as they're drawn (gamma encoded, white the most), in the middle
    /// of the picture where the two line up best. A frame times this is in the still's light: an HDR still's is
    /// well above a frame's (it's decoded with white well above 1), and a camera's SDR still is a little darker
    /// than its motion. 1 when there's too little to go by.
    @concurrent
    static func lightGain(_ m: LivePhoto.Motion, still d: DecodedImage) async throws -> CGFloat {
        let (stored, _) = try await LivePhoto.frame(of: m, at: m.stillTime)
        let frame = LivePhoto.stillSpace(stored, m, orientation: d.sourceOrientation, stillSize: d.pixelSize)
        let still = CIImage(cgImage: d.cgImage)
        let w = 128
        func samples(_ image: CIImage) -> [Float] {
            let e = image.extent
            let k = CGFloat(w) / e.width
            let s = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).concatenating(CGAffineTransform(scaleX: k, y: k)))
            let h = max(1, Int((e.height * k).rounded()))
            var px = [Float](repeating: 0, count: w * h * 4)
            EditRenderer.shared.context.render(s, toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf,
                                               colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
            return px
        }
        let a = samples(frame), b = samples(still)
        guard a.count == b.count, a.count > 0 else { return 1 }
        let h = a.count / (w * 4)
        var f: [Float] = [], t: [Float] = []
        for y in (h / 6)..<(h - h / 6) {
            for x in (w / 6)..<(w - w / 6) {
                let i = (y * w + x) * 4
                f.append(max(0, 0.2 * a[i] + 0.7 * a[i + 1] + 0.1 * a[i + 2]))
                t.append(powf(min(max(0, 0.2 * b[i] + 0.7 * b[i + 1] + 0.1 * b[i + 2]), 1), 1 / 2.2))
            }
        }
        guard f.count > 200 else { return 1 }
        var best: (gain: Float, cost: Float) = (1, .infinity)
        var g: Float = 0.5
        while g <= 4 {
            var cost: Float = 0
            for i in f.indices { cost += abs(powf(min(f[i] * g, 1), 1 / 2.2) - t[i]) }
            if cost < best.cost { best = (g, cost) }
            g *= 1.03
        }
        return CGFloat(best.gain)
    }
}

/// The motions played on the canvas: each one written with the picture's edits on it (as Save would write it,
/// but no larger than the screen needs), so what plays is what's saved and it ends on the picture as shown.
/// Kept in the caches, a few at a time.
nonisolated final class LivePreviews: @unchecked Sendable {
    static let shared = LivePreviews()

    static var folder: URL {
        // (A test run's are in its own folder.)
        if AppStorageLocation.isIsolated { return AppStorageLocation.support.appendingPathComponent("Live Photos") }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LegacyMigration.newID).appendingPathComponent("Live Photos")
    }

    private let lock = NSLock()
    private var made: [String] = []

    static func removeOld() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A movie of `d`'s motion with `e` on it.
    @concurrent
    func movie(still d: DecodedImage, edits e: EditState, maxDimension: CGFloat) async throws -> URL? {
        guard let m = try await LiveFiles.shared.motion(for: d.url) else { return nil }
        var h = Hasher()
        h.combine(d.url.path)
        h.combine((try? d.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        h.combine(m.url.path)
        h.combine((try? m.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        h.combine(e.fingerprint)
        h.combine(Int(maxDimension))
        let name = String(UInt(bitPattern: h.finalize()), radix: 36) + ".mov"
        let dest = Self.folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if let t = e.keyPhoto { try await KeyPhotos.shared.prepare(d, time: t) }
        let framing = LivePhoto.framing(for: e, still: d, motion: m, maxDimension: maxDimension)
        let temp = Self.folder.appendingPathComponent(".\(UUID().uuidString).mov")
        let keyTime = e.keyPhoto.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? m.stillTime
        try await LivePhoto.writeEdited(m, to: temp, identifier: m.identifier ?? UUID().uuidString, keyTime: keyTime, framing: framing,
                                        stopsWithTask: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
        let stale: [String] = lock.withLock {
            made.removeAll { $0 == name }
            made.insert(name, at: 0)
            guard made.count > 8 else { return [] }
            let old = Array(made.dropFirst(8))
            made = Array(made.prefix(8))
            return old
        }
        for old in stale { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(old)) }
        return dest
    }
}
