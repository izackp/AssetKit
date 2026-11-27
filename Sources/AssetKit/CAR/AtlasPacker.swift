import Foundation

/// Packs small images into atlases the way actool does.
///
/// Reverse-engineered from CoreThemeDefinition (Xcode 26.6):
/// `-[CoreThemeDocument _groupPackableRenditions]`, `_updateRenditionPackings:error:`
/// and `TDPacker`. Checked against Capture QR's Mac-built car: all 199 placements,
/// dimension1 numbers and the sizes of all 29 atlases match.
///
/// 1. An image is packable when its area is at most 18050 px per scale step
///    (scale 1 to 3). Here that means 8-bit ARGB and GA8 bitmaps outside the P3
///    gamut, and symbol cache entries.
/// 2. Packable images are grouped by a 16-part key: scale, opaque, monochrome,
///    subtype, idiom, size classes, pack id, memory class, graphics class, gamut,
///    compression, deployment target, appearance, localization, archive flag.
///    Glyph weight and size, dimension2, identifier, element and part are not in
///    it.
/// 3. Each group is ordered by area, largest first, ties in rendition-key order.
///    A group of one image is not packed.
/// 4. A group is split into runs of about 18050 px per scale step (`split`), and
///    each run is packed into one atlas by a growing binary-tree packer (`Packer`).
/// 5. Atlases are numbered (dimension1) per key without the opaque, monochrome and
///    compression parts, in string order of their full keys.
enum AtlasPacker {
    /// The area budget per scale step (`TDPacker`).
    static let areaPerScale = 18050

    /// The renditions with each packed image replaced by a link to its atlas, and
    /// each atlas inserted before the first image it holds.
    static func pack(_ renditions: [Rendition]) -> [Rendition] {
        var groups: [String: (scale: Int, members: [Member])] = [:]
        for (index, rendition) in renditions.enumerated() {
            guard let member = Member(index: index, rendition: rendition) else { continue }
            groups[member.groupKey, default: (member.scale, [])].members.append(member)
        }

        var runs: [(key: String, members: [Member])] = []
        for (groupKey, group) in groups {
            guard group.members.count > 1 else { continue }
            let ordered = group.members.sorted { a, b in
                a.area != b.area ? a.area > b.area : a.sortKey.lexicographicallyPrecedes(b.sortKey)
            }
            for (number, run) in split(ordered, scale: group.scale).enumerated() {
                runs.append(("\(groupKey).\(number)", run))
            }
        }
        // `compare:` on ASCII digits and dots: code-unit order.
        runs.sort { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }

        var output = renditions
        var atlasBefore: [Int: [Rendition]] = [:]
        var counters: [String: UInt16] = [:]
        for run in runs {
            let parts = run.key.split(separator: ".")
            let counterKey = ([parts[0]] + parts[3...10] + parts[12...15]).joined(separator: ".")
            let dimension1 = counters[counterKey, default: 0]
            counters[counterKey] = dimension1 + 1

            let packer = Packer(sizes: run.members.map { (Int($0.width) + 2, Int($0.height) + 2) })
            let first = run.members[0]
            let width = (packer.width + 2) & ~1
            let height = (packer.height + 2) & ~1
            // The link's y counts from the atlas's bottom edge: the image's top row
            // sits at row height - y - h. Each image's edge pixels are repeated
            // one pixel out into its padding, so filtering at the edge never
            // reaches a neighbour (Capture QR, Xcode 26.6).
            let bpp = first.bytesPerPixel
            var pixels = [UInt8](repeating: 0, count: width * height * bpp)
            for (member, place) in zip(run.members, packer.places) {
                let w = Int(member.width), h = Int(member.height)
                let left = place.x + 2
                let top = height - (place.y + 2) - h
                for row in -1...h {
                    let srcRow = min(max(row, 0), h - 1)
                    for col in -1...w {
                        let src = (srcRow * w + min(max(col, 0), w - 1)) * bpp
                        let dst = ((top + row) * width + left + col) * bpp
                        for byte in 0..<bpp { pixels[dst + byte] = member.pixels[src + byte] }
                    }
                }
            }
            let source = renditions[first.index]
            let renditionName = "ZZZZPackedAsset-\(first.scale).\(first.opaque ? 1 : 0)"
                + ".\(first.gray ? 1 : 0)-gamut\(first.gamut)"
            let atlas = Rendition(
                name: renditionName,
                idiom: source.idiom,
                scale: source.scale,
                appearance: source.appearance,
                gamut: source.gamut,
                subtype: source.subtype,
                deploymentTarget: source.deploymentTarget,
                body: .packedAtlas(PackedAtlasBody(
                    width: UInt32(width),
                    height: UInt32(height),
                    format: first.gray ? .gray8 : .bgra8,
                    compression: first.icon ? .lzfse : .deepmap2,
                    pixels: pixels,
                    dimension1: dimension1,
                    renditionName: renditionName
                ))
            )
            // The link names the atlas by its nonzero key tokens, ascending.
            let atlasTokens = RenditionKey(rendition: atlas).tokens(format: canonicalKeyOrder)
            let atlasKey = zip(canonicalKeyOrder, atlasTokens)
                .filter { $0.1 != 0 }
                .map { (attribute: UInt16($0.0.rawValue), value: $0.1) }
                .sorted { $0.attribute < $1.attribute }
            for (member, place) in zip(run.members, packer.places) {
                output[member.index].body = .packedLink(PackedLinkBody(
                    member: renditions[member.index].body,
                    x: UInt32(place.x + 2),
                    y: UInt32(place.y + 2),
                    atlasKey: atlasKey
                ))
            }
            atlasBefore[run.members.map(\.index).min()!, default: []].append(atlas)
        }

        var result: [Rendition] = []
        result.reserveCapacity(output.count + runs.count)
        for (index, rendition) in output.enumerated() {
            result.append(contentsOf: atlasBefore[index] ?? [])
            result.append(rendition)
        }
        return result
    }

    /// actool's split of one ordered group into atlas runs. Images are taken until
    /// their area reaches the budget; when the packing of those leaves free nodes,
    /// the run takes as many more images as there are free nodes, if the enclosing
    /// area stays the same. The image that crossed the budget closes the run.
    static func split<T: PackableImage>(_ items: [T], scale: Int) -> [[T]] {
        let n = items.count
        let budget = areaPerScale * scale
        var runs: [[T]] = []
        var i = 0
        while i < n {
            var sum = 0
            var k = 0
            var end: Int
            var crossing = i
            while true {
                crossing = i + k
                sum += items[crossing].area
                if sum >= budget { end = -1; break }
                k += 1
                if i + k == n { end = n; break }
            }
            if end < 0 {
                let sizes = { (range: Range<Int>) in items[range].map { ($0.packWidth, $0.packHeight) } }
                let first = Packer(sizes: sizes(i..<i + k))
                let extended = crossing + first.emptyNodes
                if extended < n {
                    let second = Packer(sizes: sizes(i..<i + k + first.emptyNodes))
                    end = second.width * second.height == first.width * first.height ? extended : crossing
                } else {
                    end = crossing
                }
            }
            if end > i && end <= n {
                let length = end == n ? n - i : end - i + 1
                runs.append(Array(items[i..<i + length]))
            }
            i = end + 1
        }
        return runs
    }

    /// `TDPacker`'s growing binary-tree packer. Each image takes its size plus 2 px;
    /// the root starts at the first image's size and grows right or down as needed.
    struct Packer {
        private final class Node {
            let x: Int, y: Int
            var w: Int, h: Int
            var used = false
            var fit = false
            var right: Node?
            var down: Node?
            init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) { (self.x, self.y, self.w, self.h) = (x, y, w, h) }
        }

        private var root: Node?
        /// Top-left corner of each image's node, in input order.
        private(set) var places: [(x: Int, y: Int)] = []

        var width: Int { root?.w ?? 0 }
        var height: Int { root?.h ?? 0 }

        init(sizes: [(Int, Int)]) {
            guard let firstSize = sizes.first else { return }
            root = Node(0, 0, firstSize.0, firstSize.1)
            for (w, h) in sizes {
                let node = find(root, w, h).map { split($0, w, h) } ?? grow(w, h)
                guard let node else { places.append((0, 0)); continue }
                node.fit = true
                node.w = w
                node.h = h
                places.append((node.x, node.y))
            }
        }

        /// Nodes under the root's children that hold no image.
        var emptyNodes: Int {
            guard let root else { return 0 }
            var count = 0
            func visit(_ node: Node?) {
                if let node, node.fit {
                    if node.down != nil { visit(node.down) }
                    if node.right != nil { visit(node.right) }
                } else {
                    count += 1
                }
            }
            visit(root.down)
            visit(root.right)
            return count
        }

        private func find(_ node: Node?, _ w: Int, _ h: Int) -> Node? {
            guard let node else { return nil }
            if node.used { return find(node.right, w, h) ?? find(node.down, w, h) }
            return w <= node.w && h <= node.h ? node : nil
        }

        private func split(_ node: Node, _ w: Int, _ h: Int) -> Node {
            node.used = true
            node.down = Node(node.x, node.y + h, node.w, node.h - h)
            node.right = Node(node.x + w, node.y, node.w - w, h)
            return node
        }

        private mutating func grow(_ w: Int, _ h: Int) -> Node? {
            guard let root else { return nil }
            let canGrowDown = w <= root.w
            let canGrowRight = h <= root.h
            let shouldGrowRight = canGrowRight && root.h >= root.w + w
            let shouldGrowDown = canGrowDown && root.w >= root.h + h
            if shouldGrowRight { return growRight(w, h) }
            if shouldGrowDown { return growDown(w, h) }
            if canGrowRight { return growRight(w, h) }
            if canGrowDown { return growDown(w, h) }
            return nil
        }

        private mutating func growRight(_ w: Int, _ h: Int) -> Node? {
            let old = root!
            let grown = Node(0, 0, old.w + w, old.h)
            grown.used = true
            grown.down = old
            grown.right = Node(old.w, 0, w, old.h)
            root = grown
            return find(grown, w, h).map { split($0, w, h) }
        }

        private mutating func growDown(_ w: Int, _ h: Int) -> Node? {
            let old = root!
            let grown = Node(0, 0, old.w, old.h + h)
            grown.used = true
            grown.right = old
            grown.down = Node(0, old.h, old.w, h)
            root = grown
            return find(grown, w, h).map { split($0, w, h) }
        }
    }

    /// One packable image.
    struct Member: PackableImage {
        let index: Int
        let width: UInt32
        let height: UInt32
        let scale: Int
        let gray: Bool
        let opaque: Bool
        let icon: Bool
        let gamut: UInt16
        let bytesPerPixel: Int
        let pixels: [UInt8]
        let groupKey: String
        /// Rendition-key tokens in canonical attribute order (CUICompareRenditionKey).
        let sortKey: [UInt16]

        var area: Int { Int(width) * Int(height) }
        var packWidth: Int { Int(width) + 2 }
        var packHeight: Int { Int(height) + 2 }

        init?(index: Int, rendition: Rendition) {
            guard let scale = rendition.scale?.factor, (1...3).contains(scale) else { return nil }
            let width: UInt32, height: UInt32, gray: Bool, icon: Bool, pixels: [UInt8]
            switch rendition.body {
            case .bitmap(let body):
                switch body.pixelFormat {
                case .bgra8: gray = false
                case .gray8: gray = true
                case .gray16, .argb16: return nil
                }
                (width, height, icon, pixels) = (body.width, body.height, body.kind == .appIcon, body.pixelsBGRA)
            case .symbolCached(let body):
                (width, height, gray, icon, pixels) = (body.width, body.height, true, false, body.pixelsGA)
            default:
                return nil
            }
            guard rendition.gamut != .displayP3, width > 0, height > 0,
                  Int(width) * Int(height) <= AtlasPacker.areaPerScale * scale else { return nil }
            self.index = index
            self.width = width
            self.height = height
            self.scale = scale
            self.gray = gray
            self.icon = icon
            self.gamut = 0
            self.bytesPerPixel = gray ? 2 : 4
            self.pixels = pixels
            self.opaque = gray
                ? stride(from: 1, to: pixels.count, by: 2).allSatisfy { pixels[$0] == 0xFF }
                : stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 0xFF }
            // scale, opaque, monochrome, subtype, idiom, size class h, size class v,
            // explicit pack id, memory class, graphics class, gamut, compression,
            // deployment target, appearance, localization, archive-only. Images and
            // icons compress differently; the icon value is a guess that cannot
            // matter while the two never share the rest of a key.
            let parts: [Int] = [
                scale, opaque ? 1 : 0, gray ? 1 : 0, Int(rendition.subtype ?? 0),
                Int(rendition.idiom.rawValueByte), 0, 0, 0, 0, 0, Int(gamut), icon ? 4 : 0,
                Int(rendition.deploymentTarget ?? 0), Int(rendition.appearance?.keyToken ?? 0), 0, 0,
            ]
            self.groupKey = parts.map(String.init).joined(separator: ".")
            self.sortKey = RenditionKey(rendition: rendition).tokens(format: canonicalKeyOrder)
        }
    }
}

/// What `AtlasPacker.split` needs of an image.
protocol PackableImage {
    var area: Int { get }
    var packWidth: Int { get }
    var packHeight: Int { get }
}
