import SwiftUI

/// Crop's Corners: four handles to put on the corners of something that should be square (a framed picture, a
/// page, a sign), with the shape they make outlined and what's outside it dimmed. A magnifier shows the picture
/// round the corner being dragged.
struct CornersOverlay: View {
    /// Normalized, top-left origin, in the order top left, top right, bottom right, bottom left.
    @Binding var corners: [CGPoint]
    /// The picture's frame in view coordinates.
    let frame: CGRect
    /// The picture, for the magnifier.
    let image: CGImage
    var onMove: () -> Void = {}

    @State private var dragging: Int?
    @State private var start: CGPoint?

    private static let loupeSize: CGFloat = 132
    private static let zoom: CGFloat = 4

    private func view(_ p: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + p.x * frame.width, y: frame.minY + p.y * frame.height)
    }

    var body: some View {
        let pts = corners.map(view)
        ZStack {
            Path { p in
                p.addRect(frame)
                p.addLines(pts)
                p.closeSubpath()
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // Thirds across the shape, to line things up by.
            Path { p in
                func mix(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
                for t: CGFloat in [1.0 / 3, 2.0 / 3] {
                    p.move(to: mix(pts[0], pts[3], t)); p.addLine(to: mix(pts[1], pts[2], t))
                    p.move(to: mix(pts[0], pts[1], t)); p.addLine(to: mix(pts[3], pts[2], t))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.7)
            .allowsHitTesting(false)

            Path { p in
                p.addLines(pts)
                p.closeSubpath()
            }
            .stroke(Color.white, lineWidth: 1.5)
            .shadow(color: .black.opacity(0.5), radius: 1.5)
            .allowsHitTesting(false)

            ForEach(0..<4, id: \.self) { i in
                Circle()
                    .strokeBorder(Color.white, lineWidth: 2)
                    .background(Circle().fill(Color.accentColor.opacity(dragging == i ? 0.6 : 0.3)))
                    .frame(width: 18, height: 18)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                    .position(pts[i])
                    .gesture(drag(i))
                    .help("Drag onto a corner")
            }

            if let i = dragging {
                loupe(at: corners[i], corner: pts[i])
            }
        }
    }

    private func drag(_ i: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if start == nil {
                    start = corners[i]
                    dragging = i
                }
                guard let s = start, frame.width > 0, frame.height > 0 else { return }
                // (A click alone moves nothing.)
                guard value.translation != .zero else { return }
                corners[i] = CGPoint(x: min(max(s.x + value.translation.width / frame.width, 0), 1),
                                     y: min(max(s.y + value.translation.height / frame.height, 0), 1))
                onMove()
            }
            .onEnded { _ in
                start = nil
                dragging = nil
            }
    }

    /// The picture round `p` (normalized), magnified, with cross hairs on the corner; placed toward the middle of
    /// the picture so it doesn't cover the corner.
    private func loupe(at p: CGPoint, corner: CGPoint) -> some View {
        let size = Self.loupeSize, zoom = Self.zoom
        let away: CGFloat = size * 0.5 + 30
        let at = CGPoint(x: corner.x + (corner.x < frame.midX ? away : -away), y: corner.y + (corner.y < frame.midY ? away : -away))
        return ZStack {
            Color(white: 0.1)
            // (Placed by its top left corner in a frame the loupe's size: in a ZStack alone it would be centered.)
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: frame.width * zoom, height: frame.height * zoom)
                .offset(x: size / 2 - p.x * frame.width * zoom, y: size / 2 - p.y * frame.height * zoom)
                .frame(width: size, height: size, alignment: .topLeading)
            Path { l in
                l.move(to: CGPoint(x: size / 2, y: 0)); l.addLine(to: CGPoint(x: size / 2, y: size))
                l.move(to: CGPoint(x: 0, y: size / 2)); l.addLine(to: CGPoint(x: size, y: size / 2))
            }
            .stroke(Color.white.opacity(0.85), lineWidth: 1)
            .shadow(color: .black, radius: 1)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
        .shadow(color: .black.opacity(0.5), radius: 6)
        .position(at)
        .allowsHitTesting(false)
    }
}
