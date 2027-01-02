import Foundation

extension ViewerModel {
    // MARK: - Remove Objects

    /// Remove Objects needs a still, opaque picture (a see-through area has nothing to fill from, and a patch
    /// would cover only an animation's first frame).
    var canRemoveObjects: Bool {
        guard let url = currentURL, let d = decoded, d.url == url, activeTool == nil, !savingURLs.contains(url) else { return false }
        return !d.hasTransparentPixels && !d.isAnimated
    }

    /// Image ▸ Remove Objects…: opens the tool.
    func beginRemoveObjects() {
        guard canRemoveObjects else { return }
        viewMode = .viewer
        activeTool = .removeObjects
    }

    /// Image ▸ Change Objects…: opens Remove Objects' tool for changing what's marked (another color, or
    /// something else) instead.
    func beginChangeObjects() {
        guard canRemoveObjects else { return }
        viewMode = .viewer
        activeTool = .changeObjects
    }

    /// Image ▸ Clone & Heal…: opens Remove Objects' tool for painting with what's copied from elsewhere in the
    /// picture instead.
    func beginCloneHeal() {
        guard canRemoveObjects else { return }
        viewMode = .viewer
        activeTool = .cloneHeal
    }

    /// Intelligence ▸ Remove Shadows…: opens Remove Objects' tool for lifting shadows instead: click one, or paint
    /// over it, and what's in it is redrawn as it would look in the sun.
    func beginRemoveShadows() {
        guard canRemoveObjects else { return }
        viewMode = .viewer
        activeTool = .removeShadows
    }

    /// Intelligence ▸ Remove Reflections…: opens Remove Objects' tool for taking reflections off glass: paint over a
    /// window, and what it reflected is taken away there.
    func beginRemoveReflections() {
        guard canRemoveObjects else { return }
        viewMode = .viewer
        activeTool = .removeReflections
    }

    /// Done in Remove Objects (or Change Objects, Clone & Heal, Remove Shadows or Remove Reflections: `operation`)
    /// with `removals` made: saved as "<name> (Retouched)" ("(Changed)", "(Shadows Removed)", "(Reflections
    /// Removed)"), stacked on the original (which stays
    /// as it was), or, with its copies turned off, kept as an edit of the image to save. The copy of a picture
    /// that's been cropped or straightened is the whole picture, with that as the copy's own edit: the crop can
    /// still be changed, and what was painted stays (see `EditState.copyParts`).
    func finishRemovingObjects(_ removals: [Removal], url: URL, decoded d: DecodedImage, operation: CopyOperation = .removeObjects) {
        let changed = operation == .changeObjects, shadows = operation == .removeShadows, reflections = operation == .removeReflections
        guard !removals.isEmpty, d.url == url else { return }
        let previous = edits[url] ?? .identity
        var result = previous
        result.removals = (previous.removals ?? []) + removals
        if Prefs.makesCopy(operation) {
            let kind = changed ? "changed" : "retouched"
            let failure = shadows ? "Couldn't save a copy of “\(url.named.lastPathComponent)” without its shadows"
                        : reflections ? "Couldn't save a copy of “\(url.named.lastPathComponent)” without its reflections"
                                      : "Couldn't save a \(kind) copy of “\(url.named.lastPathComponent)”"
            let save: (EditState) -> Void = { [weak self] e in
                self?.saveCopy(of: url, decoded: d, edits: e, label: changed ? "Changed" : shadows ? "Shadows Removed" : reflections ? "Reflections Removed" : "Retouched", undoName: operation.title, defaultFormat: .heic,
                               working: shadows ? "Saving the copy without shadows…" : reflections ? "Saving the copy without reflections…"
                                                : "Saving the \(kind) copy…",
                               systemImage: changed ? "paintbrush" : shadows ? "sun.max" : reflections ? "window.casement"
                                          : operation == .cloneHeal ? "bandage" : "eraser",
                               failure: failure, keepingShape: true) { $0 }
            }
            guard result.needsExtendFill else { return save(result) }
            // An extended photo: its extension continues the retouched picture, so it's made again first.
            showToast("Extending…", systemImage: "arrow.up.left.and.arrow.down.right")
            Task {
                do {
                    let fill = try await ExtendRenderer.makeFill(d, edits: result)
                    var filled = result
                    filled.extendFill = fill.extendFill(try ExtendFillStore.save(fill.fill, folded: fill.headroom != nil))
                    save(filled)
                } catch {
                    dismissToast()
                    showError(failure, error)
                }
            }
        } else {
            let undoName = switch operation {
            case .changeObjects: removals.count == 1 ? "Change Object" : "Change Objects"
            case .cloneHeal: "Clone & Heal"
            case .removeShadows: removals.count == 1 ? "Remove Shadow" : "Remove Shadows"
            case .removeReflections: "Remove Reflections"
            default: removals.count == 1 ? "Remove Object" : "Remove Objects"
            }
            applyEdits(result, to: url, undoName: undoName, previous: previous)
        }
    }
}
