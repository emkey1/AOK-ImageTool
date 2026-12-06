import AppKit

extension ViewerModel {
    // MARK: - White balance

    /// The eyedropper out or put away: while it's out, the pointer is a crosshair and a click on the picture
    /// picks (clicks anywhere else work as usual).
    func whiteBalancePickerChanged() {
        if pickingWhiteBalance {
            pickingMixColor = false
            showToast("Click something in the photo that should be white or gray", systemImage: "eyedropper")
            whiteBalanceMonitor = beginPictureClicks { [weak self] in self?.pickWhiteBalance(at: $0) }
        } else {
            endPictureClicks(&whiteBalanceMonitor)
        }
    }

    /// An eyedropper out: the edited picture showing, the pointer a crosshair, and the next click on the picture
    /// handed to `pick` (normalized in the picture, Core Image's y up) instead of doing what it would. Returns
    /// what `endPictureClicks` puts away.
    func beginPictureClicks(_ pick: @escaping (CGPoint) -> Void) -> Any? {
        viewMode = .viewer
        showOriginal = false
        window?.disableCursorRects()
        NSCursor.crosshair.push()
        return NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window, let canvas = self.canvas,
                  let hit = window.contentView?.hitTest(event.locationInWindow), hit.isDescendant(of: canvas.container) else { return event }
            let doc = canvas.documentView
            let point = doc.convert(event.locationInWindow, from: nil)
            guard doc.bounds.contains(point) else { return event }
            pick(CGPoint(x: point.x / doc.bounds.width, y: point.y / doc.bounds.height))
            return nil
        }
    }

    func endPictureClicks(_ monitor: inout Any?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NSCursor.pop()
        window?.enableCursorRects()
        if let doc = canvas?.documentView { window?.invalidateCursorRects(for: doc) }
    }

    // MARK: - The eight colors

    /// The colors' eyedropper out or put away (as White Balance's).
    func mixColorPickerChanged() {
        if pickingMixColor {
            pickingWhiteBalance = false
            showToast("Click the color in the photo you want to change", systemImage: "eyedropper")
            mixColorMonitor = beginPictureClicks { [weak self] in self?.pickMixColor(at: $0) }
        } else {
            endPictureClicks(&mixColorMonitor)
        }
    }

    /// The eyedropper's click (`point` normalized in the picture, Core Image's y up): the panel's color sliders
    /// become those of the color that's there.
    func pickMixColor(at point: CGPoint) {
        pickingMixColor = false
        guard let url = currentURL, let d = decoded, d.url == url else { return }
        let e = currentEdits
        Task {
            let picked = await ColorMix.band(in: d, edits: e, at: point)
            guard currentURL == url else { return }
            guard let found = picked.found else {
                return showToast(picked == .gray ? "That's too gray to have a color of its own. Click something more colorful."
                                                 : "There's nothing of the photo there. Click a color in it.", systemImage: "eyedropper")
            }
            mixBand = found.band
            if let also = found.also {
                showToast("\(found.band.plural), shading into \(also.plural.lowercased()): a change to either reaches it",
                          systemImage: "eyedropper")
            } else {
                showToast("That's one of the \(found.band.plural.lowercased())", systemImage: "eyedropper")
            }
        }
    }

    // MARK: - White balance, picked

    /// The eyedropper's click (`point` normalized in the picture, Core Image's y up): Warmth and Tint set so what's
    /// there comes out neutral.
    func pickWhiteBalance(at point: CGPoint) {
        pickingWhiteBalance = false
        guard let url = currentURL, let d = decoded, d.url == url else { return }
        let e = currentEdits
        Task {
            guard let pick = await WhiteBalance.neutral(d, edits: e, at: point) else {
                return showToast("That's too dark, or outside the photo, to go by. Click something white or gray that's lit.", systemImage: "eyedropper")
            }
            guard currentURL == url else { return }
            updateEdits("White Balance") {
                $0.temperature = pick.temperature
                $0.tint = pick.tint
            }
            if pick.target == .skin {
                showToast("Balanced for natural skin, from the face clicked", systemImage: "eyedropper")
            } else if pick.colorful {
                showToast("That was quite colorful for something white or gray: if the photo looks wrong, ⌘Z and pick again",
                          systemImage: "eyedropper")
            }
        }
    }

    /// White Balance ▸ Auto: the color cast taken out, going by what in the photo should be neutral.
    func autoWhiteBalance() {
        guard let url = currentURL, let d = decoded, d.url == url else { return }
        let e = currentEdits
        Task {
            guard let balance = await WhiteBalance.auto(d, edits: e) else {
                return showToast("Nothing in this photo looks like it should be neutral. Use the eyedropper on something white or gray.",
                                 systemImage: "eyedropper")
            }
            guard currentURL == url else { return }
            updateEdits("Auto White Balance") {
                $0.temperature = balance.temperature
                $0.tint = balance.tint
            }
        }
    }

    /// White Balance ▸ Lit By: corrected for `light`, or (nil) as shot.
    func setWhiteBalance(_ light: WhiteBalance.Light?) {
        let setting = light?.setting ?? (temperature: 0, tint: 0)
        updateEdits(light == nil ? "White Balance As Shot" : "White Balance") {
            $0.temperature = setting.temperature
            $0.tint = setting.tint
        }
    }
}
