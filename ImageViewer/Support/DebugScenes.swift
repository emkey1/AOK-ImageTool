import AppKit
import ObjectiveC

/// Window states for the Guide's screenshots (`-debugScene`, Debug builds; see DebugHooks). Each run
/// opens one image and puts its window in one state; nothing is saved.
enum DebugScenes {
    private static var applied = false

    /// When the window appears: a fixed size, and no saved frame (the user's stays as it was).
    static func prepare(_ window: NSWindow) {
        window.setFrameAutosaveName("")
        if scene != nil || DebugHooks.windowSize != nil { drawAsFrontmost(window) }
        if let size = DebugHooks.windowSize {
            window.setContentSize(size)
            window.center()
        }
    }

    private static var scene: String? { DebugHooks.scene }
    private static var swizzled = false

    /// Screenshot runs stay in the background, so they never take the focus from whoever is using the Mac;
    /// their windows draw as if they were frontmost instead.
    private static func drawAsFrontmost(_ window: NSWindow) {
        if !swizzled {
            swizzled = true
            let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
            for (cls, sel): (AnyClass, Selector) in [(NSWindow.self, #selector(getter: NSWindow.isKeyWindow)),
                               (NSWindow.self, #selector(getter: NSWindow.isMainWindow)),
                               (NSApplication.self, #selector(getter: NSApplication.isActive))] {
                if let method = class_getInstanceMethod(cls, sel) { method_setImplementation(method, imp_implementationWithBlock(yes)) }
            }
            #if DEBUG
            // What the title bar's buttons and the controls go by on macOS 27 (AppKit's own, so only where they exist).
            for name in ["hasKeyAppearance", "hasMainAppearance", "_hasKeyAppearance", "_hasMainAppearance", "_hasActiveAppearance", "_hasActiveControls"] {
                if let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) {
                    method_setImplementation(method, imp_implementationWithBlock(yes))
                }
            }
            #endif
        }
        announceActive(window)
        // Again once SwiftUI has built the window's contents and toolbar.
        for delay in [0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { announceActive(window) }
        }
    }

    private static func announceActive(_ window: NSWindow) {
        let nc = NotificationCenter.default
        nc.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        nc.post(name: NSWindow.didBecomeMainNotification, object: window)
        nc.post(name: NSWindow.didBecomeKeyNotification, object: window)
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.needsLayout = true
            view.subviews.forEach(redraw)
        }
        if let frame = window.contentView?.superview { redraw(frame) }
        window.displayIfNeeded()
    }

    /// Once the first image is on screen.
    static func apply(to model: ViewerModel) {
        guard let scene = DebugHooks.scene, !applied else { return }
        applied = true
        // The picture has the keyboard, as when the app is used (not the search field, which the window would
        // otherwise give it when the shot brings it forward).
        for delay in [0.5, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { model.focusCanvas() }
        }
        switch scene {
        case "grid":
            model.gridThumbnailSize = 200
            model.viewMode = .grid
        case "crop", "crop-grid":
            // The Crop tool on a picture tilted and turned a little, its sliders showing (`crop-grid`: with the
            // finer grid that shows while one of them is dragged).
            model.updateEdits("Crop") {
                $0.vertical = 8
                $0.straighten = -1.5
            }
            model.activeTool = .crop
        case "select", "select-alone", "select-touchup":
            // Select Object with what's under a click selected (`select-alone`: shown on its own; `select-touchup`:
            // part of it painted out and being painted back in).
            model.activeTool = .selectObject
        case "shadow", "shadow-lift", "shadow-paint":
            // Remove Shadows, ready (`shadow`), or with the picture clicked at `-debugPoint` (`shadow-lift`), or with a
            // loop painted round the lower left of the picture (`shadow-paint`).
            model.beginRemoveShadows()
        case "live":
            break   // (a Live Photo's badge)
        case "live-play":
            // Its motion playing (shot a second or so in).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { model.playLivePhoto() }
        case "keyphoto":
            model.beginKeyPhoto()
        case "remove":
            model.beginRemoveObjects()
        case "change":
            model.beginChangeObjects()
        case "clone":
            model.beginCloneHeal()
        case "fixblur":
            model.beginFixBlur()
        case "blackwhite":
            model.showBlackAndWhite = true
        case "newimage":
            model.newImageDescription = "a lighthouse on a rocky coast at sunset"
            model.showNewImage = true
        case "combine":
            // (The picture opened is the foreground; Mountain Lake, beside it, the background.)
            if let folder = model.folderURL {
                model.combineRequest = CombineRequest(background: folder.appendingPathComponent("Mountain Lake.heic"), foreground: model.currentURL)
            }
        #if DEBUG
        case "stitch":
            // Three hand-held views of the harbor (made for this), ready to stitch.
            if let folder = model.folderURL, let world = try? ImageDecoder.decode(url: folder.appendingPathComponent("Harbor Village.heic"), page: 0, allowHDR: false) {
                let views = FileManager.default.temporaryDirectory.appendingPathComponent("AOK-StitchViews-\(ProcessInfo.processInfo.processIdentifier)")
                model.beginStitch(StitchViews.writeSet(of: world.cgImage, into: views))
            }
        #endif
        #if DEBUG
        case "library":
            // A made-up Photos library (`-debugLibrary 100000`), opened and scrolled through with the time it takes
            // printed (to the error output).
            Task { await SelfTest.libraryScrollTest(model) }
        #endif
        case "adjust":
            model.updateEdits("Adjust") {
                $0.exposure = 0.2
                $0.contrast = 0.15
                $0.vibrance = 0.35
                $0.temperature = 0.12
            }
            model.inspectorTab = .adjust
            model.showInspector = true
        case "colors":
            // A sky deepened and the greens turned a little, with the panel at Color.
            model.updateEdits("Adjust") {
                $0[mix: .blue, .saturation] = 0.55
                $0[mix: .blue, .brightness] = -0.15
                $0[mix: .green, .hue] = 0.4
            }
            model.mixBand = .blue
            model.inspectorTab = .adjust
            model.showInspector = true
        case "adjust-object":
            // The subject adjusted on its own: brighter and more colorful than the rest.
            Task {
                for _ in 0..<100 where model.decoded?.url != model.currentURL { try? await Task.sleep(for: .milliseconds(100)) }
                guard let d = model.decoded, let mask = try? await VisionServices.subjectMask(for: d.cgImage),
                      (try? model.adjustSelection(mask, of: d.url, size: d.pixelSize)) != nil, let t = model.adjustTarget else { return }
                model.changeObjects {
                    $0.setLocalValue(\.exposure, 0.6, of: t.id, mask: t.mask)
                    $0.setLocalValue(\.vibrance, 0.4, of: t.id, mask: t.mask)
                    $0.setLocalValue(\.shadows, 0.3, of: t.id, mask: t.mask)
                }
            }
        case "select-adjust":
            model.beginAdjustingObjects()
        case "presets":
            // Two saved presets (in the run's temporary storage), the first put on the picture.
            let store = PresetStore.shared
            if store.presets.isEmpty {
                var golden = EditState()
                golden.exposure = 0.15
                golden.temperature = 0.35
                golden.vibrance = 0.3
                golden.vignette = 0.3
                store.save("Golden Hour", edits: golden)
                var noir = EditState()
                noir.filter = .noir
                noir.contrast = 0.2
                store.save("Moody Noir", edits: noir)
            }
            model.applyPreset(store.presets[0])
            model.inspectorTab = .adjust
            model.showInspector = true
        case "pictureonly":
            // Full screen with F, as far as a window in the background can show it: the toolbar, sidebar,
            // inspector and filmstrip put away, the picture on black (the window itself stays a window).
            model.showInspector = true
            model.beginPictureOnly(inWindow: true)
        case "intelligence":
            model.inspectorTab = .intelligence
            model.showInspector = true
            model.intelligence.describeCurrent()
        case "info":
            model.inspectorTab = .info
            model.showInspector = true
        case "info-late":      // (the panel opened once the picture is showing, as with the I key)
            model.inspectorTab = .info
            Task {
                try? await Task.sleep(for: .seconds(3))
                model.showInspector = true
            }
        case "info-again":     // (and closed and opened again)
            model.inspectorTab = .info
            Task {
                try? await Task.sleep(for: .seconds(3))
                model.showInspector = true
                try? await Task.sleep(for: .seconds(2))
                model.showInspector = false
                try? await Task.sleep(for: .seconds(2))
                model.showInspector = true
            }
        case "stack-open":
            Task {
                // The folder is still being scanned when the first image appears.
                for _ in 0..<100 where model.isScanning || model.stacks.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                if let root = model.stacks.keys.sorted(by: { $0.path < $1.path }).first { model.toggleStack(root) }
            }
        default:
            break
        }
    }

    static var showsSidebar: Bool { DebugHooks.scene == "viewer" || DebugHooks.scene == "grid" }
}
