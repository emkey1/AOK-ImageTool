import AppKit
import PhotosUI

extension ViewerModel {
    // MARK: - Photos library (File ▸ Open from Photos…)

    /// File ▸ Open from Photos…: picks photos in the library to browse and edit here (see `PhotosLibrary`).
    func openFromPhotos() {
        presentPhotosPicker { [weak self] ids in self?.openLibraryPhotos(ids) }
    }

    /// File ▸ Import from Photos…: photos picked in the library are copied into a folder as ordinary files (the
    /// one imported into last, or another), which then opens. Edits then belong to the files, not to Photos.
    func importFromPhotos() {
        presentPhotosPicker { [weak self] ids in self?.chooseImportFolder(for: ids) }
    }

    private func chooseImportFolder(for ids: [String]) {
        guard !ids.isEmpty else { return }
        let photos = ids.count == 1 ? "the photo" : "\(ids.count) photos"
        guard let last = Prefs.lastImportFolder else { return chooseOtherImportFolder(for: ids) }
        let alert = NSAlert()
        alert.messageText = "Import \(photos) into “\(last.lastPathComponent)”?"
        alert.informativeText = "They're copied there as ordinary files: \((last.path as NSString).abbreviatingWithTildeInPath). This is the folder you imported into last."
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Cancel")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.importLibraryPhotos(ids, into: last)
            case .alertSecondButtonReturn: self?.chooseOtherImportFolder(for: ids)
            default: break
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    private func chooseOtherImportFolder(for ids: [String]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Import Here"
        panel.message = ids.count == 1 ? "Choose the folder to import the photo into." : "Choose the folder to import \(ids.count) photos into."
        panel.directoryURL = Prefs.lastImportFolder ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.importLibraryPhotos(ids, into: folder)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    private func importLibraryPhotos(_ ids: [String], into folder: URL) {
        Prefs.set(folder.standardizedFileURL.path, PrefKey.lastImportFolder)
        showToast(ids.count == 1 ? "Importing the photo from Photos…" : "Importing \(ids.count) photos from Photos…", systemImage: "square.and.arrow.down")
        let report: @Sendable (Int, Int) -> Void = { [weak self] i, n in
            let model = self
            guard n > 1 else { return }
            Task { @MainActor in model?.showToast("Importing photo \(i + 1) of \(n) from Photos…", systemImage: "square.and.arrow.down") }
        }
        Task {
            do {
                let made = try await PhotosLibrary.shared.importPhotos(ids, into: folder, progress: report)
                guard let first = made.first else { return dismissToast() }
                openFolder(folder.standardizedFileURL, selecting: first.standardizedFileURL)
                showToast(made.count == 1 ? "Imported “\(first.lastPathComponent)” into “\(folder.lastPathComponent)”"
                          : "Imported \(made.count) photos into “\(folder.lastPathComponent)”", systemImage: "square.and.arrow.down")
            } catch {
                dismissToast()
                showError("Couldn't import from Photos", error)
            }
        }
    }

    /// Photos' picker in a sheet, after asking for access to the library; `done` gets the photos picked.
    private func presentPhotosPicker(_ done: @escaping ([String]) -> Void) {
        Task {
            do {
                try await PhotosLibrary.requestAccess()
            } catch {
                return showError("Couldn't open Photos", error)
            }
            guard let host = window?.contentViewController else { return }
            var config = PHPickerConfiguration(photoLibrary: .shared())
            config.selectionLimit = 0
            config.filter = .any(of: [.images, .livePhotos])
            let picker = PHPickerViewController(configuration: config)
            let delegate = PhotosPickerDelegate { [weak self] ids in
                self?.photosPickerDelegate = nil
                done(ids)
            }
            picker.delegate = delegate
            photosPickerDelegate = delegate
            // The picker doesn't size itself in a sheet (it shrinks to its toolbar): most of the window.
            let bounds = host.view.bounds.size
            let size = NSSize(width: max(760, bounds.width * 0.85), height: max(560, bounds.height * 0.85))
            picker.preferredContentSize = size
            picker.view.setFrameSize(size)
            host.presentAsSheet(picker)
        }
    }

    private func openLibraryPhotos(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        showToast(ids.count == 1 ? "Getting the photo from Photos…" : "Getting \(ids.count) photos from Photos…", systemImage: "photo.on.rectangle")
        let report: @Sendable (Int, Int) -> Void = { [weak self] i, n in
            let model = self
            guard n > 1 else { return }
            Task { @MainActor in model?.showToast("Getting photo \(i + 1) of \(n) from Photos…", systemImage: "photo.on.rectangle") }
        }
        Task {
            do {
                let opened = try await PhotosLibrary.shared.open(assetIDs: ids, progress: report)
                guard let first = opened.files.first else { return dismissToast() }
                for (url, e) in opened.edits { setEditsDictionary(url, e) }
                openFolder(opened.folder, selecting: first, restrictedTo: Set(opened.files))
                dismissToast()
            } catch {
                dismissToast()
                showError("Couldn't open the photos from Photos", error)
            }
        }
    }

    // MARK: Saved or not

    /// Whether `url` has changes that aren't saved: any edits to a file; for a photo from the library, edits
    /// that differ from the ones in Photos.
    func isUnsaved(_ url: URL) -> Bool {
        // (A window that doesn't list a photo in the library hasn't its saved edit either.)
        if PhotosCatalog.isItem(url), !libraryEditsTaken.contains(url) { return edits[url] != nil }
        if let photo = PhotosLibrary.shared.photo(for: url) {
            return (edits[url] ?? .identity) != (photo.savedEdits ?? .identity)
        }
        return edits[url] != nil
    }

    /// Whether File ▸ Save has something to do: edits, or a photo from Photos whose saved edits were all taken off here
    /// (saving that puts the original back in Photos).
    var canSave: Bool {
        guard objectSession == nil, let url = currentURL else { return false }
        return !currentEdits.isIdentity || isUnsaved(url)
    }

    var unsavedURLs: [URL] {
        var urls = Set(edits.keys)
        if libraryPlace != nil {
            urls.formUnion(libraryEditsTaken)
        } else {
            for item in allItems where PhotosLibrary.shared.photo(for: item.url)?.savedEdits != nil { urls.insert(item.url) }
        }
        // (Edits to files of a folder this window was on before are kept, and come back with it: they aren't this
        // window's to warn about, save or discard. Those to a photo from Photos would be lost, wherever it is.)
        return urls.filter { (PhotosRoundTrip.isFromPhotos($0) || belongsHere($0)) && isUnsaved($0) }.sorted { $0.path < $1.path }
    }

    /// Lists the unsaved edits: here, or where the photos from Photos are whose edits would be lost.
    func showUnsaved() {
        let listed = Set(allItems.map(\.url))
        if let away = unsavedURLs.first(where: { PhotosRoundTrip.isFromPhotos($0) && !listed.contains($0) }) {
            openFolder(PhotosCatalog.isItem(away) ? PhotosCatalog.root : away.deletingLastPathComponent(), selecting: away)
        }
        flagFilter = .edited
        viewMode = .grid
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Saving to Photos

    /// Save for a photo from the library: the edit goes to Photos. Taking every edit away reverts the photo
    /// to its original there.
    func saveToPhotos(url: URL, decoded d: DecodedImage, edits e: EditState) {
        guard let photo = PhotosLibrary.shared.photo(for: url) else { return }
        guard isUnsaved(url) else { return showToast("No changes to save", systemImage: "checkmark.circle") }
        // What a Photos edit can't hold, as Save can't write it over a file either.
        if !e.isIdentity, d.isAnimated || d.isReduced || e.hasTransparency {
            let why = d.isAnimated ? "Photos would keep only the animation's first frame."
                : d.isReduced ? "This photo is too large to edit at full size here, so the edit would make it smaller."
                : "Photos can't keep a see-through background: add a background first, or keep it see-through in a copy."
            alert = AlertInfo(title: "This edit can't be saved back to Photos", message: why + " Export a copy instead, and add it to Photos.")
            return
        }
        if photo.isLive && PhotosLibrary.stillOnly(e) {
            let alert = NSAlert()
            alert.messageText = "Save the Live Photo as a still photo?"
            alert.informativeText = "A removed background, removed objects, Extend and objects adjusted on their own are for a single picture, so the photo would be saved without its motion."
            alert.addButton(withTitle: "Save as Still")
            alert.addButton(withTitle: "Cancel")
            let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                if response == .alertFirstButtonReturn { self?.performPhotosSave(url: url, decoded: d, edits: e, keepLive: false) }
            }
            if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
            return
        }
        performPhotosSave(url: url, decoded: d, edits: e, keepLive: true)
    }

    private func performPhotosSave(url: URL, decoded d: DecodedImage, edits e: EditState, keepLive: Bool) {
        let live = PhotosLibrary.shared.photo(for: url)?.isLive == true && keepLive
        showToast(live ? "Saving to Photos, every frame of the Live Photo…" : "Saving to Photos…", systemImage: "photo.on.rectangle")
        Task {
            do {
                try await savePhoto(url, decoded: d, edits: e, keepLive: keepLive)
                showToast(e.isIdentity ? "Back to the original in Photos" : "Saved to Photos (Revert to Original there undoes it)",
                          systemImage: "photo.on.rectangle")
            } catch {
                dismissToast()
                showError("Couldn't save “\(url.named.lastPathComponent)” to Photos", error)
            }
        }
    }

    /// Saves to Photos, the image blocked from editing meanwhile.
    func savePhoto(_ url: URL, decoded d: DecodedImage, edits e: EditState, keepLive: Bool) async throws {
        savingURLs.insert(url)
        defer {
            savingURLs.remove(url)
            window?.isDocumentEdited = hasUnsavedEdits
        }
        if e.isIdentity {
            try await PhotosLibrary.shared.revertToOriginal(url)
        } else {
            try await PhotosLibrary.shared.save(url, decoded: d, edits: e, keepLive: keepLive)
        }
    }
}

/// Hands the photos chosen in Photos' picker on, and closes it.
final class PhotosPickerDelegate: NSObject, PHPickerViewControllerDelegate {
    private let done: ([String]) -> Void

    init(done: @escaping ([String]) -> Void) {
        self.done = done
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.presentingViewController?.dismiss(picker)
        done(results.compactMap(\.assetIdentifier))
    }
}
