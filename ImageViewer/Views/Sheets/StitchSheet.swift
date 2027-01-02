import SwiftUI
import UniformTypeIdentifiers

/// Intelligence ▸ Stitch Pictures…: pictures taken from one spot, the camera turned between them, joined into
/// one. They're lined up by what they show; the result can be kept flat (straight lines stay straight) or
/// wrapped (for wide views), leveled, tilted and turned; and what no picture covers is cropped away or filled.
/// Saved as a copy of the first picture.
struct StitchSheet: View {
    @Environment(ViewerModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: StitchRequest

    /// A picture in the set, as it shows here (edits applied), at the size it's worked with while the sheet is open.
    private struct Entry: Identifiable {
        let id = UUID()
        let url: URL
        let decoded: DecodedImage
        let picture: Stitch.Picture
        let thumbnail: CGImage?
    }

    /// How far a fill has got, read a few times a second while it's being made (the fill runs off the main actor).
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0.0
        var fraction: Double {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @State private var entries: [Entry] = []
    @State private var layout: Stitch.Layout?
    @State private var look = Stitch.Look()
    @State private var edges = StitchEdges.crop
    @State private var method = GenerativeModel.isSupported ? Prefs.preferredExtendMethod : .match
    @State private var preview: Stitch.Stitched?
    @State private var previewFor: Stitch.Look?
    @State private var filling: Stitch.Filling?
    @State private var filled: CGImage?
    /// With Fill: the part of the stitched picture that's kept (0...1 of it each way, from its top left), set by
    /// dragging the frame on it; nil: all of it.
    @State private var frame: CGRect?
    /// The frame the filling was made for. (A frame drawn in within it keeps the filling.)
    @State private var filledFrame: CGRect?
    /// How much of any part of the preview the pictures cover.
    @State private var cover: Stitch.Cover?
    @State private var fullSize: CGSize?
    @State private var seed: UInt64 = 1
    @State private var working: String?
    @State private var progress: Double?
    @State private var error: String?
    @State private var rendering: Task<Void, Never>?
    @State private var job: Task<Void, Never>?
    @State private var cancel: CancelFlag?
    @State private var adding = false
    /// Fill asked for Generate's model, which wasn't here: filled once it is.
    @State private var fillWhenInstalled = false

    private static let previewSide = 1800

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Stitch Pictures", systemImage: "rectangle.split.3x1").font(.title2.weight(.bold))
            Text("Pictures taken from one spot, the camera turned between them, joined into one. Flat keeps straight lines straight; Level, Tilt and Turn re-aim the view.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            strip
            canvas
            controls
            if let message = error ?? note {
                Text(message).font(.caption).foregroundStyle(error != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let working {
                    if let progress {
                        ProgressView(value: progress).frame(width: 120)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(working).foregroundStyle(.secondary)
                    if cancel != nil {
                        Button("Stop") { cancel?.set() }.controlSize(.small)
                    }
                } else if awaitingModel {
                    // (The window says how the download is going too, but behind this sheet.)
                    ModelDownloadNote(model: .generativeFill)
                } else if let size = savedSize {
                    Text("Makes a picture \(Int(size.width).formatted()) × \(Int(size.height).formatted()) pixels").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") {
                    cancel?.set()
                    job?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save Stitched") { save() }
                    .prominentButtonStyle()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .help(edges == .fill && !canSave ? "Fill what the pictures don't cover first, or choose Crop"
                                                           : "Save it as a new picture beside the first one, stacked with it")
            }
        }
        .padding(20)
        .frame(width: sheetSize.width, height: sheetSize.height)
        .task { await start() }
        .onChange(of: look) { render() }
        .onChange(of: edges) { fillWhenInstalled = false }
        .onChange(of: frame) {
            // (A filling holds for a frame drawn in within the one it was made for, and no other.)
            if filling != nil, !StitchFrame.holds(filledFrame ?? StitchFrame.whole, frame ?? StitchFrame.whole) { dropFilling() }
            fillWhenInstalled = false
        }
        .onChange(of: ModelDownloads.shared.installCount) {
            guard fillWhenInstalled, GenerativeModel.isInstalled else { return }
            fillWhenInstalled = false
            if working == nil, filling == nil, preview != nil, previewFor == look { fill() }
        }
        .onDisappear {
            cancel?.set()
            job?.cancel()
            rendering?.cancel()
        }
    }

    private var sheetSize: CGSize {
        let window = model.window?.contentLayoutRect.size ?? CGSize(width: 1280, height: 840)
        let height = max(620, window.height * 0.9)
        return CGSize(width: max(820, min(window.width * 0.92, height * 1.5)), height: height)
    }

    /// Whether Fill is waiting for Generate's model to be downloaded (or was, and it couldn't be).
    private var awaitingModel: Bool {
        guard edges == .fill, method == .generate else { return false }
        return ModelDownloadNote.isFetching(.generativeFill)
            || (fillWhenInstalled && ModelDownloads.shared.failure[DownloadableModel.generativeFill.id] != nil)
    }

    private var canSave: Bool {
        guard working == nil, let preview, previewFor == look else { return false }
        // (With nothing uncovered there's nothing to fill: what's kept is saved as it is.)
        return edges == .fill ? filling != nil || nothingToFill : preview.covered != nil
    }

    /// The part of the stitched picture that's kept, when that's not all of it: Fill's frame.
    private var keptFrame: CGRect? { edges == .fill ? frame : nil }

    /// Whether the pictures cover all that Fill keeps (to the pixel on its edge: `Stitch.Cover.covers`).
    private var nothingToFill: Bool {
        guard preview != nil else { return false }
        return cover?.covers(keptFrame) ?? false
    }

    /// What's said under the picture when nothing's wrong: which pictures were left out, and what was trimmed.
    private var note: String? {
        var parts: [String] = []
        if let layout {
            let out = entries.indices.filter { $0 < layout.onto.count && layout.onto[$0] == nil }.map { "“\(entries[$0].url.named.lastPathComponent)”" }
            if out.count == 1 {
                parts.append("\(out[0]) shows nothing the others do, and is left out.")
            } else if !out.isEmpty {
                parts.append("\(out.joined(separator: ", ")) show nothing the others do, and are left out.")
            }
        }
        if let preview, preview.trimmed, preview.shape == .flat {
            parts.append("The pictures take in too much to show flat: their far ends are left out. Cylinder or Sphere shows all of them.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// How big the saved picture will be.
    private var savedSize: CGSize? {
        guard let preview, let fullSize, previewFor == look else { return nil }
        guard edges == .crop else {
            guard let frame else { return fullSize }
            let kept = Stitch.pixels(of: frame, width: Int(fullSize.width), height: Int(fullSize.height))
            return CGSize(width: kept.width, height: kept.height)
        }
        guard let covered = preview.covered else { return nil }
        let s = fullSize.width / CGFloat(max(preview.image.width, 1))
        return CGSize(width: (covered.width * s).rounded(), height: (covered.height * s).rounded())
    }

    // MARK: The pictures

    private var strip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let left = layout.map { index < $0.onto.count && $0.onto[index] == nil } ?? false
                        ZStack(alignment: .topTrailing) {
                            Group {
                                if let thumbnail = entry.thumbnail {
                                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                                } else {
                                    Image(systemName: "photo").foregroundStyle(.tertiary)
                                }
                            }
                            .frame(width: 64, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .opacity(left ? 0.4 : 1)
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(left ? Color.orange : .clear, lineWidth: 1.5))
                            Button { remove(entry) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .padding(2)
                            .disabled(working != nil)
                            .help("Take “\(entry.url.named.lastPathComponent)” out")
                        }
                        .help(left ? "“\(entry.url.named.lastPathComponent)” shows nothing the others do" : entry.url.named.lastPathComponent)
                    }
                }
            }
            Button { adding = true } label: { Label("Add…", systemImage: "plus") }
                .disabled(working != nil)
                .popover(isPresented: $adding) { chooser }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    /// The folder's pictures to add, or any files.
    private var chooser: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add the pictures taken beside these").font(.headline)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(84), spacing: 8), count: 5), spacing: 8) {
                    ForEach(model.items) { item in
                        let chosen = entries.contains { $0.url == item.url }
                        ThumbnailView(item: item, tier: .small)
                            .frame(width: 84, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .opacity(chosen ? 0.35 : 1)
                            .contentShape(Rectangle())
                            .onTapGesture { if !chosen { add([item.url]) } }
                            .help(item.shownName)
                    }
                }
            }
            .frame(width: 84 * 5 + 8 * 4, height: 300)
            Button("Choose Files…") { chooseFiles() }
        }
        .padding(12)
    }

    private func chooseFiles() {
        adding = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.message = "Choose the pictures to stitch with these"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    private func add(_ urls: [URL]) {
        let new = urls.filter { url in !entries.contains { $0.url == url } }
        guard !new.isEmpty, working == nil else { return }
        error = nil
        // (The layout is of the pictures as they were: while more are opened, one at a time, it would be asked
        // about pictures it doesn't have. Adding two at once crashed there, through 1.10.1.)
        forgetLayout()
        job = Task {
            await open(new)
            await lineUp()
        }
    }

    private func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        error = nil
        forgetLayout()
        job = Task { await lineUp() }
    }

    // MARK: Lining up

    private func start() async {
        await open(request.urls)
        await lineUp()
        #if DEBUG
        // `-debugStitch flat,fill,generate,tilt=8`: the sheet as it is after those choices (for a look at it).
        guard let choices = UserDefaults.standard.string(forKey: "debugStitch")?.split(separator: ",").map(String.init) else { return }
        for choice in choices {
            let parts = choice.split(separator: "=").map(String.init)
            if let shape = Stitch.Shape(rawValue: choice) { look.shape = shape }
            if let chosen = ExtendMethod(rawValue: choice) { method = chosen }
            if choice == "fill" { edges = .fill }
            // (`frame=0.1:0.2:0.8:0.6`: Fill's frame, as left, top, width, height.)
            if parts.count == 2, parts[0] == "frame" {
                let v = parts[1].split(separator: ":").compactMap { Double($0) }
                if v.count == 4 { frame = CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
            }
            if parts.count == 2, let value = Double(parts[1]) {
                switch parts[0] {
                case "level": look.level = value
                case "tilt": look.tilt = value
                case "turn": look.turn = value
                default: break
                }
            }
        }
        // (`wait`: Fill chosen, and nothing filled yet.)
        if edges == .fill, !choices.contains("wait") {
            for _ in 0..<100 where previewFor != look || preview == nil { try? await Task.sleep(for: .milliseconds(100)) }
            fill()
        }
        #endif
    }

    private func open(_ urls: [URL]) async {
        for url in urls {
            working = "Opening “\(url.named.lastPathComponent)”…"
            let edits = model.edits[url] ?? .identity
            let space = entries.first?.picture.space
            do {
                let opened = try await Task.detached(priority: .userInitiated) {
                    let (decoded, picture) = try await Stitch.open(url, edits: edits, maxSide: Stitch.workingSide, space: space)
                    return (decoded, picture, picture.image.map { VisionServices.downscaledSync($0, maxDimension: 192) })
                }.value
                entries.append(Entry(url: url, decoded: opened.0, picture: opened.1, thumbnail: opened.2))
            } catch {
                self.error = "Couldn't open “\(url.named.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
        working = nil
    }

    /// The pictures have changed: what was worked out for them as they were no longer holds (and a preview still
    /// being made of them isn't shown).
    private func forgetLayout() {
        rendering?.cancel()
        layout = nil
        preview = nil
        previewFor = nil
        fullSize = nil
        cover = nil
        frame = nil
        dropFilling()
    }

    /// Finds how the pictures lie on each other (again, after one is added or taken out).
    private func lineUp() async {
        forgetLayout()
        guard entries.count >= 2 else {
            if error == nil { error = entries.isEmpty ? "Add the pictures to stitch." : "Add the pictures taken beside this one." }
            return
        }
        working = "Lining the pictures up…"
        let pictures = entries.map(\.picture)
        do {
            layout = try await Task.detached(priority: .userInitiated) { try Stitch.layout(of: pictures) }.value
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        working = nil
        render()
    }

    /// The stitched picture at preview size, made after a change settles.
    private func render() {
        rendering?.cancel()
        dropFilling()
        guard let layout else { return }
        let pictures = entries.map(\.picture), look = look
        rendering = Task {
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            let made = await Task.detached(priority: .userInitiated) {
                let small = try? Stitch.render(pictures, layout: layout, look: look, maxSide: Self.previewSide)
                return (small, Stitch.size(for: pictures, layout: layout, look: look), small.flatMap { Stitch.Cover($0.image) })
            }.value
            guard !Task.isCancelled else { return }
            preview = made.0
            cover = made.2
            previewFor = look
            fullSize = made.1.map { CGSize(width: ($0.size.width * $0.fit).rounded(.up), height: ($0.size.height * $0.fit).rounded(.up)) }
            if made.0 == nil, error == nil { error = StitchError.failed.localizedDescription }
        }
    }

    // MARK: The canvas

    private var canvas: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.1))
                if let preview {
                    let size = CGSize(width: preview.image.width, height: preview.image.height)
                    let fit = min((geo.size.width - 16) / size.width, (geo.size.height - 16) / size.height)
                    let shown = CGSize(width: size.width * fit, height: size.height * fit)
                    ZStack(alignment: .topLeading) {
                        Checkerboard().opacity(0.25)
                        Image(decorative: preview.image, scale: 1).resizable()
                        if edges == .fill {
                            if let filled {
                                // (The filling's own part of the picture: all of it, or the frame it was made for.)
                                let part = Stitch.pixels(of: filledFrame ?? StitchFrame.whole, width: preview.image.width, height: preview.image.height)
                                Image(decorative: filled, scale: 1).resizable()
                                    .frame(width: CGFloat(part.width) * fit, height: CGFloat(part.height) * fit)
                                    .offset(x: CGFloat(part.x) * fit, y: CGFloat(part.y) * fit)
                            }
                            StitchFrameOverlay(frame: $frame, size: shown, enabled: working == nil && previewFor == look)
                        } else if let covered = preview.covered {
                            // What's cropped away is dimmed; what's kept is outlined.
                            let kept = CGRect(x: covered.minX * fit, y: covered.minY * fit, width: covered.width * fit, height: covered.height * fit)
                            Path { path in
                                path.addRect(CGRect(origin: .zero, size: shown))
                                path.addRect(kept)
                            }
                            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                            Rectangle().strokeBorder(.white.opacity(0.9), lineWidth: 1)
                                .frame(width: kept.width, height: kept.height)
                                .offset(x: kept.minX, y: kept.minY)
                        }
                    }
                    .frame(width: shown.width, height: shown.height)
                    .clipped()
                } else if working == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "rectangle.split.3x1").font(.largeTitle).foregroundStyle(.tertiary)
                        Text(entries.count < 2 ? "Add two or more pictures that overlap" : "Nothing to show").foregroundStyle(.secondary)
                        Button("Add…") { adding = true }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// Light and dark squares, behind what no picture covers.
    private struct Checkerboard: View {
        var body: some View {
            Canvas { context, size in
                let side: CGFloat = 12
                for row in 0..<Int((size.height / side).rounded(.up)) {
                    for column in 0..<Int((size.width / side).rounded(.up)) where (row + column).isMultiple(of: 2) {
                        context.fill(Path(CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)), with: .color(.gray))
                    }
                }
            }
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Picker("Shape", selection: $look.shape) {
                    ForEach(Stitch.Shape.allCases) { shape in
                        Text(shape == .automatic ? automaticTitle : shape.title).tag(shape)
                    }
                }
                .fixedSize()
                .help("Flat keeps straight lines straight, and stretches a wide view toward its sides. Cylinder suits a wide view, Sphere one that's tall as well: lines across them bend.")
                slider("Level", value: $look.level, range: -20...20, help: "Turn the picture to level it")
                slider("Tilt", value: $look.tilt, range: -40...40, help: "Look further up or down: makes upright lines lean together or stand straight")
                slider("Turn", value: $look.turn, range: -40...40, help: "Look further left or right")
                Button("Reset") { (look.level, look.tilt, look.turn) = (0, 0, 0) }
                    .disabled(look.isStraight)
                Spacer(minLength: 0)
            }
            HStack(spacing: 14) {
                Picker("Edges", selection: $edges) {
                    ForEach(StitchEdges.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Crop keeps the largest part the pictures cover. Fill keeps everything, or the part you frame (drag the frame's edges or corners on the picture), and fills what the pictures don't cover there.")
                if edges == .fill {
                    Picker("With", selection: $method) {
                        // (Generate only where its model can run: on Apple silicon.)
                        ForEach(ExtendMethod.allCases.filter { $0 == .match || GenerativeModel.isSupported }) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                    .help("Match Photo copies texture from the pictures. Generate draws what's missing with the model on this Mac, as Extend does.")
                    Button(filling == nil ? "Fill" : "Try Another") { fill() }
                        .disabled(working != nil || preview == nil || previewFor != look || nothingToFill
                                  || (method == .generate && ModelDownloadNote.isFetching(.generativeFill)))
                        .help(filling == nil ? "Fill what the pictures don't cover" : "Fill it again, differently")
                    if frame != nil {
                        Button("Whole Picture") { frame = nil }
                            .help("Keep everything again: put the frame back on the picture's edges")
                    }
                    if preview != nil, nothingToFill {
                        Text("Nothing to fill").foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .disabled(layout == nil || working != nil)
        .onChange(of: method) {
            dropFilling()
            fillWhenInstalled = false
        }
    }

    private var automaticTitle: String {
        guard look.shape == .automatic, let preview else { return Stitch.Shape.automatic.title }
        return "Automatic (\(preview.shape.title))"
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, help: String) -> some View {
        HStack(spacing: 6) {
            Text(title).fixedSize()
            Slider(value: value, in: range).frame(minWidth: 60, maxWidth: 130)
            Text("\(Int(value.wrappedValue.rounded()))°").monospacedDigit().foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
        }
        .help(help)
    }

    // MARK: Filling and saving

    private func dropFilling() {
        filling = nil
        filled = nil
        filledFrame = nil
    }

    /// Fills what the pictures don't cover (in the frame, if there's one), on a canvas the size Extend fills at;
    /// shown on the preview.
    private func fill() {
        guard let layout, let first = entries.first, let preview else { return }
        if method == .generate, !GenerativeModel.isInstalled {
            // (Offered for download, on top of this sheet; filled once it's here.)
            fillWhenInstalled = true
            return model.offerDownload(.generativeFill) { }
        }
        if filling != nil { seed = UInt64.random(in: 1...UInt64.max) }
        let pictures = entries.map(\.picture), look = look, method = method, seed = seed, frame = keptFrame
        let side = Stitch.fillSide(for: frame, width: preview.image.width, height: preview.image.height)
        let edits = model.edits[first.url] ?? .identity, decoded = first.decoded
        let flag = CancelFlag(), meter = Meter()
        cancel = flag
        error = nil
        working = method == .generate ? "Generating what's missing…" : "Filling what's missing…"
        progress = method == .generate ? 0 : nil
        let watching = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if progress != nil { progress = meter.fraction }
            }
        }
        job = Task {
            defer {
                watching.cancel()
                working = nil
                progress = nil
                cancel = nil
            }
            do {
                let made = try await Task.detached(priority: .userInitiated) { () async throws -> (Stitch.Filling, CGImage?) in
                    var canvas = try Stitch.render(pictures, layout: layout, look: look, maxSide: side)
                    if let frame {
                        guard let part = Stitch.part(of: canvas, frame: frame) else { throw StitchError.failed }
                        canvas = part
                    }
                    // (Generate is told the setting, as Extend's is; never the subject.)
                    let setting = method == .generate ? await ExtendRenderer.settingDescription(decoded, edits: edits) : nil
                    let filling = try await Stitch.fill(canvas, method: method, prompt: GenerativeExtend.prompt(nil, setting: setting), seed: seed) { fraction in
                        meter.fraction = fraction
                        return flag.isSet
                    }
                    var small = try Stitch.render(pictures, layout: layout, look: look, maxSide: Self.previewSide)
                    if let frame {
                        guard let part = Stitch.part(of: small, frame: frame) else { throw StitchError.failed }
                        small = part
                    }
                    return (filling, Stitch.filled(small, with: filling))
                }.value
                guard self.look == look, self.method == method, keptFrame == frame else { return }
                filling = made.0
                filled = made.1
                filledFrame = frame
            } catch StitchError.cancelled {
                return
            } catch {
                self.error = "Couldn't fill it: \(error.localizedDescription)"
            }
        }
    }

    private func save() {
        guard let layout, canSave else { return }
        let (joined, indices) = layout.joinedOnly()
        let kept = indices.map { entries[$0] }
        guard let first = kept.first else { return }
        let pictures = kept.map(\.picture)
        let fit = Stitch.size(for: pictures, layout: joined, look: look)?.fit ?? 1
        let filling = edges == .fill ? filling : nil
        // (With nothing to fill there's no filling: Fill then keeps the picture, or the frame, as it is.)
        model.saveStitched(kept.map(\.url), decoded: first.decoded, layout: joined, look: look, edges: edges, filling: filling,
                           frame: keptFrame, fit: fit, space: first.picture.space)
        dismiss()
    }
}

/// Fill's frame on the stitched picture: what's outside it is dimmed, and its edges and corners drag (the
/// inside moves it, once it's smaller than the picture).
private struct StitchFrameOverlay: View {
    /// 0...1 of the picture each way, from its top left; nil: all of it.
    @Binding var frame: CGRect?
    /// The picture as it shows.
    let size: CGSize
    let enabled: Bool
    @State private var start: CGRect?

    var body: some View {
        let unit = frame ?? StitchFrame.whole
        let kept = CGRect(x: unit.minX * size.width, y: unit.minY * size.height, width: unit.width * size.width, height: unit.height * size.height)
        ZStack(alignment: .topLeading) {
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(kept)
            }
            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Rectangle().strokeBorder(.white.opacity(0.9), lineWidth: 1)
                .frame(width: kept.width, height: kept.height)
                .offset(x: kept.minX, y: kept.minY)
                .allowsHitTesting(false)
            // What to take hold of: a corner piece at each corner and a bar in the middle of each side, drawn
            // just inside the frame (it starts on the picture's own edges, where outside doesn't show).
            marks(kept).stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .square)).shadow(color: .black.opacity(0.5), radius: 1)
                .allowsHitTesting(false)
            if enabled {
                ForEach(StitchFrame.Handle.allCases) { handle in
                    let spot = Self.spot(handle, on: kept)
                    Color.clear.contentShape(Rectangle())
                        .frame(width: spot.width, height: spot.height)
                        .offset(x: spot.minX, y: spot.minY)
                        .pointerStyle(Self.pointer(handle, moving: start != nil, whole: frame == nil))
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("stitchFrame"))
                            .onChanged { drag in
                                let from = start ?? unit
                                start = from
                                let moved = StitchFrame.dragged(from, handle, by: CGSize(width: drag.translation.width / max(size.width, 1),
                                                                                         height: drag.translation.height / max(size.height, 1)))
                                frame = moved == StitchFrame.whole ? nil : moved
                            }
                            .onEnded { _ in start = nil })
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(.named("stitchFrame"))
    }

    /// Where a handle is taken hold of: a strip along each side, a square at each corner (over the strips' ends),
    /// and the inside.
    private static func spot(_ handle: StitchFrame.Handle, on kept: CGRect) -> CGRect {
        let inside: CGFloat = 10, outside: CGFloat = 6, t = inside + outside, corner: CGFloat = 22
        switch handle {
        case .inside: return kept.insetBy(dx: min(inside, kept.width / 4), dy: min(inside, kept.height / 4))
        case .top: return CGRect(x: kept.minX + corner, y: kept.minY - outside, width: max(kept.width - 2 * corner, 1), height: t)
        case .bottom: return CGRect(x: kept.minX + corner, y: kept.maxY - inside, width: max(kept.width - 2 * corner, 1), height: t)
        case .left: return CGRect(x: kept.minX - outside, y: kept.minY + corner, width: t, height: max(kept.height - 2 * corner, 1))
        case .right: return CGRect(x: kept.maxX - inside, y: kept.minY + corner, width: t, height: max(kept.height - 2 * corner, 1))
        case .topLeft: return CGRect(x: kept.minX - outside, y: kept.minY - outside, width: corner + outside, height: corner + outside)
        case .topRight: return CGRect(x: kept.maxX - corner, y: kept.minY - outside, width: corner + outside, height: corner + outside)
        case .bottomLeft: return CGRect(x: kept.minX - outside, y: kept.maxY - corner, width: corner + outside, height: corner + outside)
        case .bottomRight: return CGRect(x: kept.maxX - corner, y: kept.maxY - corner, width: corner + outside, height: corner + outside)
        }
    }

    private static func pointer(_ handle: StitchFrame.Handle, moving: Bool, whole: Bool) -> PointerStyle {
        switch handle {
        case .inside: whole ? .default : (moving ? .grabActive : .grabIdle)
        case .top: .frameResize(position: .top)
        case .bottom: .frameResize(position: .bottom)
        case .left: .frameResize(position: .leading)
        case .right: .frameResize(position: .trailing)
        case .topLeft: .frameResize(position: .topLeading)
        case .topRight: .frameResize(position: .topTrailing)
        case .bottomLeft: .frameResize(position: .bottomLeading)
        case .bottomRight: .frameResize(position: .bottomTrailing)
        }
    }

    private func marks(_ kept: CGRect) -> Path {
        let r = kept.insetBy(dx: 2.5, dy: 2.5), arm = min(16, r.width / 4, r.height / 4), bar = min(22, r.width / 4, r.height / 4)
        return Path { path in
            for (x, sx) in [(r.minX, 1.0), (r.maxX, -1.0)] {
                for (y, sy) in [(r.minY, 1.0), (r.maxY, -1.0)] {
                    path.move(to: CGPoint(x: x + sx * arm, y: y))
                    path.addLine(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + sy * arm))
                }
            }
            for y in [r.minY, r.maxY] {
                path.move(to: CGPoint(x: r.midX - bar / 2, y: y))
                path.addLine(to: CGPoint(x: r.midX + bar / 2, y: y))
            }
            for x in [r.minX, r.maxX] {
                path.move(to: CGPoint(x: x, y: r.midY - bar / 2))
                path.addLine(to: CGPoint(x: x, y: r.midY + bar / 2))
            }
        }
    }
}
