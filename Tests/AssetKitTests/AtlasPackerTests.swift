import Foundation
import Testing
@testable import AssetKit

@Suite("Atlas packing and actool's name identifiers")
struct AtlasPackerTests {
    private func image(_ name: String, _ w: UInt32, _ h: UInt32, scale: Scale = .x1, alpha: UInt8 = 0x80) -> Rendition {
        var px = [UInt8](repeating: 0x40, count: Int(w * h) * 4)
        for i in stride(from: 3, to: px.count, by: 4) { px[i] = alpha }
        return Rendition(
            name: name, idiom: .universal, scale: scale,
            body: .bitmap(BitmapBody(width: w, height: h, pixelsBGRA: px, colorSpaceID: 1, kind: .image,
                                     renditionName: "\(name).png")))
    }

    /// Xcode 26.6's identifier for Capture QR's "Account-Icn-Act" (the old CRC32
    /// numbering gave 64098).
    @Test("Identifiers follow IBHashImageName")
    func identifier() {
        #expect(FacetKeys.firstChoice(FacetKeys.hashImageName("Account-Icn-Act")) == 29679)
    }

    @Test("A colliding name moves to the probe sequence; the earlier name keeps its value")
    func collision() {
        let names = (0..<4000).map { "name\($0)" }
        let ids = FacetKeys.identifiers(for: names)
        #expect(Set(ids.values).count == names.count)
        let sorted = names.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
        #expect(ids[sorted[0]] == FacetKeys.firstChoice(FacetKeys.hashImageName(sorted[0])))
    }

    @Test("A group of one image stays loose")
    func singleton() {
        let out = AtlasPacker.pack([image("a", 10, 10)])
        guard case .bitmap = out[0].body else { Issue.record("packed a lone image"); return }
        #expect(out.count == 1)
    }

    /// Two images: the larger first at (2, 2), the smaller grown to its right, each
    /// node 2 px larger than its image; the atlas is the root plus one, made even.
    @Test("Two images share one atlas, inserted before the first of them")
    func pair() throws {
        let out = AtlasPacker.pack([image("small", 10, 8), image("big", 20, 12)])
        #expect(out.count == 3)
        guard case .packedAtlas(let atlas) = out[0].body else { Issue.record("no atlas first"); return }
        // Root 34x14 (22x14 grown right by 12): 35x15, made even.
        #expect((atlas.width, atlas.height) == (36, 16))
        #expect(atlas.renditionName == "ZZZZPackedAsset-1.0.0-gamut0")
        guard case .packedLink(let small) = out[1].body, case .packedLink(let big) = out[2].body else {
            Issue.record("images not linked"); return
        }
        #expect((big.x, big.y) == (2, 2))
        #expect((small.x, small.y) == (24, 2))
        // Universal idiom is token 0, so the key names element, part and scale only.
        #expect(small.atlasKey.map(\.attribute) == [1, 2, 12])
        // y counts from the bottom: the small image's top row is atlas row
        // 16 - 2 - 8 = 6. Its edge repeats one pixel out, no further.
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            let offset = (y * Int(atlas.width) + x) * 4
            return Array(atlas.pixels[offset..<offset + 4])
        }
        #expect(pixel(24, 6) == [0x40, 0x40, 0x40, 0x80])
        #expect(pixel(23, 5) == [0x40, 0x40, 0x40, 0x80])
        #expect(pixel(34, 14) == [0x40, 0x40, 0x40, 0x80])
        #expect(pixel(23, 4) == [0, 0, 0, 0])
        #expect(pixel(35, 6) == [0, 0, 0, 0])
    }

    @Test("Opaque and translucent images pack apart; dimension1 numbers them")
    func numbering() throws {
        let renditions = [image("a", 10, 10), image("b", 10, 10), image("c", 10, 10, alpha: 0xFF), image("d", 10, 10, alpha: 0xFF)]
        let atlases = AtlasPacker.pack(renditions).compactMap { r -> PackedAtlasBody? in
            if case .packedAtlas(let body) = r.body { return body } else { return nil }
        }
        #expect(atlases.map(\.renditionName).sorted() == ["ZZZZPackedAsset-1.0.0-gamut0", "ZZZZPackedAsset-1.1.0-gamut0"])
        #expect(Set(atlases.map(\.dimension1)) == [0, 1])
    }

    @Test("Images past 18050 px per scale step stay loose")
    func tooLarge() {
        let out = AtlasPacker.pack([image("a", 200, 100), image("b", 200, 100)])
        #expect(out.count == 2)
        #expect(out.allSatisfy { if case .bitmap = $0.body { true } else { false } })
    }

    /// actool's LZFSE chunk count: one per 8 KiB of pixels, at most three, plus the
    /// leftover rows; under 16 KiB the stream is not chunked (Xcode 26.6 probes).
    @Test("LZFSE MLEC chunking", arguments: [
        (58, [UInt32]()), (60, []), (64, [32, 32]), (80, [26, 26, 26, 2]),
    ])
    func chunks(size: Int, rows: [UInt32]) {
        let n = UInt32(size)
        let data = [UInt8](MLECBody.encode(width: n, height: n, opaque: false,
                                           pixels: [UInt8](repeating: 1, count: size * size * 4)))
        func u32(_ o: Int) -> UInt32 { UInt32(data[o]) | UInt32(data[o + 1]) << 8 | UInt32(data[o + 2]) << 16 | UInt32(data[o + 3]) << 24 }
        if rows.isEmpty {
            #expect(u32(4) == 0)
            #expect(Int(u32(12)) == data.count - 16)
            return
        }
        #expect(u32(4) == 1)
        #expect(Int(u32(12)) == rows.count)
        var offset = 16
        var found: [UInt32] = []
        while offset < data.count {
            found.append(u32(offset + 12))
            offset += 20 + Int(u32(offset + 16))
        }
        #expect(found == rows)
    }
}
