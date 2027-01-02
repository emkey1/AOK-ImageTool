import ImagePlayground
import SwiftUI

/// A window's folder, picture, and the files it was opened with when it shows just those (paths, one a line).
struct WindowPlace: Equatable {
    var folder: String
    var image: String?
    var files: String?
}

struct ViewerWindow: View {
    @Environment(\.openWindow) private var openWindow
    @State private var model = ViewerModel()
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .detailOnly
    // (Kept by macOS with the window, so one brought back at launch shows its folder again.)
    @SceneStorage("folder") private var savedFolder: String?
    @SceneStorage("image") private var savedImage: String?
    @SceneStorage("files") private var savedFiles: String?

    var body: some View {
        @Bindable var model = model
        // (Full screen with F shows the picture alone: the sidebar is put away, and comes back as it was.)
        // The sidebar opens only when asked (its toolbar button, View menu or shortcut, all of which act once
        // the button is let go), never while a mouse button is held: a press or a stroke near the window's
        // left edge, painting what to remove, would otherwise catch the closed sidebar's edge and pull it open.
        let sidebar = Binding(get: { model.pictureOnly ? .detailOnly : sidebarVisibility },
                              set: { value in
                                  guard !model.pictureOnly else { return }
                                  if sidebarVisibility == .detailOnly, value != .detailOnly, NSEvent.pressedMouseButtons != 0 { return }
                                  sidebarVisibility = value
                              })
        NavigationSplitView(columnVisibility: sidebar) {
            FolderSidebar()
                .navigationSplitViewColumnWidth(min: 180, ideal: 230, max: 340)
        } detail: {
            MainContent()
                // (In full screen with F the picture has the whole screen, up to its top edge.)
                .ignoresSafeArea(.container, edges: model.pictureOnly ? .top : [])
                .toolbar { ViewerToolbar() }
                .inspector(isPresented: $model.showInspector) {
                    InspectorPanel()
                        .inspectorColumnWidth(min: 290, ideal: 330, max: 460)
                }
        }
        .focusedSceneValue(\.viewer, model)
        .navigationTitle(model.windowTitle)
        .navigationSubtitle(model.windowSubtitle)
        .searchable(text: $model.searchText, placement: .toolbar, prompt: Text("Search images"))
        .onSubmit(of: .search) { model.focusCanvas() }
        .onOpenURL { model.enqueueOpen($0) }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .background(WindowAccessor { window in
            model.attach(to: window)
            Self.stopSidebarSpringLoading(in: window)
        })
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
            return !urls.isEmpty
        }
        .sheet(item: $model.exportRequest) { ExportSheet(request: $0) }
        .sheet(item: $model.renameTarget) { RenameSheet(item: $0) }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsSheet() }
        .sheet(isPresented: $model.showDuplicates) { DuplicatesSheet() }
        .sheet(isPresented: $model.showGenerateBackground) { GenerateBackgroundSheet() }
        .sheet(isPresented: $model.showBlackAndWhite) { BlackAndWhiteSheet() }
        .sheet(isPresented: $model.showFixBlur) { FixBlurSheet() }
        .sheet(isPresented: $model.showNewImage) { NewImageSheet() }
        .sheet(item: $model.combineRequest) { CombineSheet(request: $0) }
        .sheet(item: $model.stitchRequest) { StitchSheet(request: $0) }
        .sheet(item: $model.presetNaming) { PresetNameSheet(naming: $0) }
        .alert(model.alert?.title ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        } message: {
            Text(model.alert?.message ?? "")
        }
        .modifier(PlaygroundSheet(model: model))
        .onAppear {
            let pending = PendingOpen.take()
            // (Only the launch's first window gets them, whatever it shows.)
            let lastTime = WindowSession.takeAtLaunch()
            if !pending.isEmpty {
                model.open(pending)
            } else if !PendingOpen.windows.isEmpty {
                let window = PendingOpen.windows.removeFirst()
                model.reopen(window.place, frame: window.frame)
            } else if let folder = savedFolder {
                model.reopen(WindowPlace(folder: folder, image: savedImage, files: savedFiles))
            } else if !lastTime.isEmpty {
                reopen(lastTime)
            }
            if DebugScenes.showsSidebar { sidebarVisibility = .all }
        }
        // (Again as a tool opens, in case SwiftUI has made the sidebar afresh.)
        .onChange(of: model.activeTool) { _, tool in
            if tool != nil, let window = model.window { Self.stopSidebarSpringLoading(in: window, retries: 0) }
        }
        .onChange(of: model.place) { _, place in
            savedFolder = place?.folder
            savedImage = place?.image
            savedFiles = place?.files
        }
        // Outermost, so sheets, alerts, toolbar and inspector all see the model.
        .environment(model)
    }

    /// A sidebar is "spring-loaded" by default: holding a drag, or pressing firmly, at the closed sidebar's edge
    /// opens it for a moment. Here the edge is the picture's left side, where you paint and drag, so it isn't.
    /// (SwiftUI makes the split view once the window has its content: looked for again shortly after.)
    static func stopSidebarSpringLoading(in window: NSWindow, retries: Int = 3) {
        // (The split view's controller is its delegate; SwiftUI keeps it out of the window's controller tree.)
        func splitViews(_ v: NSView?) -> [NSSplitView] {
            guard let v else { return [] }
            return ((v as? NSSplitView).map { [$0] } ?? []) + v.subviews.flatMap { splitViews($0) }
        }
        let found = splitViews(window.contentView)
        let items = found.compactMap { $0.delegate as? NSSplitViewController }.flatMap(\.splitViewItems).filter { $0.behavior == .sidebar }
        items.forEach { $0.isSpringLoaded = false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["AOK_SIDEBAR_TRACE"] != nil {
            let kinds = found.map { "\(type(of: $0)) delegate \($0.delegate.map { "\(type(of: $0))" } ?? "none")" }
            fputs("split views: \(kinds); sidebar items no longer spring-loaded: \(items.count) (retries left \(retries))\n", stderr)
        }
        #endif
        if items.isEmpty, retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { stopSidebarSpringLoading(in: window, retries: retries - 1) }
        }
    }

    /// The first window of a launch brings back the windows open at quit, unless macOS brought back its own or
    /// the app was opened to show files.
    private func reopen(_ windows: [WindowSession.Window]) {
        Task {
            // (Windows macOS restores, or a file the app was opened with, arrive just after this one.)
            try? await Task.sleep(for: .milliseconds(300))
            guard model.folderURL == nil, ViewerRegistry.shared.windowCount <= 1, !WindowSession.launchedToOpenFiles else { return }
            // This window takes the backmost; the others open in front of it, the frontmost last.
            model.reopen(windows[windows.count - 1].place, frame: windows[windows.count - 1].frame)
            for window in windows.dropLast().reversed() {
                PendingOpen.windows.append(window)
                openWindow(id: "viewer")
            }
        }
    }
}

/// Image Playground: "Reimagine" (from the current image), a scene to put behind a cutout
/// (Intelligence ▸ Background ▸ Generate…), and a new picture from New Image from Description's description. The sheets hang off a background view, so switching between
/// having an image and not doesn't rebuild the window.
private struct PlaygroundSheet: ViewModifier {
    @Bindable var model: ViewerModel

    func body(content: Content) -> some View {
        if #available(macOS 15.1, *) {
            content.background { PlaygroundSheets(model: model) }
        } else {
            content
        }
    }
}

@available(macOS 15.1, *)
private struct PlaygroundSheets: View {
    @Bindable var model: ViewerModel

    var body: some View {
        Group {
            if let url = model.currentURL {
                Color.clear.imagePlaygroundSheet(isPresented: $model.showPlayground, concepts: [], sourceImageURL: url) { result in
                    model.intelligence.savePlaygroundImage(from: result)
                }
            } else {
                Color.clear.imagePlaygroundSheet(isPresented: $model.showPlayground, concepts: []) { result in
                    model.intelligence.savePlaygroundImage(from: result)
                }
            }
        }
        .background {
            Color.clear.imagePlaygroundSheet(isPresented: $model.showBackgroundPlayground, concepts: []) { url in
                model.useGeneratedBackground(from: url)
            }
        }
        .background {
            Color.clear.imagePlaygroundSheet(isPresented: $model.showNewImagePlayground, concept: model.newImageDescription) { url in
                model.saveNewImage(from: url, description: model.newImageDescription)
            }
        }
    }
}

struct MainContent: View {
    @Environment(ViewerModel.self) private var model

    var body: some View {
        Group {
            if model.folderURL == nil {
                WelcomeView()
            } else {
                VStack(spacing: 0) {
                    if let reference = model.intelligence.similarityReference, !model.pictureOnly {
                        SimilarityBanner(reference: reference)
                    }
                    ZStack {
                        switch model.viewMode {
                        case .viewer: ViewerPane()
                        case .grid: GridPane()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.showsFilmstrip {
                        Divider()
                        FilmstripView()
                    }
                }
            }
        }
        .overlay(alignment: .bottom) { ToastView() }
    }
}

struct ViewerPane: View {
    @Environment(ViewerModel.self) private var model

    var body: some View {
        ZStack {
            ImageCanvas(model: model)

            if let tool = model.activeTool {
                switch tool {
                case .crop: CropEditor()
                case .selectObject: ObjectSelectEditor()
                case .selectToAdjust: ObjectSelectEditor(toAdjust: true)
                case .adjustObjects: ObjectAdjustBar()
                case .removeObjects: RemoveObjectsEditor()
                case .changeObjects: RemoveObjectsEditor(mode: .change)
                case .cloneHeal: RemoveObjectsEditor(mode: .clone)
                case .removeShadows: RemoveObjectsEditor(mode: .shadow)
                case .removeReflections: RemoveObjectsEditor(mode: .reflection)
                case .keyPhoto: KeyPhotoEditor()
                }
            } else {
                stateOverlay
                CanvasBadges()
            }
        }
    }

    @ViewBuilder
    private var stateOverlay: some View {
        if model.items.isEmpty && !model.isScanning {
            if !model.trimmedSearch.isEmpty {
                ContentUnavailableView.search(text: model.trimmedSearch)
            } else if model.flagFilter != .all {
                if model.flagFilter.minimumStars != nil {
                    ContentUnavailableView("Nothing Rated \(model.flagFilter.title)", systemImage: "star.slash",
                                           description: Text("Press 1–5 to rate images (again for a half star)."))
                } else {
                    ContentUnavailableView("No \(model.flagFilter.title)", systemImage: "flag.slash",
                                           description: Text("Press P to pick or X to reject images."))
                }
            } else {
                EmptyFolderView()
            }
        } else if let error = model.loadError {
            ContentUnavailableView("Can't Display Image", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if model.isLoading && model.display == nil {
            ProgressView().controlSize(.large)
        }
    }
}

/// Small status overlays on the canvas: flag, edit state, HDR, pages, AI work in progress.
struct CanvasBadges: View {
    @Environment(ViewerModel.self) private var model

    var body: some View {
        VStack {
            HStack(alignment: .top, spacing: 6) {
                if model.currentIsLive, !model.pictureOnly {
                    LiveBadge()
                }
                Group {
                if let item = model.currentItem, item.flag == .pick, PhotosCatalog.isItem(item.url) {
                    Badge(text: "Favorite", systemImage: "heart.fill", tint: .pink)
                } else if let item = model.currentItem, item.flag != .none {
                    Badge(text: item.flag == .pick ? "Pick" : "Reject",
                          systemImage: item.flag == .pick ? "flag.fill" : "xmark.circle.fill",
                          tint: item.flag == .pick ? .green : .red)
                }
                if model.showOriginal {
                    Badge(text: "Original", systemImage: "eye", tint: .orange)
                } else if !model.currentEdits.isIdentity, !model.pictureOnly {
                    Badge(text: "Edited", systemImage: "slider.horizontal.3", tint: .accentColor)
                }
                if model.decoded?.isHDR == true, model.display?.isHDR == true, !model.pictureOnly {
                    Badge(text: "HDR", systemImage: "sun.max.fill", tint: .yellow)
                }
                if model.lockZoom, !model.pictureOnly {
                    Badge(text: "Zoom Locked", systemImage: "lock.fill", tint: .secondary)
                }
                }
                .allowsHitTesting(false)
                Spacer()
                if let busy = model.intelligence.busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(busy).font(.callout)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .glassBackground(in: .capsule)
                    .allowsHitTesting(false)
                } else if let progress = model.extendProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("\(model.currentEdits.effectiveExtendMethod == .generate ? "Generating" : "Extending")… \(Int(progress * 100))%")
                            .font(.callout).monospacedDigit()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .glassBackground(in: .capsule)
                    .allowsHitTesting(false)
                } else if model.isLoading && model.display != nil {
                    ProgressView().controlSize(.small)
                        .padding(8)
                        .glassBackground(in: .circle)
                        .allowsHitTesting(false)
                }
            }
            Spacer()
            if model.pageCount > 1 {
                HStack(spacing: 12) {
                    Button { model.previousPage() } label: { Image(systemName: "chevron.left") }
                        .disabled(model.pageIndex == 0)
                    Text("Page \(model.pageIndex + 1) of \(model.pageCount)")
                        .monospacedDigit()
                    Button { model.nextPage() } label: { Image(systemName: "chevron.right") }
                        .disabled(model.pageIndex + 1 >= model.pageCount)
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassBackground(in: .capsule)
            }
        }
        .padding(12)
    }
}

/// A Live Photo's badge, as in Photos: the pointer over it plays the motion (so does a click, again).
struct LiveBadge: View {
    @Environment(ViewerModel.self) private var model

    var body: some View {
        let preparing = if case .preparing = model.livePlayback { true } else { false }
        HStack(spacing: 4) {
            if preparing {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "livephoto")
            }
            Text("LIVE")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(model.livePlayback == .idle ? Color.primary : Color.yellow)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .glassBackground(in: .capsule)
        .contentShape(.capsule)
        .onHover { inside in
            if inside, model.livePlayback == .idle { model.playLivePhoto() }
        }
        .onTapGesture { model.playLivePhoto() }
        .help("Play the Live Photo (Image ▸ Play Live Photo)")
    }
}

struct Badge: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .glassBackground(in: .capsule)
    }
}

struct SimilarityBanner: View {
    @Environment(ViewerModel.self) private var model
    let reference: URL

    var body: some View {
        HStack {
            Image(systemName: "sparkles.rectangle.stack")
            Text("Images similar to **\(reference.named.lastPathComponent)**")
            Spacer()
            Button("Show All") { model.intelligence.clearSimilar() }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }
}

struct ToastView: View {
    @Environment(ViewerModel.self) private var model

    var body: some View {
        if let toast = model.toast {
            HStack(spacing: 10) {
                if let icon = toast.systemImage { Image(systemName: icon) }
                Text(toast.text).lineLimit(2)
                if let action = toast.actionTitle {
                    Button(action) { model.performToastAction() }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .glassBackground(in: .capsule)
            .padding(.bottom, model.showsFilmstrip ? 100 : 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(toast.id)
            .onTapGesture { model.dismissToast() }
        }
    }
}

/// Gives the model its hosting NSWindow (for key handling, full screen, sheets).
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {}

    final class TrackingView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// Image Playground (macOS 15.1+, on Macs with Apple Intelligence).
enum PlaygroundSupport {
    static var isAvailable: Bool {
        if #available(macOS 15.1, *) { return ImagePlaygroundViewController.isAvailable }
        return false
    }
}
