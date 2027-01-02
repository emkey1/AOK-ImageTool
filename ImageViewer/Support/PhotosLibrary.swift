import CoreImage
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Photos from the library being edited here (File ▸ Open from Photos…). Each one is a working file in a
/// private folder, which everything else in the app treats like any file; this remembers which photo each
/// file stands for. Save hands the edit back to Photos as a Photos edit: revertible (Revert to Original), synced
/// by iCloud Photos, with the edit's settings attached so this app can pick them up again. A Live Photo stays
/// live: the edit is applied to every frame of its motion.
final class PhotosLibrary {
    static let shared = PhotosLibrary()

    /// What this app saves with an edit, so it can be opened again with the same settings.
    nonisolated static let formatIdentifier = "com.oneopa.AOK-ImageTool"
    nonisolated static let formatVersion = "1"

    struct Photo {
        let assetID: String
        let isLive: Bool
        /// The edit as it is in Photos (the settings last saved), if it was made here.
        var savedEdits: EditState?
        /// When its picture was last changed in Photos, as the file was made or saved (see `dropChangedFiles`).
        var version: Date? = nil
    }

    enum Failure: LocalizedError {
        case notAllowed, notFound(String), unreadable, saveFailed, inCloud

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                "AOK-ImageTool isn't allowed to use your Photos library. You can allow it in System Settings ▸ Privacy & Security ▸ Photos."
            case .notFound(let name): "“\(name)” isn't in the Photos library any more."
            case .unreadable: "Photos couldn't provide the photo."
            case .saveFailed: "Photos didn't accept the edit."
            case .inCloud: "The original is in iCloud, and isn't on this Mac yet."
            }
        }
    }

    private(set) var photos: [URL: Photo] = [:]

    /// Where working files live (in the caches: it's all in Photos).
    nonisolated static var folder: URL {
        if AppStorageLocation.isIsolated { return AppStorageLocation.support.appendingPathComponent("From Photos") }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LegacyMigration.newID).appendingPathComponent("From Photos")
    }

    nonisolated static func isWorkingFile(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/")
    }

    func photo(for url: URL) -> Photo? { photos[url.standardizedFileURL] }

    #if DEBUG
    /// The self-test's stand-in for a photo opened from the library.
    func registerForTesting(_ url: URL, isLive: Bool, savedEdits: EditState?) {
        photos[url.standardizedFileURL] = Photo(assetID: "test", isLive: isLive, savedEdits: savedEdits)
    }
    #endif

    /// Working files from an earlier run (at launch: the photos are in Photos, edits not saved there are gone).
    nonisolated static func removeOldWorkingFiles() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Asks for access to the library, once.
    static func requestAccess() async throws {
        if PhotosCatalog.shared.isStandIn { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw Failure.notAllowed }
    }

    // MARK: Opening

    struct Opened {
        let folder: URL
        let files: [URL]
        /// Settings of edits made here before, by working file.
        let edits: [URL: EditState]
    }

    /// Makes working files for these photos (downloading originals from iCloud if need be). A photo last
    /// edited here comes as its original with that edit's settings; any other, as it looks now.
    func open(assetIDs: [String], progress: @escaping @Sendable (Int, Int) -> Void) async throws -> Opened {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        var byID: [String: PHAsset] = [:]
        assets.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        let session = Self.folder.appendingPathComponent(UUID().uuidString.prefix(8).description)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        var files: [URL] = []
        var edits: [URL: EditState] = [:]
        for (i, id) in assetIDs.enumerated() {
            progress(i, assetIDs.count)
            guard let asset = byID[id] else { continue }
            let made = try await Self.makeFile(for: asset) { source in
                let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? source.lastPathComponent
                let stem = (name as NSString).deletingPathExtension
                return ImageWriter.uniqueURL(in: session, baseName: stem.isEmpty ? "Photo" : stem, ext: source.pathExtension)
            }
            let url = made.file, saved = made.edits
            photos[url] = Photo(assetID: id, isLive: made.isLive, savedEdits: saved, version: made.version)
            if let saved { edits[url] = saved }
            files.append(url)
        }
        return Opened(folder: session.standardizedFileURL, files: files, edits: edits)
    }

    /// A photo's file here.
    nonisolated struct Made: Sendable {
        let file: URL
        let isLive: Bool
        /// The settings of an edit made here before.
        let edits: EditState?
        let version: Date?
    }

    /// Makes a photo's working file, where `place` puts it (given the file Photos has), and a Live Photo's motion beside
    /// it. A photo last edited here comes as its original with that edit's settings; any other, as it looks now.
    @concurrent
    nonisolated static func makeFile(for asset: PHAsset, network: Bool = true, downloading: (@Sendable () -> Void)? = nil,
                                     at place: @Sendable (URL) -> URL) async throws -> Made {
        let input = try await editingInput(for: asset, network: network, downloading: downloading)
        guard let source = input.fullSizeImageURL else { throw Failure.unreadable }
        let file = place(source)
        try copy(source, to: file, orientation: input.fullSizeImageOrientation)
        let saved = edits(from: input.adjustmentData)
        let url = file.standardizedFileURL
        let isLive = asset.mediaSubtypes.contains(.photoLive)
        if isLive {
            // Its motion beside it, to play and to choose a key photo from: as it was taken when the still is
            // (the edit made here comes as its settings), else as it looks now. (Without it, it's a still here.)
            let resources = PHAssetResource.assetResources(for: asset)
            let video = saved != nil
                ? resources.first { $0.type == .pairedVideo }
                : resources.first { $0.type == .fullSizePairedVideo } ?? resources.first { $0.type == .pairedVideo }
            if let video {
                var ext = (video.originalFilename as NSString).pathExtension
                if ext.isEmpty { ext = "MOV" }
                let movie = file.deletingPathExtension().appendingPathExtension(ext)
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = network
                if (try? await PHAssetResourceManager.default().writeData(for: video, toFile: movie, options: options)) != nil {
                    LiveFiles.shared.trust(still: url, movie: movie)
                } else if !network {
                    // (Its motion is in iCloud: the photo waits for it, like one that's there itself.)
                    try? FileManager.default.removeItem(at: file)
                    throw Failure.inCloud
                }
            }
        }
        return Made(file: url, isLive: isLive, edits: saved, version: asset.adjustmentTimestamp)
    }

    // MARK: The library as a folder (see `PhotosCatalog`)

    private var making: [URL: (task: Task<Void, Error>, network: Bool)] = [:]

    /// The library's photos that have files, the oldest first, and those not to let go of (handed to other apps).
    private(set) var libraryFiles: [URL] = []
    private var pinned: Set<URL> = []

    /// Whether a photo of the library opened as a folder has its file yet. (The system may empty the caches.)
    func hasFile(_ url: URL) -> Bool { photos[url] != nil && FileManager.default.fileExists(atPath: url.path) }

    func pin(_ urls: [URL]) { pinned.formUnion(urls) }

    private func letGo(of url: URL) {
        for model in ViewerRegistry.shared.all { model.forgetLibraryEdits(url) }
        photos[url] = nil
        libraryFiles.removeAll { $0 == url }
        LiveFiles.shared.forget(url)
        ImagePipeline.shared.invalidate(url)
        EditRenderer.shared.forget(url)
        MaskStore.shared.forget(url)
    }

    /// Files are kept for the last photos looked at: browsing a library through would fill the disk with the rest. (One
    /// that's let go of is made again when it's next needed.) Not one that's showing, edited, or given to another app.
    func trimFiles(to most: Int = 200) {
        guard libraryFiles.count > most else { return }
        let models = ViewerRegistry.shared.all
        let old = libraryFiles.dropLast(most / 2).filter { url in
            !pinned.contains(url) && photos[url]?.savedEdits == nil
                && !models.contains { $0.currentURL == url || $0.edits[url] != nil || $0.savingURLs.contains(url) || $0.selection.contains(url) }
        }
        for url in old {
            letGo(of: url)
            // (Now, not in the background: one could be made again meanwhile.)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// A file of a picture to give to another app: a photo in the library as it looks in Photos, with the extension
    /// of what it is (one edited in Photos is a JPEG or HEIC, whatever its name says); anything else, itself.
    func sharedFile(for url: URL) async throws -> URL {
        guard let id = PhotosCatalog.assetID(of: url) else { return url }
        pin([url])
        try await ensureFile(url)
        let type = ImageDecoder.contentType(of: url)
        _ = await PhotosCatalog.shared.readName(url)
        let folder = url.deletingLastPathComponent().appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let named = folder.appendingPathComponent(url.named.lastPathComponent)
        guard photo(for: url)?.savedEdits == nil, type == nil || type == UTType(filenameExtension: named.pathExtension) else {
            return try await PhotosCatalog.shared.reader.writeCurrent(id, as: named)
        }
        try? FileManager.default.removeItem(at: named)
        try FileManager.default.copyItem(at: url, to: named)
        return named
    }

    /// Makes the file of a photo in the library opened as a folder, if it hasn't one yet (anything else has its file:
    /// nothing to do). An edit made here before arrives with it, in every window that lists the photo. Without
    /// `network`, it fails for a photo whose original is only in iCloud.
    func ensureFile(_ url: URL, network: Bool = true, downloading: (@Sendable () -> Void)? = nil) async throws {
        let url = url.standardizedFileURL
        guard let id = PhotosCatalog.assetID(of: url), !hasFile(url) else { return }
        if let running = making[url] {
            do {
                return try await running.task.value
            } catch {
                if running.network || !network { throw error }
            }
            // (That one wasn't to download it; this may.)
            return try await ensureFile(url, network: network, downloading: downloading)
        }
        let task = Task {
            defer { making[url] = nil }
            let folder = url.deletingLastPathComponent()
            // (What a failed attempt left, if anything.)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            async let name = PhotosCatalog.shared.readName(url)   // (what's done with the file goes by it)
            let made = try await PhotosCatalog.shared.reader.makeFile(id, at: url, network: network, downloading: downloading)
            photos[url] = Photo(assetID: id, isLive: made.isLive, savedEdits: made.edits, version: made.version)
            _ = await name
            libraryFiles.removeAll { $0 == url }
            libraryFiles.append(url)
            let size = PhotosCatalog.shared.noteSize(of: url)
            for model in ViewerRegistry.shared.all {
                model.updateItem(url) { $0.fileSize = size }
                model.takeLibraryEdits()
            }
        }
        making[url] = (task, network)
        try await task.value
    }

    /// Lets go of the files of photos that were edited somewhere else since (in Photos, or on another device), so that
    /// they're read again. One with unsaved changes here is left as it is, until it's saved or reverted.
    func dropChangedFiles() async -> Set<URL> {
        let known = photos.filter { PhotosCatalog.isItem($0.key) }
        guard !known.isEmpty else { return [] }
        let ids = known.values.map(\.assetID)
        let versions = await Task.detached { PhotosCatalog.shared.reader.versions(of: ids) }.value
        var dropped: Set<URL> = []
        for (url, photo) in known {
            let models = ViewerRegistry.shared.all
            guard let version = versions[photo.assetID], let now = photos[url], version != now.version, version != photo.version,
                  !models.contains(where: { $0.savingURLs.contains(url) || $0.isUnsaved(url) || ($0.activeTool != nil && $0.currentURL == url) })
            else { continue }
            letGo(of: url)
            ThumbnailCache.shared.invalidate(url)
            for model in models where model.currentURL == url { model.reloadCurrent() }
            dropped.insert(url)
        }
        return dropped
    }

    /// After a save: how the photo now stands in Photos, which isn't a change made elsewhere.
    private func noteVersion(_ url: URL) async {
        guard let id = photo(for: url)?.assetID else { return }
        let version = await Task.detached { PhotosCatalog.shared.reader.versions(of: [id]) }.value[id]
        photos[url.standardizedFileURL]?.version = version ?? nil
        ThumbnailCache.shared.invalidate(url)
    }

    // MARK: Importing

    /// Copies these photos out of the library into `folder` as ordinary files (File ▸ Import from Photos…):
    /// each as it looks now (its edited version if it's been edited in Photos, else its original), with its own
    /// name and its date taken as the file's date. A Live Photo comes as its still and its motion, a movie with
    /// the still's name (as Photos exports it). Originals are downloaded from iCloud if need be.
    func importPhotos(_ assetIDs: [String], into folder: URL, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> [URL] {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        var byID: [String: PHAsset] = [:]
        assets.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        var made: [URL] = []
        for (i, id) in assetIDs.enumerated() {
            progress(i, assetIDs.count)
            guard let asset = byID[id] else { continue }
            let resources = PHAssetResource.assetResources(for: asset)
            guard let original = resources.first(where: { $0.type == .photo }) ?? resources.first(where: { $0.type != .pairedVideo }) else { continue }
            let current = resources.first(where: { $0.type == .fullSizePhoto }) ?? original
            let stem = (original.originalFilename as NSString).deletingPathExtension
            var ext = (current.originalFilename as NSString).pathExtension
            if ext.isEmpty { ext = UTType(current.uniformTypeIdentifier)?.preferredFilenameExtension ?? "heic" }
            // A Live Photo's movie, with the still's name: one that's free for it too, and for no other still (which
            // would make the movie either's).
            let video = !asset.mediaSubtypes.contains(.photoLive) ? nil : current.type == .fullSizePhoto
                ? resources.first(where: { $0.type == .fullSizePairedVideo }) ?? resources.first(where: { $0.type == .pairedVideo })
                : resources.first(where: { $0.type == .pairedVideo })
            var movieExt = video.map { ($0.originalFilename as NSString).pathExtension } ?? ""
            if movieExt.isEmpty { movieExt = "MOV" }
            let alsoFree = video == nil ? [] : ["MOV", "mov"] + ["heic", "heif", "jpg", "jpeg"].filter { $0 != ext.lowercased() }.flatMap { [$0, $0.uppercased()] }
            let dest = ImageWriter.uniqueURL(in: folder, baseName: stem.isEmpty ? "Photo" : stem, ext: ext, alsoFree: alsoFree)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await PHAssetResourceManager.default().writeData(for: current, toFile: dest, options: options)
            var written = [dest]
            if let video {
                let movie = dest.deletingPathExtension().appendingPathExtension(movieExt)
                do {
                    try await PHAssetResourceManager.default().writeData(for: video, toFile: movie, options: options)
                    // (An edited one's two may not carry the same identifier: the movie is given the still's.)
                    if await LivePhoto.motionFile(for: dest) == nil, let id = LivePhoto.identifier(ofStill: dest) {
                        try? await LivePhoto.retag(movie, identifier: id)
                    }
                    written.append(movie)
                } catch {
                    // (The still alone, then: what was written of the movie, if anything, is taken away.)
                    try? FileManager.default.removeItem(at: movie)
                }
            }
            if let date = asset.creationDate {
                for file in written {
                    try? FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: file.path)
                }
            }
            made.append(dest)
        }
        return made
    }

    private nonisolated static func editingInput(for asset: PHAsset, network: Bool = true,
                                     downloading: (@Sendable () -> Void)? = nil) async throws -> PHContentEditingInput {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = network
        if let downloading { options.progressHandler = { progress, _ in if progress < 1 { downloading() } } }
        // (Only when the files the edit refers to are still here, e.g. not on another Mac: else Photos hands over
        // the photo as it looks now, to edit further.)
        options.canHandleAdjustmentData = { edits(from: $0)?.referencedFilesExist == true }
        return try await withCheckedThrowingContinuation { continuation in
            asset.requestContentEditingInput(with: options) { input, info in
                if let input {
                    continuation.resume(returning: input)
                } else if !network, info[PHContentEditingInputResultIsInCloudKey] as? Bool == true {
                    continuation.resume(throwing: Failure.inCloud)
                } else {
                    continuation.resume(throwing: (info[PHContentEditingInputErrorKey] as? Error) ?? Failure.unreadable)
                }
            }
        }
    }

    /// Copies Photos' file, making sure it carries the orientation Photos says it has (it isn't always in the file).
    private nonisolated static func copy(_ source: URL, to file: URL, orientation: Int32) throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil), let type = CGImageSourceGetType(src) else {
            try FileManager.default.copyItem(at: source, to: file)
            return
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let current = (props?[kCGImagePropertyOrientation] as? Int32) ?? 1
        guard current != orientation, let dest = CGImageDestinationCreateWithURL(file as CFURL, type, 1, nil) else {
            try FileManager.default.copyItem(at: source, to: file)
            return
        }
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, src, [kCGImageDestinationOrientation: orientation] as CFDictionary, &error) else {
            try FileManager.default.copyItem(at: source, to: file)
            return
        }
    }

    nonisolated static func edits(from data: PHAdjustmentData?) -> EditState? {
        guard let data, data.formatIdentifier == formatIdentifier, data.formatVersion == formatVersion else { return nil }
        return try? JSONDecoder().decode(EditState.self, from: data.data)
    }

    // MARK: Saving

    /// Hands `edits` of the working file `url` (decoded as `decoded`) to Photos as the photo's edit. For a Live
    /// Photo, with `still` false, the edit is applied to every frame of its motion as well.
    func save(_ url: URL, decoded: DecodedImage, edits: EditState, keepLive: Bool) async throws {
        guard let photo = photo(for: url) else { return }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photo.assetID], options: nil).firstObject else {
            throw Failure.notFound(url.named.lastPathComponent)
        }
        let input = try await Self.editingInput(for: asset)
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: Self.formatIdentifier, formatVersion: Self.formatVersion,
                                                 data: try JSONEncoder().encode(edits))
        if photo.isLive && keepLive {
            try await Self.renderLive(input: input, output: output, edits: edits, still: decoded)
        } else {
            try await Task.detached(priority: .userInitiated) {
                try await MaskStore.shared.prepare(edits, for: decoded)
                guard let rendered = EditRenderer.shared.renderSync(decoded, edits: edits, maxDimension: nil) else {
                    throw ImageWriteError.finalizeFailed
                }
                let type = output.supportedRenderedContentTypes.contains(.heic) ? UTType.heic : UTType.jpeg
                let file = try output.renderedContentURL(for: type)
                try ImageWriter.write(rendered.image, to: file, format: type == .heic ? .heic : .jpeg, quality: 0.93,
                                      sourceProperties: decoded.properties, metadata: .keepAll)
            }.value
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).contentEditingOutput = output
        }
        photos[url.standardizedFileURL]?.savedEdits = edits
        await noteVersion(url)
        Self.keepFiles(of: edits)
    }

    /// Files in Application Support (backgrounds, Extend fills, removal patches, selections) that edits saved to
    /// Photos refer to: kept when those stores are cleaned up at launch, so the edits open with their settings again.
    nonisolated static var keptFiles: Set<String> { Set(UserDefaults.standard.stringArray(forKey: PrefKey.photosEditFiles) ?? []) }

    nonisolated static func keepFiles(of e: EditState) {
        var paths = (e.removals?.map(\.path) ?? []) + (e.localAdjustments?.map(\.mask) ?? [])
        if let path = e.extendFill?.path { paths.append(path) }
        if case .image(let path, _) = e.background { paths.append(path) }
        if case .object(let id) = e.cutout { paths.append(SelectionStore.cutoutURL(id).path) }
        guard !paths.isEmpty else { return }
        Prefs.set(keptFiles.union(paths).sorted(), PrefKey.photosEditFiles)
    }

    /// Takes this app's edit off the photo in Photos (all of its edits were removed here).
    func revertToOriginal(_ url: URL) async throws {
        guard let photo = photo(for: url) else { return }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photo.assetID], options: nil).firstObject else {
            throw Failure.notFound(url.named.lastPathComponent)
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).revertAssetContentToOriginal()
        }
        photos[url.standardizedFileURL]?.savedEdits = nil
        await noteVersion(url)
    }

    /// Every frame of the Live Photo (and its still) through the edits that hold for every frame.
    private static func renderLive(input: PHContentEditingInput, output: PHContentEditingOutput, edits: EditState,
                                   still: DecodedImage) async throws {
        guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw Failure.unreadable }
        let orientation = context.orientation
        let upright = Self.inverse(orientation)
        // A key photo chosen here is the still: the picture as it's shown here (Photos lines up the motion itself).
        // So is a drawn one (Pencil Sketch): as a frame it would be drawn smaller, with other strokes.
        var keyStill: CIImage?
        if edits.keyPhoto != nil || edits.shown.filter.isArtistic {
            keyStill = try await Task.detached(priority: .userInitiated) {
                try await MaskStore.shared.prepare(edits, for: still)
                guard let rendered = EditRenderer.shared.renderSync(still, edits: edits, maxDimension: nil) else {
                    throw ImageWriteError.finalizeFailed
                }
                return CIImage(cgImage: rendered.image)
            }.value
        }
        let key = keyStill
        context.frameProcessor = { frame, _ in
            let image = frame.image.oriented(orientation)
            let edited = EditRenderer.shared.applyToFrame(image, edits: edits, still: still, renderScale: frame.renderScale)
            if frame.type == .photo, let key {
                // (In the place, and at the size, the still itself would have come out.)
                let r = edited.extent
                let placed = key.transformed(by: CGAffineTransform(translationX: -key.extent.minX, y: -key.extent.minY)
                    .concatenating(CGAffineTransform(scaleX: r.width / key.extent.width, y: r.height / key.extent.height))
                    .concatenating(CGAffineTransform(translationX: r.minX, y: r.minY)))
                return placed.oriented(upright)
            }
            return edited.oriented(upright)
        }
        try await context.saveLivePhoto(to: output)
    }

    /// The orientation that undoes `o`.
    nonisolated static func inverse(_ o: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        switch o {
        case .right: .left
        case .left: .right
        default: o   // the rest undo themselves
        }
    }

    /// Edits a Live Photo's motion can't take: they're for one picture (a cutout, a background, Extend,
    /// removed objects, objects adjusted on their own).
    nonisolated static func stillOnly(_ e: EditState) -> Bool {
        e.cutout != nil || e.background != nil || e.cropExtendsBeyondImage || e.removals != nil || e.shown.localAdjustments != nil
    }
}
