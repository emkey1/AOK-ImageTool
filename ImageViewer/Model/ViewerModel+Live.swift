import AppKit
import AVFoundation

/// Where a Live Photo's motion is on the canvas.
enum LivePlayback: Equatable {
    case idle
    /// Its motion is being written with the picture's edits on it, to play.
    case preparing(URL)
    case playing(URL)
}

extension ViewerModel {
    // MARK: - Live Photos

    /// The picture showing is a Live Photo: a still with its motion beside it (or one opened from Photos as one).
    var currentIsLive: Bool {
        guard let url = currentURL, decoded?.url == url else { return false }
        return isLive(url)
    }

    func isLive(_ url: URL) -> Bool {
        if PhotosRoundTrip.isEditWithFile(url) { return false }
        return LiveFiles.shared.looksLive(url)
    }

    /// Image ▸ Choose Key Photo… is open to it: a Live Photo, with nothing done to it that belongs to the still
    /// alone (a removed object, a cutout, Extend: they were made on the still the camera took).
    var canChooseKeyPhoto: Bool {
        guard canEdit, currentIsLive, let d = decoded, !d.isReduced else { return false }
        return !PhotosLibrary.stillOnly(currentEdits)
    }

    /// Plays the Live Photo's motion over the picture, with the picture's edits on it, ending on the picture.
    /// (Hovering over its LIVE badge does the same.)
    func playLivePhoto() {
        guard let url = currentURL, let d = decoded, d.url == url, isLive(url), activeTool == nil, viewMode == .viewer, canvas != nil else { return }
        if livePlayback != .idle, livePlayback != .playing(url) { return }
        let e = showOriginal ? EditState.identity : currentEdits
        livePlaybackTask?.cancel()
        livePlayback = .preparing(url)
        livePlaybackTask = Task {
            do {
                let movie = try await LivePreviews.shared.movie(still: d, edits: e, maxDimension: 1920)
                guard !Task.isCancelled, currentURL == url, livePlayback == .preparing(url) else { return }
                // (The part of the picture the frames show: a little less than all of it, unless it's straightened.)
                let shown = try await LiveFiles.shared.motion(for: url).map { LivePhoto.framing(for: e, still: d, motion: $0).shown }
                    ?? CGRect(x: 0, y: 0, width: 1, height: 1)
                guard !Task.isCancelled, livePlayback == .preparing(url) else { return }
                guard let movie else {
                    livePlayback = .idle
                    return showToast("“\(url.named.lastPathComponent)” isn't a Live Photo any more: its motion is gone", systemImage: "livephoto.slash")
                }
                livePlayback = .playing(url)
                canvas?.playMotion(movie, in: shown) { [weak self] in
                    guard let self, self.livePlayback == .playing(url) else { return }
                    self.livePlayback = .idle
                }
            } catch {
                guard !Task.isCancelled, livePlayback == .preparing(url) else { return }
                livePlayback = .idle
                showError("Couldn't play the Live Photo", error)
            }
        }
    }

    /// Stops the motion, if it's playing or getting ready.
    func stopLivePhoto() {
        livePlaybackTask?.cancel()
        livePlaybackTask = nil
        if livePlayback != .idle { livePlayback = .idle }
        canvas?.stopMotion()
    }

    /// Image ▸ Choose Key Photo…
    func beginKeyPhoto() {
        guard canChooseKeyPhoto else {
            if currentIsLive, PhotosLibrary.stillOnly(currentEdits) {
                showToast("The key photo can't change under a removed object, cutout or Extend: undo those first", systemImage: "livephoto")
            }
            return
        }
        viewMode = .viewer
        activeTool = .keyPhoto
    }

    /// The key photo chosen: `time` seconds into the motion, or nil for the camera's own still.
    func setKeyPhoto(_ time: Double?, of url: URL? = nil) {
        updateEdits(time == nil ? "Original Key Photo" : "Key Photo", of: url) { $0.keyPhoto = time }
    }
}
