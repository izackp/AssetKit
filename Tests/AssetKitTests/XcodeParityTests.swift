import Foundation
import PNG
import Testing
@testable import AssetKit

/// Behaviours measured against Xcode 26.6's actool on the PhotoDay Capture QR
/// catalog (assetutil --info of both cars).
@Suite("Xcode 26.6 parity")
struct XcodeParityTests {
    /// A minimal ICC profile: header, tag table, and XYZ tags for the colorants.
    private func profile(r: [Double], g: [Double], b: [Double]) -> [UInt8] {
        func be32(_ v: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).bigEndian) { Array($0) } }
        func xyz(_ v: [Double]) -> [UInt8] {
            Array("XYZ ".utf8) + be32(0) + v.flatMap { be32(Int(($0 * 65536).rounded())) }
        }
        let tags = [("rXYZ", xyz(r)), ("gXYZ", xyz(g)), ("bXYZ", xyz(b))]
        var table = be32(tags.count)
        var body: [UInt8] = []
        let base = 128 + 4 + tags.count * 12
        for (sig, data) in tags {
            table += Array(sig.utf8) + be32(base + body.count) + be32(data.count)
            body += data
        }
        return [UInt8](repeating: 0, count: 128) + table + body
    }

    @Test("A profile with Display P3's colorants is P3 whatever its name")
    func displayP3ByColorants() {
        let p3 = profile(r: [0.5151, 0.2412, -0.0011], g: [0.2920, 0.6922, 0.0419], b: [0.1571, 0.0665, 0.7841])
        #expect(PNGSource.hasDisplayP3Colorants(p3))
        let srgb = profile(r: [0.4360, 0.2225, 0.0139], g: [0.3851, 0.7169, 0.0971], b: [0.1431, 0.0606, 0.7141])
        #expect(!PNGSource.hasDisplayP3Colorants(srgb))
        #expect(!PNGSource.hasDisplayP3Colorants([]))
        #expect(!PNGSource.hasDisplayP3Colorants([UInt8](repeating: 0, count: 140)))
    }

    @Test("A PNG imageset entry without a scale is keyed 1x, an app icon is not")
    func unscaledPNGIsOneX() throws {
        let rgba = [PNG.RGBA<UInt8>](repeating: PNG.RGBA<UInt8>(10, 200, 30, 255), count: 4)
        let image = PNG.Image(packing: rgba, size: (x: 2, y: 2), layout: .init(format: .rgba8(palette: [], fill: nil)))
        var stream = MemoryBytestreamDestination()
        try image.compress(stream: &stream)
        let bytes = Data(stream.bytes)
        func context(_ kind: BitmapBody.Kind) -> PNGSource.Context {
            PNGSource.Context(assetName: "a", idiom: .universal, scale: nil, appearance: nil, gamut: .sRGB,
                              filename: "a.png", kind: kind)
        }
        #expect(try PNGSource.renditions(bytes: bytes, context: context(.image)).first?.scale == .x1)
        #expect(try PNGSource.renditions(bytes: bytes, context: context(.appIcon)).first?.scale == nil)
    }

    @Test("A colorless SVG raster is stored as gray plus alpha")
    func colorlessSVGRasterIsGray() throws {
        struct GraySVG: SVGRasterizer {
            func rasterize(svgData: Data, pixelWidth: UInt32, pixelHeight: UInt32) throws -> Data {
                let count = Int(pixelWidth) * Int(pixelHeight)
                let rgba = [PNG.RGBA<UInt8>](repeating: PNG.RGBA<UInt8>(80, 80, 80, 200), count: count)
                let image = PNG.Image(packing: rgba, size: (x: Int(pixelWidth), y: Int(pixelHeight)),
                                      layout: .init(format: .rgba8(palette: [], fill: nil)))
                var stream = MemoryBytestreamDestination()
                try image.compress(stream: &stream)
                return Data(stream.bytes)
            }
        }
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"/>"#.utf8)
        let out = try SVGSource.renditions(
            bytes: svg,
            context: .init(assetName: "g", idiom: .universal, appearance: nil, filename: "g.svg"),
            rasteriser: GraySVG())
        let bitmaps = out.compactMap { rendition -> BitmapBody? in
            if case .bitmap(let body) = rendition.body { return body } else { return nil }
        }
        #expect(bitmaps.count == 3)
        #expect(bitmaps.allSatisfy { $0.pixelFormat == .gray8 && $0.colorSpaceID == 2 })
    }
}
