import AppKit
import CoreTransferable
import UniformTypeIdentifiers

/// The Photos library opened as a folder (see `PhotosCatalog`).
extension ViewerModel {
    /// The folder of the library this window is on, if it's on the library.
    var libraryPlace: PhotosCatalog.Place? { restrictedTo == nil ? folderURL.flatMap(PhotosCatalog.place) : nil }

    /// File ▸ Open Photos Library (or one of its albums, by its folder's URL), after asking for access to it.
    func openPhotosLibrary(_ folder: URL = PhotosCatalog.root, selecting: URL? = nil, inGrid: Bool = true) {
        Task {
            do {
                try await PhotosLibrary.requestAccess()
            } catch {
                return showError("Couldn't open the Photos library", error)
            }
            openFolder(folder, selecting: selecting)
            if inGrid { viewMode = .grid }
        }
    }

    /// Go ▸ Enclosing Folder, and Next or Previous Folder, in the library.
    func openLibraryParent() {
        guard let folder = folderURL, let place = libraryPlace else { return }
        Task {
            guard let parent = await Task.detached(operation: { PhotosCatalog.shared.parent(of: place) }).value, folderURL == folder else {
                return NSSound.beep()
            }
            openFolder(parent.url, selecting: nil)
        }
    }

    func openLibrarySibling(_ delta: Int) {
        guard let folder = folderURL, let place = libraryPlace else { return }
        Task {
            let siblings = await Task.detached(operation: {
                PhotosCatalog.shared.parent(of: place).map { PhotosCatalog.shared.folders(in: $0.place) } ?? []
            }).value
            guard folderURL == folder, let i = siblings.firstIndex(where: { $0.place == place }), siblings.indices.contains(i + delta) else {
                return NSSound.beep()
            }
            openFolder(siblings[i + delta].url, selecting: nil)
            showToast(siblings[i + delta].title, systemImage: siblings[i + delta].icon)
        }
    }

    /// Something changed in the library: photos edited elsewhere are read again, and the list with them.
    func libraryDidChange() {
        Task {
            _ = await PhotosLibrary.shared.dropChangedFiles()
            libraryRevision += 1
            rescan()
        }
    }

    // MARK: Edits that come with a photo

    /// Edits made here before, of listed photos whose files have been made since: from another window that has them
    /// (with what's changed there), else as they were saved.
    func takeLibraryEdits() {
        let new = PhotosLibrary.shared.libraryFiles.filter { !libraryEditsTaken.contains($0) }
        guard !new.isEmpty, !allItems.isEmpty else { return }
        let listed: Set<URL> = new.count < 8 ? Set(new.filter { url in allItems.contains { $0.url == url } })
                                             : Set(new).intersection(allItems.map(\.url))
        for url in listed {
            let other = ViewerRegistry.shared.all.first { $0 !== self && $0.libraryEditsTaken.contains(url) }
            libraryEditsTaken.insert(url)
            guard edits[url] == nil, let e = other.map({ $0.edits[url] }) ?? PhotosLibrary.shared.photo(for: url)?.savedEdits else { continue }
            takeEdits(e, for: url)
        }
    }

    func forgetLibraryEdits(_ url: URL) {
        libraryEditsTaken.remove(url)
        takeEdits(nil, for: url)
    }

    // MARK: Files for photos that have none yet

    /// Does `action` once every one of `urls` that's a photo in the library has its file: at once if they have (as for
    /// anything that is a file), else after getting them.
    func withFiles(_ urls: [URL], _ action: @escaping () -> Void) {
        let missing = urls.filter { PhotosCatalog.isItem($0) && !PhotosLibrary.shared.hasFile($0) }
        guard !missing.isEmpty else { return action() }
        PhotosLibrary.shared.pin(urls)
        Task {
            do {
                for (i, url) in missing.enumerated() {
                    showToast(missing.count == 1 ? "Getting the photo from Photos…" : "Getting photo \(i + 1) of \(missing.count) from Photos…",
                              systemImage: "photo.on.rectangle")
                    try await PhotosLibrary.shared.ensureFile(url)
                }
                dismissToast()
                action()
            } catch {
                dismissToast()
                showError("Couldn't get the photos from Photos", error)
            }
        }
    }

    /// Files to hand to another app, for pictures wherever they are: a file is itself; a photo in the library, a file
    /// of it as it looks in Photos.
    func withSharedFiles(_ urls: [URL], _ action: @escaping ([URL]) -> Void) {
        guard urls.contains(where: PhotosCatalog.isItem) else { return action(urls) }
        withFiles(urls) { [weak self] in
            Task {
                do {
                    var files: [URL] = []
                    for url in urls { files.append(try await PhotosLibrary.shared.sharedFile(for: url)) }
                    action(files)
                } catch {
                    self?.showError("Couldn't get the photos from Photos", error)
                }
            }
        }
    }

    /// Copy To…, from the library: as File ▸ Import from Photos… copies them.
    func copyLibraryPhotos(_ urls: [URL], to folder: URL) {
        let ids = urls.compactMap(PhotosCatalog.assetID)
        let report: @Sendable (Int, Int) -> Void = { [weak self] i, n in
            let model = self
            Task { @MainActor in
                model?.showToast(n == 1 ? "Copying the photo from Photos…" : "Copying photo \(i + 1) of \(n) from Photos…", systemImage: "doc.on.doc")
            }
        }
        Task {
            do {
                let made = try await PhotosLibrary.shared.importPhotos(ids, into: folder, progress: report)
                showToast("Copied \(made.count) image\(made.count == 1 ? "" : "s") to \(folder.lastPathComponent)", systemImage: "doc.on.doc",
                          actionTitle: "Show") { NSWorkspace.shared.activateFileViewerSelecting(made) }
            } catch {
                dismissToast()
                showError("Couldn't copy the photos from Photos", error)
            }
        }
    }

    // MARK: Favorites and stars

    /// In the library a pick is a favorite, kept by Photos. (It has nothing like a reject.)
    func setLibraryFlag(_ flag: Flag, for urls: [URL]) {
        guard flag != .reject else {
            return showToast("Photos has favorites, but no rejects", systemImage: "heart.slash")
        }
        let favorite = flag == .pick
        let text = urls.count == 1 ? (favorite ? "Added to Favorites in Photos" : "Removed from Favorites in Photos")
                                   : (favorite ? "Added \(urls.count) photos to Favorites" : "Removed \(urls.count) photos from Favorites")
        changeInLibrary(urls, favorite: favorite, rating: nil, title: "Couldn't change the favorites", done: text,
                        systemImage: favorite ? "heart.fill" : "heart.slash") { $0.flag = flag }
        if flagFilter == .all, Prefs.advanceAfterFlag, viewMode == .viewer, urls.count == 1, favorite { step(1, wrap: false) }
    }

    /// Photos keeps whole stars, from macOS 27.
    static var libraryHasRatings: Bool {
        if #available(macOS 27, *) { true } else { false }
    }

    func setLibraryRating(_ rating: Double, for urls: [URL]) {
        guard Self.libraryHasRatings else {
            alert = AlertInfo(title: "Photos doesn't keep star ratings", message: "It does from macOS 27 on. Here, P makes a photo a favorite.")
            return
        }
        let stars = Int(rating.rounded(.down))
        changeInLibrary(urls, favorite: nil, rating: stars, title: "Couldn't rate in Photos",
                        done: stars == 0 ? "Rating removed in Photos" : "Rated \(starsText(Double(stars))) in Photos",
                        systemImage: stars == 0 ? "star.slash" : "star.fill") { $0.rating = Double(stars) }
    }

    /// Shown at once, in every window, and put back if Photos doesn't take it.
    private func changeInLibrary(_ urls: [URL], favorite: Bool?, rating: Int?, title: String, done: String, systemImage: String,
                                 _ change: @escaping (inout ImageItem) -> Void) {
        func show(_ change: (URL, inout ImageItem) -> Void) {
            for model in ViewerRegistry.shared.all {
                for url in urls { model.updateItem(url) { change(url, &$0) } }
                if model.flagFilter != .all || model.sortKey == .rating { model.applySortAndFilter() }
            }
        }
        let chosen = Set(urls)
        let before = Dictionary(allItems.filter { chosen.contains($0.url) }.map { ($0.url, ($0.flag, $0.rating)) }, uniquingKeysWith: { a, _ in a })
        show { change(&$1) }
        showToast(done, systemImage: systemImage)
        Task {
            do {
                try await PhotosCatalog.shared.reader.change(urls.compactMap(PhotosCatalog.assetID), favorite: favorite, rating: rating)
            } catch {
                show { url, item in if let old = before[url] { (item.flag, item.rating) = old } }
                dismissToast()
                showError(title, error)
            }
        }
    }
}

/// A picture dragged or shared to another app: its file, made when it's asked for if it's a photo in the library.
struct SharedPicture: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { SentTransferredFile(try await PhotosLibrary.shared.sharedFile(for: $0.url)) }
    }

    /// For dragging: a file's own URL, or a promise of the photo's file.
    static func provider(for url: URL) -> NSItemProvider {
        guard PhotosCatalog.isItem(url) else { return NSItemProvider(object: url as NSURL) }
        let provider = NSItemProvider()
        provider.suggestedName = url.deletingPathExtension().lastPathComponent
        // (A type of its own, by its name: dropped in a folder, it's given that type's extension.)
        let type = UTType(filenameExtension: url.pathExtension) ?? .image
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            Task { @MainActor in
                do {
                    completion(try await PhotosLibrary.shared.sharedFile(for: url), false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }
}
