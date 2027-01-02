import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum ViewMode: String {
    case viewer, grid
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case info, adjust, intelligence

    var id: String { rawValue }

    var title: String {
        switch self {
        case .info: "Info"
        case .adjust: "Adjust"
        case .intelligence: "Intelligence"
        }
    }

    var systemImage: String {
        switch self {
        case .info: "info.circle"
        case .adjust: "slider.horizontal.3"
        case .intelligence: "apple.intelligence"
        }
    }
}

enum ActiveTool: Equatable {
    case crop
    case selectObject
    /// Select Object, to adjust what's selected on its own (Adjust Objects).
    case selectToAdjust
    /// Adjust Objects: the Adjust panel's sliders change the selected objects alone, until Done or Cancel.
    case adjustObjects
    case removeObjects
    case changeObjects
    case cloneHeal
    case removeShadows
    case removeReflections
    /// A Live Photo's key photo, chosen from its motion.
    case keyPhoto

    /// Remove and Change Objects, Clone & Heal, Remove Shadows and Remove Reflections: the tools that paint over the
    /// picture, with their own undo, zoom and brush.
    var paintsObjects: Bool {
        self == .removeObjects || self == .changeObjects || self == .cloneHeal || self == .removeShadows || self == .removeReflections
    }

    /// Those and Select Object: the tools with a picture of their own to zoom and a brush, whose steps ⌘Z takes
    /// back.
    var hasCanvas: Bool { paintsObjects || self == .selectObject || self == .selectToAdjust }
}

/// What the canvas should draw right now.
nonisolated struct DisplayImage: Equatable, @unchecked Sendable {
    let url: URL
    let image: CGImage
    /// Pixel size of the full-resolution result (the canvas zooms in these units even when `image` is a proxy).
    let logicalSize: CGSize
    let isPlaceholder: Bool
    let isHDR: Bool
    let hasAlpha: Bool
    let animate: Bool
    /// Identifies the visual content (file + page + edits) so Live Text only re-runs when it changes.
    let contentKey: Int
    let revision: Int

    static func == (a: DisplayImage, b: DisplayImage) -> Bool { a.revision == b.revision }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let systemImage: String?
    let actionTitle: String?
}

struct ExportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// The undo target for one image's edits (see `ViewerModel.editUndoTargets`).
final class EditUndoTarget {}

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@Observable
final class ViewerModel {
    // MARK: Source
    private(set) var folderURL: URL?
    private(set) var restrictedTo: Set<URL>?
    var allItems: [ImageItem] = []
    private(set) var items: [ImageItem] = []
    private(set) var currentIndex: Int?
    var selection: Set<URL> = []
    private(set) var isScanning = false

    // MARK: Display
    private(set) var decoded: DecodedImage?
    private(set) var display: DisplayImage?
    private(set) var isLoading = false
    private(set) var loadError: String?
    private(set) var pageIndex = 0
    private(set) var zoomPercent: Double = 100
    private(set) var isFitMode = true
    private(set) var hasLiveText = false

    // MARK: UI state
    var viewMode: ViewMode = .viewer {
        didSet {
            if viewMode == .grid, activeTool != nil { activeTool = nil }   // tools work in the viewer
            if viewMode == .grid, pictureOnly { endPictureOnly(restoringView: false) }   // and the grid isn't one picture
            if viewMode == .grid { putEyedroppersAway() }   // nor a picture to click a color in
            // (A photo in the library isn't downloaded for the grid: now it's wanted.)
            if viewMode == .viewer, oldValue == .grid, decoded == nil, let url = currentURL, PhotosCatalog.isItem(url) { loadCurrent() }
        }
    }
    var showInspector = false {
        didSet {
            if showInspector, pictureOnly { endPictureOnly(restoringView: false) }   // a panel asked for: back to the window
            if !showInspector { putEyedroppersAway() }
        }
    }
    var inspectorTab: InspectorTab = .info {
        didSet { if inspectorTab != .adjust { putEyedroppersAway() } }
    }
    /// An eyedropper is turned off by its button in the Adjust panel: with that out of sight (another tab, the
    /// panel closed, the grid) it's put away, or the crosshair and the click it takes would stay with no way
    /// to see why.
    private func putEyedroppersAway() {
        if pickingWhiteBalance { pickingWhiteBalance = false }
        if pickingMixColor { pickingMixColor = false }
    }
    /// The selected object the Adjust panel's sliders change, instead of the whole picture, in Adjust Objects
    /// (see `currentAdjustTarget`).
    var adjustTarget: AdjustTarget?
    /// The object whose selection Select Object is open to change (Edit Selection… in Adjust Objects), rather than
    /// to select another.
    var selectionEdit: AdjustTarget?
    /// Adjust Objects in progress (see `ObjectSession`).
    var objectSession: ObjectSession? {
        // (The colors' eyedropper is the whole picture's: its button isn't there in Adjust Objects to turn it off.)
        didSet { if objectSession != nil, pickingMixColor { pickingMixColor = false } }
    }
    var showFilmstrip: Bool = Prefs.showFilmstrip {
        didSet { Prefs.setBool(showFilmstrip, PrefKey.showFilmstrip) }
    }
    /// The filmstrip is on screen: turned on, in the viewer, and not put away by a slideshow or full screen.
    var showsFilmstrip: Bool { viewMode == .viewer && showFilmstrip && !items.isEmpty && !isSlideshowRunning && !pictureOnly }
    var lockZoom = false
    var showOriginal = false {
        didSet {
            if oldValue != showOriginal { refreshDisplay() }
            // (The eyedroppers go by the edited picture.)
            if showOriginal {
                pickingWhiteBalance = false
                pickingMixColor = false
            }
        }
    }
    /// White Balance's eyedropper is out: the next click on the picture sets Warmth and Tint from what's there.
    var pickingWhiteBalance = false {
        didSet { if oldValue != pickingWhiteBalance { whiteBalancePickerChanged() } }
    }
    @ObservationIgnored var whiteBalanceMonitor: Any?
    /// Which of the eight colors the Adjust panel's color sliders change (see `ColorMix`).
    var mixBand = ColorMix.Band.red
    /// The colors' eyedropper is out: the next click on the picture chooses the color that's there (`mixBand`).
    var pickingMixColor = false {
        didSet { if oldValue != pickingMixColor { mixColorPickerChanged() } }
    }
    @ObservationIgnored var mixColorMonitor: Any?
    /// The Photos picker's delegate while it's open in this window (the picker doesn't keep its delegate).
    @ObservationIgnored var photosPickerDelegate: NSObject?
    var activeTool: ActiveTool? {
        didSet {
            // The zoom goes to a tool with a picture of its own to zoom from the viewer, and back to the viewer
            // from it (when it's still on the picture the tool was opened on).
            let hadCanvas = oldValue?.hasCanvas ?? false, hasCanvas = activeTool?.hasCanvas ?? false
            if !hadCanvas, hasCanvas {
                // (Not what the original looks like, when that's what's showing.)
                viewZoom = showOriginal ? nil : canvas?.viewZoom()
            } else if hadCanvas, !hasCanvas {
                if let viewZoom, toolImage == currentURL, !showOriginal { canvas?.apply(viewZoom) }
                viewZoom = nil
            }
            toolImage = activeTool == nil ? nil : currentURL
            if activeTool != nil {
                pickingWhiteBalance = false
                pickingMixColor = false
                stopLivePhoto()
            }
            // Adjust Objects put away some other way (another picture, the grid) is cancelled.
            if objectSession != nil, activeTool != .adjustObjects, activeTool != .selectToAdjust { leaveObjectSession() }
            if activeTool != .selectToAdjust { selectionEdit = nil }
        }
    }
    /// The image the open tool was opened on.
    @ObservationIgnored private var toolImage: URL?
    /// A Live Photo's motion getting ready to play, or playing, on the canvas (see `playLivePhoto`).
    var livePlayback = LivePlayback.idle
    @ObservationIgnored var livePlaybackTask: Task<Void, Never>?
    /// How far in and where the picture is shown, while a tool with a picture of its own to zoom is open: the
    /// viewer's as it opened, then the tool's (see `ViewZoom`).
    @ObservationIgnored var viewZoom: ViewZoom?
    /// Set to open the Crop tool already extending, with this fill; the tool takes it when it appears.
    var pendingExtend: ExtendMethod?
    /// Something to do once this image has loaded (see `whenShown`).
    @ObservationIgnored var whenLoaded: (url: URL, action: () -> Void)?
    private(set) var isSlideshowRunning = false
    private(set) var isSlideshowPaused = false
    private(set) var isFullScreen = false
    /// Full screen with F: the picture alone on the whole screen, on black. The window is full screen with its
    /// toolbar, sidebar, inspector and filmstrip put away until F or Esc brings them back (see `toggleFullScreen`).
    private(set) var pictureOnly = false
    /// What F puts back: the window out of full screen (if F took it there), the grid, the inspector, the toolbar.
    @ObservationIgnored private var pictureOnlyRestore = (leaveFullScreen: false, grid: false, inspector: false, toolbar: false)
    /// The window is on its way into or out of full screen (F and Esc wait for it).
    @ObservationIgnored private(set) var fullScreenChanging = false
    @ObservationIgnored private var fullScreenChanges = 0
    var gridColumns = 4
    var gridThumbnailSize: Double = {
        let v = UserDefaults.standard.double(forKey: PrefKey.gridThumbnailSize)
        return v > 0 ? v : 170
    }() {
        didSet { Prefs.set(gridThumbnailSize, PrefKey.gridThumbnailSize) }
    }

    // MARK: Sheets & alerts
    var showShortcuts = false
    var exportRequest: ExportRequest?
    var combineRequest: CombineRequest?
    var stitchRequest: StitchRequest?
    /// Saving the picture's adjustments as a preset, or renaming one (`PresetNameSheet`).
    var presetNaming: PresetNaming?
    var renameTarget: ImageItem?
    var showPlayground = false
    var showBackgroundPlayground = false
    /// The on-device model's background sheet (GenerateSheets.swift).
    var showGenerateBackground = false
    /// File ▸ New Image from Description…, and Image Playground for the same description (other styles).
    var showNewImage = false
    var showNewImagePlayground = false
    /// What New Image from Description was last asked for in this window (kept between openings).
    var newImageDescription = ""
    var showBlackAndWhite = false
    var showFixBlur = false
    var showDuplicates = false
    var alert: AlertInfo?
    private(set) var toast: ToastMessage?

    // MARK: Sorting & filtering
    var sortKey: SortKey = SortKey(rawValue: UserDefaults.standard.string(forKey: PrefKey.sortKey) ?? "") ?? .name {
        didSet {
            Prefs.set(sortKey.rawValue, PrefKey.sortKey)
            sortKeyDidChange()
        }
    }
    var sortAscending: Bool = UserDefaults.standard.object(forKey: PrefKey.sortAscending) as? Bool ?? true {
        didSet {
            Prefs.set(sortAscending, PrefKey.sortAscending)
            applySortAndFilter()
        }
    }
    var flagFilter: FlagFilter = .all {
        didSet { applySortAndFilter() }
    }
    var searchText = "" {
        didSet { searchTextDidChange(oldValue) }
    }
    var includeSubfolders: Bool = Prefs.includeSubfolders {
        didSet {
            Prefs.setBool(includeSubfolders, PrefKey.includeSubfolders)
            rescan()
        }
    }

    // MARK: Stacks (ViewerModel+Stacks.swift)
    /// Copies made from an image stack with it (see `ImageStacks`).
    var stacksEnabled: Bool = Prefs.stackCopies {
        didSet {
            Prefs.setBool(stacksEnabled, PrefKey.stackCopies)
            applySortAndFilter()
        }
    }
    /// A stack takes its original's place in the sort, not its newest copy's: an old photo edited today stays
    /// with its day.
    var stacksByOriginal: Bool = Prefs.stacksByOriginal {
        didSet {
            Prefs.setBool(stacksByOriginal, PrefKey.stacksByOriginal)
            applySortAndFilter()
        }
    }
    /// The stacks in `items`, by their original: newest copy first, the original last.
    private(set) var stacks: [URL: [URL]] = [:]
    /// The stack (by its original) of each stacked item.
    private(set) var stackOf: [URL: URL] = [:]
    /// Stacks shown spread out, every copy side by side.
    var expandedStacks: Set<URL> = []
    /// Which copy a closed stack shows, by its original (the newest when not set): the one last viewed or made.
    /// Remembered per folder (`StackFronts`).
    @ObservationIgnored var stackFront: [URL: URL] = [:] {
        didSet {
            guard stackFront != oldValue, let folderURL, !PhotosRoundTrip.isFromPhotos(folderURL.appendingPathComponent("x")) else { return }
            StackFronts.save(stackFront, in: folderURL)
        }
    }

    // MARK: Edits
    private(set) var edits: [URL: EditState] = [:]
    /// Images being saved; they can't be edited until the save is done.
    var savingURLs: Set<URL> = []
    /// Each image's edit undos are registered with its own target, so saving it can drop just them.
    @ObservationIgnored var editUndoTargets: [URL: EditUndoTarget] = [:]
    /// Progress (0...1) of the Extend fill being made, nil when idle.
    var extendProgress: Double?
    @ObservationIgnored var extendTask: Task<Void, Never>?
    @ObservationIgnored var extendTaskKey: String?

    // MARK: Collaborators
    let intelligence = IntelligenceModel()
    @ObservationIgnored weak var canvas: CanvasController?
    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private lazy var watcher = FolderWatcher { [weak self] in self?.rescan() }
    /// The same for the Photos library opened as a folder (ViewerModel+Library.swift).
    @ObservationIgnored private lazy var photosWatcher = PhotosWatcher { [weak self] in self?.libraryDidChange() }
    /// Goes up when the app comes to the front: the toolbar's Rotate and Crop are then made anew. (A picture loaded again
    /// while the app was in the background, changed in Photos or by another app, grayed them, and macOS 15 left them
    /// gray for good.)
    var toolbarRevision = 0
    /// Goes up when the library changes, for its albums in the sidebar.
    var libraryRevision = 0
    /// Reads the names of the library's photos (see `loadLibraryNames`); goes up when the one showing got its name.
    @ObservationIgnored var namesTask: Task<Void, Never>?
    var namesRevision = 0
    /// Photos of the library whose saved edits this window has.
    @ObservationIgnored var libraryEditsTaken: Set<URL> = []
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var fullRenderTask: Task<Void, Never>?
    @ObservationIgnored private var slideshowTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var toastAction: (() -> Void)?
    @ObservationIgnored private var displayRevision = 0
    @ObservationIgnored private var renderInFlight = false
    @ObservationIgnored private var renderDirty = false
    @ObservationIgnored private var lastNavigation = Date.distantPast
    @ObservationIgnored private var navigationDirection = 1
    @ObservationIgnored var keyMonitor: Any?
    /// Option is held in this window (the toolbar's Rotate button then turns right).
    var optionKeyDown = false
    /// M is held: the original shows until it's let go.
    @ObservationIgnored var holdingOriginalKey = false
    @ObservationIgnored private var windowObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var pendingOpenURLs: [URL] = []
    /// Where a window being reopened goes, once it has its window.
    @ObservationIgnored private var pendingFrame: NSRect?
    @ObservationIgnored private var openDebounce: Task<Void, Never>?
    @ObservationIgnored private var enteredFullScreenForSlideshow = false
    @ObservationIgnored var gridAnchor: Int?
    @ObservationIgnored var isSavingBeforeClose = false
    @ObservationIgnored private var subjectMaskLoads: Set<URL> = []
    @ObservationIgnored private var keyPhotoLoads: Set<URL> = []
    @ObservationIgnored private var enhanceTask: Task<Void, Never>?
    /// The AI-upscaled display (by revision) and the image it was made from.
    @ObservationIgnored private var enhanced: (revision: Int, base: CGImage)?

    static let proxyDimension: CGFloat = 2048

    init() {
        intelligence.viewer = self
        ViewerRegistry.shared.add(self)
    }

    // MARK: - Derived

    var currentItem: ImageItem? {
        guard let i = currentIndex, items.indices.contains(i) else { return nil }
        return items[i]
    }

    var currentURL: URL? { currentItem?.url }

    /// The edits the picture showing is shown with (in Adjust Objects, with its objects' adjustments so far).
    var currentEdits: EditState {
        if let s = objectSession, s.url == currentURL { return s.working }
        return currentURL.flatMap { edits[$0] } ?? .identity
    }

    var hasUnsavedEdits: Bool { !unsavedURLs.isEmpty }

    var pageCount: Int { decoded?.pageCount ?? 1 }

    var trimmedSearch: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var windowTitle: String {
        _ = namesRevision
        return currentItem?.shownName ?? folderURL?.lastPathComponent ?? "AOK-ImageTool"
    }

    var windowSubtitle: String {
        // (With more than one window, which folder this one is on, here and in the Window menu.)
        let folder = ViewerRegistry.shared.windowCount > 1 ? folderURL?.lastPathComponent : nil
        guard let i = currentIndex, !items.isEmpty else {
            if isScanning { return "Loading…" }
            return folderURL == nil ? "" : [folder, "No images"].compactMap { $0 }.joined(separator: "  ·  ")
        }
        var parts = [folder, "\(i + 1) of \(items.count)"].compactMap { $0 }
        if let p = currentStackPosition { parts.append("Stack \(p.index + 1)/\(p.count)") }
        if let url = currentURL, PhotosRoundTrip.isFromPhotos(url) {
            parts.append(PhotosLibrary.shared.photo(for: url)?.isLive == true ? "Live Photo from Photos" : "From Photos")
        }
        if let shown = display, shown.url == currentURL, !shown.isPlaceholder {
            parts.append(MetadataFormatting.dimensions(shown.logicalSize))
        } else if let d = decoded, d.url == currentURL {
            parts.append(MetadataFormatting.dimensions(d.pixelSize))
        }
        if let item = currentItem, item.fileSize > 0 || !PhotosCatalog.isItem(item.url) { parts.append(MetadataFormatting.fileSize(item.fileSize)) }
        if viewMode == .viewer, display != nil { parts.append("\(Int(zoomPercent.rounded()))%") }
        if let url = currentURL, edits[url] != nil { parts.append("Edited") }
        return parts.joined(separator: "  ·  ")
    }

    // MARK: - Window attachment

    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        ViewerRegistry.shared.windowsChanged()
        if let frame = pendingFrame {
            pendingFrame = nil
            window.setFrame(frame, display: true)
        }
        if DebugHooks.isActive { DebugScenes.prepare(window) }
        // The default size is bigger than a small screen (or a VM's); keep the whole window on it.
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame,
           window.frame.width > screen.width || window.frame.height > screen.height {
            let size = CGSize(width: min(window.frame.width, screen.width), height: min(window.frame.height, screen.height))
            window.setFrame(CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height),
                            display: true)
        }
        window.isDocumentEdited = hasUnsavedEdits
        installKeyMonitor()
        WindowCloseInterception.install(for: window)
        let nc = NotificationCenter.default
        windowObservers.forEach(nc.removeObserver)
        windowObservers = [
            nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fullScreenWillChange() }
            },
            nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fullScreenWillChange() }
            },
            nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isFullScreen = true
                    self?.fullScreenChanging = false
                }
            },
            nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isFullScreen = false
                    self?.fullScreenChanging = false
                    self?.enteredFullScreenForSlideshow = false
                    // Left some other way (the green button, View ▸ Exit Full Screen, a slideshow ending): the
                    // window gets its toolbar and panels back.
                    self?.endPictureOnly()
                }
            },
            nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowWillClose() }
            },
            // Back from another app: see `toolbarRevision`.
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.toolbarRevision += 1 }
            },
            // Keys let go of in another window or app: the toolbar turns left again, the edits come back.
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.optionKeyDown = false
                    if self.holdingOriginalKey {
                        self.holdingOriginalKey = false
                        self.showOriginal = false
                    }
                }
            },
        ]
    }

    private func windowWillClose() {
        pickingWhiteBalance = false
        pickingMixColor = false
        removeKeyMonitor()
        stopSlideshow()
        watcher.stop()
        photosWatcher.stop()
        scanTask?.cancel()
        loadTask?.cancel()
        intelligence.cancelAll()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        ViewerRegistry.shared.remove(self)
        ViewerRegistry.shared.windowsChanged()
    }

    var undoManager: UndoManager? { window?.undoManager }

    // MARK: - Opening

    /// Coalesces the burst of `onOpenURL` calls macOS sends when several files are opened at once.
    func enqueueOpen(_ url: URL) {
        pendingOpenURLs.append(url)
        openDebounce?.cancel()
        openDebounce = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let urls = pendingOpenURLs
            pendingOpenURLs = []
            // A window already showing it (this one first) shows it again, rather than this one switching folders.
            let windows = [self] + ViewerRegistry.shared.all.filter { $0 !== self }
            if let showing = windows.first(where: { $0.showAgain(urls) }) {
                showing.window?.makeKeyAndOrderFront(nil)
                return
            }
            open(urls)
        }
    }

    /// Shows what Finder (or the Dock) opened, if it's this window's folder or a picture in it: the picture is
    /// selected, nothing else changes. False if it's somewhere else.
    private func showAgain(_ urls: [URL]) -> Bool {
        guard let folderURL, urls.count == 1, let url = urls.first?.standardizedFileURL else { return false }
        if url == folderURL { return restrictedTo == nil }
        // (Not one a filter or search is hiding: opening it again shows the whole folder.)
        guard items.contains(where: { $0.url == url }) || stackOf[url] != nil else { return false }
        select(url)
        if viewMode == .grid { viewMode = .viewer }
        return true
    }

    func open(_ urls: [URL]) {
        let urls = urls.map(\.standardizedFileURL)
        guard let first = urls.first else { return }
        if urls.count == 1 {
            if PhotosRoundTrip.isEditWithFile(first) {
                openEditWithFile(first)
                return
            }
            if PhotosCatalog.isFolder(first) {
                openPhotosLibrary(first)
            } else if FolderScanner.isDirectory(first) {
                openFolder(first, selecting: LastViewed.file(in: first))
            } else {
                openFolder(first.deletingLastPathComponent(), selecting: first)
            }
            return
        }
        let files = urls.filter { !FolderScanner.isDirectory($0) }
        if let firstFile = files.first {
            openFolder(firstFile.deletingLastPathComponent(), selecting: firstFile, restrictedTo: Set(files))
        } else {
            openFolder(first, selecting: nil)
        }
    }

    /// Photos' Edit With: just this photo (Photos' library folder isn't for browsing). macOS only lets the app
    /// read it with access to Photos, which is asked for the first time.
    private func openEditWithFile(_ file: URL, askedForAccess: Bool = false) {
        let readable: Bool = {
            guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
            try? handle.close()
            return true
        }()
        guard readable else {
            if askedForAccess {
                alert = AlertInfo(title: "AOK-ImageTool can't read the photo Photos handed over",
                                  message: "Allow it in System Settings ▸ Privacy & Security ▸ Photos, or use File ▸ Open from Photos… instead.")
            } else {
                Task {
                    try? await PhotosLibrary.requestAccess()
                    openEditWithFile(file, askedForAccess: true)
                }
            }
            return
        }
        openFolder(file.deletingLastPathComponent(), selecting: file, restrictedTo: [file])
        showToast("Editing a photo from Photos: Save sends your changes back to it", systemImage: "photo.on.rectangle")
    }

    /// Where this window is, for macOS to keep with it: nil for photos from Photos (their files don't last).
    var place: WindowPlace? {
        guard let folderURL, libraryPlace != nil || !PhotosRoundTrip.isFromPhotos(folderURL.appendingPathComponent("x")) else { return nil }
        return WindowPlace(folder: folderURL.path, image: currentURL?.path,
                           files: restrictedTo.map { $0.map(\.path).sorted().joined(separator: "\n") })
    }

    /// A window brought back at launch: its folder and picture again, if they're still there (and where it was).
    func reopen(_ place: WindowPlace, frame: NSRect? = nil) {
        if let frame {
            if let window { window.setFrame(frame, display: true) } else { pendingFrame = frame }
        }
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: place.folder, isDirectory: true)
        if folderURL == nil, PhotosCatalog.isFolder(folder) {
            return openPhotosLibrary(folder, selecting: place.image.map { URL(fileURLWithPath: $0) })
        }
        guard folderURL == nil, FolderScanner.isDirectory(folder) else { return }
        let image = place.image.map { URL(fileURLWithPath: $0) }.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        guard let files = place.files else { return openFolder(folder, selecting: image ?? LastViewed.file(in: folder)) }
        let chosen = Set(files.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }.filter { fm.fileExists(atPath: $0.path) })
        guard let first = chosen.min(by: { $0.path < $1.path }) else { return }
        openFolder(folder, selecting: image ?? first, restrictedTo: chosen)
    }

    func openFolder(_ folder: URL, selecting: URL?, restrictedTo: Set<URL>? = nil) {
        stopSlideshow()
        activeTool = nil
        folderURL = folder.standardizedFileURL
        self.restrictedTo = restrictedTo
        expandedStacks = []
        namesTask?.cancel()
        namesTask = nil
        stackFront = StackFronts.load(in: folder)
        if !PhotosRoundTrip.isFromPhotos(folder) { RecentFolders.add(folder) }
        watchFolder()
        if !searchText.isEmpty { searchText = "" }
        flagFilter = .all
        intelligence.folderDidChange(folder)

        // Unsaved edits from an earlier session, for files that haven't changed since.
        let restored = PendingEdits.shared.restore(in: folder, recursive: includeSubfolders, restrictedTo: restrictedTo)
        for (url, e) in restored where edits[url] == nil {
            // (Kept by an earlier version, edits that don't show are forgotten.)
            if e.isIdentity { PendingEdits.shared.set(nil, for: url, modificationDate: nil) } else { edits[url] = e }
        }
        window?.isDocumentEdited = hasUnsavedEdits

        // Show the requested file right away while the (possibly large) folder scan runs.
        if let selecting, let item = FolderScanner.item(for: selecting.standardizedFileURL) {
            allItems = [item]
            items = [item]
            currentIndex = 0
            loadCurrent()
        } else {
            allItems = []
            items = []
            currentIndex = nil
            clearDisplay()
        }
        rescan(selecting: selecting?.standardizedFileURL)
    }

    func showOpenPanel() {
        let panel = Self.openPanel()
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.open(Self.chosen(in: panel))
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// File ▸ Open's panel: images or folders, and a New Folder button.
    static func openPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.allowedContentTypes = SupportedFormats.readableTypes + [.folder]
        panel.message = "Choose images or a folder"
        return panel
    }

    /// What was chosen: Open with nothing selected (inside an empty folder, say) means the folder showing.
    static func chosen(in panel: NSOpenPanel) -> [URL] {
        if !panel.urls.isEmpty { return panel.urls }
        return panel.directoryURL.map { [$0] } ?? []
    }

    /// File ▸ New Folder…: a new, empty folder (named and placed in a Save panel, inside this one to start
    /// with), opened here, ready for pictures pasted, dropped, made with New Image or copied in.
    func beginNewFolder() {
        let panel = NSSavePanel()
        panel.title = "New Folder"
        panel.prompt = "Create"
        panel.nameFieldLabel = "Name:"
        panel.nameFieldStringValue = "Untitled Folder"
        panel.message = "Make a new folder for pictures, and open it."
        panel.canCreateDirectories = true
        panel.directoryURL = newImageFolder.isHere ? folderURL : FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            // (A name that's taken: the panel asked to "replace" it, which here just opens that folder.)
            if !FolderScanner.isDirectory(url) {
                do {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                } catch {
                    return showError("Couldn't make the folder", error)
                }
            }
            openFolder(url, selecting: nil)
            showToast("Opened “\(url.named.lastPathComponent)”", systemImage: "folder.badge.plus")
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    private func watchFolder() {
        if libraryPlace != nil {
            watcher.stop()
            photosWatcher.start()
        } else {
            photosWatcher.stop()
            watcher.watch(folderURL, subfolders: includeSubfolders, hidden: Prefs.showHiddenFiles)
        }
    }

    /// Edits that came with a photo from the library (or went with it), which aren't a change made here.
    func takeEdits(_ e: EditState?, for url: URL) {
        guard edits[url] != e else { return }
        edits[url] = e
        if url == currentURL { refreshDisplay() }
        window?.isDocumentEdited = hasUnsavedEdits
    }

    func rescan(selecting: URL? = nil) {
        guard let folder = folderURL else { return }
        scanTask?.cancel()
        isScanning = true
        let recursive = includeSubfolders
        let hidden = Prefs.showHiddenFiles
        let restricted = restrictedTo
        let library = libraryPlace
        // (Subfolders or hidden files just turned on or off: watched, or not, from now.)
        watchFolder()
        if let library, restricted == nil {
            scanTask = Task { await rescanLibrary(library, selecting: selecting) }
            return
        }
        scanTask = Task {
            let started = ContinuousClock.now
            let scanned = await Task.detached(priority: .userInitiated) { () -> [ImageItem] in
                // Chosen files: just those (no need to read the folder, which may not even be allowed).
                if let restricted { return restricted.compactMap(FolderScanner.item(for:)) }
                return (try? FolderScanner.scan(folder: folder, recursive: recursive, showHidden: hidden)) ?? []
            }.value
            guard !Task.isCancelled, folder == folderURL else { return }
            finishedScan(after: ContinuousClock.now - started)
            var dates: [URL: Date] = [:]
            var previousModified: [URL: Date] = [:]
            var ratings: [URL: Double] = [:]
            var pixels: [URL: Int] = [:]
            for item in allItems {
                if let d = item.dateTaken { dates[item.url] = d }
                if let m = item.modificationDate { previousModified[item.url] = m }
                if let r = item.rating { ratings[item.url] = r }
                if let n = item.pixelCount { pixels[item.url] = n }
            }
            // Files changed by another app: drop stale decodes/thumbnails.
            var currentChanged = false
            for item in scanned {
                if let old = previousModified[item.url], old != item.modificationDate {
                    ImagePipeline.shared.invalidate(item.url)
                    ThumbnailCache.shared.invalidate(item.url)
                    EditRenderer.shared.forget(item.url)
                    if item.url == currentURL { currentChanged = true }
                }
            }
            if currentChanged { decoded = nil }
            allItems = scanned.map { item in
                var item = item
                item.dateTaken = dates[item.url]
                // (A file changed elsewhere is read again.)
                if previousModified[item.url] == item.modificationDate {
                    item.rating = ratings[item.url]
                    item.pixelCount = pixels[item.url]
                }
                return item
            }
            // (The image now on screen: the user may have moved on while the folder was scanned.)
            applySortAndFilter(selecting: selecting ?? currentURL)
            if sortKey == .dateTaken { loadDatesTaken() }
            if sortKey == .dimensions { loadPixelCounts() }
            loadRatings()
            intelligence.itemsDidChange()
        }
    }

    func finishedScan(after time: Duration) {
        isScanning = false
        // A folder that takes a while to read is read again, for changes in it, a tenth of the time at most.
        watcher.spacing = min(.seconds(60), time * 10)
        photosWatcher.spacing = watcher.spacing
    }

    func applySortAndFilter(selecting target: URL? = nil) {
        let before = currentURL
        defer { currentImageMoved(from: before) }
        let keep = target ?? currentURL
        var sorted = FolderScanner.sort(allItems, by: sortKey, ascending: sortAscending, scores: intelligence.qualityScores)
        let distances = intelligence.similarityDistances
        if intelligence.similarityReference != nil, !distances.isEmpty {
            sorted = Array(allItems.filter { distances[$0.url] != nil }
                .sorted { distances[$0.url]! < distances[$1.url]! }
                .prefix(60))
        }
        var filtered = flagFilter == .edited ? sorted.filter { isUnsaved($0.url) } : sorted.filter { flagFilter.includes($0) }
        let query = trimmedSearch
        if !query.isEmpty {
            let terms = intelligence.searchTerms(for: query)
            filtered = filtered.filter { intelligence.matches($0, terms: terms) }
        }
        let stacked = stacked(filtered, keeping: keep)
        items = stacked.items
        stacks = stacked.stacks
        stackOf = stacked.stackOf
        if !selection.isEmpty {
            let chosen = selection, present = Set(items.lazy.map(\.url).filter(chosen.contains))
            if present.count != chosen.count { selection = present }
        }

        if let keep, let idx = items.firstIndex(where: { $0.url == keep }) {
            currentIndex = idx
            if decoded?.url != keep || display == nil { loadCurrent() }
        } else if items.isEmpty {
            currentIndex = nil
            clearDisplay()
        } else {
            currentIndex = min(currentIndex ?? 0, items.count - 1)
            loadCurrent()
        }
    }

    private func sortKeyDidChange() {
        if sortKey == .dateTaken { loadDatesTaken() }
        if sortKey == .rating { loadRatings() }
        if sortKey == .dimensions { loadPixelCounts() }
        if sortKey == .quality { intelligence.ensureIndexed(reason: .quality) }
        loadLibraryNames()
        applySortAndFilter()
    }

    private func searchTextDidChange(_ old: String) {
        let query = trimmedSearch
        if !query.isEmpty { intelligence.ensureIndexed(reason: .search) }
        loadLibraryNames()
        if query != old.trimmingCharacters(in: .whitespacesAndNewlines) { applySortAndFilter() }
    }

    private func loadDatesTaken() {
        let missing = allItems.filter { $0.dateTaken == nil && !PhotosCatalog.isItem($0.url) }.map(\.url)
        guard !missing.isEmpty else { return }
        Task {
            let dates = await Task.detached(priority: .utility) { () -> [URL: Date] in
                var result: [URL: Date] = [:]
                for url in missing { if let d = FolderScanner.dateTaken(for: url) { result[url] = d } }
                return result
            }.value
            allItems = allItems.map { item in
                var item = item
                if item.dateTaken == nil { item.dateTaken = dates[item.url] }
                return item
            }
            if sortKey == .dateTaken { applySortAndFilter() }
        }
    }

    /// The sizes in pixels of the images not read yet, from their headers (in the background).
    private func loadPixelCounts() {
        let missing = allItems.filter { $0.pixelCount == nil && !PhotosCatalog.isItem($0.url) }.map(\.url)
        guard !missing.isEmpty else { return }
        Task {
            let counts = await Task.detached(priority: .utility) { () -> [URL: Int] in
                var result: [URL: Int] = [:]
                for url in missing { if let n = FolderScanner.pixelCount(for: url) { result[url] = n } }
                return result
            }.value
            allItems = allItems.map { item in
                var item = item
                if item.pixelCount == nil { item.pixelCount = counts[item.url] }
                return item
            }
            if sortKey == .dimensions { applySortAndFilter() }
        }
    }

    /// The star ratings of the images not read yet, from their XMP (in the background).
    private func loadRatings() {
        let missing = allItems.filter { $0.rating == nil && !PhotosCatalog.isItem($0.url) }.map(\.url)
        guard !missing.isEmpty else { return }
        Task {
            let ratings = await Task.detached(priority: .utility) { () -> [URL: Double] in
                var result: [URL: Double] = [:]
                for url in missing { result[url] = FileTags.read(url).rating }
                return result
            }.value
            allItems = allItems.map { item in
                var item = item
                if item.rating == nil { item.rating = ratings[item.url] }
                return item
            }
            if sortKey == .rating || flagFilter.minimumStars != nil { applySortAndFilter() } else { refreshListedRatings() }
        }
    }

    /// The listed items take their (newly read) ratings, keeping their order.
    private func refreshListedRatings() {
        let ratings = Dictionary(allItems.map { ($0.url, $0.rating) }, uniquingKeysWith: { a, _ in a })
        for i in items.indices { items[i].rating = ratings[items[i].url] ?? items[i].rating }
    }

    // MARK: - Navigation

    func next() { step(1) }
    func previous() { step(-1) }

    func first() {
        guard !items.isEmpty else { return }
        navigationDirection = 1
        show(index: 0)
    }

    func last() {
        guard !items.isEmpty else { return }
        navigationDirection = -1
        show(index: items.count - 1)
    }

    func step(_ delta: Int, wrap: Bool = Prefs.wrapAround) {
        guard !items.isEmpty else { return }
        guard let i = currentIndex else {
            show(index: 0)
            return
        }
        var n = i + delta
        if wrap {
            n = ((n % items.count) + items.count) % items.count
        } else {
            n = min(max(n, 0), items.count - 1)
        }
        guard n != i else {
            NSSound.beep()
            return
        }
        navigationDirection = delta >= 0 ? 1 : -1
        show(index: n)
    }

    func show(index: Int) {
        guard items.indices.contains(index) else { return }
        if activeTool != nil { activeTool = nil }
        currentIndex = index
        selection = [items[index].url]
        gridAnchor = index
        pageIndex = 0
        if showOriginal { showOriginal = false }
        loadCurrent()
        if let folderURL, !PhotosRoundTrip.isFromPhotos(folderURL) { LastViewed.remember(items[index].url, in: folderURL) }
    }

    /// When re-sorting, filtering or a rescan puts another image on screen, what `show(index:)` resets for a
    /// new image is reset too (an open tool belongs to the image it was opened on).
    private func currentImageMoved(from before: URL?) {
        gridAnchor = currentIndex
        guard currentURL != before else { return }
        if activeTool != nil { activeTool = nil }
        pageIndex = 0
        if showOriginal { showOriginal = false }
    }

    func select(_ url: URL) {
        if let i = items.firstIndex(where: { $0.url == url }) { return show(index: i) }
        // Inside a closed stack: it becomes the copy the stack shows.
        if let root = stackOf[url] {
            stackFront[root] = url
            applySortAndFilter(selecting: url)
        }
    }

    func nextPage() {
        guard pageIndex + 1 < pageCount else { return next() }
        pageIndex += 1
        loadCurrent()
    }

    func previousPage() {
        guard pageIndex > 0 else { return previous() }
        pageIndex -= 1
        loadCurrent()
    }

    // MARK: - Loading

    private func clearDisplay() {
        loadTask?.cancel()
        decoded = nil
        display = nil
        isLoading = false
        loadError = nil
    }

    func reloadCurrent() {
        if let url = currentURL {
            ImagePipeline.shared.invalidate(url)
            ThumbnailCache.shared.invalidate(url)
        }
        loadCurrent()
    }

    private func loadCurrent() {
        loadTask?.cancel()
        fullRenderTask?.cancel()
        // A tool belongs to the image it was opened on (another one may now be current: a removed file, an undo).
        if activeTool != nil, toolImage != currentURL { activeTool = nil }
        // (Another picture opens on adjusting the whole of it.)
        if let t = adjustTarget, t.url != currentURL { adjustTarget = nil }
        guard let item = currentItem else {
            clearDisplay()
            return
        }
        let url = item.url
        let page = pageIndex
        let hdr = Prefs.hdrEnabled
        loadError = nil
        hasLiveText = false
        let now = Date()
        let rapid = now.timeIntervalSince(lastNavigation) < 0.15
        lastNavigation = now

        if let hit = ImagePipeline.shared.cached(url, page: page, hdr: hdr) {
            isLoading = false
            setDecoded(hit)
            return
        }

        isLoading = true
        decoded = nil
        let thumbnail = ThumbnailCache.shared.bestCached(url)
        if PhotosCatalog.isItem(url) { return loadLibraryPhoto(url, page: page, hdr: hdr, thumbnail: thumbnail, rapid: rapid) }
        loadTask = Task {
            let header = await Task.detached(priority: .userInitiated) { ImageDecoder.header(url: url) }.value
            guard !Task.isCancelled else { return }
            if let header, let thumbnail { showPlaceholder(thumbnail, url: url, size: header.pixelSize) }

            // While keys are auto-repeating, only show thumbnails; decode once the user pauses.
            if rapid {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
            }

            if let header, let preview = await Task.detached(priority: .userInitiated, operation: { ImageDecoder.quickPreview(url: url, header: header) }).value {
                guard !Task.isCancelled else { return }
                showPlaceholder(preview, url: url, size: header.pixelSize)
            }

            do {
                let image = try await ImagePipeline.shared.image(for: url, page: page, hdr: hdr)
                guard !Task.isCancelled, currentURL == url else { return }
                isLoading = false
                setDecoded(image)
            } catch {
                guard !Task.isCancelled, currentURL == url else { return }
                isLoading = false
                display = nil
                loadError = error.localizedDescription
            }
        }
    }

    /// A photo in the library: Photos' picture of it first, then its file, downloaded from iCloud if it's only there
    /// (not for the grid, which has no use for it).
    private func loadLibraryPhoto(_ url: URL, page: Int, hdr: Bool, thumbnail: CGImage?, rapid: Bool) {
        let looking = viewMode == .viewer
        loadCurrentName(url)
        loadTask = Task {
            var shown = thumbnail
            if shown == nil { shown = await ThumbnailCache.shared.thumbnail(for: url, tier: .large) }
            guard !Task.isCancelled else { return }
            if let shown, let size = PhotosCatalog.shared.pixelSize(of: url) { showPlaceholder(shown, url: url, size: size) }
            if rapid {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
            }
            let notice = DownloadNotice()
            let downloading: @Sendable () -> Void = { [weak self] in
                let model = self
                Task { @MainActor in
                    guard let model, model.currentURL == url, model.isLoading, !notice.shown else { return }
                    notice.shown = true
                    model.showToast("Downloading the original from iCloud…", systemImage: "icloud.and.arrow.down")
                }
            }
            do {
                try await PhotosLibrary.shared.ensureFile(url, network: looking, downloading: downloading)
                guard !Task.isCancelled else { return }
                let image: DecodedImage
                do {
                    image = try await ImagePipeline.shared.image(for: url, page: page, hdr: hdr)
                } catch PhotosLibrary.Failure.inCloud {
                    // (It was being got ready ahead, without a download, just then.)
                    image = try await ImagePipeline.shared.image(for: url, page: page, hdr: hdr)
                }
                guard !Task.isCancelled, currentURL == url else { return }
                isLoading = false
                if notice.shown { dismissToast() }
                setDecoded(image)
                PhotosLibrary.shared.trimFiles()
            } catch {
                guard !Task.isCancelled, currentURL == url else { return }
                isLoading = false
                guard looking else { return }
                if notice.shown { dismissToast() }
                display = nil
                loadError = error.localizedDescription
            }
        }
    }

    private final class DownloadNotice { var shown = false }

    private func showPlaceholder(_ image: CGImage, url: URL, size: CGSize) {
        guard currentURL == url else { return }
        displayRevision += 1
        display = DisplayImage(url: url, image: image, logicalSize: size, isPlaceholder: true, isHDR: false,
                               hasAlpha: false, animate: false, contentKey: 0, revision: displayRevision)
    }

    private func setDecoded(_ image: DecodedImage) {
        decoded = image
        refreshDisplay()
        refillExtensionIfNeeded()
        if let pending = whenLoaded, pending.url == image.url.standardizedFileURL {
            whenLoaded = nil
            pending.action()
        }
        if DebugHooks.extendOnLaunch, activeTool == nil { activeTool = .crop }
        if DebugHooks.scene != nil { DebugScenes.apply(to: self) }
        #if DEBUG
        if DebugHooks.keyTestFolder != nil { KeyTest.start(self) }
        #endif
        schedulePrefetch()
        intelligence.imageDidChange()
    }

    private func schedulePrefetch() {
        guard let i = currentIndex, items.count > 1, viewMode == .viewer || !PhotosCatalog.isItem(items[i].url) else { return }
        let dir = navigationDirection
        var urls: [URL] = []
        for offset in [dir, 2 * dir, -dir] {
            var j = i + offset
            if Prefs.wrapAround { j = ((j % items.count) + items.count) % items.count }
            if items.indices.contains(j), j != i { urls.append(items[j].url) }
        }
        ImagePipeline.shared.prefetch(urls, hdr: Prefs.hdrEnabled)
    }

    // MARK: - Display & edit rendering

    func refreshDisplay() {
        fullRenderTask?.cancel()
        guard let d = decoded, d.url == currentURL else { return }
        let e = currentEdits
        if e.isIdentity || showOriginal {
            displayRevision += 1
            display = DisplayImage(url: d.url, image: d.cgImage, logicalSize: d.pixelSize, isPlaceholder: false,
                                   isHDR: d.isHDR, hasAlpha: d.hasAlpha, animate: d.isAnimated,
                                   contentKey: contentKey(d, .identity), revision: displayRevision)
            enhanceDisplayIfNeeded()
            return
        }
        requestEditRender()
    }

    private func contentKey(_ d: DecodedImage, _ e: EditState) -> Int {
        var h = Hasher()
        h.combine(d.url)
        h.combine(d.pageIndex)
        h.combine(e.fingerprint)
        return h.finalize()
    }

    /// Renders a proxy for interactive feedback, coalescing requests while one is in flight,
    /// then swaps in a full-resolution render once edits settle.
    private func requestEditRender() {
        if renderInFlight {
            renderDirty = true
            return
        }
        renderInFlight = true
        Task {
            repeat {
                renderDirty = false
                guard let d = decoded, d.url == currentURL, !showOriginal else { break }
                let e = currentEdits
                guard !e.isIdentity else { break }
                if e.cutout == .subject { loadSubjectMaskIfNeeded(d) }
                if let time = e.keyPhoto, KeyPhotos.shared.frame(for: d.url, at: time, hdr: d.isHDR) == nil { loadKeyPhotoIfNeeded(d, time: time) }
                let output = await EditRenderer.shared.render(d, edits: e, maxDimension: Self.proxyDimension, asReady: true)
                if !renderDirty, let output, decoded === d, currentEdits == e, !showOriginal {
                    displayRevision += 1
                    display = DisplayImage(url: d.url, image: output.image, logicalSize: output.fullSize, isPlaceholder: false,
                                           isHDR: d.isHDR, hasAlpha: d.hasAlpha || e.hasTransparency, animate: false,
                                           contentKey: contentKey(d, e), revision: displayRevision)
                    scheduleFullRender(d, e)
                    enhanceDisplayIfNeeded()
                }
            } while renderDirty
            renderInFlight = false
        }
    }

    /// A background removal restored from an earlier session has no mask yet: shows the image
    /// without it meanwhile, computes it, and re-renders. Drops the cutout if no subject is found.
    private func loadSubjectMaskIfNeeded(_ d: DecodedImage) {
        let url = d.url
        guard MaskStore.shared.subjectMask(for: MaskStore.subjectKey(url, keyPhoto: edits[url]?.keyPhoto)) == nil,
              subjectMaskLoads.insert(url).inserted else { return }
        Task {
            defer { subjectMaskLoads.remove(url) }
            do {
                try await MaskStore.shared.prepare(edits[url] ?? .identity, for: d)
            } catch {
                if var e = edits[url], e.cutout == .subject {
                    e.removeCutout()
                    setEditsDictionary(url, e.isIdentity ? nil : e)
                    window?.isDocumentEdited = hasUnsavedEdits
                }
            }
            if decoded === d { refreshDisplay() }
        }
    }

    /// A key photo restored from an earlier session (or its frame let go of): shows the still meanwhile, takes
    /// the frame from the motion and renders again. If the motion is gone, the key photo is dropped, and said so;
    /// if it couldn't be read, that's said, and the key photo is kept (it's tried again on the next render).
    private func loadKeyPhotoIfNeeded(_ d: DecodedImage, time: Double) {
        let url = d.url
        guard keyPhotoLoads.insert(url).inserted else { return }
        Task {
            defer { keyPhotoLoads.remove(url) }
            do {
                try await KeyPhotos.shared.prepare(d, time: time)
            } catch KeyPhotos.Failure.notLive {
                if var e = edits[url], e.keyPhoto == time {
                    e.keyPhoto = nil
                    setEditsDictionary(url, e.isIdentity ? nil : e)
                    window?.isDocumentEdited = hasUnsavedEdits
                    showError("Couldn't show the key photo of “\(url.named.lastPathComponent)”", KeyPhotos.Failure.notLive)
                }
                return
            } catch {
                showError("Couldn't show the key photo of “\(url.named.lastPathComponent)”", error)
                return
            }
            if decoded === d { refreshDisplay() }
        }
    }

    private func scheduleFullRender(_ d: DecodedImage, _ e: EditState) {
        fullRenderTask?.cancel()
        guard max(d.pixelSize.width, d.pixelSize.height) > Self.proxyDimension else { return }
        fullRenderTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            guard let output = await EditRenderer.shared.render(d, edits: e, maxDimension: nil) else { return }
            guard !Task.isCancelled, decoded === d, currentEdits == e, !showOriginal else { return }
            displayRevision += 1
            display = DisplayImage(url: d.url, image: output.image, logicalSize: output.fullSize, isPlaceholder: false,
                                   isHDR: d.isHDR, hasAlpha: d.hasAlpha || e.hasTransparency, animate: false,
                                   contentKey: contentKey(d, e), revision: displayRevision)
        }
    }

    /// With "Sharpen Enlarged Images with AI" on, swaps in an AI-upscaled copy of an image shown larger
    /// than its pixels, at the shown scale. Same logical size, so zoom and Live Text don't change.
    func enhanceDisplayIfNeeded() {
        enhanceTask?.cancel()
        guard Prefs.aiEnhanceEnlarged, SuperResolution.isSupported else { return }
        enhanceTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let shown = display, !shown.isPlaceholder, !shown.animate, !shown.isHDR else { return }
            let base = (enhanced?.revision == shown.revision ? enhanced?.base : nil) ?? shown.image
            let scale = min(CGFloat(SuperResolution.factor), zoomPercent / 100)
            let current = CGFloat(shown.image.width) / CGFloat(max(base.width, 1))
            guard scale > 1.15, scale > current * 1.1,
                  abs(CGFloat(base.width) - shown.logicalSize.width) < 1,
                  SuperResolution.fits(width: base.width, height: base.height),
                  SuperResolution.modelState == .ready else { return }
            guard let image = try? await SuperResolution.upscale(base, scale: scale),
                  !Task.isCancelled, display?.revision == shown.revision else { return }
            displayRevision += 1
            enhanced = (displayRevision, base)
            display = DisplayImage(url: shown.url, image: image, logicalSize: shown.logicalSize, isPlaceholder: false,
                                   isHDR: false, hasAlpha: shown.hasAlpha, animate: false,
                                   contentKey: shown.contentKey, revision: displayRevision)
        }
    }

    // MARK: - Canvas callbacks

    func zoomDidChange(percent: Double, isFit: Bool) {
        if abs(zoomPercent - percent) > 0.5 {
            zoomPercent = percent
            enhanceDisplayIfNeeded()
        }
        if isFitMode != isFit { isFitMode = isFit }
    }

    func liveTextDidUpdate(hasText: Bool) {
        hasLiveText = hasText
    }

    func zoomIn() { viewMode == .grid ? adjustGridSize(by: 1.2) : canvas?.zoomIn() }
    func zoomOut() { viewMode == .grid ? adjustGridSize(by: 1 / 1.2) : canvas?.zoomOut() }
    func zoomToFit() { canvas?.fit() }
    func zoomToActualSize() { canvas?.actualSize() }

    func toggleFitActual() {
        if isFitMode { canvas?.actualSize() } else { canvas?.fit() }
    }

    func adjustGridSize(by factor: Double) {
        gridThumbnailSize = min(max(gridThumbnailSize * factor, 80), 420)
    }

    // MARK: - Modes

    func toggleInspector(_ tab: InspectorTab) {
        if showInspector && inspectorTab == tab {
            showInspector = false
        } else {
            inspectorTab = tab
            showInspector = true
        }
    }

    func toggleViewMode() {
        viewMode = viewMode == .viewer ? .grid : .viewer
    }

    // MARK: - Full screen

    /// The window itself is full screen (asked of the window: one that macOS brought back full screen never
    /// sent a notification).
    private var windowIsFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    /// The window is about to change to or from full screen; F and Esc wait until it has (or, should it never
    /// say so, a few seconds).
    private func fullScreenWillChange() {
        fullScreenChanging = true
        fullScreenChanges += 1
        let change = fullScreenChanges
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.fullScreenChanges == change { self?.fullScreenChanging = false }
        }
    }

    /// The window to or from macOS's full screen, with its toolbar and panels as they are (Esc, the slideshow).
    func toggleWindowFullScreen() {
        guard !fullScreenChanging else { return }
        window?.toggleFullScreen(nil)
    }

    /// F: the picture alone on the whole screen, and back to how the window was.
    func toggleFullScreen() {
        guard !fullScreenChanging else { return }
        if pictureOnly { endPictureOnly() } else { beginPictureOnly() }
    }

    /// (`inWindow` leaves the window as it is, for `-debugScene pictureonly`: a run in the background mustn't
    /// take the screen.)
    func beginPictureOnly(inWindow: Bool = false) {
        // (With no picture to show, F is the window's own full screen.)
        guard currentItem != nil else { return toggleWindowFullScreen() }
        let fromGrid = viewMode == .grid
        if fromGrid { viewMode = .viewer }
        let already = windowIsFullScreen || inWindow
        pictureOnlyRestore = (leaveFullScreen: !already, grid: fromGrid, inspector: showInspector, toolbar: window?.toolbar?.isVisible ?? false)
        showInspector = false
        pictureOnly = true
        // (The toolbar's own switch, as View ▸ Hide Toolbar would set it: a toolbar hidden with SwiftUI's
        // modifier keeps its place, empty, across the top of the screen.)
        window?.toolbar?.isVisible = false
        if !already { window?.toggleFullScreen(nil) }
        // The pointer is in the way of the picture until it's moved.
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    /// Ends F's full screen: the toolbar and panels come back, the inspector if it was open, and the window
    /// leaves full screen if F took it there. `restoringView` also goes back to the grid F was pressed in
    /// (not when the grid or a panel was asked for, which is where to be).
    func endPictureOnly(restoringView: Bool = true) {
        guard pictureOnly else { return }
        let restore = pictureOnlyRestore
        pictureOnly = false
        if restore.toolbar { window?.toolbar?.isVisible = true }
        if restore.inspector { showInspector = true }
        if restoringView, restore.grid { viewMode = .grid }
        if restore.leaveFullScreen, windowIsFullScreen { window?.toggleFullScreen(nil) }
    }

    func toggleSlideshow() {
        isSlideshowRunning ? stopSlideshow() : startSlideshow()
    }

    func startSlideshow() {
        guard items.count > 1 else { return }
        viewMode = .viewer
        activeTool = nil
        isSlideshowRunning = true
        isSlideshowPaused = false
        if !isFullScreen {
            enteredFullScreenForSlideshow = true
            window?.toggleFullScreen(nil)
        }
        runSlideshowTimer()
        showToast("Slideshow — Space to pause, Esc to stop", systemImage: "play.rectangle")
    }

    private func runSlideshowTimer() {
        slideshowTask?.cancel()
        slideshowTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Prefs.slideshowInterval))
                guard !Task.isCancelled else { break }
                step(1, wrap: true)
            }
        }
    }

    func toggleSlideshowPause() {
        guard isSlideshowRunning else { return }
        isSlideshowPaused.toggle()
        if isSlideshowPaused {
            slideshowTask?.cancel()
            showToast("Paused", systemImage: "pause.fill")
        } else {
            runSlideshowTimer()
            showToast("Playing", systemImage: "play.fill")
        }
    }

    func stopSlideshow() {
        guard isSlideshowRunning else { return }
        slideshowTask?.cancel()
        isSlideshowRunning = false
        isSlideshowPaused = false
        if enteredFullScreenForSlideshow, isFullScreen { window?.toggleFullScreen(nil) }
        enteredFullScreenForSlideshow = false
    }

    // MARK: - Toasts

    func showToast(_ text: String, systemImage: String? = nil, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        toast = ToastMessage(text: text, systemImage: systemImage, actionTitle: actionTitle)
        toastAction = action
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(action == nil ? 2.5 : 5))
            guard !Task.isCancelled else { return }
            withAnimation { toast = nil }
        }
    }

    func performToastAction() {
        toastAction?()
        toastAction = nil
        withAnimation { toast = nil }
    }

    func dismissToast() {
        toast = nil
    }

    func showError(_ title: String, _ error: Error) {
        alert = AlertInfo(title: title, message: error.localizedDescription)
    }

    // MARK: - Mutating the item list (used by file operations)

    func updateItem(_ url: URL, _ change: (inout ImageItem) -> Void) {
        if let i = allItems.firstIndex(where: { $0.url == url }) { change(&allItems[i]) }
        if let i = items.firstIndex(where: { $0.url == url }) { change(&items[i]) }
    }

    func removeItems(_ urls: Set<URL>) {
        let oldIndex = currentIndex ?? 0
        let currentRemoved = currentURL.map(urls.contains) ?? false
        allItems.removeAll { urls.contains($0.url) }
        if urls.contains(where: { stackOf[$0] != nil }) {
            // A stack shows its next copy in place of a removed one.
            for url in urls where edits[url] != nil { setEditsDictionary(url, nil) }
            applySortAndFilter(selecting: currentRemoved ? nil : currentURL)
            return
        }
        items.removeAll { urls.contains($0.url) }
        selection.subtract(urls)
        for url in urls where edits[url] != nil { setEditsDictionary(url, nil) }
        if items.isEmpty {
            currentIndex = nil
            clearDisplay()
        } else if currentRemoved {
            currentIndex = min(oldIndex, items.count - 1)
            if let url = currentURL { selection = [url] }
            loadCurrent()
        } else if let url = decoded?.url, let i = items.firstIndex(where: { $0.url == url }) {
            currentIndex = i
        }
    }

    /// Puts another item (one of a stack's copies) in the list at `index`.
    func replaceListedItem(at index: Int, with item: ImageItem) {
        items[index] = item
    }

    /// Adds a file this window made (a copy, an export) to the list, if it belongs in it.
    /// A file just made here joins the list. `edits`: the edits it starts with (a tool's copy of a cropped picture
    /// is the whole picture, with the crop its own edit: see `saveCopy`), there before it's listed, so it's never
    /// shown without them, nor left out when only edited pictures are showing.
    func insertItem(_ item: ImageItem, select: Bool, edits starting: EditState? = nil) {
        guard isInFolder(item.url) else { return }
        let starting = starting.flatMap { $0.isIdentity ? nil : $0 }
        if let starting { edits[item.url] = starting }
        if restrictedTo != nil { restrictedTo?.insert(item.url.standardizedFileURL) }
        allItems.removeAll { $0.url == item.url }
        allItems.append(item)
        applySortAndFilter(selecting: select ? item.url : nil)
        intelligence.itemsDidChange()
        guard let starting else { return }
        // (Now that it's listed: kept for the next launch, and told to another window on this folder.)
        setEditsDictionary(item.url, starting)
        window?.isDocumentEdited = hasUnsavedEdits
    }

    /// One of the pictures this window is on: in its folder, and among the chosen ones when it shows only those.
    func belongsHere(_ url: URL) -> Bool { isInFolder(url) && restrictedTo?.contains(url) ?? true }

    /// In the folder this window is on (or under it, with subfolders shown).
    private func isInFolder(_ url: URL) -> Bool {
        guard let folderURL else { return false }
        let parent = url.deletingLastPathComponent().standardizedFileURL
        return parent == folderURL || (includeSubfolders && parent.path.hasPrefix(folderURL.path + "/"))
    }

    func replaceURL(_ old: URL, with newItem: ImageItem) {
        if let e = edits.removeValue(forKey: old) {
            edits[newItem.url] = e
            PendingEdits.shared.move(from: old, to: newItem.url)
            // (Other windows see the new name when they next look at the folder.)
            for other in ViewerRegistry.shared.all where other !== self {
                if let e = other.edits.removeValue(forKey: old) { other.edits[newItem.url] = e }
            }
        }
        if let i = allItems.firstIndex(where: { $0.url == old }) { allItems[i] = newItem }
        if let i = items.firstIndex(where: { $0.url == old }) { items[i] = newItem }
        if selection.remove(old) != nil { selection.insert(newItem.url) }
        if stackOf[old] != nil {
            if expandedStacks.remove(old) != nil { expandedStacks.insert(newItem.url) }
            if let front = stackFront.removeValue(forKey: old) { stackFront[newItem.url] = front }
            for (root, front) in stackFront where front == old { stackFront[root] = newItem.url }
            applySortAndFilter()
        }
        ImagePipeline.shared.invalidate(old)
        ThumbnailCache.shared.invalidate(old)
        if decoded?.url == old { loadCurrent() }
    }

    // Internal setter for edit bookkeeping in other files. Also keeps the copy that survives a relaunch current.
    func setEditsDictionary(_ url: URL, _ state: EditState?) {
        let state = state.flatMap { $0.isIdentity ? nil : $0 }
        let wasEdited = edits[url] != nil
        edits[url] = state
        // (Showing only edited images: one that's reverted, or newly edited, comes or goes.)
        if flagFilter == .edited, wasEdited != (state != nil) { applySortAndFilter(selecting: currentURL) }
        for other in ViewerRegistry.shared.all where other !== self { other.mirrorEdits(state, for: url) }
        // (Not for a photo opened from Photos: its working file is gone after a relaunch.)
        guard !PhotosLibrary.isWorkingFile(url) else { return }
        PendingEdits.shared.set(state, for: url, modificationDate: allItems.first { $0.url == url }?.modificationDate)
    }

    /// Another window changed `url`'s edits: they change here too, if this window has the image (two windows
    /// on one folder show the same edits, so saving in one doesn't leave them in the other).
    ///
    /// Also for a file of this folder that isn't listed here yet: a copy the other window has just made, whose
    /// edits (its crop: see `saveCopy`) arrive before the folder is read again.
    private func mirrorEdits(_ state: EditState?, for url: URL) {
        guard edits[url] != state, edits[url] != nil || allItems.contains(where: { $0.url == url })
                || (state != nil && restrictedTo == nil && isInFolder(url)) else { return }
        let wasEdited = edits[url] != nil
        edits[url] = state
        if flagFilter == .edited, wasEdited != (state != nil) { applySortAndFilter(selecting: currentURL) }
        if url == currentURL { refreshDisplay() }
        window?.isDocumentEdited = hasUnsavedEdits
    }

    /// The unsaved edits that are only in this window: closing it leaves any other window's alone.
    var unsavedURLsOnlyHere: [URL] {
        let others = ViewerRegistry.shared.all.filter { $0 !== self }
        return unsavedURLs.filter { url in !others.contains { $0.isUnsaved(url) } }
    }
}

/// Weak registry of open viewer windows (used to warn about unsaved edits on quit, and to share edits between
/// windows on the same images).
@Observable
final class ViewerRegistry {
    static let shared = ViewerRegistry()
    @ObservationIgnored private var models: [WeakModel] = []
    /// How many windows are open (with more than one, each says which folder it's on).
    private(set) var windowCount = 0

    private struct WeakModel {
        weak var model: ViewerModel?
    }

    func add(_ model: ViewerModel) {
        models.removeAll { $0.model == nil }
        models.append(WeakModel(model: model))
    }

    func remove(_ model: ViewerModel) {
        models.removeAll { $0.model == nil || $0.model === model }
    }

    var all: [ViewerModel] { models.compactMap(\.model) }

    func windowsChanged() {
        windowCount = all.filter { $0.window != nil }.count
    }
}
