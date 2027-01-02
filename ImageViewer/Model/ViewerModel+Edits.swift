import AppKit
import AVFoundation
import SwiftUI

nonisolated struct ExportOptions: Sendable {
    var format: ExportFormat = .jpeg
    var quality: Double = 0.88
    var maxDimension: Int?
    var metadata: MetadataPolicy = .keepAll
    var applyEdits = true
}

extension ViewerModel {
    // MARK: - Editing

    /// Applies a discrete edit (button press) with undo support.
    /// Changes the edits of `image` (the current image when nil: pass the image a slow operation started
    /// on, so its result doesn't land on whatever is showing when it finishes).
    func updateEdits(_ actionName: String, of image: URL? = nil, _ change: (inout EditState) -> Void) {
        guard let url = image ?? currentURL else { return }
        let old = edits[url] ?? .identity
        var new = old
        change(&new)
        guard new != old else { return }
        applyEdits(new, to: url, undoName: actionName, previous: old)
    }

    /// Live update for continuous controls (sliders). Pair with `commitEdits(from:actionName:)`.
    func previewEdits(_ change: (inout EditState) -> Void) {
        guard let url = currentURL, !savingURLs.contains(url) else { return }
        // (In Adjust Objects, its own until Done.)
        if objectSession?.url == url, var working = objectSession?.working {
            change(&working)
            objectSession?.working = working
            return refreshDisplay()
        }
        var state = edits[url] ?? .identity
        change(&state)
        setEditsDictionary(url, state.isIdentity ? nil : state)
        refreshDisplay()
        window?.isDocumentEdited = hasUnsavedEdits
    }

    /// Registers a single undo step for a completed slider drag.
    func commitEdits(from start: EditState, actionName: String) {
        guard let url = currentURL else { return }
        let current = edits[url] ?? .identity
        guard current != start else { return }
        registerEditUndo(url: url, restoring: start, redoState: current, name: actionName)
    }

    func applyEdits(_ new: EditState, to url: URL, undoName: String?, previous: EditState) {
        guard !savingURLs.contains(url) else {
            NSSound.beep()
            return
        }
        setEditsDictionary(url, new.isIdentity ? nil : new)
        if let undoName { registerEditUndo(url: url, restoring: previous, redoState: new, name: undoName) }
        if url == currentURL {
            refreshDisplay()
            refillExtensionIfNeeded()
        }
        window?.isDocumentEdited = hasUnsavedEdits
    }

    private func registerEditUndo(url: URL, restoring previous: EditState, redoState: EditState, name: String) {
        guard let undoManager else { return }
        let target = editUndoTargets[url] ?? EditUndoTarget()
        editUndoTargets[url] = target
        undoManager.registerUndo(withTarget: target) { [weak self] _ in
            guard let model = self else { return }
            if model.currentURL != url { model.select(url) }
            model.applyEdits(previous, to: url, undoName: name, previous: redoState)
        }
        undoManager.setActionName(name)
    }

    /// Once edits are in the file, undoing them would apply them again: forget that image's edit undos.
    private func dropEditUndos(for url: URL) {
        if let target = editUndoTargets.removeValue(forKey: url) { undoManager?.removeAllActions(withTarget: target) }
    }

    func rotate(clockwise: Bool) {
        updateEdits(clockwise ? "Rotate Right" : "Rotate Left") { $0.rotate(clockwise: clockwise) }
    }

    func flip(horizontal: Bool) {
        updateEdits(horizontal ? "Flip Horizontal" : "Flip Vertical") { $0.flip(horizontal: horizontal) }
    }

    func toggleAutoEnhance() {
        updateEdits("Auto Enhance") { $0.autoEnhance.toggle() }
    }

    /// File ▸ Revert All Edited Images…: every image in the folder with unsaved edits back to how it was (a photo
    /// from Photos, to what's saved there), after asking, as one step to undo.
    func revertAllEdits() {
        let listed = Set(allItems.map(\.url))
        let urls = unsavedURLs.filter { !savingURLs.contains($0) && listed.contains($0) }
        guard !urls.isEmpty else { return showToast("No unsaved edits", systemImage: "checkmark.circle") }
        let alert = NSAlert()
        alert.messageText = "Revert \(urls.count) image\(urls.count == 1 ? "" : "s") to how \(urls.count == 1 ? "it was" : "they were")?"
        alert.informativeText = "Their unsaved edits are taken off. Edit ▸ Undo puts them back."
        alert.addButton(withTitle: "Revert")
        alert.addButton(withTitle: "Cancel")
        let revert: () -> Void = { [weak self] in
            guard let self else { return }
            let name = "Revert All Edited Images"
            undoManager?.beginUndoGrouping()
            for url in urls {
                applyEdits(PhotosLibrary.shared.photo(for: url)?.savedEdits ?? .identity, to: url, undoName: name, previous: edits[url] ?? .identity)
            }
            undoManager?.endUndoGrouping()
            undoManager?.setActionName(name)
            showToast("Reverted \(urls.count) image\(urls.count == 1 ? "" : "s")", systemImage: "arrow.uturn.backward")
        }
        if let window {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { revert() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            revert()
        }
    }

    func revertEdits() {
        updateEdits("Revert to Original") { $0 = .identity }
    }

    func resetAdjustments() {
        updateEdits("Reset Adjustments") { $0.resetAdjustments() }
    }

    // MARK: - Copy and paste edits

    /// Edit ▸ Copy Edits: an image's light, color, detail and filter (the current one unless given), to paste
    /// onto others, in any window.
    func copyEdits(from image: URL? = nil) {
        guard let url = image ?? currentURL else { return }
        let copied = (edits[url] ?? .identity).adjustments
        guard !copied.isIdentity else { return showToast("No adjustments to copy", systemImage: "slider.horizontal.3") }
        EditClipboard.shared.adjustments = copied
        showToast("Copied edits", systemImage: "doc.on.doc")
    }

    /// Edit ▸ Paste Edits: the copied adjustments on the selected images (or `targets`), replacing theirs; each
    /// keeps its own crop, turn and retouching. One step to undo.
    func pasteEdits(to targets: [URL]? = nil) {
        guard let copied = EditClipboard.shared.adjustments else { return }
        let urls = (targets ?? actionTargets).filter { !savingURLs.contains($0) }
        guard !urls.isEmpty else { return }
        if urls.contains(where: { PhotosCatalog.isItem($0) && !PhotosLibrary.shared.hasFile($0) }) {
            return withFiles(urls) { [weak self] in self?.pasteEdits(to: urls) }
        }
        let changed = putAdjustments(copied, on: urls, undoName: "Paste Edits")
        guard changed > 0 else { return showToast(urls.count == 1 ? "It already has these edits" : "They already have these edits",
                                                  systemImage: "checkmark.circle") }
        showToast(changed == 1 ? "Pasted edits" : "Pasted edits to \(changed) images", systemImage: "doc.on.clipboard")
    }

    var canEdit: Bool {
        guard let url = currentURL else { return false }
        return decoded != nil && activeTool == nil && !savingURLs.contains(url)
    }

    /// Whether the toolbar's Crop button can open Crop, or close it: not while another tool is open. Crop opened
    /// over a tool puts it away with everything done in it and not yet kept (Clone & Heal's strokes, in December
    /// 2026: "recropping resets heals"), so that tool's Done or Cancel comes first, as for the menu and the C key.
    var canToggleCrop: Bool { decoded != nil && (activeTool == nil || activeTool == .crop) }

    /// The toolbar's Crop button, and the canvas menu's Crop…: opens Crop; from Crop, the toolbar's closes it.
    func toggleCrop(closing: Bool = true) {
        guard canToggleCrop, closing || activeTool == nil else { return }
        viewMode = .viewer
        activeTool = activeTool == .crop ? nil : .crop
    }

    // MARK: - Saving

    /// Writes the edits back into the original file (same format), keeping metadata.
    func save() {
        guard let url = currentURL, let d = decoded, d.url == url else { return }
        guard objectSession == nil else {
            return showToast("Finish Adjust Objects first: Done or Cancel", systemImage: "person.crop.rectangle")
        }
        guard !extendIsPending(for: url) else {
            showToast("Extend is still filling in the new area — try again in a moment", systemImage: "hourglass")
            return
        }
        let e = currentEdits
        if PhotosLibrary.shared.photo(for: url) != nil {
            return saveToPhotos(url: url, decoded: d, edits: e)
        }
        guard !e.isIdentity else {
            showToast("No changes to save", systemImage: "checkmark.circle")
            return
        }
        let fromPhotos = PhotosRoundTrip.isFromPhotos(url)
        guard let format = inPlaceFormat(for: d, edits: e) else {
            if fromPhotos {
                alert = AlertInfo(title: "This photo can't be saved back to Photos",
                                  message: "Photos handed over a file in a format AOK-ImageTool can't write (such as RAW). Export a copy instead, and add it to Photos.")
                return
            }
            showToast("This file can't be saved in place — choose an export format", systemImage: "square.and.arrow.up")
            exportRequest = ExportRequest(urls: [url])
            return
        }

        // A Live Photo whose edits are for the still alone (a removed object, a cutout, Extend…) is saved as a
        // still, its motion going to the Trash: asked every time, as it's more than the edit being saved.
        if !fromPhotos, LiveFiles.shared.looksLive(url), PhotosLibrary.stillOnly(e) {
            let alert = NSAlert()
            alert.messageText = "Save “\(url.named.lastPathComponent)” as a still photo?"
            alert.informativeText = "It's a Live Photo. A removed or new background, Extend, removed or changed objects, removed shadows or reflections, Clone & Heal and objects adjusted on their own are for a single picture, so it would be saved without its motion, which is moved to the Trash."
                + (Prefs.trashOriginalOnSave ? " The original still goes to the Trash too." : "")
            alert.addButton(withTitle: "Save as Still")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Export a Copy…")
            let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn: self.performSave(url: url, decoded: d, edits: e, format: format)
                case .alertThirdButtonReturn: self.exportRequest = ExportRequest(urls: [url])
                default: break
                }
            }
            if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
            return
        }

        // (Photos keeps the original: Revert to Original there undoes the edit, so there's nothing to confirm.)
        if Prefs.confirmOverwrite && !fromPhotos {
            let alert = NSAlert()
            alert.messageText = "Save changes to “\(url.named.lastPathComponent)”?"
            alert.informativeText = Prefs.trashOriginalOnSave
                ? "The edited image replaces the file. The original is moved to the Trash, so you can still recover it."
                : "The edited image replaces the original file. This can't be undone."
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Export a Copy…")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
            let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self else { return }
                if alert.suppressionButton?.state == .on { Prefs.setBool(false, PrefKey.confirmOverwrite) }
                switch response {
                case .alertFirstButtonReturn: self.performSave(url: url, decoded: d, edits: e, format: format)
                case .alertThirdButtonReturn: self.exportRequest = ExportRequest(urls: [url])
                default: break
                }
            }
            if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
        } else {
            performSave(url: url, decoded: d, edits: e, format: format)
        }
    }

    /// The format to write `d` back in, or nil when it can't be saved in place.
    func inPlaceFormat(for d: DecodedImage, edits e: EditState) -> ExportFormat? {
        // Not animations (one frame would replace them all) or images reduced to fit the display.
        guard let format = SupportedFormats.writableFormat(for: d.contentType),
              !d.isVector, d.pageCount == 1, !d.isAnimated, !d.isReduced,
              !(e.hasTransparency && !format.supportsAlpha)
        else { return nil }
        return format
    }

    private func performSave(url: URL, decoded d: DecodedImage, edits e: EditState, format: ExportFormat) {
        showToast("Saving…", systemImage: "arrow.down.doc")
        Task {
            do {
                try await writeEdits(url: url, decoded: d, edits: e, format: format)
                if PhotosRoundTrip.isFromPhotos(url) {
                    showToast("Saved to Photos (Revert to Original there undoes it)", systemImage: "photo.on.rectangle")
                } else {
                    showToast("Saved \(url.named.lastPathComponent)", systemImage: "checkmark.circle")
                }
            } catch {
                showError("Couldn't save “\(url.named.lastPathComponent)”", error)
            }
        }
    }

    /// Renders `e` at full resolution, replaces the file with it, then drops the saved edits.
    private func writeEdits(url: URL, decoded d: DecodedImage, edits e: EditState, format: ExportFormat) async throws {
        try await writeOver(url: url, decoded: d, edits: e, format: format)
    }

    /// Renders `e` at full resolution, passes that through `transform` (Colorize, Upscale… when they don't make
    /// copies), replaces the file with the result, then drops the edits that are now in it.
    ///
    /// A Live Photo (a still with its motion beside it) stays one: its motion is written again with the edits on
    /// every frame, and both take the place of the old pair. When the edits are for the still alone, or
    /// `transform` makes a new picture of it, the still is saved on its own and the motion is moved to the
    /// Trash (asked first: see `save`).
    func writeOver(url: URL, decoded d: DecodedImage, edits e: EditState, format: ExportFormat,
                   transform: (@Sendable (CGImage) async throws -> CGImage)? = nil) async throws {
        let trash = Prefs.trashOriginalOnSave
        savingURLs.insert(url)
        defer { savingURLs.remove(url) }
        let editWith = PhotosRoundTrip.isEditWithFile(url)
        let movie = editWith ? nil : await LiveFiles.shared.movie(for: url)
        let keepLive = movie != nil && transform == nil && !PhotosLibrary.stillOnly(e)
        // (A motion that couldn't take its old one's place once the still had: the save is done, and said.)
        let motionFailure: Error? = try await Task.detached(priority: .userInitiated) { () async throws -> Error? in
            try await MaskStore.shared.prepare(e, for: d)
            guard let output = EditRenderer.shared.renderSync(d, edits: e, maxDimension: nil) else {
                throw ImageWriteError.finalizeFailed
            }
            let image = try await transform?(output.image) ?? output.image
            if editWith {
                // Photos watches this file: write over it where it is (Photos keeps the original).
                try ImageWriter.overwrite(original: url, with: image, format: format, quality: 0.93, sourceProperties: d.properties)
                return nil
            }
            var motionFailure: Error?
            // The new file is a new file: keep its record of what it was made from (it may be a stacked copy).
            let source = ImageStacks.source(of: url)
            if keepLive, let movie, let m = try await LiveFiles.shared.motion(for: url) {
                // The motion first, beside the old one, so nothing's replaced unless both are made.
                let id = m.identifier ?? LivePhoto.identifier(ofStill: url) ?? UUID().uuidString
                let temp = movie.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)").appendingPathExtension(movie.pathExtension)
                let keyTime = e.keyPhoto.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? m.stillTime
                try await LivePhoto.writeEdited(m, to: temp, identifier: id, keyTime: keyTime, framing: LivePhoto.framing(for: e, still: d, motion: m))
                do {
                    try ImageWriter.replace(original: url, with: image, format: format, quality: 0.93, sourceProperties: d.properties,
                                            trashOriginal: trash, extraProperties: LivePhoto.pairing([:], identifier: id))
                } catch {
                    try? FileManager.default.removeItem(at: temp)
                    throw error
                }
                do { try ImageWriter.replace(movie, with: temp, trashOriginal: trash) } catch { motionFailure = error }
            } else {
                // (Unpaired: it isn't what the motion shows any more.)
                try ImageWriter.replace(original: url, with: image, format: format, quality: 0.93,
                                        sourceProperties: d.properties, trashOriginal: trash, unpair: movie != nil)
                // (Kept in the Trash, whatever Save does with stills: a still alone can't bring it back.)
                if let movie { try? Trash.move(movie) }
            }
            if let source { ImageStacks.setSource(source, of: url) }
            return motionFailure
        }.value
        LiveFiles.shared.forget(url)
        KeyPhotos.shared.forget(url)
        setEditsDictionary(url, nil)
        dropEditUndos(for: url)
        // (Its selection fits the picture as it was before its turn and crop went into the file.)
        if adjustTarget?.url == url { adjustTarget = nil }
        window?.isDocumentEdited = hasUnsavedEdits
        fileDidChange(url)
        if let motionFailure {
            showError("“\(url.named.lastPathComponent)” was saved, but its Live Photo motion couldn't be replaced with the edited one", motionFailure)
        }
    }

    /// Saves every edited image (or just `urls`) in place, one at a time, without asking (closing the window
    /// already asked). Returns a line for each image that couldn't be saved.
    func saveAllEdits(_ urls: [URL]? = nil) async -> [String] {
        var failures: [String] = []
        let hdr = Prefs.hdrEnabled
        for url in urls ?? unsavedURLs {
            let e = edits[url] ?? .identity
            do {
                try await PhotosLibrary.shared.ensureFile(url)
                let d: DecodedImage
                if let current = decoded, current.url == url {
                    d = current
                } else if let cached = ImagePipeline.shared.cached(url, page: 0, hdr: hdr) {
                    d = cached
                } else {
                    d = try await Task.detached(priority: .userInitiated) {
                        try ImageDecoder.decode(url: url, page: 0, allowHDR: hdr)
                    }.value
                }
                if PhotosLibrary.shared.photo(for: url) != nil {
                    try await savePhoto(url, decoded: d, edits: e, keepLive: !PhotosLibrary.stillOnly(e))
                    continue
                }
                guard let format = inPlaceFormat(for: d, edits: e) else {
                    failures.append("\(url.named.lastPathComponent): can't be saved in its own format")
                    continue
                }
                if !PhotosRoundTrip.isFromPhotos(url), LiveFiles.shared.looksLive(url), PhotosLibrary.stillOnly(e) {
                    failures.append("\(url.named.lastPathComponent): a Live Photo whose edits are for the still alone (save it on its own to choose)")
                    continue
                }
                try await writeEdits(url: url, decoded: d, edits: e, format: format)
            } catch {
                failures.append("\(url.named.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return failures
    }

    /// Refreshes caches and item metadata after a file is rewritten.
    func fileDidChange(_ url: URL) {
        ImagePipeline.shared.invalidate(url)
        ThumbnailCache.shared.invalidate(url)
        EditRenderer.shared.forget(url)
        MaskStore.shared.forget(url)
        intelligence.forget(url)
        if let fresh = FolderScanner.item(for: url) {
            updateItem(url) { $0 = fresh }
        }
        if currentURL == url { reloadCurrent() }
    }

    // MARK: - Export

    func requestExport() {
        let urls = actionTargets
        guard !urls.isEmpty else { return }
        guard !urls.contains(where: extendIsPending) else {
            showToast("Extend is still filling in the new area — try again in a moment", systemImage: "hourglass")
            return
        }
        exportRequest = ExportRequest(urls: urls)
    }

    /// Exports `urls` into `folder`. Returns the written files.
    func export(_ urls: [URL], options: ExportOptions, to folder: URL, singleName: String?,
                progress: @escaping (Double) -> Void) async -> (written: [URL], errors: [String]) {
        var written: [URL] = []
        var errors: [String] = []
        let hdr = Prefs.hdrEnabled
        for (i, url) in urls.enumerated() {
            // (A photo in the library: its file, and the edit made here before that comes with it.)
            do {
                try await PhotosLibrary.shared.ensureFile(url)
            } catch {
                errors.append("\(url.named.lastPathComponent): \(error.localizedDescription)")
                progress(Double(i + 1) / Double(urls.count))
                continue
            }
            let e = options.applyEdits ? (edits[url] ?? .identity) : .identity
            let cached = ImagePipeline.shared.cached(url, page: 0, hdr: hdr)
            let name = (urls.count == 1 ? singleName : nil) ?? url.named.deletingPathExtension().lastPathComponent
            do {
                let out = try await Task.detached(priority: .userInitiated) { () async throws -> URL in
                    let d = try cached ?? ImageDecoder.decode(url: url, page: 0, allowHDR: hdr)
                    try await MaskStore.shared.prepare(e, for: d)
                    let maxDim = options.maxDimension.map { CGFloat($0) }
                    guard let rendered = EditRenderer.shared.renderSync(d, edits: e, maxDimension: maxDim) else {
                        throw ImageWriteError.finalizeFailed
                    }
                    let dest = ImageWriter.uniqueURL(in: folder, baseName: name, ext: options.format.fileExtension)
                    try ImageWriter.write(rendered.image, to: dest, format: options.format, quality: options.quality,
                                          sourceProperties: d.properties, metadata: options.metadata, source: url)
                    ImageStacks.markDerived(dest, from: url)    // (when it's beside the original)
                    return dest
                }.value
                written.append(out)
            } catch {
                errors.append("\(url.named.lastPathComponent): \(error.localizedDescription)")
            }
            progress(Double(i + 1) / Double(urls.count))
        }
        if let folderURL, written.contains(where: { $0.deletingLastPathComponent().standardizedFileURL == folderURL }) {
            rescan()
        }
        return (written, errors)
    }
}

/// The adjustments Copy Edits took, for Paste Edits in any window.
@Observable
final class EditClipboard {
    static let shared = EditClipboard()
    var adjustments: EditState?
}
