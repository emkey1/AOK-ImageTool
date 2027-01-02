import SwiftUI

/// Images in tiles of one size that scroll: the grid (in columns) and the filmstrip (one row, scrolling sideways).
///
/// SwiftUI's own lazy stacks and grids go through everything before the part they show. At the end of 100,000 photos
/// (where the Photos library opens) that held the window up for most of a minute, and again at every bit of
/// scrolling. Tiles of one size need none of it: where each goes, and which ones show, is a matter of arithmetic.
struct TileScroll<Tile: View>: View {
    let items: [ImageItem]
    let axis: Axis
    let tile: CGSize
    let spacing: CGFloat
    let margins: CGSize
    /// Tiles side by side, across the way it scrolls.
    var columns = 1
    /// The current image, kept in view: in the middle, or (`centers` off) scrolled to no further than it takes.
    let current: Int?
    let centers: Bool
    @ViewBuilder let content: (Int, ImageItem) -> Tile

    /// The lines (rows of the grid, tiles of the filmstrip) to draw: those showing, and some to each side.
    @State private var lines: Range<Int>?
    @State private var position = ScrollPosition()
    @State private var viewport = Viewport()
    /// Where the current image was when last scrolled to.
    @State private var shown: Int?

    /// What's showing, along the way it scrolls. (Kept out of the view's state: it changes with every bit of scrolling.)
    private final class Viewport {
        var start: CGFloat = 0
        var length: CGFloat = 0
    }

    private struct Span: Equatable {
        var start: CGFloat
        var length: CGFloat
    }

    private var vertical: Bool { axis == .vertical }
    private var margin: CGFloat { vertical ? margins.height : margins.width }
    /// From one line to the next.
    private var pitch: CGFloat { (vertical ? tile.height : tile.width) + spacing }
    private var lineCount: Int { (items.count + columns - 1) / columns }
    private var length: CGFloat { max(0, CGFloat(lineCount) * pitch - spacing) + margin * 2 }

    var body: some View {
        let drawn = drawn
        ScrollView(vertical ? .vertical : .horizontal, showsIndicators: vertical) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: vertical ? nil : length, height: vertical ? length : nil)
                ForEach(items[drawn].indices, id: \.self) { i in
                    content(i, items[i])
                        .frame(width: tile.width, height: tile.height)
                        .offset(origin(i))
                        .id(items[i].url)
                }
            }
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Span.self) { g in
            vertical ? Span(start: g.contentOffset.y + g.contentInsets.top, length: g.containerSize.height)
                     : Span(start: g.contentOffset.x + g.contentInsets.leading, length: g.containerSize.width)
        } action: { _, span in
            let first = viewport.length == 0
            viewport.start = span.start
            viewport.length = span.length
            if first, span.length > 0 { scrollToCurrent(centered: true, animated: false) }
            update()
        }
        .onChange(of: current.map { items[$0].url }) { scrollToCurrent(centered: centers, animated: true) }
        // (Images added or gone before it: the filmstrip stays with it, the grid where it was scrolled to.)
        .onChange(of: current) { if centers { scrollToCurrent(centered: true, animated: true) } }
        .onChange(of: columns) { scrollToCurrent(centered: centers, animated: false) }
        .onChange(of: tile) { scrollToCurrent(centered: centers, animated: false) }
    }

    /// The images to draw.
    private var drawn: Range<Int> {
        let around = (current ?? 0) / columns
        let lines = lines ?? max(0, around - 8)..<(around + 8)
        let last = min(items.count, lines.upperBound * columns)
        return min(lines.lowerBound * columns, last)..<last
    }

    private func origin(_ i: Int) -> CGSize {
        let along = margin + CGFloat(i / columns) * pitch
        guard vertical else { return CGSize(width: along, height: margins.height) }
        return CGSize(width: margins.width + CGFloat(i % columns) * (tile.width + spacing), height: along)
    }

    /// Takes in what's showing and as much again to each side, a few lines at a time, so that most scrolling changes
    /// nothing here.
    private func update() {
        guard viewport.length > 0 else { return }
        let step = 4
        let from = Int((viewport.start - viewport.length - margin) / pitch) / step * step
        let to = (Int((viewport.start + viewport.length * 2 - margin) / pitch) / step + 1) * step
        let now = max(0, from)..<max(max(0, from), to)
        if now != lines { lines = now }
    }

    private func scrollToCurrent(centered: Bool, animated: Bool) {
        guard let current, viewport.length > 0 else { return }
        let from = shown
        shown = current
        let start = margin + CGFloat(current / columns) * pitch, end = start + pitch - spacing
        var target = viewport.start
        if centered {
            target = (start + end - viewport.length) / 2
        } else if start - margin < viewport.start {
            target = start - margin
        } else if end + margin > viewport.start + viewport.length {
            target = end + margin - viewport.length
        }
        target = min(max(0, target), max(0, length - viewport.length))
        guard abs(target - viewport.start) > 0.5 else { return }
        func scroll() {
            if vertical { position.scrollTo(y: target) } else { position.scrollTo(x: target) }
        }
        // (Far away, straight there.)
        if animated, let from, abs(from - current) < 200 {
            withAnimation(.easeOut(duration: centers ? 0.18 : 0.15)) { scroll() }
        } else {
            scroll()
        }
    }
}
