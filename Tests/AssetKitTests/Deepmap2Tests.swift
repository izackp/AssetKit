import Foundation
import Testing
import CLZFSE
@testable import AssetKit

/// Deepmap2 (MLEC compression 11) encoder, checked by decoding its output with an
/// independent reading of the format (github.com/devcxm/carfile-go's decoder): the
/// default method may lose the chroma low bit (each channel within 1), the lossless
/// method nothing. Byte parity with actool was measured separately against the
/// Capture QR oracle car (42 of 44 default segments identical, LZFSE included).
@Suite("Deepmap2 encoder")
struct Deepmap2Tests {
    // MARK: decoder

    struct Decoded {
        var method: UInt8
        var width: Int
        var pixels: [UInt8]
    }

    static func lzfseDecode(_ src: [UInt8], capacity: Int) -> [UInt8] {
        var input = src
        if !(src.count >= 3 && src[0] == 0x62 && src[1] == 0x76 && src[2] == 0x78) {
            // Bare LZVN: frame it as a bvxn block for the reference decoder.
            var framed: [UInt8] = Array("bvxn".utf8)
            for v in [UInt32(capacity), UInt32(src.count)] {
                framed += [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)]
            }
            input = framed + src + Array("bvx$".utf8)
        }
        var out = [UInt8](repeating: 0, count: capacity + 64)
        let n = out.withUnsafeMutableBufferPointer { o in
            input.withUnsafeBufferPointer { i in
                lzfse_decode_buffer(o.baseAddress!, o.count, i.baseAddress!, i.count, nil)
            }
        }
        return Array(out.prefix(n))
    }

    static func u32(_ b: [UInt8], _ at: Int) -> Int {
        Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24
    }

    static func decode(_ container: [UInt8], height: Int, format: Deepmap2.Format) -> Decoded {
        #expect(u32(container, 0) == 1)
        #expect(u32(container, 4) == Int(format.code))
        let length = u32(container, 8)
        #expect(16 + length == container.count)
        #expect(Array(container[16..<20]) == Array("dmp2".utf8))
        let method = container[20]
        #expect(container[21] == 1 && container[22] == 10 && container[23] == format.code)
        let width = Int(container[24]) | Int(container[25]) << 8
        var segments: [[UInt8]] = []
        var at = 28
        while at < container.count {
            let n = u32(container, at)
            segments.append(Array(container[(at + 4)..<(at + 4 + n)]))
            at += 4 + n
        }
        // Single-segment containers only: a bare LZVN block needs its exact decoded size.
        #expect(segments.count == 1)
        let capacity = method == 3
            ? width * height * format.bytesPerPixel
            : ((width + 1 + 2 * format.residuals * width) * height + 15) & ~15
        var pixels: [UInt8] = []
        for segment in segments {
            let raw = lzfseDecode(segment, capacity: capacity)
            if method == 3 {
                pixels += raw
            } else {
                pixels += decodeDefault(raw, width: width, format: format)
            }
        }
        return Decoded(method: method, width: width, pixels: pixels)
    }

    static func decodeDefault(_ raw: [UInt8], width w: Int, format: Deepmap2.Format) -> [UInt8] {
        let res = format.residuals
        let rowBytes = w + 1 + 2 * res * w
        let h = raw.count / rowBytes
        let n = w * h
        let alpha = Array(raw[0..<n]), predictors = Array(raw[n..<(n + h)])
        let high = Array(raw[(n + h)..<(n + h + res * n)])
        let low = Array(raw[(n + h + res * n)..<(n + h + 2 * res * n)])
        var previous = [Int32](repeating: 0, count: w * 3)
        var out: [UInt8] = []
        for y in 0..<h {
            var row = [Int32](repeating: 0, count: w * 3)
            for x in 0..<w {
                for c in 0..<res {
                    let i = (y * w + x) * res + c
                    let e = Int32(high[i]) << 8 | Int32(low[i])
                    row[x * 3 + c] = e & 1 != 0 ? -(e >> 1) : e >> 1
                }
            }
            switch predictors[y] {
            case 0: break
            case 3: for i in row.indices { row[i] += previous[i] }
            case 2: for i in 3..<max(3, row.count) { row[i] += row[i - 3] }
            case 1:
                for c in 0..<3 { row[c] += previous[c] }
                if w > 1 {
                    for x in 1..<w {
                        let i = x * 3
                        let up = (previous[i] - previous[i - 3]).magnitude > (row[i - 3] - previous[i - 3]).magnitude
                        for c in 0..<3 { row[i + c] += up ? previous[i + c] : row[i - 3 + c] }
                    }
                }
            case 4:
                for c in 0..<3 { row[c] += previous[c] }
                for i in 3..<max(3, row.count) {
                    var s = row[i - 3] + previous[i] + 1
                    if s < 0 { s += 1 }
                    row[i] += s >> 1
                }
            default: Issue.record("predictor \(predictors[y])")
            }
            for x in 0..<w {
                let a = alpha[y * w + x]
                if format == .gray8 {
                    out += [UInt8(truncatingIfNeeded: row[x * 3]), a]
                    continue
                }
                let yv = row[x * 3], c1 = row[x * 3 + 1], c2 = row[x * 3 + 2]
                let t = yv - c2
                let x1 = t + 2 * c2, x2 = t - c1, x0 = x2 + 2 * c1
                if format == .bgra8 {
                    out += [UInt8(truncatingIfNeeded: x0), UInt8(truncatingIfNeeded: x1), UInt8(truncatingIfNeeded: x2), a]
                } else {
                    // Wide: 1/512 steps; kept as integers here (little-endian Int16) for comparison.
                    for v in [x0, x1, x2, Int32(a)] {
                        out += [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)]
                    }
                }
            }
            previous = row
        }
        return out
    }

    // MARK: fixtures

    /// A premultiplied BGRA gradient with soft-edged alpha and saturated corners.
    static func photo(width: Int, height: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let a = UInt32(min(255, (x * 7 + y * 3) % 300))
                let r = UInt32((x * 255) / max(1, width - 1)), g = UInt32((y * 255) / max(1, height - 1))
                let b = UInt32(((x ^ y) * 37) & 0xFF)
                let i = (y * width + x) * 4
                p[i] = UInt8((b * a + 127) / 255)
                p[i + 1] = UInt8((g * a + 127) / 255)
                p[i + 2] = UInt8((r * a + 127) / 255)
                p[i + 3] = UInt8(a)
            }
        }
        return p
    }

    static func maxDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }

    // MARK: tests

    @Test("Default method: BGRA within 1 per channel, alpha exact")
    func defaultBGRA() {
        let (w, h) = (97, 61)
        let pixels = Self.photo(width: w, height: h)
        let segments = Deepmap2.encodeDefault(pixels: pixels, width: w, height: h, format: .bgra8)
        let raw = Self.lzfseDecode(segments[0].payload, capacity: w * h * 8)
        let decoded = Self.decodeDefault(raw, width: w, format: .bgra8)
        #expect(decoded.count == pixels.count)
        #expect(Self.maxDifference(decoded, pixels) <= 1)
        #expect(stride(from: 3, to: pixels.count, by: 4).allSatisfy { decoded[$0] == pixels[$0] })
    }

    @Test("Saturated chroma does not wrap: Co/Cg halve toward zero")
    func saturatedChroma() {
        // Pure blue, pure red and a dark-red over full alpha: odd negative chroma.
        let pixels: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 255, 233, 73, 112, 255, 1, 0, 254, 255]
        let segments = Deepmap2.encodeDefault(pixels: pixels, width: 4, height: 1, format: .bgra8)
        let raw = Self.lzfseDecode(segments[0].payload, capacity: 64)
        #expect(Self.maxDifference(Self.decodeDefault(raw, width: 4, format: .bgra8), pixels) <= 1)
    }

    @Test("Container round-trips gray+alpha exactly or within 1, and picks the smaller method")
    func grayContainer() {
        let (w, h) = (40, 30)
        var pixels = [UInt8](repeating: 0, count: w * h * 2)
        for i in 0..<(w * h) {
            pixels[i * 2] = UInt8((i * 13) % 200)
            pixels[i * 2 + 1] = 255
        }
        let container = Deepmap2.encode(pixels: pixels, width: w, height: h, format: .gray8)
        let decoded = Self.decode(container, height: h, format: .gray8)
        #expect(decoded.width == w)
        #expect(decoded.pixels == pixels)  // gray loses nothing in either method
        let lossless = Deepmap2.encodeLossless(pixels: pixels, width: w, height: h, format: .gray8)
        let dflt = Deepmap2.encodeDefault(pixels: pixels, width: w, height: h, format: .gray8)
        let smaller: UInt8 = lossless[0].payload.count < dflt[0].payload.count ? 3 : 2
        #expect(decoded.method == smaller)
    }

    @Test("Segments hold at most 2 MiB of uncompressed rows")
    func segmentRows() {
        let (w, h) = (1284, 500)
        let pixels = Self.photo(width: w, height: h)
        let segments = Deepmap2.encodeDefault(pixels: pixels, width: w, height: h, format: .bgra8)
        // actool: 233 rows per segment at width 1284 (8989-byte rows).
        #expect(segments.map(\.rows) == [233, 233, 34])
    }

    @Test("A short stream is stored as a bare LZVN block")
    func bareLZVN() {
        let pixels: [UInt8] = (0..<200).map { $0 % 2 == 1 ? 255 : 0 }
        let segments = Deepmap2.encodeLossless(pixels: pixels, width: 10, height: 10, format: .gray8)
        // Xcode 26.6's actool, Capture QR background.png (10x10, uniform gray).
        #expect(segments[0].payload == [0x98, 0x02, 0x00, 0xFF, 0xF0, 0xAF, 0xE1, 0xFF, 0x06, 0, 0, 0, 0, 0, 0, 0])
    }

    @Test("Tall images are KCBC-chunked every 4 MiB of 4-byte rows")
    func kcbcChunks() {
        let (w, h) = (856, 1300)
        let body = MLECBody.encodeDeepmap2(
            width: UInt32(w), height: UInt32(h), format: .bgra8, opaque: true,
            pixels: [UInt8](repeating: 0xFF, count: w * h * 4))
        let b = [UInt8](body)
        #expect(Self.u32(b, 4) == 3)   // KCBC chunks, opaque
        #expect(Self.u32(b, 8) == 11)
        #expect(Self.u32(b, 12) == 2)
        #expect(Self.u32(b, 16 + 12) == 1224)  // first chunk's rows
    }
}
