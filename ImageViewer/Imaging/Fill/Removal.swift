import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// How Remove Objects fills what's removed.
nonisolated enum RemovalMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    /// LaMa, a model made for this: it paints in what was behind the object (a one-time download).
    case erase
    /// Texture copied from the photo itself, like Extend's Match Photo (always available).
    case match
    /// Stable Diffusion paints what's described in place of what's marked (replacing rather than removing: on
    /// its own it paints a new object into the gap).
    case generate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .erase: "Erase"
        case .match: "Match Photo"
        case .generate: "Generate"
        }
    }

    var isAvailable: Bool {
        switch self {
        case .erase: RemovalModel.isInstalled
        case .match: true
        case .generate: GenerativeModel.isInstalled
        }
    }
}

nonisolated enum RemovalError: LocalizedError {
    case nothingMarked, noDescription, cancelled, failed
    /// Remove Shadows: no shadow it can be sure of where it was clicked; too little painted over to tell a shadow
    /// by; or nothing in the sun beside what was painted to go by.
    case noShadow, tooLittlePainted, nothingSunlit
    /// Remove Shadows on a face: no shadow across it that it can be sure of, after a click on it or under paint.
    case noFaceShadow, noFaceShadowPainted
    /// Remove Reflections, a selected reflection: too little of the scene round what's selected to go by.
    case noSceneAround

    var errorDescription: String? {
        switch self {
        case .nothingMarked: "Nothing is marked to remove."
        case .noDescription: "Describe what Generate should put there, or choose Erase to just remove it."
        case .cancelled: "Removing was cancelled."
        case .failed: "That couldn't be removed."
        case .noShadow: "No clear shadow was found there. Paint over the shadow instead."
        case .tooLittlePainted: "That's too little to tell the shadow by. Paint over more of it."
        case .nothingSunlit: "That shadow has nothing in the sun beside it to go by. Paint over a shadow that lies on something sunlit, first."
        case .noFaceShadow: "No clear shadow was found across this face. If part of it is in shade, paint over that part."
        case .noFaceShadowPainted: "No shadow was found on this face under the paint. Paint only the shaded skin, leaving some sunlit skin unpainted."
        case .noSceneAround: "Select only the reflection: the scene round it is what it goes by."
        }
    }
}

/// Remove Objects' Erase model: Big LaMa (Apache-2.0, github.com/advimman/lama), converted to Core ML by
/// scripts/convert-removal-model.sh and installed per user like the other models. It looks at 800 × 800 pixels
/// and a mask, and paints the masked area in from what's around it. (Converted at full precision: its Fourier
/// convolutions overflow in half precision.)
nonisolated enum RemovalModel {
    static let displayName = "LaMa"
    static let model = ImageModel(purpose: "object removal", folder: "Remove", modelName: "LaMa.mlmodelc", side: 800)
    static var side: Int { model.side }
    static var directory: URL { model.directory }
    static var isInstalled: Bool { model.isInstalled }
    static func install(from source: URL) throws { try model.install(from: source) }
    static func remove() throws { try model.remove() }
    static var sizeOnDisk: Int64 { model.sizeOnDisk }

    /// `image` (`side` × `side`, drawn in `space`) with the pixels `mask` marks (`side` × `side` bytes, rows
    /// top-down, nonzero = fill) painted in.
    static func inpaint(_ image: CGImage, mask: [UInt8], space: CGColorSpace) async throws -> CGImage {
        try await model.predict(image, mask: mask, space: space)
    }
}

/// Remove Objects' patches, kept in Application Support so an edit keeps working across relaunches (with
/// pending edits).
nonisolated enum RemovalStore {
    static var directory: URL {
        AppStorageLocation.support.appendingPathComponent("Removals")
    }

    static func save(_ image: CGImage) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        try ImageWriter.writeAsIs(image, to: url, format: .png, quality: 1)
        return url.path
    }

    /// Deletes patches nothing refers to any more (at launch, when only pending edits can).
    static func prune(keeping paths: Set<String>) {
        let keep = Set(paths.map { URL(fileURLWithPath: $0).lastPathComponent })
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// Removes an object from a photo: the area around it is cut out at full resolution (with enough of its
/// surroundings to continue), filled, and what changed is kept as a patch that fades out just past it.
nonisolated enum ObjectRemover {
    /// The area worked on is at least this big (when the image is), so small objects are removed at full
    /// resolution with plenty around them; LaMa looks at it at this size.
    static let minRegion: CGFloat = 800
    /// How far past a clicked object's outline Remove Objects fills: objects' outlines are tight, so past their
    /// edges (and a little shadow). `mask` is the object and `bounds` its box, in a picture `shown` big (turned as
    /// shown: long sides are compared); the result is in the image's own pixels. It goes by the object's length,
    /// but no more than five times its thickness: a railing across a whole photo was grown by 110 pixels, twice
    /// its own thickness, and took the arm of someone standing in front of it (the user's report, 2026-12-27).
    static func objectGrow(of mask: CIImage, bounds: CGRect, shown: CGSize, pixelSize: CGSize) -> CGFloat {
        let scale = max(pixelSize.width, pixelSize.height) / max(shown.width, shown.height)
        let size = min(max(bounds.width, bounds.height), 5 * thickness(of: mask, shown: shown))
        return 0.02 * size * scale + 0.003 * max(pixelSize.width, pixelSize.height)
    }

    /// How thick what `mask` marks is where it's thickest (the side of the largest square inside it), in the
    /// pixels of a picture `shown` big.
    static func thickness(of mask: CIImage, shown: CGSize) -> CGFloat {
        guard mask.extent.width > 0, mask.extent.height > 0 else { return 0 }
        let small = SmallMasks(size: shown)
        let outside = small.read(mask).map { !$0 }
        // (Past the picture's edge counts as outside too: half a thing at the edge is as thick as what's seen.)
        var most: Int32 = 0
        let far = small.distances(from: outside)
        for y in 0..<small.h {
            for x in 0..<small.w {
                most = max(most, min(far[y * small.w + x], Int32(min(x, y, small.w - 1 - x, small.h - 1 - y)) + 1))
            }
        }
        return CGFloat(max(0, 2 * most - 1)) / small.scale
    }

    /// Masks of a picture looked at small (`side` pixels on the long side at most), rows top-down.
    struct SmallMasks {
        let w: Int, h: Int, scale: CGFloat
        init(size: CGSize, side: CGFloat = 1024) {
            scale = min(1, side / max(size.width, size.height, 1))
            w = max(1, Int((size.width * scale).rounded()))
            h = max(1, Int((size.height * scale).rounded()))
        }
        func read(_ mask: CIImage) -> [Bool] {
            let fitted = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / mask.extent.width, y: CGFloat(h) / mask.extent.height))
            return ImageDecoder.ciContext.renderGray(fitted, bounds: CGRect(x: 0, y: 0, width: w, height: h)).map { $0 > 127 }
        }
        /// How far each pixel is from the nearest of `marked` (chessboard), in two passes.
        func distances(from marked: [Bool]) -> [Int32] {
            let far = Int32(w + h)
            var dist = marked.map { $0 ? Int32(0) : far }
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x
                    var d = dist[i]
                    if x > 0 { d = min(d, dist[i - 1] + 1) }
                    if y > 0 {
                        d = min(d, dist[i - w] + 1)
                        if x > 0 { d = min(d, dist[i - w - 1] + 1) }
                        if x < w - 1 { d = min(d, dist[i - w + 1] + 1) }
                    }
                    dist[i] = d
                }
            }
            for y in stride(from: h - 1, through: 0, by: -1) {
                for x in stride(from: w - 1, through: 0, by: -1) {
                    let i = y * w + x
                    var d = dist[i]
                    if x < w - 1 { d = min(d, dist[i + 1] + 1) }
                    if y < h - 1 {
                        d = min(d, dist[i + w] + 1)
                        if x < w - 1 { d = min(d, dist[i + w + 1] + 1) }
                        if x > 0 { d = min(d, dist[i + w - 1] + 1) }
                    }
                    dist[i] = d
                }
            }
            return dist
        }
        /// The connected groups of `marked` (4 neighbors), each as its pixels.
        func groups(of marked: [Bool]) -> [[Int]] {
            var seen = [Bool](repeating: false, count: w * h), all: [[Int]] = []
            for start in marked.indices where marked[start] && !seen[start] {
                var group = [start], next = 0
                seen[start] = true
                while next < group.count {
                    let i = group[next], x = i % w
                    next += 1
                    if x > 0, marked[i - 1], !seen[i - 1] { seen[i - 1] = true; group.append(i - 1) }
                    if x < w - 1, marked[i + 1], !seen[i + 1] { seen[i + 1] = true; group.append(i + 1) }
                    if i >= w, marked[i - w], !seen[i - w] { seen[i - w] = true; group.append(i - w) }
                    if i + w < w * h, marked[i + w], !seen[i + w] { seen[i + w] = true; group.append(i + w) }
                }
                all.append(group)
            }
            return all
        }
        /// The share of `part` whose color isn't found (within 40 of 255) in the rest of `whole` near it.
        func unlike(_ part: [Bool], among whole: [Bool], in picture: CGImage) -> Double {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let fitted = CIImage(cgImage: picture).transformed(by: CGAffineTransform(scaleX: CGFloat(w) / CGFloat(picture.width), y: CGFloat(h) / CGFloat(picture.height)))
            ImageDecoder.ciContext.render(fitted, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            let rest = part.indices.map { whole[$0] && !part[$0] }, away = distances(from: rest)
            let all = part.indices.filter { part[$0] }, step = max(1, all.count / 1500)
            var asked = 0, odd = 0
            for i in stride(from: 0, to: all.count, by: step).map({ all[$0] }) where away[i] <= 60 {
                let r = Int(away[i]) + 6, x = i % w, y = i / w
                asked += 1
                let found = (max(0, y - r)...min(h - 1, y + r)).contains { v in
                    (max(0, x - r)...min(w - 1, x + r)).contains { u in
                        let j = v * w + u
                        return rest[j] && (0..<3).allSatisfy { abs(Int(px[i * 4 + $0]) - Int(px[j * 4 + $0])) <= 40 }
                    }
                }
                if !found { odd += 1 }
            }
            return asked > 0 ? Double(odd) / Double(asked) : 0
        }
        /// How many of `inner`'s pixels (where `counted`) have `outer` on both sides, across or up and down, with no
        /// more than `gap` pixels between the two.
        func between(_ inner: [Bool], _ outer: [Bool], gap: Int = .max, counted: (Int) -> Bool = { _ in true }) -> Int {
            var amid = [Bool](repeating: false, count: w * h)
            func scan(_ start: Int, _ step: Int, _ count: Int) {
                var last = -1
                for k in 0..<count where outer[start + k * step] {
                    if last >= 0, k - last > 1, k - last - 1 <= gap { for g in (last + 1)..<k { amid[start + g * step] = true } }
                    last = k
                }
            }
            for y in 0..<h { scan(y * w, 1, w) }
            for x in 0..<w { scan(x, w, h) }
            return inner.indices.count { inner[$0] && amid[$0] && counted($0) }
        }
        /// Vision's point (0…1, y up) at pixel `i`.
        func point(_ i: Int) -> CGPoint {
            CGPoint(x: (Double(i % w) + 0.5) / Double(w), y: 1 - (Double(i / w) + 0.5) / Double(h))
        }
    }

    /// How near in color (of 255, the most of red, green and blue) a pixel round a clicked object must be to
    /// what's beyond it to be left as it is (see `iv_removal_band`).
    static let bandMatch = 12
    /// …and how much further from it the object's own colors near it must be.
    static let bandApart = 48

    /// Remove Objects (macOS 27): the objects in front of the one `object` marks (a sign it walked behind), found
    /// the way a click finds an object, from points just outside its outline, `ring` pixels out. One counts when
    /// it touches the object, takes up some of the object's box while its own box holds little of the object, and
    /// reaches out past it (what hides part of it does; what's behind it holds the object, only meets its edge or
    /// shows through a gap in it), and isn't the object itself or what's round it. The result is white where they are, in
    /// `picture`'s pixels (Core Image's y up), or nil when there are none. They're left exactly as they are.
    @available(macOS 27, *)
    @concurrent
    static func objectsInFront(of object: CIImage, in picture: CGImage, ring: CGFloat) async -> CIImage? {
        let size = CGSize(width: picture.width, height: picture.height)
        // Looked at small: about 512 pixels on the long side.
        let small = SmallMasks(size: size, side: 512)
        let scale = small.scale, sw = small.w, sh = small.h
        func shrunk(_ mask: CIImage) -> [Bool] { small.read(mask) }
        guard object.extent.width > 0, object.extent.height > 0 else { return nil }
        let obj = shrunk(object)
        let dist = small.distances(from: obj)
        let reach = max(2, Int32((ring * scale).rounded()))
        let out = max(2, Int32((Double(reach) * 0.6).rounded()))
        var objBox = (minX: sw, minY: sh, maxX: -1, maxY: -1), objArea = 0, cx = 0.0, cy = 0.0
        var circle: [Int] = []
        for y in 0..<sh {
            for x in 0..<sw {
                let i = y * sw + x
                if obj[i] {
                    objBox = (min(objBox.minX, x), min(objBox.minY, y), max(objBox.maxX, x), max(objBox.maxY, y))
                    objArea += 1
                    cx += Double(x)
                    cy += Double(y)
                } else if dist[i] == out {
                    circle.append(i)
                }
            }
        }
        guard objArea > 0, !circle.isEmpty else { return nil }
        cx /= Double(objArea)
        cy /= Double(objArea)
        // Points spread round the object, in order round it.
        circle.sort { atan2(Double($0 / sw) - cy, Double($0 % sw) - cx) < atan2(Double($1 / sw) - cy, Double($1 % sw) - cx) }
        let tries = 16, most = 8
        let seeds = (0..<min(tries, circle.count)).map { circle[$0 * circle.count / min(tries, circle.count)] }
        // People who hide some of it, and what it's cut in two by, are looked for first (see below).
        var found = await hidingParts(of: object, in: picture, ring: ring)
        var covered = found.map { shrunk($0) } ?? [Bool](repeating: false, count: sw * sh)
        var asked = 0
        for seed in seeds where !covered[seed] && asked < most {
            if Task.isCancelled { return nil }
            asked += 1
            let point = CGPoint(x: (Double(seed % sw) + 0.5) / Double(sw), y: 1 - (Double(seed / sw) + 0.5) / Double(sh))
            guard let mask = try? await VisionServices.objectMask(for: picture, included: [point], excluded: []),
                  mask.extent.width > 0, mask.extent.height > 0 else { continue }
            let m = shrunk(mask)
            var area = 0, onObject = 0, touching = 0, inBox = 0
            var box = (minX: sw, minY: sh, maxX: -1, maxY: -1)
            for i in m.indices where m[i] {
                covered[i] = true
                area += 1
                if obj[i] { onObject += 1 } else if dist[i] <= reach { touching += 1 }
                let x = i % sw, y = i / sw
                if !obj[i], x >= objBox.minX, x <= objBox.maxX, y >= objBox.minY, y <= objBox.maxY { inBox += 1 }
                box = (min(box.minX, x), min(box.minY, y), max(box.maxX, x), max(box.maxY, y))
            }
            covered[seed] = true
            let surrounds = box.minX <= objBox.minX + 1 && box.minY <= objBox.minY + 1 && box.maxX >= objBox.maxX - 1 && box.maxY >= objBox.maxY - 1
            // In front, it hides some of the object, so it takes up some of the object's box, while its own box holds
            // little of the object (what's hidden isn't in the object's mask), and it reaches out past the object.
            // Behind (a shop front behind a walker's head), its box holds much of the object; or it only meets the
            // object's edge (the road at its feet); or it shows through a gap in the object, inside its box (the
            // jacket between a bag's straps). A part of the object its mask missed, such as a hand, overlaps the mask.
            let boxArea = (objBox.maxX - objBox.minX + 1) * (objBox.maxY - objBox.minY + 1)
            guard area > 0, onObject * 10 < area, area * 5 < 2 * sw * sh, !surrounds, touching >= 4, inBox * 100 >= 3 * boxArea else { continue }
            var objectInBox = 0
            for i in obj.indices where obj[i] {
                let x = i % sw, y = i / sw
                if x >= box.minX, x <= box.maxX, y >= box.minY, y <= box.maxY { objectInBox += 1 }
            }
            guard objectInBox * 10 < objArea, inBox * 10 < 6 * (area - onObject) else { continue }
            let fitted = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: size.width / mask.extent.width, y: size.height / mask.extent.height))
            found = found.map { fitted.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? fitted
        }
        return found?.cropped(to: CGRect(origin: .zero, size: size))
    }

    /// The part of `objectsInFront` that goes by what's hidden: people in front of the object, and anything that
    /// cuts it in two (someone in front of a railing, a pole in front of a wall). Click segmentation gives exact
    /// outlines, but only of what it's asked about, and round a long object the points asked about missed the
    /// person altogether; Vision's people masks say who's there, but only roughly (one cut through a hand). So the
    /// second says where to ask, and the first draws the outline. `painted`: `object` is a brush stroke, and
    /// people it's mostly beside are looked for, whether they hide anything or not. `people`: rough masks of who's
    /// there, for the checks; Vision's if nil.
    @available(macOS 27, *)
    @concurrent
    static func hidingParts(of object: CIImage, in picture: CGImage, ring: CGFloat, painted: Bool = false,
                            people given: [CIImage]? = nil) async -> CIImage? {
        let size = CGSize(width: picture.width, height: picture.height)
        guard object.extent.width > 0, object.extent.height > 0 else { return nil }
        let small = SmallMasks(size: size)
        let obj = small.read(object), objArea = obj.count { $0 }
        guard objArea > 0 else { return nil }
        let dist = small.distances(from: obj)
        let reach = max(2, Int32((ring * small.scale).rounded(.up)))
        // The object's pieces, its specks left out.
        let pieces = small.groups(of: obj).filter { $0.count * 50 >= objArea }
        func piecesTouched(_ far: [Int32]) -> Int { pieces.count { $0.contains { far[$0] <= reach + 3 } } }
        let thick = Int((thickness(of: object, shown: size) * small.scale).rounded(.up))
        /// Whether the object runs across `m` (`far` is how far from it), so it's in front of it: what's near it of the
        /// object has it on both sides, no further apart than the object is thick.
        func crosses(_ m: [Bool], _ far: [Int32]) -> Bool {
            let zone = max(8, 2 * reach)
            let near = obj.indices.count { obj[$0] && !m[$0] && far[$0] <= zone }
            return small.between(obj, m, gap: max(6, thick)) { far[$0] <= zone } * 5 >= near && near > 0
        }
        /// Whether `m` is between parts of the object, so it hides some of it, rather than beside it: an eighth of what's
        /// near the object at least. (A sign in front of someone 37%; the wall behind someone, touching both their vest
        /// and their legs, none; the ground round a sign's post half a percent.)
        func amid(_ m: [Bool]) -> Bool {
            let near = m.indices.count { m[$0] && dist[$0] <= max(8, 2 * reach) }
            return near > 0 && small.between(m, obj) * 8 >= near
        }
        func fitted(_ mask: CIImage) -> CIImage {
            mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: size.width / mask.extent.width, y: size.height / mask.extent.height))
        }
        func joined(_ a: CIImage?, _ b: CIImage) -> CIImage {
            a.map { b.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? b
        }
        var covered = [Bool](repeating: false, count: obj.count), found: CIImage?

        var people = given ?? []
        if given == nil { people = (try? await VisionServices.peopleMasks(for: picture)) ?? [] }
        let roughs = people.map { small.read($0) }
        // (A person, or something someone's wearing or carrying, is told from who's beside them by the rules for objects.)
        let onPeople = roughs.map { rough in obj.indices.count { obj[$0] && rough[$0] } }
        if !painted, onPeople.contains(where: { $0 * 2 > objArea }) { return nil }
        for (rough, on) in zip(roughs, onPeople) where on * 5 <= objArea {
            if Task.isCancelled { return nil }
            // (Someone who's mostly painted over, one of a group circled, is what's to go.)
            if painted, on * 2 > rough.count(where: { $0 }) { continue }
            guard rough.indices.contains(where: { rough[$0] && dist[$0] <= reach + 6 }) else { continue }
            // (A clicked object that goes on past them on both sides, and is what's seen of them in between, is in front.)
            if !painted {
                let past = rough.indices.map { obj[$0] && !rough[$0] }
                let amid = small.between(rough, past), seen = small.between(rough, past) { obj[$0] }
                if seen * 2 > amid { continue }
            }
            let inside = small.distances(from: rough.map { !$0 }), around = small.distances(from: rough)
            let window = max(24, 2 * reach)
            var left = rough.indices.map { rough[$0] && inside[$0] >= 3 && dist[$0] <= window && (painted || !obj[$0]) }
            var exact: CIImage?, m = [Bool](repeating: false, count: obj.count)
            // What of them is near the object is asked about until it's all found: a bag they carry is often apart.
            for _ in 0..<4 {
                guard let group = small.groups(of: left).max(by: { $0.count < $1.count }), group.count >= 12,
                      let seed = group.max(by: { inside[$0] < inside[$1] }) else { break }
                for i in group where abs(i % small.w - seed % small.w) <= 12 && abs(i / small.w - seed / small.w) <= 12 { left[i] = false }
                guard let mask = try? await VisionServices.objectMask(for: picture, included: [small.point(seed)], excluded: []),
                      mask.extent.width > 0, mask.extent.height > 0 else { continue }
                let part = small.read(mask), area = part.count { $0 }
                // (It's them, not the ground between their legs.)
                guard area > 0, part.indices.count(where: { part[$0] && around[$0] <= 8 }) * 5 >= 4 * area else { continue }
                for i in part.indices where part[i] { m[i] = true; left[i] = false }
                exact = joined(exact, fitted(mask))
            }
            guard var exact else { continue }
            let far = small.distances(from: m)
            // Whether what's painted is in front of them (a pole across their coat) shows in how much of it that's on them
            // isn't them; or, where Vision took the pole for part of them, in the paint going on past them on both
            // sides and what's under it being unlike the rest of them beside it.
            if painted {
                let on = rough.indices.map { rough[$0] && obj[$0] }, onArea = on.count { $0 }
                let notThem = on.indices.count { on[$0] && inside[$0] >= 3 && far[$0] > 1 }
                if notThem * 5 >= max(onArea, 100) { continue }
                let past = on.indices.map { obj[$0] && !rough[$0] }
                if small.between(on, past) * 2 > onArea, small.unlike(on, among: rough, in: picture) > 0.25 { continue }
            } else if crosses(m, far) {
                continue
            }
            // The outlines leave out dark lettering on a white bag: gaps that small are closed where what's round them is
            // surely them (in the corner between an arm and a strap, only half sure, the closing took a bit of the
            // railing), and well inside the person, all of it is them.
            let close = (0.003 * max(size.width, size.height)).rounded(.up)
            let closed = exact.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: close])
                .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: close])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 5, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 5, z: 0, w: 0),
                                                              "inputBVector": CIVector(x: 0, y: 0, z: 5, w: 0), "inputBiasVector": CIVector(x: -3, y: -3, z: -3, w: 0)])
                .applyingFilter("CIColorClamp").cropped(to: CGRect(origin: .zero, size: size))
            exact = joined(exact, closed)
            if let whole = maskImage(inside.map { $0 >= 2 ? 255 : 0 }, width: small.w, height: small.h) { exact = joined(exact, fitted(whole)) }
            if !painted, !amid(m) {
                // Beside it, or hiding an end of it: which can't be told, so what's next to it goes, in case it's them
                // behind. (A line of a sign's edge left on someone behind it, LaMa carried on as a pane of glass.)
                let clear = maskImage(dist.map { $0 > max(1, reach / 2) ? 255 : 0 }, width: small.w, height: small.h).map(fitted)
                if let clear { exact = exact.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: clear]) }
            }
            for i in m.indices where m[i] || inside[i] >= 2 { covered[i] = true }
            found = joined(found, exact)
        }

        // What else cuts it in two: asked about from the longest stretches of its surroundings not accounted for.
        if !painted, pieces.count >= 2 {
            let out = max(2, Int32((Double(reach) * 0.6).rounded()))
            for _ in 0..<6 {
                if Task.isCancelled { return nil }
                let left = dist.indices.map { dist[$0] >= out && dist[$0] <= out + 1 && !covered[$0] }
                guard let stretch = small.groups(of: left).max(by: { $0.count < $1.count }), stretch.count >= 8 else { break }
                let seed = stretch[stretch.count / 2]
                for i in stretch where abs(i % small.w - seed % small.w) <= 12 && abs(i / small.w - seed / small.w) <= 12 { covered[i] = true }
                guard let mask = try? await VisionServices.objectMask(for: picture, included: [small.point(seed)], excluded: []),
                      mask.extent.width > 0, mask.extent.height > 0 else { continue }
                let m = small.read(mask), area = m.count { $0 }, onObject = m.indices.count { m[$0] && obj[$0] }
                for i in m.indices where m[i] { covered[i] = true }
                guard area > 0, onObject * 10 < area, area * 5 < 2 * m.count else { continue }
                let far = small.distances(from: m)
                guard piecesTouched(far) >= 2, amid(m), !crosses(m, far) else { continue }
                found = joined(found, fitted(mask))
            }
        }
        return found?.cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Remove Objects' brush: `stroke` without the people it's mostly beside, and those people, to be left as they are
    /// (in `picture`'s pixels), so painting up to someone doesn't take their edge. Nil when there's nobody (or they're
    /// what's painted): then all of it is filled, as painted.
    @available(macOS 27, *)
    @concurrent
    static func besidePeople(_ stroke: CIImage, in picture: CGImage, ring: CGFloat, people given: [CIImage]? = nil) async -> (mask: CIImage, people: CIImage)? {
        guard let people = await hidingParts(of: stroke, in: picture, ring: ring, painted: true, people: given) else { return nil }
        let rest = people.applyingFilter("CIColorInvert").applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: stroke])
            .cropped(to: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        guard VisionServices.maskBounds(rest, imageSize: rest.extent.size) != nil else { return nil }
        return (rest, people)
    }

    /// What `method` fills of a mark, and what it leaves alone in front of it. Generate paints something new where a
    /// stroke is painted, so it takes the whole stroke (`painted`), people and all; the others leave them out.
    static func filled(by method: RemovalMethod, mask: CIImage, inFront: CIImage?, painted: CIImage?) -> (mask: CIImage, inFront: CIImage?) {
        if method == .generate, let painted { return (painted, nil) }
        return (mask, inFront)
    }

    /// Match Photo works on bigger areas at this size, then enlarges the fill.
    static let matchMaxSide = 2048
    /// How much Change Objects' Generate redraws what's there: enough for a new look, little enough to keep its
    /// shape and folds.
    static let changeStrength: Float = 0.8

    /// The picture a tool works on: `decoded` as the `earlier` removals left it, and with a Live Photo's key photo
    /// chosen (`EditState.keyPhoto`), that moment rather than the still. (Every tool starts here: made from the still,
    /// its patch shows the still's moment on the key photo.)
    @concurrent
    static func picture(_ decoded: DecodedImage, after earlier: [Removal], keyPhoto: Double?) async throws -> CIImage {
        if let keyPhoto { try await KeyPhotos.shared.prepare(decoded, time: keyPhoto) }
        var e = EditState()
        e.keyPhoto = keyPhoto
        e.removals = earlier.isEmpty ? nil : earlier
        return EditRenderer.shared.makeImage(decoded, edits: e, maxDimension: nil, stage: .source)
    }

    /// Removes what `mask` marks (white = remove; Core Image, the image's pixel size, origin at 0) from
    /// `decoded` as the `earlier` removals left it. The marked area, grown by `grow` pixels, is filled with
    /// `method` (Generate paints `prompt` there); the patch that covers it is saved in `RemovalStore`. With
    /// `keepShape` (Change Objects), Generate redraws what's there instead of emptying it first, so the new
    /// thing keeps its folds and shape, recolored to `tint` first when the description names a color (the model
    /// keeps the colors it starts from). `progress` gets 0...1 and returns true to cancel.
    @concurrent
    static func remove(_ decoded: DecodedImage, after earlier: [Removal], keyPhoto: Double? = nil, mask: CIImage, grow: CGFloat, method: RemovalMethod,
                       seed: UInt64, prompt: String? = nil, keepShape: Bool = false, tint: ChangeRequest.Color? = nil,
                       keepAround: Bool = false, inFront: CIImage? = nil, progress: (@Sendable (Double) -> Bool)? = nil) async throws -> Removal {
        let text = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if method == .generate, text.isEmpty { throw RemovalError.noDescription }
        let renderer = EditRenderer.shared
        var source = try await picture(decoded, after: earlier, keyPhoto: keyPhoto)
        let full = source.extent
        guard let marked = VisionServices.maskBounds(mask, imageSize: full.size) else { throw RemovalError.nothingMarked }
        let grow = max(1, grow.rounded())
        let feather = max(1.5, (grow / 2).rounded())
        let grown = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: grow])
        // The patch: everything the grown mark covers, and its fade.
        let reach = grow + 3 * feather + 2
        let patchRect = marked.insetBy(dx: -reach, dy: -reach).intersection(full).integral
        let region = Self.region(around: patchRect, in: full.size)
        let w = Int(region.width), h = Int(region.height)
        guard w > 8, h > 8 else { throw RemovalError.nothingMarked }
        // (8-bit buffers can't use an extended-range space.)
        var space = CGColorSpaceCreateCopyWithStandardRange(renderer.outputColorSpace(for: decoded))
        // An HDR photo comes folded into an ordinary picture, as Extend takes it (`HighlightFold`). The models know
        // ordinary pictures only: shown the photo's own PQ values, LaMa filled a road with pink specks, paler than the
        // road beside it (the user's report, 2026-12-27).
        let fold = HighlightFold(decoded)
        if let fold {
            guard let folded = fold.picture(of: source.cropped(to: region), context: renderer.context) else { throw RemovalError.failed }
            source = CIImage(cgImage: folded).transformed(by: CGAffineTransform(translationX: region.minX, y: region.minY))
            space = HighlightFold.space
        }

        // The area and what to fill in it (1), rows top-down.
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        renderer.context.render(source, toBitmap: &pixels, rowBytes: w * 4, bounds: region, format: .RGBA8, colorSpace: space)
        // (Half sure is 55 here: `renderGray` reads Vision's masks as gray levels made linear. A clicked object is what
        // it's three quarters sure of, 127, and what it's more sure of than not, 80, where that's thick, and grown less:
        // a railing's far post, little more than half sure all through, went in patches; the thin line like that round
        // someone behind a sign is the sign's border.)
        func sure(_ m: CIImage, _ level: UInt8) -> [UInt8] { renderer.context.renderGray(m, bounds: region).map { $0 > level ? 1 : 0 } }
        func either(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { zip(a, b).map { $0 | $1 } }
        let thin = (0.003 * max(full.width, full.height)).rounded(.up)
        let thick = mask.applyingGaussianBlur(sigma: thin / 5).applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: thin])
        var hole = sure(grown, 127)
        if keepAround { hole = either(hole, sure(thick.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: thin + grow / 2]), 80)) }
        guard hole.contains(1) else { throw RemovalError.nothingMarked }
        // What's grown round an object found under a click, and looks like what's beyond it (a sign or a post
        // the object stood behind), is put back once it's filled; its outline and shadow stay filled. (All of
        // `hole` is still filled, as if the object weren't there: with the sign's edge left beside it, LaMa
        // carried that edge on through the hole as a post.) The object and the inner half of what's filled
        // round it are then covered fully: next to what's put back, a fade let the object show through.
        var shown = hole
        var whole: [UInt8]?
        if keepAround {
            let core = either(sure(mask, 127), sure(thick.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: thin]), 80))
            let always = max(2, Int((grow / 8).rounded()))
            if iv_removal_band(pixels, core, &shown, Int32(w), Int32(h), Int32(always), Int32(grow), Int32(Self.bandMatch), Int32(Self.bandApart)) >= 0 {
                // (Even when nothing's put back: what's found in front is left out below, and a fade beside it let
                // the object show through.)
                whole = shown.map { $0 == 2 ? 255 : 0 }
            }
            for i in shown.indices where shown[i] == 2 { shown[i] = 1 }
        }
        /// What's in front of the object (`inFront`, where it's surer of it than of the object), over `rect`. (Only
        /// where it's quite sure: at half sure, stubs of a railing beside someone were kept, and the fill made
        /// smudges of them.)
        func before(_ rect: CGRect) -> [Bool]? {
            guard let inFront else { return nil }
            let front = renderer.context.renderGray(inFront, bounds: rect), object = renderer.context.renderGray(mask, bounds: rect)
            var kept = zip(front, object).map { $0 > 127 && $0 > $1 }
            // (Specks by themselves are the object's own edge, a pixel or two of it left standing.)
            dropSpecks(&kept, width: Int(rect.width), smaller: Int(pow(0.002 * max(full.width, full.height), 2)))
            return kept
        }
        // What's in front of it is neither filled nor changed: the fill continues up to its edge. (Unlike what's
        // only put back for its color, its whole outline is known, so the fill sees its edge as an edge, not a
        // stripe of it beside the hole. Filled as well, LaMa carried the sign on past its edge as a pale column.)
        if let front = before(region) {
            for i in shown.indices where front[i] { shown[i] = 0 }
            for i in hole.indices where front[i] { hole[i] = 0 }
        }

        let filled: [UInt8]
        do {
            switch method {
            case .erase:
                filled = try await erase(pixels, hole: hole, width: w, height: h, space: space, progress: progress)
            case .match:
                filled = try match(pixels, hole: hole, width: w, height: h, seed: seed, space: space, progress: progress)
            case .generate where keepShape:
                var start = pixels
                if let tint {
                    iv_recolor(&start, hole.map { $0 * 255 }, nil, Int32(w), Int32(h), tint.red, tint.green, tint.blue)
                }
                filled = try await generate(pixels, start: start, hole: hole, width: w, height: h, prompt: text, seed: seed, space: space,
                                            strength: changeStrength, startBlur: 2, progress: progress)
            case .generate:
                let start = RemovalModel.isInstalled
                    ? try await erase(pixels, hole: hole, width: w, height: h, space: space)
                    : try match(pixels, hole: hole, width: w, height: h, seed: seed, space: space, progress: { progress?(0.1 * $0) ?? false })
                filled = try await generate(pixels, start: start, hole: hole, width: w, height: h, prompt: text, seed: seed, space: space,
                                            progress: { progress?(0.1 + 0.9 * $0) ?? false })
            }
        } catch ExtendError.cancelled {
            throw RemovalError.cancelled
        } catch StableDiffusionInpainter.Failure.cancelled {
            throw RemovalError.cancelled
        } catch ExtendError.nothingToCopy {
            throw RemovalError.failed
        }

        // The fill where the mark is and the photo around it, fading from one to the other just past the mark.
        // Blended by exactly the area that was filled (`hole`, less what's put back), all of it: a selected
        // object's mask is soft (and Core Image takes a gray mask's values as gray levels, making them lower), so
        // blended by the mark itself the fill covered a person at 50–90% and the rest showed through as a ghost.
        guard let fillImage = image(filled, width: w, height: h, space: space),
              let area = maskImage(shown.map { $0 * 255 }, width: w, height: h)?
                  .transformed(by: CGAffineTransform(translationX: region.minX, y: region.minY))
                  .composited(over: CIImage(color: .black))
        else { throw RemovalError.failed }
        let fill = CIImage(cgImage: fillImage).transformed(by: CGAffineTransform(translationX: region.minX, y: region.minY))
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: source, kCIInputMaskImageKey: area])
        let pw = Int(patchRect.width), ph = Int(patchRect.height)
        var color = [UInt8](repeating: 0, count: pw * ph * 4)
        renderer.context.render(fill, toBitmap: &color, rowBytes: pw * 4, bounds: patchRect, format: .RGBA8, colorSpace: space)
        var fade = renderer.context.renderGray(area.applyingGaussianBlur(sigma: feather), bounds: patchRect)
        if let whole, let wholeImage = maskImage(whole, width: w, height: h)?
            .transformed(by: CGAffineTransform(translationX: region.minX, y: region.minY)).composited(over: CIImage(color: .black)) {
            // (Softened by a pixel or two where it meets what's put back, so there's no seam.)
            let full = renderer.context.renderGray(wholeImage.applyingGaussianBlur(sigma: 1.5), bounds: patchRect)
            for i in fade.indices { fade[i] = max(fade[i], full[i]) }
        }
        // (Nor does the fade reach into what's in front.)
        if let front = before(patchRect) {
            for i in fade.indices where front[i] { fade[i] = 0 }
        }
        guard let picture = patch(color, cover: fade, width: pw, height: ph, space: space) else { throw RemovalError.failed }
        let path = try RemovalStore.save(picture)
        let rect = CGRect(x: patchRect.minX / full.width, y: 1 - patchRect.maxY / full.height,
                          width: patchRect.width / full.width, height: patchRect.height / full.height)
        return Removal(path: path, rect: rect, headroom: fold.flatMap { $0.headroom > 1.001 ? $0.headroom : nil })
    }

    /// Change Objects' selection: of what `mask` roughly covers (an object found under a click, or a brush
    /// stroke), the pixels close in color to the spot clicked (`seed`, normalized, top-left origin, in `source`)
    /// or, for a stroke, to the color most of it covers. So a click on a shirt takes the shirt, not the whole
    /// person Vision finds there. `source` and `mask` are Core Image, origin at 0; returns the refined mask,
    /// `source`'s size.
    static func selectByColor(in source: CIImage, mask: CIImage, seed: CGPoint?) throws -> CIImage {
        let renderer = EditRenderer.shared
        let full = source.extent
        guard let marked = VisionServices.maskBounds(mask, imageSize: full.size) else { throw RemovalError.nothingMarked }
        let rect = marked.insetBy(dx: -4, dy: -4).intersection(full).integral
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { throw RemovalError.nothingMarked }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        renderer.context.render(source, toBitmap: &pixels, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: srgb)
        let rough = renderer.context.renderGray(mask, bounds: rect)
        // The color to keep: around the spot clicked, else the most of what's marked.
        var color = [UInt8](repeating: 0, count: 3)
        var spot = rough
        if let seed {
            // (Bitmap rows are top-down.)
            let cx = seed.x * full.width - rect.minX, row = seed.y * full.height - (full.height - rect.maxY)
            let r = max(4, min(rect.width, rect.height) * 0.01)
            spot = [UInt8](repeating: 0, count: w * h)
            let ys = max(0, Int(row - r)), ye = min(h, Int(row + r) + 1), xs = max(0, Int(cx - r)), xe = min(w, Int(cx + r) + 1)
            for y in ys..<max(ys, ye) {
                for x in xs..<max(xs, xe) {
                    let dx = CGFloat(x) - cx, dy = CGFloat(y) - row
                    if dx * dx + dy * dy <= r * r { spot[y * w + x] = 255 }
                }
            }
        }
        guard iv_median_color(pixels, spot, Int32(w), Int32(h), &color) != 0
                || iv_median_color(pixels, rough, Int32(w), Int32(h), &color) != 0 else { throw RemovalError.nothingMarked }
        var picked = [UInt8](repeating: 0, count: w * h)
        iv_select_color(pixels, rough, &picked, Int32(w), Int32(h), color[0], color[1], color[2], 22)

        guard let picked = maskImage(picked, width: w, height: h) else { throw RemovalError.failed }
        // Specks of the color elsewhere in the object dropped, small gaps (stitching, shadows) filled.
        let cleaned = picked
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1.5])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 3])
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1.5])
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return cleaned.cropped(to: rect).composited(over: CIImage(color: .black).cropped(to: full))
    }

    /// A mask from bytes (`width` × `height`, rows top-down), its values as they are: Core Image would otherwise
    /// take them as gray levels and make them linear, so 50% would mask about 20%.
    static func maskImage(_ bytes: [UInt8], width w: Int, height h: Int) -> CIImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let gray = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return CIImage(cgImage: gray, options: [.colorSpace: NSNull()])
    }

    /// `mask` worked out into pixels (`rect`, origin at 0), so a mask built up in many steps stays quick to use.
    static func flattened(_ mask: CIImage, in rect: CGRect) -> CIImage? {
        let w = Int(rect.width), h = Int(rect.height)
        return maskImage(EditRenderer.shared.context.renderGray(mask, bounds: rect), width: w, height: h)
    }

    /// Change Objects with a color: what `mask` covers (soft-edged) given `color`, keeping its shading (the C
    /// engine, `iv_recolor`), as a patch over `decoded` as the `earlier` removals left it. A few pixels past its
    /// edge, and in `reach` (the objects it was found in) near it, pixels that are a mix of its color and something
    /// neutral change as much as they're its color, so where it blends into what's next to it, or shows between
    /// strands of hair, none of the old color is left.
    @concurrent
    static func recolor(_ decoded: DecodedImage, after earlier: [Removal], keyPhoto: Double? = nil, mask: CIImage, reach: CIImage? = nil,
                        color: ChangeRequest.Color) async throws -> Removal {
        let renderer = EditRenderer.shared
        let source = try await picture(decoded, after: earlier, keyPhoto: keyPhoto)
        let full = source.extent
        let edge = max(2, (0.002 * max(full.width, full.height)).rounded())
        var area = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: edge])
        if let reach {
            // (Only near what's selected: within 3% of the picture's size of it, worked out on a smaller copy.)
            let small: CGFloat = 0.125, band = 0.03 * max(full.width, full.height)
            let near = mask.transformed(by: CGAffineTransform(scaleX: small, y: small))
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: (band * small).rounded(.up)])
                .transformed(by: CGAffineTransform(scaleX: 1 / small, y: 1 / small))
            let nearby = reach.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: near])
            area = area.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: nearby])
        }
        guard VisionServices.maskBounds(mask, imageSize: full.size) != nil,
              let marked = VisionServices.maskBounds(area, imageSize: full.size) else { throw RemovalError.nothingMarked }
        let rect = marked.insetBy(dx: -4, dy: -4).intersection(full).integral
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { throw RemovalError.nothingMarked }
        let soft = area.clampedToExtent().applyingGaussianBlur(sigma: 1).cropped(to: full)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        renderer.context.render(source, toBitmap: &pixels, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: srgb)
        let weight = renderer.context.renderGray(soft, bounds: rect), core = renderer.context.renderGray(mask, bounds: rect)
        iv_recolor(&pixels, weight, core, Int32(w), Int32(h), color.red, color.green, color.blue)
        guard let picture = patch(pixels, cover: weight, width: w, height: h, space: srgb) else { throw RemovalError.failed }
        let path = try RemovalStore.save(picture)
        return Removal(path: path, rect: CGRect(x: rect.minX / full.width, y: 1 - rect.maxY / full.height,
                                                width: rect.width / full.width, height: rect.height / full.height))
    }

    #if DEBUG
    /// Where `liftShadow` writes the small copy it plans on (width, height, then linear RGB floats), if anywhere; the
    /// copy of the part round a face, which it plans on first, beside it with `.face` added.
    nonisolated(unsafe) static var shadowWorkDump: URL?
    #endif

    /// Remove Shadows: the shadow at `point` (normalized, top-left origin, in the image as decoded), or the one
    /// `painted` marks (a mask on the image's own pixels), lifted so what's in it looks as it would in the sun: a
    /// patch over `decoded` as the `earlier` changes left it (the C engine, `iv_shadow_plan_make` and
    /// `iv_shadow_plan_apply`). `learned` is what an earlier lift in this picture learned of its shadows, for one
    /// with nothing sunlit beside it; it comes back with what this one learned.
    ///
    /// The engine works in linear light (an HDR photo's sunlit side is brighter than white, and its shade is to be
    /// lifted to that): a small copy to plan on, then the part of the picture the plan changes, a band at a time.
    @concurrent
    static func liftShadow(_ decoded: DecodedImage, after earlier: [Removal], keyPhoto: Double? = nil, at point: CGPoint, painted: CIImage? = nil,
                           learned: [Float]? = nil) async throws -> (removal: Removal, learned: [Float]?, face: Bool) {
        let renderer = EditRenderer.shared
        let source = try await picture(decoded, after: earlier, keyPhoto: keyPhoto)
        let full = source.extent
        let W = Int(full.width), H = Int(full.height)
        // (What to say when it comes to nothing: after a click, to paint instead; after painting, that it was too little.)
        let nothing: RemovalError = painted == nil ? .noShadow : .tooLittlePainted
        guard W >= 32, H >= 32, let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { throw nothing }
        // A shadow across a face is another matter than one across a pavement: no clear edge, glasses and hair and
        // a beard in it, and the skin all one surface. If the point is on a face (or the paint over one), it's
        // found the face's way, on a copy of the part of the picture round the face. If that comes to nothing and
        // the point (or the paint) is on the face itself, the usual way is held to little: on a face it takes a
        // pair of dark glasses or a head of hair for the shadow.
        // - A click: the usual way counts only if the shadow it finds is the scene's, far bigger than the face (a
        //   person standing in a building's shadow).
        // - Paint: only for what an earlier lift left dark (a face in a shadow already lifted, by what that lift
        //   learned), or a small piece (a nose's shadow), which the usual way does well enough.
        // Just outside a face, it's the usual way as ever.
        var clickedFace: CGRect?
        if let found = await face(in: source, at: point, painted: painted) {
            let tried = try liftFaceShadow(decoded, source: source, face: found.box, eyes: found.eyes, mouth: found.mouth, outline: found.outline, at: found.at, painted: painted, linear: linear)
            if let lifted = tried.removal { return (lifted, nil, true) }
            if tried.onFace {
                if let paint = found.paint {
                    let small = paint.width * paint.height < 0.25 * found.box.width * found.box.height
                    if !small, learned == nil { throw RemovalError.noFaceShadowPainted }
                } else {
                    clickedFace = found.box
                }
            }
        }
        // The small copy (the picture itself when it's small).
        let scale = min(1, CGFloat(IV_SHADOW_WORK) / max(full.width, full.height))
        let w = max(1, Int((full.width * scale).rounded())), h = max(1, Int((full.height * scale).rounded()))
        func small(_ image: CIImage) -> CIImage {
            scale >= 1 ? image : image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        }
        let workRect = CGRect(x: 0, y: 0, width: w, height: h)
        // (Its edges repeated before it's scaled, as the renderer does, so the copy's outermost pixels don't fade.)
        func copy(of image: CIImage) -> [Float] {
            var rgba = [Float](repeating: 0, count: w * h * 4)
            rgba.withUnsafeMutableBytes {
                renderer.context.render(small(image.clampedToExtent()).cropped(to: workRect), toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: workRect, format: .RGBAf, colorSpace: linear)
            }
            var rgb = [Float](repeating: 0, count: w * h * 3)
            for i in 0..<(w * h) { rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2] }
            return rgb
        }
        let rgb = copy(of: source)
        let limit = painted.map { renderer.context.renderGray(small($0).cropped(to: workRect), bounds: workRect) }
        // A thing standing in a shadow that's already been lifted round it, painted over (a person, a post the
        // first lift left dark): its edge is the thing against the lifted ground, which teaches nothing of the
        // shadow and would turn it the ground's color. It's lifted by what the earlier lift learned instead. That's
        // the case when most of what lies just outside the paint was made much brighter by the changes so far.
        var borrow = false
        if let painted, let limit, learned?.count == Int(IV_SHADOW_TRANSFER), !earlier.isEmpty {
            let before = copy(of: try await picture(decoded, after: [], keyPhoto: keyPhoto))
            let reach = max(4, Double(max(w, h)) / 85)
            let grown = renderer.context.renderGray(small(painted).applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: reach]).cropped(to: workRect), bounds: workRect)
            var around = 0, lifted = 0
            for i in 0..<(w * h) where grown[i] > 127 && limit[i] <= 127 {
                around += 1
                let now = 0.2126 * rgb[i * 3] + 0.7152 * rgb[i * 3 + 1] + 0.0722 * rgb[i * 3 + 2]
                let was = 0.2126 * before[i * 3] + 0.7152 * before[i * 3 + 1] + 0.0722 * before[i * 3 + 2]
                if now > 1.6 * was + 0.002 { lifted += 1 }
            }
            // (Six tenths: another piece of the same shadow, painted next to a piece already lifted, has sunlit
            // ground along the rest of its edge, and learns from that as usual.)
            borrow = around > 0 && lifted * 10 >= around * 6
        }
        try Task.checkCancellation()
        #if DEBUG
        // (For the lab: the small copy as the engine gets it, to try the engine on outside the app.)
        if let url = shadowWorkDump {
            var data = Data()
            withUnsafeBytes(of: Int32(w)) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: Int32(h)) { data.append(contentsOf: $0) }
            rgb.withUnsafeBytes { data.append(contentsOf: $0) }
            try? data.write(to: url)
        }
        #endif
        var transfer = learned ?? []
        let had: Int32 = transfer.count == Int(IV_SHADOW_TRANSFER) ? (borrow ? 2 : 1) : 0
        if had == 0 { transfer = [Float](repeating: 0, count: Int(IV_SHADOW_TRANSFER)) }
        var plan: OpaquePointer?
        var bounds = [Double](repeating: 0, count: 4)
        let status: Int32
        if let limit {
            status = limit.withUnsafeBufferPointer {
                iv_shadow_plan_make(rgb, Int32(w), Int32(h), Double(point.x), Double(point.y), $0.baseAddress, &transfer, had, &plan, &bounds)
            }
        } else {
            status = iv_shadow_plan_make(rgb, Int32(w), Int32(h), Double(point.x), Double(point.y), nil, &transfer, had, &plan, &bounds)
        }
        // (A click that comes to nothing has one thing to say, whichever way it failed: paint over it instead.)
        guard status == 0, let plan else {
            throw painted == nil ? (clickedFace == nil ? RemovalError.noShadow : RemovalError.noFaceShadow) : status == 1 ? RemovalError.tooLittlePainted : RemovalError.nothingSunlit
        }
        defer { iv_shadow_plan_free(plan) }
        // (From a click on a face: the scene's shadow, four times the face and more, or nothing.)
        if let clickedFace, bounds[2] * bounds[3] * Double(W) * Double(H) < 4 * Double(clickedFace.width * clickedFace.height) { throw RemovalError.noFaceShadow }
        guard let removal = try layOn(plan, bounds: bounds, madeOn: (0, 0, W, H), decoded: decoded, source: source, linear: linear) else { throw nothing }
        return (removal, transfer, false)
    }

    /// A shadow plan laid on the picture: the part it changes lifted a band at a time, and kept as the other
    /// patches are, 8 bits in the picture's own color space. `madeOn`: the part of the picture (pixels from its
    /// top left) the plan was made on a copy of; `bounds`: what it changes, 0...1 of that part. Nil if nothing does.
    private static func layOn(_ plan: OpaquePointer, bounds: [Double], madeOn part: (x: Int, y: Int, width: Int, height: Int),
                              decoded: DecodedImage, source: CIImage, linear: CGColorSpace) throws -> Removal? {
        let renderer = EditRenderer.shared
        let full = source.extent
        let bx = part.x + max(0, Int((bounds[0] * Double(part.width)).rounded(.down))), by = part.y + max(0, Int((bounds[1] * Double(part.height)).rounded(.down)))
        let bw = min(part.x + part.width - bx, Int((bounds[2] * Double(part.width)).rounded(.up)) + 1)
        let bh = min(part.y + part.height - by, Int((bounds[3] * Double(part.height)).rounded(.up)) + 1)
        guard bw > 0, bh > 0 else { return nil }
        let space = CGColorSpaceCreateCopyWithStandardRange(renderer.outputColorSpace(for: decoded))
        var pixels = [UInt8](repeating: 0, count: bw * bh * 4), cover = [UInt8](repeating: 0, count: bw * bh)
        let rows = max(64, 4_000_000 / bw)
        var band = [Float](repeating: 0, count: bw * min(rows, bh) * 4)
        var y = 0
        while y < bh {
            try Task.checkCancellation()
            let n = min(rows, bh - y)
            // (Core Image's rows run upward: this band's are these.)
            let rect = CGRect(x: full.minX + CGFloat(bx), y: full.maxY - CGFloat(by + y + n), width: CGFloat(bw), height: CGFloat(n))
            band.withUnsafeMutableBytes {
                renderer.context.render(source, toBitmap: $0.baseAddress!, rowBytes: bw * 16, bounds: rect, format: .RGBAf, colorSpace: linear)
            }
            cover.withUnsafeMutableBufferPointer { cov in
                iv_shadow_plan_apply(plan, &band, Int32(bw), Int32(n), Int32(bx - part.x), Int32(by - part.y + y), Int32(part.width), Int32(part.height), cov.baseAddress! + y * bw)
            }
            let lifted = band.withUnsafeBytes {
                CIImage(bitmapData: Data(bytes: $0.baseAddress!, count: bw * n * 16), bytesPerRow: bw * 16, size: CGSize(width: bw, height: n), format: .RGBAf, colorSpace: linear)
            }
            pixels.withUnsafeMutableBytes {
                renderer.context.render(lifted, toBitmap: $0.baseAddress! + y * bw * 4, rowBytes: bw * 4, bounds: CGRect(x: 0, y: 0, width: bw, height: n), format: .RGBA8, colorSpace: space)
            }
            y += n
        }
        guard cover.contains(where: { $0 > 0 }) else { return nil }
        try Task.checkCancellation()
        guard let picture = patch(pixels, cover: cover, width: bw, height: bh, space: space) else { throw RemovalError.failed }
        let path = try RemovalStore.save(picture)
        return Removal(path: path, rect: CGRect(x: CGFloat(bx) / full.width, y: CGFloat(by) / full.height, width: CGFloat(bw) / full.width, height: CGFloat(bh) / full.height))
    }

    /// The face the point is on, or the paint is over: its box and its two eyes (if Vision found them), in pixels
    /// from the picture's top left. Nil if there's none there, or it's too small to work on.
    private static func face(in source: CIImage, at point: CGPoint, painted: CIImage?) async -> (box: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint], at: CGPoint, paint: CGRect?)? {
        let full = source.extent
        var over: CGRect?
        if let painted {
            guard let b = VisionServices.maskBounds(painted, imageSize: full.size) else { return nil }
            over = CGRect(x: b.minX, y: full.height - b.maxY, width: b.width, height: b.height)
        }
        // (Where it was clicked, or the middle of the paint: pixels from the picture's top left.)
        let at = over.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: point.x * full.width, y: point.y * full.height)
        // The faces in a part of the picture (pixels from its top left), found on a copy of it 1280 pixels at most.
        func faces(in part: CGRect) async -> [(box: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint])] {
            let scale = min(1, 1280 / max(part.width, part.height))
            let cut = source.cropped(to: CGRect(x: full.minX + part.minX, y: full.maxY - part.maxY, width: part.width, height: part.height))
            let small = scale < 1 ? cut.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1]) : cut
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let cg = EditRenderer.shared.context.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: srgb) else { return [] }
            // (Vision's boxes and points come back 0...1 from the top left of what it was given.)
            func placed(_ p: CGPoint) -> CGPoint { CGPoint(x: part.minX + p.x * part.width, y: part.minY + p.y * part.height) }
            return await VisionServices.facesWithEyes(cg).map { face in
                (CGRect(x: part.minX + face.box.minX * part.width, y: part.minY + face.box.minY * part.height, width: face.box.width * part.width, height: face.box.height * part.height),
                 face.eyes.map { $0.map(placed) }, face.mouth.map(placed), face.outline.map(placed))
            }
        }
        // The face it's on: a click, anywhere on the face or a little outside its box (the box Vision gives runs
        // from the brow to the chin: a forehead is above it). Paint: mostly on the one face, not a stroke that
        // takes in a face on its way across the picture.
        func taken(_ all: [(box: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint])]) -> (box: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint])? {
            all.filter { face in
                guard face.box.insetBy(dx: -0.2 * face.box.width, dy: -0.3 * face.box.height).contains(at) else { return false }
                if let over { return over.width < 2.2 * face.box.width && over.height < 2.6 * face.box.height }
                return true
            }.min { hypot($0.box.midX - at.x, $0.box.midY - at.y) < hypot($1.box.midX - at.x, $1.box.midY - at.y) }
        }
        var all = await faces(in: CGRect(origin: .zero, size: full.size))
        var found = taken(all)
        // (In a big photo a face a few hundred pixels across is a few dozen in that copy, and may be missed: then
        // the part round the point is looked at by itself.)
        let near: CGFloat = 2560
        if found == nil, max(full.width, full.height) > near {
            let side = CGSize(width: min(near, full.width), height: min(near, full.height))
            let part = CGRect(x: min(max(0, (at.x - side.width / 2).rounded()), full.width - side.width), y: min(max(0, (at.y - side.height / 2).rounded()), full.height - side.height),
                              width: side.width, height: side.height)
            all = await faces(in: part)
            found = taken(all)
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["AOK_SHADOW_TRACE"] != nil {
            let listed = all.map { String(format: "%.3f %.3f %.3f %.3f", $0.box.minX / full.width, $0.box.minY / full.height, $0.box.width / full.width, $0.box.height / full.height) }
            FileHandle.standardError.write("faces: \(listed), taken: \(found.map { "\($0.box)" } ?? "none")\n".data(using: .utf8)!)
        }
        #endif
        // (A face under a hundred pixels across has too little skin to tell shade from hair by.)
        guard let found, min(found.box.width, found.box.height) >= 96 else { return nil }
        return (found.box, found.eyes, found.mouth, found.outline, at, over)
    }

    /// Remove Shadows on a face (`face`: its box, with its eyes, mouth and outline as Vision gave them, pixels from
    /// the picture's top left; `at`: the point clicked or the middle of the paint, the same way): the engine's plan
    /// for a face (`iv_shadow_plan_make_face`), made on a small copy of the part of the picture round the face,
    /// and laid on that part. No removal when the engine finds no shadow on the face to lift; `onFace` says
    /// whether `at` is on the face itself, not just near it.
    private static func liftFaceShadow(_ decoded: DecodedImage, source: CIImage, face: CGRect, eyes: [CGPoint]?, mouth: CGPoint?, outline: [CGPoint], at: CGPoint,
                                       painted: CIImage?, linear: CGColorSpace) throws -> (removal: Removal?, onFace: Bool) {
        let renderer = EditRenderer.shared
        let full = source.extent
        let W = Int(full.width), H = Int(full.height)
        // The face: an ellipse, with its eyes and its mouth, which give the face's own way up: toward the brow is
        // away from the mouth, however the head or the picture is turned.
        var up = CGVector(dx: 0, dy: -1)
        if let eyes, eyes.count == 2, hypot(eyes[1].x - eyes[0].x, eyes[1].y - eyes[0].y) >= 1 {
            let apart = hypot(eyes[1].x - eyes[0].x, eyes[1].y - eyes[0].y)
            up = CGVector(dx: (eyes[1].y - eyes[0].y) / apart, dy: -(eyes[1].x - eyes[0].x) / apart)
            let middle = CGPoint(x: (eyes[0].x + eyes[1].x) / 2, y: (eyes[0].y + eyes[1].y) / 2)
            let towardMouth = mouth.map { ($0.x - middle.x) * up.dx + ($0.y - middle.y) * up.dy > 0 } ?? (up.dy > 0)
            if towardMouth { up = CGVector(dx: -up.dx, dy: -up.dy) }
        }
        // (Vision's box is about the face's width and runs from about the brow to under the mouth: the ellipse is
        // the box's width and a little taller, its middle a little toward the brow, and the engine reaches a
        // little past it. The face's outline, when Vision gives it, sets the ellipse across the face, from cheek
        // to cheek, and brings it down to the chin: on a face seen from one side the box sits over the features,
        // and the near cheek and temple are well outside it.)
        let across = CGVector(dx: -up.dy, dy: up.dx)
        var middleAcross: CGFloat = 0, halfAcross = 0.5 * face.width
        let top = -0.62 * face.height
        var bottom = 0.54 * face.height
        if outline.count >= 5 {
            let along = outline.map { ($0.x - face.midX) * across.dx + ($0.y - face.midY) * across.dy }
            let down = outline.map { -(($0.x - face.midX) * up.dx + ($0.y - face.midY) * up.dy) }
            if let least = along.min(), let most = along.max(), let chin = down.max() {
                let half = (most - least) / 2
                if half > 0.4 * face.width, half < 0.8 * face.width { middleAcross = (least + most) / 2; halfAcross = half }
                bottom = max(bottom, min(chin + 0.03 * face.height, 0.85 * face.height))
            }
        }
        let middleDown = (top + bottom) / 2, halfDown = (bottom - top) / 2
        let center = CGPoint(x: face.midX + middleAcross * across.dx - middleDown * up.dx, y: face.midY + middleAcross * across.dy - middleDown * up.dy)
        // (On the face: in that ellipse, or a little outside it.)
        let onFace = pow(((at.x - center.x) * across.dx + (at.y - center.y) * across.dy) / halfAcross, 2)
            + pow(((at.x - center.x) * up.dx + (at.y - center.y) * up.dy) / halfDown, 2) < 1.1 * 1.1
        // The part worked on: the face with as much again round it, for the hairline and the jaw.
        let side = 2.4 * max(face.width, face.height, 2 * halfAcross)
        let px = max(0, Int((center.x - side / 2).rounded())), py = max(0, Int((center.y - side / 2).rounded()))
        let pw = min(W - px, Int(side.rounded())), ph = min(H - py, Int(side.rounded()))
        guard pw >= 32, ph >= 32 else { return (nil, onFace) }
        let scale = min(1, CGFloat(IV_SHADOW_WORK) / CGFloat(max(pw, ph)))
        let w = max(1, Int((CGFloat(pw) * scale).rounded())), h = max(1, Int((CGFloat(ph) * scale).rounded()))
        guard w >= 32, h >= 32 else { return (nil, onFace) }
        let workRect = CGRect(x: 0, y: 0, width: w, height: h)
        // (That part, its corner moved to the origin, then scaled: Core Image's y runs up.)
        func small(_ image: CIImage) -> CIImage {
            let moved = image.transformed(by: CGAffineTransform(translationX: -(full.minX + CGFloat(px)), y: -(full.maxY - CGFloat(py + ph))))
            return scale >= 1 ? moved : moved.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        }
        var rgba = [Float](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes {
            renderer.context.render(small(source.clampedToExtent()).cropped(to: workRect), toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: workRect, format: .RGBAf, colorSpace: linear)
        }
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2] }
        let limit = painted.map { renderer.context.renderGray(small($0).cropped(to: workRect), bounds: workRect) }
        try Task.checkCancellation()
        #if DEBUG
        if let url = shadowWorkDump {
            var data = Data()
            withUnsafeBytes(of: Int32(w)) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: Int32(h)) { data.append(contentsOf: $0) }
            rgb.withUnsafeBytes { data.append(contentsOf: $0) }
            try? data.write(to: url.appendingPathExtension("face"))
        }
        #endif
        var plan: OpaquePointer?
        var bounds = [Double](repeating: 0, count: 4)
        // A shadow with a sharp edge across a cheek or a beard (an arm's, held up to take the picture) is found by
        // that edge. What was painted is tried so first: the face's way is for the skin, and lifts a beard to a flat
        // brown. A click is tried the face's way first, as it takes in the whole of a shadow across a face.
        func byItsEdge() throws -> Removal? {
            guard onFace else { return nil }
            let x = Double((at.x - CGFloat(px)) / CGFloat(pw)), y = Double((at.y - CGFloat(py)) / CGFloat(ph))
            let status: Int32
            if let limit {
                status = limit.withUnsafeBufferPointer { iv_shadow_plan_make_close(rgb, Int32(w), Int32(h), x, y, $0.baseAddress, &plan, &bounds) }
            } else {
                status = iv_shadow_plan_make_close(rgb, Int32(w), Int32(h), x, y, nil, &plan, &bounds)
            }
            guard status == 0, let found = plan else { return nil }
            plan = nil
            defer { iv_shadow_plan_free(found) }
            return try layOn(found, bounds: bounds, madeOn: (px, py, pw, ph), decoded: decoded, source: source, linear: linear)
        }
        if painted != nil, let lifted = try byItsEdge() { return (lifted, onFace) }
        // (Without its eyes there's no telling a dark lens from skin in deep shade: not tried the face's way.)
        guard let eyes, eyes.count == 2 else { return (painted == nil ? try byItsEdge() : nil, onFace) }
        // (For the engine: 0...1 of the part.)
        func placed(_ p: CGPoint) -> [Double] { [Double((p.x - CGFloat(px)) / CGFloat(pw)), Double((p.y - CGFloat(py)) / CGFloat(ph))] }
        var ellipse = placed(center) + [Double(halfAcross / CGFloat(pw)), Double(halfDown / CGFloat(ph))] + placed(eyes[0]) + placed(eyes[1]) + (mouth.map(placed) ?? [-1, -1])
        // (An eye outside the part can't be told from one that isn't known: the engine takes below zero for that.)
        if ellipse[4...7].contains(where: { $0 < 0 }) { return (painted == nil ? try byItsEdge() : nil, onFace) }
        let point = placed(at)
        let status: Int32
        if let limit {
            status = limit.withUnsafeBufferPointer { iv_shadow_plan_make_face(rgb, Int32(w), Int32(h), point[0], point[1], $0.baseAddress, &ellipse, &plan, &bounds) }
        } else {
            status = iv_shadow_plan_make_face(rgb, Int32(w), Int32(h), point[0], point[1], nil, &ellipse, &plan, &bounds)
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["AOK_SHADOW_TRACE"] != nil {
            FileHandle.standardError.write("face part \(px) \(py) \(pw) \(ph), copy \(w)×\(h), ellipse \(ellipse.map { String(format: "%.3f", $0) }), point \(String(format: "%.3f %.3f", point[0], point[1])): status \(status)\n".data(using: .utf8)!)
        }
        #endif
        guard status == 0, let plan else { return (painted == nil ? try byItsEdge() : nil, onFace) }
        defer { iv_shadow_plan_free(plan) }
        return (try layOn(plan, bounds: bounds, madeOn: (px, py, pw, ph), decoded: decoded, source: source, linear: linear), onFace)
    }

    /// The area worked on (Core Image pixels): `marked` with room around it, square where the image allows,
    /// at least `minRegion` on a side, inside the image.
    static func region(around marked: CGRect, in size: CGSize) -> CGRect {
        let long = max(marked.width, marked.height)
        let pad = max(0.4 * long, 0.03 * max(size.width, size.height), 48)
        let side = max(long + 2 * pad, minRegion)
        let w = min(side, size.width), h = min(side, size.height)
        let x = min(max(marked.midX - w / 2, 0), size.width - w)
        let y = min(max(marked.midY - h / 2, 0), size.height - h)
        return CGRect(x: x, y: y, width: w, height: h).integral.intersection(CGRect(origin: .zero, size: size))
    }

    /// Clone & Heal: what `mask` covers (soft-edged) painted with what's `offset` from it (image pixels, Core
    /// Image's y up), as a patch over `decoded` as the `earlier` changes left it. `heal` keeps only its detail, in
    /// the color and light around where it goes (`iv_heal`); otherwise it's copied as it is. It's copied from a
    /// whole number of pixels away (`offset` rounded): from between the pixels, each one copied is a mix of four,
    /// which takes half the grain off what's copied for its grain.
    @concurrent
    static func clone(_ decoded: DecodedImage, after earlier: [Removal], keyPhoto: Double? = nil, mask: CIImage, offset: CGVector, heal: Bool) async throws -> Removal {
        let offset = CGVector(dx: offset.dx.rounded(), dy: offset.dy.rounded())
        let renderer = EditRenderer.shared
        let source = try await picture(decoded, after: earlier, keyPhoto: keyPhoto)
        let full = source.extent
        guard let marked = VisionServices.maskBounds(mask, imageSize: full.size) else { throw RemovalError.nothingMarked }
        // (Room around it, for the color it's healed into: past the soft brush's fade, which grows with the
        // stroke's width, and the bounds are measured roughly.)
        let margin = max(8, 0.004 * max(full.width, full.height), 0.35 * min(marked.width, marked.height)).rounded()
        let rect = marked.insetBy(dx: -margin, dy: -margin).intersection(full).integral
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { throw RemovalError.nothingMarked }
        let space = CGColorSpaceCreateCopyWithStandardRange(renderer.outputColorSpace(for: decoded))
        var here = [UInt8](repeating: 0, count: w * h * 4), there = here
        renderer.context.render(source, toBitmap: &here, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: space)
        // (Copying from past the edge takes the edge.)
        let moved = source.clampedToExtent().transformed(by: CGAffineTransform(translationX: -offset.dx, y: -offset.dy))
        renderer.context.render(moved, toBitmap: &there, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: space)
        let cover = renderer.context.renderGray(mask, bounds: rect)
        var painted = there
        if heal {
            // What the stroke is on, and what's another thing at its rim, Heal tells by eye: from the same
            // pixels in sRGB, when the picture's own space is another (an HDR photo's PQ holds a jacket and a
            // shirt a third as far apart as they look, and nothing in it was an edge).
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
            var seenHere: [UInt8] = [], seenThere: [UInt8] = []
            if !CFEqual(space, sRGB) {
                seenHere = [UInt8](repeating: 0, count: w * h * 4)
                seenThere = seenHere
                renderer.context.render(source, toBitmap: &seenHere, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: sRGB)
                renderer.context.render(moved, toBitmap: &seenThere, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: sRGB)
            }
            let done = seenHere.isEmpty ? iv_heal(&here, there, cover, Int32(w), Int32(h))
                                        : iv_heal_as_seen(&here, there, cover, Int32(w), Int32(h), seenHere, seenThere)
            if done != 0 { painted = here }
        }
        guard let made = patch(painted, cover: cover, width: w, height: h, space: space) else { throw RemovalError.failed }
        let path = try RemovalStore.save(made)
        return Removal(path: path, rect: CGRect(x: rect.minX / full.width, y: 1 - rect.maxY / full.height,
                                                width: rect.width / full.width, height: rect.height / full.height))
    }

    /// A point on the picture as `e` shows it (see `EditRenderer.sourcePoint`).
    static func sourcePoint(_ p: CGPoint, shownWith e: EditState, shown: CGSize, size: CGSize) -> CGPoint {
        EditRenderer.shared.sourcePoint(p, shownWith: e, shown: shown, size: size)
    }

    /// A mask drawn over the picture as `e` shows it, on the image's own pixels (see `EditRenderer.sourceMask`).
    static func sourceMask(_ mask: CIImage, shownWith e: EditState, size: CGSize) -> CIImage {
        EditRenderer.shared.sourceMask(mask, shownWith: e, size: size)
    }

    // MARK: Fills (all `width` × `height` RGBA, rows top-down; `hole` 1 = fill)

    /// LaMa, at its 800 × 800: the area scaled to fit, the rest of the square its mirror image.
    private static func erase(_ pixels: [UInt8], hole: [UInt8], width w: Int, height h: Int, space: CGColorSpace,
                              progress: (@Sendable (Double) -> Bool)? = nil) async throws -> [UInt8] {
        if let filled = try await eraseInPieces(pixels, hole: hole, width: w, height: h, space: space, progress: progress) { return filled }
        return try await eraseWhole(pixels, hole: hole, width: w, height: h, space: space)
    }

    private static func eraseWhole(_ pixels: [UInt8], hole: [UInt8], width w: Int, height h: Int, space: CGColorSpace) async throws -> [UInt8] {
        let n = RemovalModel.side
        let scale = CGFloat(n) / CGFloat(max(w, h))
        let sw = min(n, max(1, Int((CGFloat(w) * scale).rounded()))), sh = min(n, max(1, Int((CGFloat(h) * scale).rounded())))
        guard let picture = image(pixels, width: w, height: h, space: space) else { throw RemovalError.failed }
        var square = RGBABitmap(width: n, height: n)
        square.draw(picture, topLeftRect: CGRect(x: 0, y: 0, width: sw, height: sh), space: space, quality: .high)
        square.mirror(beyondWidth: sw, height: sh)
        let small = scaledMask(hole, width: w, height: h, to: sw, sh)
        var mask = [UInt8](repeating: 0, count: n * n)
        for y in 0..<sh { mask.replaceSubrange((y * n)..<(y * n + sw), with: small[(y * sw)..<((y + 1) * sw)]) }
        guard let input = square.makeImage(space: space) else { throw RemovalError.failed }
        let output = try await RemovalModel.inpaint(input, mask: mask, space: space)
        guard let painted = output.cropping(to: CGRect(x: 0, y: 0, width: sw, height: sh)) else { throw RemovalError.failed }
        var result = RGBABitmap(width: w, height: h)
        result.draw(painted, topLeftRect: CGRect(x: 0, y: 0, width: w, height: h), space: space, quality: .high)
        return result.pixels
    }

    /// The model's fill of a long thin mark (a railing, a wire), in overlapping pieces, each continuing the photo and
    /// the pieces before it: seen whole, a railing across a photo was made six times smaller for the model, and came
    /// back as a smooth smear in the gravel. A piece is several times as wide as the mark is thick, so there's
    /// plenty round it to go by. Nil when the mark isn't thin beside the area: then it's filled in one.
    private static func eraseInPieces(_ pixels: [UInt8], hole: [UInt8], width w: Int, height h: Int, space: CGColorSpace,
                                      progress: (@Sendable (Double) -> Bool)?) async throws -> [UInt8]? {
        let longest = max(w, h), least = RemovalModel.side * 5 / 4
        guard longest >= least * 2, let marked = maskImage(hole.map { $0 != 0 ? 255 : 0 }, width: w, height: h) else { return nil }
        let side = max(least, Int(3.5 * thickness(of: marked, shown: CGSize(width: w, height: h))))
        guard longest >= side * 2 else { return nil }
        let pw = min(side, w), ph = min(side, h), margin = side / 8
        func starts(_ length: Int, _ piece: Int) -> [Int] {
            guard length > piece else { return [0] }
            let count = Int((Double(length - piece) / Double(piece - 2 * margin)).rounded(.up)) + 1
            return (0..<count).map { Int((Double($0) * Double(length - piece) / Double(count - 1)).rounded()) }
        }
        var canvas = RGBABitmap(width: w, height: h, pixels: pixels), left = hole
        /// What's left to fill of a piece, short of its margin (where it doesn't see enough round it).
        func own(_ x0: Int, _ y0: Int) -> [Int] {
            let xs = (x0 == 0 ? 0 : x0 + margin)..<(x0 + pw == w ? w : x0 + pw - margin)
            let ys = (y0 == 0 ? 0 : y0 + margin)..<(y0 + ph == h ? h : y0 + ph - margin)
            return ys.flatMap { y in xs.lazy.map { y * w + $0 }.filter { left[$0] != 0 } }
        }
        var pieces = starts(h, ph).flatMap { y in starts(w, pw).map { (x: $0, y: y) } }.filter { !own($0.x, $0.y).isEmpty }
        let count = pieces.count
        while !pieces.isEmpty {
            // (The one with the least to fill next: the more of what's round it is known, the better.)
            let fills = pieces.map { own($0.x, $0.y) }
            let next = fills.indices.min { fills[$0].count < fills[$1].count }!
            let (x0, y0) = pieces.remove(at: next), mine = fills[next]
            guard !mine.isEmpty else { continue }
            if Task.isCancelled || progress?(Double(count - pieces.count - 1) / Double(count)) == true { throw RemovalError.cancelled }
            var mask = [UInt8](repeating: 0, count: pw * ph)
            for y in 0..<ph { mask.replaceSubrange((y * pw)..<((y + 1) * pw), with: left[((y0 + y) * w + x0)..<((y0 + y) * w + x0 + pw)]) }
            let made = try await eraseWhole(canvas.crop(x: x0, y: y0, width: pw, height: ph), hole: mask, width: pw, height: ph, space: space)
            for i in mine {
                let from = ((i / w - y0) * pw + i % w - x0) * 4
                for c in 0..<4 { canvas.pixels[i * 4 + c] = made[from + c] }
                left[i] = 0
            }
        }
        return canvas.pixels
    }

    /// Clears the connected groups of `mask` (`width` across) with fewer than `least` pixels.
    static func dropSpecks(_ mask: inout [Bool], width w: Int, smaller least: Int) {
        guard least > 1, w > 0 else { return }
        var seen = [Bool](repeating: false, count: mask.count), group: [Int] = []
        for start in mask.indices where mask[start] && !seen[start] {
            group.removeAll(keepingCapacity: true)
            group.append(start)
            seen[start] = true
            var next = 0
            while next < group.count {
                let i = group[next], x = i % w
                next += 1
                for j in [i - w, i + w, x > 0 ? i - 1 : -1, x + 1 < w ? i + 1 : -1] where j >= 0 && j < mask.count && mask[j] && !seen[j] {
                    seen[j] = true
                    group.append(j)
                }
            }
            if group.count < least { for i in group { mask[i] = false } }
        }
    }

    /// The photo's own texture (the C engine), at most `matchMaxSide` on a side.
    private static func match(_ pixels: [UInt8], hole: [UInt8], width w: Int, height h: Int, seed: UInt64, space: CGColorSpace,
                              progress: (@Sendable (Double) -> Bool)?) throws -> [UInt8] {
        let longest = max(w, h)
        guard longest > matchMaxSide else {
            var rgba = pixels
            try ContentAwareFill.fill(&rgba, known: hole.map { $0 == 0 ? 1 : 0 }, width: w, height: h, seed: seed, progress: progress)
            return rgba
        }
        let scale = CGFloat(matchMaxSide) / CGFloat(longest)
        let sw = max(1, Int((CGFloat(w) * scale).rounded())), sh = max(1, Int((CGFloat(h) * scale).rounded()))
        guard let picture = image(pixels, width: w, height: h, space: space) else { throw RemovalError.failed }
        var small = RGBABitmap(width: sw, height: sh)
        small.draw(picture, topLeftRect: CGRect(x: 0, y: 0, width: sw, height: sh), space: space, quality: .high)
        let known = scaledMask(hole, width: w, height: h, to: sw, sh).map { $0 == 0 ? UInt8(1) : 0 }
        try ContentAwareFill.fill(&small.pixels, known: known, width: sw, height: sh, seed: seed, progress: progress)
        guard let made = small.makeImage(space: space) else { throw RemovalError.failed }
        var result = RGBABitmap(width: w, height: h)
        result.draw(made, topLeftRect: CGRect(x: 0, y: 0, width: w, height: h), space: space, quality: .high)
        return result.pixels
    }

    /// Stable Diffusion painting `prompt` at its working size (short side 512), as Extend's Generate does: from
    /// the area emptied first (blurred, so only its colors carry over), and for a big area a second, finer pass
    /// that keeps the first one's layout.
    private static func generate(_ pixels: [UInt8], start: [UInt8], hole: [UInt8], width w: Int, height h: Int, prompt: String,
                                 seed: UInt64, space: CGColorSpace, strength: Float = GenerativeExtend.strength,
                                 startBlur: Int = GenerativeExtend.roughBlur,
                                 progress: (@Sendable (Double) -> Bool)?) async throws -> [UInt8] {
        let n = GenerativeExtend.window
        let text = GenerativeExtend.prompt(prompt)
        guard let photo = image(pixels, width: w, height: h, space: space),
              let rough = image(start, width: w, height: h, space: space) else { throw RemovalError.failed }
        let fine = min(w, h) > 900
        func pass(_ scale: CGFloat, base: CGImage, start: CGImage?, strength: Float, steps: Int, overlap: Int,
                  report: (@Sendable (Double) -> Bool)?) async throws -> CGImage {
            let cw = max(n, Int((CGFloat(w) * scale).rounded())), ch = max(n, Int((CGFloat(h) * scale).rounded()))
            let rect = CGRect(x: 0, y: 0, width: cw, height: ch)
            var canvas = RGBABitmap(width: cw, height: ch)
            canvas.draw(photo, topLeftRect: rect, space: space, quality: .high)
            var known = scaledMask(hole, width: w, height: h, to: cw, ch).map { $0 == 0 ? UInt8(1) : 0 }
            // Inside the mark, what to start from.
            var under = RGBABitmap(width: cw, height: ch)
            under.draw(base, topLeftRect: rect, space: space, quality: .high)
            for i in 0..<(cw * ch) where known[i] == 0 { for c in 0..<4 { canvas.pixels[i * 4 + c] = under.pixels[i * 4 + c] } }
            var startBitmap: RGBABitmap?
            if let start {
                var s = RGBABitmap(width: cw, height: ch)
                s.draw(start, topLeftRect: rect, space: space, quality: .high)
                s.blur(radius: startBlur)
                startBitmap = s
            }
            try await GenerativeExtend.paint(&canvas, known: &known, start: startBitmap, prompt: text, seed: seed, strength: strength,
                                             steps: steps, overlap: overlap, progress: report)
            guard let made = canvas.makeImage(space: space) else { throw RemovalError.failed }
            return made
        }
        var made = try await pass(CGFloat(n) / CGFloat(min(w, h)), base: rough, start: rough, strength: strength,
                                  steps: GenerativeExtend.steps, overlap: GenerativeExtend.overlap) { progress?((fine ? 0.6 : 1) * $0) ?? false }
        if fine {
            made = try await pass(min(1, 1024 / CGFloat(min(w, h))), base: made, start: nil, strength: GenerativeExtend.refineStrength,
                                  steps: GenerativeExtend.refineSteps, overlap: GenerativeExtend.refineOverlap) { progress?(0.6 + 0.4 * $0) ?? false }
        }
        var result = RGBABitmap(width: w, height: h)
        result.draw(made, topLeftRect: CGRect(x: 0, y: 0, width: w, height: h), space: space, quality: .high)
        return result.pixels
    }

    // MARK: Helpers

    /// A patch: its color (`pixels`, RGBA, rows top-down) and how much of it shows (`cover`, a byte a pixel), kept
    /// apart in the picture made (straight alpha). Multiplied together in 8 bits, as Core Image makes a faded
    /// picture, a color has only a level or two left where the patch has all but faded out; in an HDR photo's
    /// color space (PQ) the step from one to the next is from black to its very brightest, and a soft edge came
    /// back as a thin bright line around the patch.
    static func patch(_ pixels: [UInt8], cover: [UInt8], width w: Int, height h: Int, space: CGColorSpace) -> CGImage? {
        guard w > 0, h > 0, pixels.count == w * h * 4, cover.count == w * h else { return nil }
        var bytes = pixels
        bytes.withUnsafeMutableBufferPointer { px in
            cover.withUnsafeBufferPointer { shows in
                for i in 0..<(w * h) {
                    let a = Int(px[i * 4 + 3])
                    if a == 255 {
                        px[i * 4 + 3] = shows[i]
                    } else {
                        // (A see-through picture: its own alpha, which its color comes multiplied by, counts too.)
                        if a > 0 { for c in 0..<3 { px[i * 4 + c] = UInt8(min(255, (Int(px[i * 4 + c]) * 255 + a / 2) / a)) } }
                        px[i * 4 + 3] = UInt8((a * Int(shows[i]) + 127) / 255)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func image(_ pixels: [UInt8], width: Int, height: Int, space: CGColorSpace) -> CGImage? {
        var bitmap = RGBABitmap(width: width, height: height)
        bitmap.pixels = pixels
        return bitmap.makeImage(space: space)
    }

    /// `mask` (1 = marked) at another size; a pixel the mark touches at all counts as marked.
    private static func scaledMask(_ mask: [UInt8], width w: Int, height h: Int, to sw: Int, _ sh: Int) -> [UInt8] {
        if sw == w, sh == h { return mask }
        var bytes = mask.map { $0 != 0 ? UInt8(255) : 0 }
        let gray = CGColorSpaceCreateDeviceGray()
        let source = bytes.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: gray,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
        }
        var out = [UInt8](repeating: 0, count: sw * sh)
        guard let source else { return out }
        out.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw, space: gray,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        }
        return out.map { $0 > 24 ? 1 : 0 }
    }
}

nonisolated extension RGBABitmap {
    /// Fills everything right of `width` and below `height` with the picture there, mirrored (so a model sees
    /// surroundings that continue rather than an edge).
    mutating func mirror(beyondWidth cw: Int, height ch: Int) {
        guard cw < width || ch < height, cw > 0, ch > 0 else { return }
        func reflect(_ i: Int, _ n: Int) -> Int {
            let period = 2 * n, m = i % period
            return m < n ? m : period - 1 - m
        }
        let w = width
        pixels.withUnsafeMutableBufferPointer { px in
            for y in 0..<height {
                let sy = reflect(y, ch)
                for x in 0..<w where x >= cw || y >= ch {
                    let s = (sy * w + reflect(x, cw)) * 4, d = (y * w + x) * 4
                    px[d] = px[s]; px[d + 1] = px[s + 1]; px[d + 2] = px[s + 2]; px[d + 3] = px[s + 3]
                }
            }
        }
    }
}
