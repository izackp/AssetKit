import Foundation
import Testing
@testable import AssetKit

/// The TVL 1007 stride must equal the byte width of the pixel rows in the
/// MLEC chunks. Apple `assetutil --validate-file` decodes each chunk with
/// that stride: a 16-byte-aligned stride over unpadded rows made it report
/// `early EOF ... at row N` and `Image data corrupted` for the packed symbol
/// atlases of an AssetKit-built IceCubes car (118x25 GA8: rows of 236 bytes,
/// stride written as 240). The same car with the stride written as 236
/// passed. Apple's car stores the exact stride.
@Suite("TVL bytes per row")
struct BytesPerRowTests {
    /// The 1007 entry's stride value inside a CSI blob, found by its type and length fields.
    private func stride(in csi: Data) -> UInt32? {
        let needle: [UInt8] = [0xEF, 0x03, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00]
        let bytes = [UInt8](csi)
        guard bytes.count > needle.count + 4 else { return nil }
        for i in 0...(bytes.count - needle.count - 4) where Array(bytes[i..<i + needle.count]) == needle {
            let o = i + needle.count
            return UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
        }
        return nil
    }

    /// An atlas is deepmap2-compressed like a loose image and records the same
    /// 32-byte-aligned drawing-buffer stride (Capture QR, Xcode 26.6: 29 of 29).
    @Test("Atlas strides are 32-byte aligned, 4 bytes per pixel unless opaque gray")
    func packedAtlasStride() throws {
        func csi(_ format: PackedAtlasBody.Format, alpha: UInt8) -> Data {
            let bpp = format == .gray8 ? 2 : 4
            var px = [UInt8](repeating: 0, count: 118 * 25 * bpp)
            for i in Swift.stride(from: bpp - 1, to: px.count, by: bpp) { px[i] = alpha }
            return CSIWriter.packedAtlas(body: PackedAtlasBody(
                width: 118, height: 25, format: format, compression: .deepmap2, pixels: px,
                dimension1: 0, renditionName: "ZZZZPackedAsset-1.0.1-gamut0"), scaleFactor: 100)
        }
        #expect(stride(in: csi(.gray8, alpha: 0)) == 480)
        #expect(stride(in: csi(.gray8, alpha: 255)) == 256)
        #expect(stride(in: csi(.bgra8, alpha: 0)) == 480)
    }

    @Test("LZFSE (app icon) BGRA bitmap of width 3 carries stride 12, not 16")
    func bitmapStride() throws {
        let body = BitmapBody(
            width: 3, height: 2, pixelsBGRA: [UInt8](repeating: 0, count: 3 * 2 * 4), colorSpaceID: 1,
            kind: .appIcon, renditionName: "x.png")
        #expect(stride(in: CSIWriter.bitmap(name: "x", body: body, scaleFactor: 100)) == 12)
    }

    /// A deepmap2 image records actool's 32-byte-aligned drawing-buffer stride
    /// (Capture QR oracle: 193 px ARGB 800, 573 px GA8 2304, 10 px opaque GA8 32).
    @Test("Deepmap2 image strides are 32-byte aligned")
    func deepmap2Stride() throws {
        func csi(_ w: UInt32, _ format: BitmapBody.PixelFormat, alpha: UInt8) -> Data {
            let bpp = Int(format.bytesPerPixel)
            var px = [UInt8](repeating: 0, count: Int(w) * bpp)
            if format == .gray8 { for i in Swift.stride(from: 1, to: px.count, by: 2) { px[i] = alpha } }
            if format == .bgra8 { for i in Swift.stride(from: 3, to: px.count, by: 4) { px[i] = alpha } }
            var body = BitmapBody(width: w, height: 1, pixelsBGRA: px, colorSpaceID: 1, kind: .image, renditionName: "x.png")
            body.pixelFormat = format
            return CSIWriter.bitmap(name: "x", body: body, scaleFactor: 100)
        }
        #expect(stride(in: csi(193, .bgra8, alpha: 128)) == 800)
        #expect(stride(in: csi(573, .gray8, alpha: 128)) == 2304)
        #expect(stride(in: csi(10, .gray8, alpha: 255)) == 32)
    }
}
