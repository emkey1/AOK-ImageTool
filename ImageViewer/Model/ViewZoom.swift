import CoreGraphics

/// How far in a picture is shown, and where: carried between the viewer and the tools with a picture of their own
/// to zoom (`ActiveTool.hasCanvas`), which show the same picture, so opening a tool, switching to another or
/// closing it, and the copy its Done saves, keep it rather than going back to Fit.
struct ViewZoom: Equatable {
    /// The picture's width on screen, in points (the same size on screen in each view); nil when it's fitted to
    /// the view.
    var width: CGFloat?
    /// The point of the picture in the middle of the view (0…1, from its top left).
    var center: CGPoint
    /// The picture's width over its height: a zoom isn't carried onto a picture of another shape (a new crop).
    var aspect: CGFloat

    static func sameShape(_ a: CGFloat, _ b: CGFloat) -> Bool { a > 0 && b > 0 && abs(a / b - 1) < 0.01 }
}

extension ViewZoom {
    /// A tool's: the picture fitted at `fitted` in a view `viewport` big, zoomed by `zoom` (1 = fit) about the
    /// fitted picture's middle and moved by `pan`.
    init(zoom: CGFloat, pan: CGSize, fitted: CGRect, viewport: CGSize) {
        let w = fitted.width * zoom, h = fitted.height * zoom
        let minX = fitted.midX - w / 2 + pan.width, minY = fitted.midY - h / 2 + pan.height
        self.init(width: zoom <= 1.001 ? nil : w,
                  center: CGPoint(x: (viewport.width / 2 - minX) / max(w, 1), y: (viewport.height / 2 - minY) / max(h, 1)),
                  aspect: fitted.height > 0 ? fitted.width / fitted.height : 0)
    }

    /// The other way, for a tool: its zoom (1 = fit, up to `maxZoom`) and the pan that puts `center` in the
    /// middle of the view (for the tool to keep inside its picture); nil for a picture of another shape.
    func zoomAndPan(fitted: CGRect, viewport: CGSize, maxZoom: CGFloat) -> (zoom: CGFloat, pan: CGSize)? {
        guard fitted.width > 0, fitted.height > 0, Self.sameShape(aspect, fitted.width / fitted.height) else { return nil }
        guard let width else { return (1, .zero) }
        let zoom = min(max(width / fitted.width, 1), maxZoom)
        let w = fitted.width * zoom, h = fitted.height * zoom
        return (zoom, CGSize(width: viewport.width / 2 - center.x * w - fitted.midX + w / 2,
                             height: viewport.height / 2 - center.y * h - fitted.midY + h / 2))
    }
}
