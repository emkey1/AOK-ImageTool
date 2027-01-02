import AppKit
import Photos
import UniformTypeIdentifiers

/// The Photos library opened as a folder (File ▸ Open Photos Library): its photos are the folder's pictures, and its
/// albums and folders of albums the folders in it.
///
/// A photo isn't a file, and everything here works on files. So each has a file URL of its own that's always the same
/// (in `PhotosLibrary.folder`, with the files of File ▸ Open from Photos…, which the rest of the app already knows belong
/// to Photos), and its file is made there only once something needs it: `PhotosLibrary.ensureFile`. Listing the
/// library reads none of its pictures, and the thumbnails are Photos' own.
nonisolated final class PhotosCatalog: @unchecked Sendable {
    static let shared = PhotosCatalog()

    /// A folder of the library.
    enum Place: Hashable, Sendable {
        case all
        case smart(Smart)
        /// An album, and a folder of albums, by Photos' identifier.
        case album(String)
        case list(String)
    }

    /// The albums Photos keeps by itself that hold pictures.
    enum Smart: String, CaseIterable, Sendable {
        case favorites, recentlyAdded, selfies, livePhotos, portraits, panoramas, screenshots, raw

        var title: String {
            switch self {
            case .favorites: "Favorites"
            case .recentlyAdded: "Recently Added"
            case .selfies: "Selfies"
            case .livePhotos: "Live Photos"
            case .portraits: "Portrait"
            case .panoramas: "Panoramas"
            case .screenshots: "Screenshots"
            case .raw: "RAW"
            }
        }

        var icon: String {
            switch self {
            case .favorites: "heart"
            case .recentlyAdded: "clock.arrow.circlepath"
            case .selfies: "person.crop.square"
            case .livePhotos: "livephoto"
            case .portraits: "cube"
            case .panoramas: "pano"
            case .screenshots: "camera.viewfinder"
            case .raw: "r.square"
            }
        }

        var subtype: PHAssetCollectionSubtype {
            switch self {
            case .favorites: .smartAlbumFavorites
            case .recentlyAdded: .smartAlbumRecentlyAdded
            case .selfies: .smartAlbumSelfPortraits
            case .livePhotos: .smartAlbumLivePhotos
            case .portraits: .smartAlbumDepthEffect
            case .panoramas: .smartAlbumPanoramas
            case .screenshots: .smartAlbumScreenshots
            case .raw: .smartAlbumRAW
            }
        }
    }

    /// A folder in the sidebar.
    struct Folder: Hashable, Sendable {
        let place: Place
        let title: String

        var url: URL { PhotosCatalog.url(of: place, title: title) }

        var icon: String {
            switch place {
            case .all: "photo.on.rectangle.angled"
            case .smart(let smart): smart.icon
            case .album: "rectangle.stack"
            case .list: "folder"
            }
        }
    }

    /// What's listed of a photo.
    struct Record: Sendable {
        let id: String
        /// What it is, where Photos says (macOS 26).
        var type: UTType?
        let created: Date?
        var modified: Date?
        var added: Date?
        var isFavorite = false
        /// Stars, where Photos has them (macOS 27).
        var rating = 0.0
        let pixelSize: CGSize
        var isLive = false
    }

    // MARK: URLs

    static let rootName = "Photos Library"
    static let root = PhotosLibrary.folder.appendingPathComponent(rootName, isDirectory: true).standardizedFileURL
    private static let itemsPrefix = root.appendingPathComponent("Photos", isDirectory: true).path + "/"

    /// (Photos' identifiers have slashes in them: "…/L0/001".)
    private static func key(_ id: String) -> String {
        String(decoding: id.utf8.map { $0 == UInt8(ascii: "/") ? UInt8(ascii: "~") : $0 }, as: UTF8.self)
    }
    private static func id(_ key: String) -> String { key.replacingOccurrences(of: "~", with: "/") }

    /// A name as a file's: no slashes, and not one that means something in a path.
    static func fileName(_ name: String, else fallback: String) -> String {
        let name = name.replacingOccurrences(of: "/", with: ":").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "." || name == ".." ? fallback : name
    }

    static func url(of place: Place, title: String) -> URL {
        let parts: [String] = switch place {
        case .all: []
        case .smart(let smart): ["Collections", smart.rawValue, smart.title]
        case .album(let id): ["Albums", key(id), fileName(title, else: "Untitled Album")]
        case .list(let id): ["Folders", key(id), fileName(title, else: "Untitled Folder")]
        }
        return parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }.standardizedFileURL
    }

    /// The folder of the library `url` stands for (nil for anything else, a photo in it included).
    static func place(of url: URL) -> Place? {
        let path = url.standardizedFileURL.path
        if path == root.path { return .all }
        guard path.hasPrefix(root.path + "/") else { return nil }
        let parts = path.dropFirst(root.path.count + 1).split(separator: "/").map(String.init)
        guard parts.count == 3 else { return nil }
        switch parts[0] {
        case "Collections": return Smart(rawValue: parts[1]).map(Place.smart)
        case "Albums": return .album(id(parts[1]))
        case "Folders": return .list(id(parts[1]))
        default: return nil
        }
    }

    static func isFolder(_ url: URL) -> Bool { place(of: url) != nil }

    /// (Without the photo's name, which takes Photos a while to look up for a whole library: see `name(of:)`.)
    static func itemURL(id: String, type: UTType?) -> URL {
        itemURL(id: id, file: fileName(type))
    }

    private static func itemURL(id: String, file: String) -> URL {
        URL(fileURLWithPath: itemsPrefix + key(id) + "/" + file, isDirectory: false)
    }

    private static func fileName(_ type: UTType?) -> String { "Photo." + (type?.preferredFilenameExtension ?? "heic") }

    /// The file URL of a photo in the library opened as a folder. (Not one of File ▸ Open from Photos….)
    static func isItem(_ url: URL) -> Bool { url.path.hasPrefix(itemsPrefix) }

    static func assetID(of url: URL) -> String? {
        guard isItem(url) else { return nil }
        return url.path.dropFirst(itemsPrefix.count).split(separator: "/").first.map { id(String($0)) }
    }

    // MARK: What's in it

    private let lock = NSLock()
    private var source: any PhotosSource = PhotoKitSource()
    private var sizes: [String: CGSize] = [:]
    private var bytes: [String: Int64] = [:]
    /// The names the photos came with, as far as they've been read (they don't change).
    private var names: [String: String] = [:]
    /// What each photo's URL ends in: as it was first listed, whatever it's turned into since (its edits go by its URL).
    private var files: [String: String] = [:]
    private var namesLoaded = false
    private var unsavedNames = 0
    private let nameLimiter = AsyncLimiter(3)
    /// One window at a time reads them all (another then finds them read).
    private let allNamesLimiter = AsyncLimiter(1)

    #if DEBUG
    /// The self-test's stand-in for the library, so it never reads the user's (nil: the library again).
    func useForTesting(_ stand: (any PhotosSource)?) {
        lock.withLock {
            source = stand ?? PhotoKitSource()
            sizes = [:]
            bytes = [:]
            names = [:]
            files = [:]
            namesLoaded = true
        }
    }
    #endif

    var reader: any PhotosSource { lock.withLock { source } }

    /// Whether it's the self-test's stand-in (no access to ask for).
    var isStandIn: Bool { !(reader is PhotoKitSource) }

    /// The pictures in a folder of the library. `recursive`: with a folder of albums, what's in its albums. `named`: with
    /// the names read so far (else none: they're looked up as they're shown).
    func items(in place: Place, recursive: Bool, named: Bool) -> [ImageItem] {
        if named { loadNames() }
        let records = reader.photos(in: place, recursive: recursive)
        let (known, names, files) = lock.withLock {
            for r in records {
                sizes[r.id] = r.pixelSize
                if files[r.id] == nil { files[r.id] = Self.fileName(r.type) }
            }
            return (bytes, named ? self.names : [:], files)
        }
        return records.map { r in
            var item = ImageItem(url: Self.itemURL(id: r.id, file: files[r.id] ?? "Photo.heic"), name: names[r.id] ?? "", contentType: r.type ?? .image,
                                 fileSize: known[r.id] ?? 0, creationDate: r.created, modificationDate: r.modified,
                                 flag: r.isFavorite ? .pick : .none)   // (a pick is a favorite here)
            item.rating = r.rating
            item.dateTaken = r.created
            item.dateAdded = r.added
            item.pixelCount = Int(r.pixelSize.width * r.pixelSize.height)
            return item
        }
    }

    // MARK: Names
    //
    // Photos gives a photo's name only with a call to its service for each (on macOS 27 too, asked for with the list):
    // minutes for a big library. So photos are listed without, and the names read are kept, here and on disk.

    /// The name a photo of the library came with (IMG_1234.HEIC), if it's been read.
    func name(of url: URL) -> String? {
        Self.assetID(of: url).flatMap { id in lock.withLock { names[id] } }
    }

    /// Reads it if need be (nil if that's called off meanwhile).
    @concurrent
    func readName(_ url: URL) async -> String? {
        guard let id = Self.assetID(of: url) else { return nil }
        loadNames()
        if let known = lock.withLock({ names[id] }) { return known }
        await nameLimiter.acquire()
        let read = Task.isCancelled ? [:] : reader.names(of: [id])
        await nameLimiter.release()
        note(read)
        return read[id]
    }

    /// Reads the names of all of these, telling how many there are so far.
    @concurrent
    func readNames(_ urls: [URL], progress: @Sendable (Int) -> Void) async -> [URL: String] {
        loadNames()
        await allNamesLimiter.acquire()
        let ids = urls.compactMap { url in Self.assetID(of: url).map { (url, $0) } }
        let known = lock.withLock { names }
        let missing = ids.map(\.1).filter { known[$0] == nil }
        var i = 0
        while i < missing.count, !Task.isCancelled {
            let some = Array(missing[i..<min(i + 500, missing.count)])
            note(reader.names(of: some))
            i += some.count
            progress(urls.count - missing.count + i)
        }
        saveNames()
        await allNamesLimiter.release()
        return lock.withLock { Dictionary(ids.compactMap { url, id in names[id].map { (url, $0) } }, uniquingKeysWith: { a, _ in a }) }
    }

    private func note(_ read: [String: String]) {
        guard !read.isEmpty else { return }
        let save = lock.withLock {
            names.merge(read) { _, new in new }
            unsavedNames += read.count
            return unsavedNames >= 2_000
        }
        if save { saveNames() }
    }

    private static let namesFile = PhotosLibrary.folder.deletingLastPathComponent().appendingPathComponent("Photos Names.plist")

    private func loadNames() {
        guard !lock.withLock({ namesLoaded }) else { return }
        let stored = (try? Data(contentsOf: Self.namesFile)).flatMap { try? PropertyListDecoder().decode([String: String].self, from: $0) } ?? [:]
        lock.withLock {
            guard !namesLoaded else { return }
            namesLoaded = true
            names.merge(stored) { now, _ in now }
        }
    }

    private func saveNames() {
        guard !isStandIn, let all = lock.withLock({ () -> [String: String]? in
            guard unsavedNames > 0 else { return nil }
            unsavedNames = 0
            return names
        }) else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? FileManager.default.createDirectory(at: Self.namesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoder.encode(all).write(to: Self.namesFile, options: .atomic)
    }

    func folders(in place: Place) -> [Folder] { reader.folders(in: place) }

    /// The folder `place` is in: the folder of albums an album is in, else the library itself (nil for that).
    func parent(of place: Place) -> Folder? {
        place == .all ? nil : reader.parent(of: place) ?? Folder(place: .all, title: Self.rootName)
    }

    /// The photo's width and height, as listed.
    func pixelSize(of url: URL) -> CGSize? {
        Self.assetID(of: url).flatMap { id in lock.withLock { sizes[id] } }
    }

    /// Its file's size, once there is one.
    func noteSize(of url: URL) -> Int64 {
        guard let id = Self.assetID(of: url),
              let n = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 else { return 0 }
        lock.withLock { bytes[id] = n }
        return n
    }

    /// The photo as it looks in Photos now, no bigger than `side`, from what's on this Mac (nothing is downloaded).
    /// `quick`: what Photos has ready, which may be small.
    @concurrent
    func picture(of url: URL, side: Int, quick: Bool = false) async -> CGImage? {
        guard let id = Self.assetID(of: url) else { return nil }
        return await reader.picture(id, side: side, quick: quick)
    }

    /// A small picture of any image the app lists: a file's own, or Photos' for a photo in the library.
    static func thumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
        guard isItem(url) else {
            return await Task.detached(priority: .userInitiated) { ImageDecoder.thumbnail(url: url, maxPixelSize: maxPixelSize) }.value
        }
        return await shared.picture(of: url, side: maxPixelSize)
    }
}

/// Where the library is read from: PhotoKit, or the self-test's stand-in.
nonisolated protocol PhotosSource: Sendable {
    func photos(in place: PhotosCatalog.Place, recursive: Bool) -> [PhotosCatalog.Record]
    func folders(in place: PhotosCatalog.Place) -> [PhotosCatalog.Folder]
    func parent(of place: PhotosCatalog.Place) -> PhotosCatalog.Folder?
    func picture(_ id: String, side: Int, quick: Bool) async -> CGImage?
    /// The names the photos came with (IMG_1234.HEIC), read one by one.
    func names(of ids: [String]) -> [String: String]
    /// When each photo's picture was last changed (edited, reverted); none for one that's gone.
    func versions(of ids: [String]) -> [String: Date?]
    /// Makes the photo's file at `file`. Without `network`, only from what's on this Mac. `downloading` is called if
    /// the original has to come from iCloud.
    func makeFile(_ id: String, at file: URL, network: Bool, downloading: (@Sendable () -> Void)?) async throws -> PhotosLibrary.Made
    /// Writes the photo as it looks now at `file`, its extension what it really is; gives where it put it.
    func writeCurrent(_ id: String, as file: URL) async throws -> URL
    func change(_ ids: [String], favorite: Bool?, rating: Int?) async throws
    /// Calls back when anything in the library changes, until what's returned is let go of.
    func watch(_ changed: @escaping @Sendable () -> Void) -> AnyObject?
}

nonisolated final class PhotoKitSource: PhotosSource, @unchecked Sendable {
    private let lock = NSLock()
    /// The photos listed, so that a thumbnail needs no further lookup. (Looked up one at a time, each is a blocking
    /// call to Photos' service.)
    private var assets: [String: PHAsset] = [:]

    private static func options() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = .typeUserLibrary
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.wantsIncrementalChangeDetails = false
        return options
    }

    func photos(in place: PhotosCatalog.Place, recursive: Bool) -> [PhotosCatalog.Record] {
        var found: [PHAsset] = []
        var seen: Set<String> = []
        func add(_ result: PHFetchResult<PHAsset>) {
            result.enumerateObjects { asset, _, _ in
                if seen.insert(asset.localIdentifier).inserted { found.append(asset) }
            }
        }
        switch place {
        case .all:
            add(PHAsset.fetchAssets(with: Self.options()))
        case .smart, .album:
            if let album = collection(place) { add(PHAsset.fetchAssets(in: album, options: Self.options())) }
        case .list(let id):
            guard recursive, let list = list(id) else { return [] }
            for album in albums(in: list) { add(PHAsset.fetchAssets(in: album, options: Self.options())) }
        }
        lock.withLock { for asset in found { assets[asset.localIdentifier] = asset } }
        return found.map { asset in
            var r = PhotosCatalog.Record(id: asset.localIdentifier, created: asset.creationDate, modified: asset.modificationDate,
                                         pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight))
            r.isFavorite = asset.isFavorite
            r.isLive = asset.mediaSubtypes.contains(.photoLive)
            if #available(macOS 26, *) {
                r.added = asset.addedDate
                r.type = asset.contentType
            }
            if #available(macOS 27, *) { r.rating = Double(asset.rating.rawValue) }
            return r
        }
    }

    func names(of ids: [String]) -> [String: String] {
        let found = ids.compactMap { id in asset(id).map { (id, $0) } }
        guard !found.isEmpty else { return [:] }
        let read = UnsafeMutableBufferPointer<String?>.allocate(capacity: found.count)
        read.initialize(repeating: nil)
        defer {
            read.deinitialize()
            read.deallocate()
        }
        nonisolated(unsafe) let out = read
        DispatchQueue.concurrentPerform(iterations: found.count) { i in
            autoreleasepool {
                let resources = PHAssetResource.assetResources(for: found[i].1)
                out[i] = (resources.first { $0.type == .photo } ?? resources.first)?.originalFilename
            }
        }
        // (One that has none won't have one later.)
        return Dictionary(zip(found, read).map { ($0.0, $1 ?? "Photo.heic") }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Albums

    private func collection(_ place: PhotosCatalog.Place) -> PHAssetCollection? {
        switch place {
        case .smart(let smart): PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: smart.subtype, options: nil).firstObject
        case .album(let id): PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        default: nil
        }
    }

    private func list(_ id: String) -> PHCollectionList? {
        PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func albums(in list: PHCollectionList) -> [PHAssetCollection] {
        var result: [PHAssetCollection] = []
        PHCollection.fetchCollections(in: list, options: nil).enumerateObjects { child, _, _ in
            if let album = child as? PHAssetCollection { result.append(album) }
            if let list = child as? PHCollectionList { result += self.albums(in: list) }
        }
        return result
    }

    private static func folder(_ collection: PHCollection) -> PhotosCatalog.Folder? {
        let title = collection.localizedTitle ?? ""
        if collection is PHCollectionList { return .init(place: .list(collection.localIdentifier), title: title.isEmpty ? "Untitled Folder" : title) }
        if collection is PHAssetCollection { return .init(place: .album(collection.localIdentifier), title: title.isEmpty ? "Untitled Album" : title) }
        return nil
    }

    func folders(in place: PhotosCatalog.Place) -> [PhotosCatalog.Folder] {
        var result: [PhotosCatalog.Folder] = []
        switch place {
        case .all:
            let one = Self.options()
            one.fetchLimit = 1
            // (Photos' own albums only when there's something in them.)
            for smart in PhotosCatalog.Smart.allCases {
                guard let album = collection(.smart(smart)), PHAsset.fetchAssets(in: album, options: one).count > 0 else { continue }
                result.append(.init(place: .smart(smart), title: smart.title))
            }
            PHCollectionList.fetchTopLevelUserCollections(with: nil).enumerateObjects { c, _, _ in
                if let folder = Self.folder(c) { result.append(folder) }
            }
        case .list(let id):
            guard let list = list(id) else { return [] }
            PHCollection.fetchCollections(in: list, options: nil).enumerateObjects { c, _, _ in
                if let folder = Self.folder(c) { result.append(folder) }
            }
        case .smart, .album:
            break
        }
        return result
    }

    func parent(of place: PhotosCatalog.Place) -> PhotosCatalog.Folder? {
        let inside: PHCollection? = switch place {
        case .album: collection(place)
        case .list(let id): list(id)
        default: nil
        }
        return inside.flatMap { PHCollectionList.fetchCollectionListsContaining($0, options: nil).firstObject }.flatMap(Self.folder)
    }

    // MARK: Pictures

    private func asset(_ id: String) -> PHAsset? {
        if let known = lock.withLock({ assets[id] }) { return known }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
        if let found { lock.withLock { assets[id] = found } }
        return found
    }

    @concurrent
    func picture(_ id: String, side: Int, quick: Bool) async -> CGImage? {
        guard let asset = asset(id) else { return nil }
        let ready = await request(asset, side: side, mode: .fastFormat)
        // (Big enough as it is, or all there is to show: most of a photo's life in the grid.)
        let whole = max(asset.pixelWidth, asset.pixelHeight)
        if quick || Task.isCancelled { return ready }
        if let ready, max(ready.width, ready.height) * 4 >= min(side, whole) * 3 { return ready }
        // (Asked for more than is on this Mac, Photos gives nothing, not something smaller: so then less is asked for.)
        for size in [side, 1024, 512] where size == side || size < side {
            if Task.isCancelled { return ready }
            if let ready, max(ready.width, ready.height) >= size { break }
            if let image = await request(asset, side: size, mode: .highQualityFormat) { return image }
        }
        return ready
    }

    private func request(_ asset: PHAsset, side: Int, mode: PHImageRequestOptionsDeliveryMode) async -> CGImage? {
        struct Box: @unchecked Sendable { let image: CGImage? }
        let options = PHImageRequestOptions()
        options.deliveryMode = mode   // (either way one callback)
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        let box = await withCheckedContinuation { (continuation: CheckedContinuation<Box, Never>) in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit,
                                                  options: options) { image, _ in
                continuation.resume(returning: Box(image: image?.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            }
        }
        return box.image
    }

    func versions(of ids: [String]) -> [String: Date?] {
        var result: [String: Date?] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            result.updateValue(asset.adjustmentTimestamp, forKey: asset.localIdentifier)
        }
        return result
    }

    @concurrent
    func makeFile(_ id: String, at file: URL, network: Bool, downloading: (@Sendable () -> Void)?) async throws -> PhotosLibrary.Made {
        // (As it is now, not as it was listed.)
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw PhotosLibrary.Failure.notFound(file.lastPathComponent)
        }
        return try await PhotosLibrary.makeFile(for: asset, network: network, downloading: downloading) { _ in file }
    }

    @concurrent
    func writeCurrent(_ id: String, as file: URL) async throws -> URL {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw PhotosLibrary.Failure.notFound(file.lastPathComponent)
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let now = resources.first(where: { $0.type == .fullSizePhoto }) ?? resources.first(where: { $0.type == .photo }) else {
            throw PhotosLibrary.Failure.unreadable
        }
        let ext = UTType(now.uniformTypeIdentifier)?.preferredFilenameExtension ?? file.pathExtension
        let target = file.deletingPathExtension().appendingPathExtension(ext)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try? FileManager.default.removeItem(at: target)
        try await PHAssetResourceManager.default().writeData(for: now, toFile: target, options: options)
        return target
    }

    func change(_ ids: [String], favorite: Bool?, rating: Int?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                guard asset.canPerform(.properties) else { return }
                let request = PHAssetChangeRequest(for: asset)
                if let favorite { request.isFavorite = favorite }
                if let rating, #available(macOS 27, *), let stars = PHAsset.Rating(rawValue: rating) { request.rating = stars }
            }
        }
    }

    func watch(_ changed: @escaping @Sendable () -> Void) -> AnyObject? { Observer(changed) }

    private final class Observer: NSObject, PHPhotoLibraryChangeObserver {
        private let changed: @Sendable () -> Void

        init(_ changed: @escaping @Sendable () -> Void) {
            self.changed = changed
            super.init()
            PHPhotoLibrary.shared().register(self)
        }

        deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

        func photoLibraryDidChange(_ change: PHChange) { changed() }
    }
}

/// Calls back on the main actor a moment after the library changes: once for a burst of changes, and no more often than
/// `spacing` (a big library takes a while to read, and Photos reports every photo iCloud brings).
final class PhotosWatcher {
    private var watch: AnyObject?
    private var debounce: Task<Void, Never>?
    private var lastCall: ContinuousClock.Instant?
    private let onChange: () -> Void
    var spacing: Duration = .zero

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard watch == nil else { return }
        watch = PhotosCatalog.shared.reader.watch { [weak self] in
            let watcher = self
            Task { @MainActor in watcher?.changed() }
        }
    }

    func stop() {
        watch = nil
        debounce?.cancel()
        debounce = nil
    }

    private func changed() {
        guard watch != nil, debounce == nil else { return }
        let now = ContinuousClock.now
        let wait = max(.seconds(1), lastCall.map { $0 + spacing - now } ?? .zero)
        debounce = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            debounce = nil
            lastCall = .now
            onChange()
        }
    }
}

nonisolated extension URL {
    /// The URL to take a picture's name from: for a photo in the Photos library opened as a folder, whose own URL hasn't
    /// it, one that ends in its name; any other is itself.
    var named: URL {
        guard PhotosCatalog.isItem(self), let name = PhotosCatalog.shared.name(of: self) else { return self }
        return deletingLastPathComponent().appendingPathComponent(PhotosCatalog.fileName(name, else: lastPathComponent), isDirectory: false)
    }
}
