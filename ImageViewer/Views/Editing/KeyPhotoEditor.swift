import AVFoundation
import SwiftUI

/// Image ▸ Choose Key Photo…: a Live Photo's motion as a strip of frames to drag along, as Photos has it; the
/// frame under the pointer shows above, as the picture would be with it as its key photo (with the picture's
/// edits on it). Make Key Photo makes it the picture, an edit like any other (Undo, Revert, Save); the white dot
/// marks the camera's own still, which is the picture again when it's chosen.
struct KeyPhotoEditor: View {
    @Environment(ViewerModel.self) private var model

    @State private var motion: LivePhoto.Motion?
    @State private var times: [Double] = []
    /// The frame nearest the camera's still.
    @State private var original: Double?
    @State private var shown: Double?
    @State private var strip: [Double: CGImage] = [:]
    @State private var preview: CGImage?
    @State private var previewTask: Task<Void, Never>?
    @State private var failure: String?
    @State private var applying = false

    private static let stripCount = 12

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            VStack(spacing: 0) {
                ZStack {
                    if let preview {
                        Image(decorative: preview, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(24)
                    } else if let failure {
                        ContentUnavailableView("Can't Show the Motion", systemImage: "livephoto.slash", description: Text(failure))
                    } else {
                        ProgressView().controlSize(.large)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bar
            }
        }
        .task { await load() }
        .onDisappear { previewTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: .toolCommit)) { note in
            if note.object as AnyObject? === model { makeKeyPhoto() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toolCancel)) { note in
            if note.object as AnyObject? === model, !applying { model.activeTool = nil }
        }
    }

    private var bar: some View {
        VStack(spacing: 10) {
            filmstrip
                .frame(height: 64)
                .disabled(times.isEmpty || applying)
            HStack(spacing: 10) {
                Image(systemName: "livephoto")
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Camera's Photo") { if let original { show(original) } }
                    .disabled(original == nil || shown == original || applying)
                    .help("Go back to the still the camera took (the white dot)")
                Button("Cancel") { model.activeTool = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                Button("Make Key Photo") { makeKeyPhoto() }
                    .prominentButtonStyle()
                    .keyboardShortcut(.defaultAction)
                    .disabled(shown == nil || applying)
                    .help("Make the frame shown the picture")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var message: String {
        if applying { return "Making the key photo…" }
        guard let shown, let original else { return "Getting the motion…" }
        let current = model.currentEdits.keyPhoto ?? original
        if abs(shown - original) < 0.0005 { return "The still the camera took. Drag along the motion to choose another moment." }
        return (abs(shown - current) < 0.0005 ? "The key photo now. " : "")
            + "A frame of the motion is smaller than the camera's still, so it's a little softer, and a little closer in."
    }

    private var filmstrip: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let cell = width / CGFloat(Self.stripCount)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(stripTimes, id: \.self) { t in
                        ZStack {
                            Color.black.opacity(0.3)
                            if let image = strip[t] {
                                Image(decorative: image, scale: 1)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            }
                        }
                        .frame(width: cell, height: geo.size.height - 10)
                        .clipped()
                    }
                }
                .clipShape(.rect(cornerRadius: 4))
                if let original {
                    Circle().fill(.white)
                        .frame(width: 6, height: 6)
                        .offset(x: x(of: original, width) - 3, y: geo.size.height - 7)
                }
                if let key = model.currentEdits.keyPhoto, key != original {
                    Circle().fill(.yellow)
                        .frame(width: 6, height: 6)
                        .offset(x: x(of: key, width) - 3, y: geo.size.height - 7)
                }
                if let shown {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(.white, lineWidth: 3)
                        .shadow(radius: 2)
                        .frame(width: max(cell * 0.8, 24), height: geo.size.height - 4)
                        .offset(x: min(max(x(of: shown, width) - max(cell * 0.8, 24) / 2, 0), width - max(cell * 0.8, 24)), y: -3)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                show(time(at: value.location.x, width))
            })
        }
    }

    /// Times for the strip's pictures, spread along the motion.
    private var stripTimes: [Double] {
        guard let first = times.first, let last = times.last, last > first else { return times }
        return (0..<Self.stripCount).map { i in
            let target = first + (last - first) * (Double(i) + 0.5) / Double(Self.stripCount)
            return nearest(target)
        }
    }

    private func x(of t: Double, _ width: CGFloat) -> CGFloat {
        guard let first = times.first, let last = times.last, last > first else { return width / 2 }
        return CGFloat((t - first) / (last - first)) * width
    }

    private func time(at x: CGFloat, _ width: CGFloat) -> Double {
        guard let first = times.first, let last = times.last, last > first, width > 0 else { return times.first ?? 0 }
        return nearest(first + (last - first) * Double(min(max(x / width, 0), 1)))
    }

    private func nearest(_ t: Double) -> Double {
        times.min { abs($0 - t) < abs($1 - t) } ?? t
    }

    // MARK: Work

    private func load() async {
        guard let d = model.decoded, d.url == model.currentURL else { return }
        do {
            guard let m = try await LiveFiles.shared.motion(for: d.url) else {
                failure = "Its motion isn't beside it any more."
                return
            }
            let frameTimes = try await LivePhoto.frameTimes(of: m).map(\.seconds)
            guard !frameTimes.isEmpty else { failure = "Its motion has no frames."; return }
            motion = m
            times = frameTimes
            let still = nearest(m.stillTime.seconds)
            original = still
            show(model.currentEdits.keyPhoto.map(nearest) ?? still)
            await makeStrip(m, d)
        } catch {
            failure = error.localizedDescription
        }
    }

    private func makeStrip(_ m: LivePhoto.Motion, _ d: DecodedImage) async {
        var e = model.currentEdits
        e.keyPhoto = nil
        let framing = LivePhoto.framing(for: e, still: d, motion: m, maxDimension: 160)
        for t in stripTimes where strip[t] == nil {
            guard !Task.isCancelled else { return }
            guard let (stored, _) = try? await LivePhoto.frame(of: m, at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let framed = framing.frame(stored, m)
                return EditRenderer.shared.context.createCGImage(framed, from: framed.extent, format: .RGBA8,
                                                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
            }.value
            if let image { strip[t] = image }
        }
    }

    /// Shows the picture as it would be with the frame at `t` as its key photo.
    private func show(_ t: Double) {
        guard t != shown || preview == nil else { return }
        shown = t
        guard let d = model.decoded else { return }
        var e = model.currentEdits
        e.keyPhoto = t == original ? nil : t
        previewTask?.cancel()
        previewTask = Task {
            // (While dragging: only the frame dragged to last, once the one before is shown.)
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            do {
                try await MaskStore.shared.prepare(e, for: d)
            } catch {
                failure = error.localizedDescription
                return
            }
            guard !Task.isCancelled, let output = await EditRenderer.shared.render(d, edits: e, maxDimension: 1600) else { return }
            guard !Task.isCancelled, shown == t else { return }
            preview = output.image
        }
    }

    private func makeKeyPhoto() {
        guard let t = shown, let d = model.decoded, !applying else { return }
        let key: Double? = t == original ? nil : t
        guard key != model.currentEdits.keyPhoto else { return model.activeTool = nil }
        applying = true
        Task {
            if let key {
                do {
                    try await KeyPhotos.shared.prepare(d, time: key)
                } catch {
                    applying = false
                    return model.showError("Couldn't make the key photo", error)
                }
            }
            // (Only on the picture it was opened on, if the tool's still open on it.)
            applying = false
            guard model.activeTool == .keyPhoto, model.currentURL == d.url else { return }
            model.activeTool = nil
            model.setKeyPhoto(key, of: d.url)
        }
    }
}
