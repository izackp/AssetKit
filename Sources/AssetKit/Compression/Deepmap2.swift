import Foundation

/// CoreUI's deepmap2 bitmap compression (MLEC compression type 11), which Xcode's
/// actool uses for `.imageset` bitmaps.
///
/// Format (decoder side: github.com/devcxm/carfile-go, codec/deepmap2), with the
/// encoder's choices measured against Xcode 26.6's actool on the Capture QR catalog
/// (42 of 44 default-method segments byte-identical, LZFSE stream included):
///
///     u32 1, u32 pixel format, u64 length of what follows
///     "dmp2", u8 method, u8 1, u8 10, u8 pixel format, u16 width, u16 rows
///     u32 first segment's compressed length, segment, then (u32 length, segment)...
///
/// Pixel formats: 2 gray+alpha (GA8), 4 BGRA (ARGB), 20 RGBA halves (RGBW).
///
/// Method 2, default: each pixel becomes YCoCg-R with the chroma low bits dropped
/// (Y, Co / 2, Cg / 2, truncating; gray keeps its value), so it is near-lossless. Each row
/// takes the predictor (none, left, up, adaptive, average) whose residuals have the
/// smallest sum of log2(|r| + 1), ties in the order 0, 2, 3, 1, 4. A segment holds
/// the alpha plane, one predictor byte per row, then the residuals sign-magnitude
/// encoded (|r| << 1 | sign) as a high-byte plane and a low-byte plane, padded to
/// 16 bytes. Wide (RGBW) channels are quantized to 1/512 steps first, alpha to 8 bits.
///
/// Method 3, lossless: the pixel bytes themselves.
///
/// actool keeps whichever method compresses smaller (RGBW: always default). A
/// segment covers at most 2 MiB of uncompressed bytes; each is LZFSE-compressed,
/// and a stream short enough for LZVN is stored as the bare LZVN block.
enum Deepmap2 {
    enum Format {
        case gray8, bgra8, rgbaHalf

        var code: UInt8 {
            switch self {
            case .gray8: return 2
            case .bgra8: return 4
            case .rgbaHalf: return 20
            }
        }

        var bytesPerPixel: Int {
            switch self {
            case .gray8: return 2
            case .bgra8: return 4
            case .rgbaHalf: return 8
            }
        }

        /// Residual components per pixel in the default method.
        var residuals: Int { self == .gray8 ? 1 : 3 }
    }

    static let segmentBytes = 1 << 21
    static let predictorOrder = [0, 2, 3, 1, 4]

    /// The dmp2 container (with its 16-byte outer header) for `height` rows of pixels.
    static func encode(pixels: [UInt8], width: Int, height: Int, format: Format) -> [UInt8] {
        let defaultSegments = encodeDefault(pixels: pixels, width: width, height: height, format: format)
        var method: UInt8 = 2
        var segments = defaultSegments
        if format != .rgbaHalf {
            let lossless = encodeLossless(pixels: pixels, width: width, height: height, format: format)
            if size(lossless) < size(defaultSegments) {
                method = 3
                segments = lossless
            }
        }
        var blob = ByteWriter()
        blob.writeFourCC("dmp2")
        blob.write([method, 1, 10, format.code])
        blob.writeLE(UInt16(width))
        blob.writeLE(UInt16(segments[0].rows))
        for segment in segments {
            blob.writeLE(UInt32(segment.payload.count))
            blob.write(segment.payload)
        }
        var out = ByteWriter()
        out.writeLE(UInt32(1))
        out.writeLE(UInt32(format.code))
        out.writeLE(UInt64(blob.data.count))
        out.write([UInt8](blob.data))
        return [UInt8](out.data)
    }

    typealias Segment = (rows: Int, payload: [UInt8])

    private static func size(_ segments: [Segment]) -> Int {
        segments.reduce(0) { $0 + $1.payload.count }
    }

    /// LZFSE, or the bare LZVN block when the encoder chose LZVN for a short stream.
    static func compress(_ bytes: [UInt8]) -> [UInt8] {
        let framed = LZFSE.encode(bytes)
        // bvxn, raw length, payload length, payload, bvx$
        if framed.count >= 16, framed[0...3] == [0x62, 0x76, 0x78, 0x6E] {
            let payload = Int(framed[8]) | Int(framed[9]) << 8 | Int(framed[10]) << 16 | Int(framed[11]) << 24
            if 12 + payload + 4 == framed.count { return Array(framed[12..<(12 + payload)]) }
        }
        return framed
    }

    // MARK: - lossless

    static func encodeLossless(pixels: [UInt8], width: Int, height: Int, format: Format) -> [Segment] {
        let rowBytes = width * format.bytesPerPixel
        let rowsPerSegment = max(1, segmentBytes / rowBytes)
        var segments: [Segment] = []
        var row = 0
        while row < height {
            let rows = min(rowsPerSegment, height - row)
            let start = row * rowBytes
            segments.append((rows, compress(Array(pixels[start..<(start + rows * rowBytes)]))))
            row += rows
        }
        return segments
    }

    // MARK: - default

    static func encodeDefault(pixels: [UInt8], width: Int, height: Int, format: Format) -> [Segment] {
        let (values, alpha) = transform(pixels: pixels, width: width, height: height, format: format)
        let res = format.residuals
        let rowBytes = width + 1 + 2 * res * width
        var rowsPerSegment = max(1, segmentBytes / rowBytes)
        while rowsPerSegment > 1, (rowsPerSegment * rowBytes + 15) & ~15 > segmentBytes { rowsPerSegment -= 1 }
        var segments: [Segment] = []
        var row = 0
        while row < height {
            let rows = min(rowsPerSegment, height - row)
            let raw = defaultSegment(values: values, alpha: alpha, width: width, firstRow: row, rows: rows, residuals: res)
            segments.append((rows, compress(raw)))
            row += rows
        }
        return segments
    }

    /// Per pixel, three values (Y, Co >> 1, Cg >> 1; gray in the first), and the alpha plane.
    static func transform(pixels: [UInt8], width: Int, height: Int, format: Format) -> ([Int32], [UInt8]) {
        let count = width * height
        var values = [Int32](repeating: 0, count: count * 3)
        var alpha = [UInt8](repeating: 0, count: count)
        // Halved with C division, toward zero: an arithmetic shift rounds negative odd
        // chroma down instead, and the decoder then wraps the extremes past 0...255.
        func ycocg(_ i: Int, _ x0: Int32, _ x1: Int32, _ x2: Int32) {
            let co = x0 - x2
            let t = x2 + co / 2
            let cg = x1 - t
            values[i * 3] = t + cg / 2
            values[i * 3 + 1] = co / 2
            values[i * 3 + 2] = cg / 2
        }
        switch format {
        case .gray8:
            for i in 0..<count {
                values[i * 3] = Int32(pixels[i * 2])
                alpha[i] = pixels[i * 2 + 1]
            }
        case .bgra8:
            for i in 0..<count {
                ycocg(i, Int32(pixels[i * 4]), Int32(pixels[i * 4 + 1]), Int32(pixels[i * 4 + 2]))
                alpha[i] = pixels[i * 4 + 3]
            }
        case .rgbaHalf:
            func half(_ at: Int) -> Double { halfToDouble(UInt16(pixels[at]) | UInt16(pixels[at + 1]) << 8) }
            func wide(_ at: Int) -> Int32 { Int32((half(at) * 512 + 0.5).rounded(.down)) }
            for i in 0..<count {
                let p = i * 8
                ycocg(i, wide(p), wide(p + 2), wide(p + 4))
                alpha[i] = UInt8(min(255, max(0, (half(p + 6) * 255).rounded())))
            }
        }
        return (values, alpha)
    }

    static func halfToDouble(_ bits: UInt16) -> Double {
        let sign: Double = bits & 0x8000 != 0 ? -1 : 1
        let exponent = Int(bits >> 10 & 0x1F)
        let fraction = Double(bits & 0x3FF)
        switch exponent {
        case 0: return sign * fraction * 0x1p-24
        case 31: return fraction == 0 ? sign * .infinity : .nan
        default: return sign * (1 + fraction / 1024) * pow(2, Double(exponent - 15))
        }
    }

    /// log2(v + 1) for residual magnitudes, the predictor cost actool uses.
    private static let costTable: [Double] = (0..<65536).map { log2(Double($0) + 1) }

    static func defaultSegment(values: [Int32], alpha: [UInt8], width: Int, firstRow: Int, rows: Int, residuals res: Int) -> [UInt8] {
        let pixelCount = width * rows
        var predictors = [UInt8](repeating: 0, count: rows)
        var high = [UInt8](repeating: 0, count: pixelCount * res)
        var low = [UInt8](repeating: 0, count: pixelCount * res)
        var candidate = [[Int32]](repeating: [Int32](repeating: 0, count: width * 3), count: 5)
        let zeroRow = [Int32](repeating: 0, count: width * 3)
        var previous = zeroRow
        for r in 0..<rows {
            let base = (firstRow + r) * width * 3
            let row = Array(values[base..<(base + width * 3)])
            var best = -1
            var bestCost = Double.infinity
            for p in predictorOrder {
                predict(row: row, previous: previous, predictor: p, width: width, into: &candidate[p])
                var cost = 0.0
                let residual = candidate[p]
                for x in 0..<width {
                    for c in 0..<res {
                        let v = residual[x * 3 + c]
                        cost += costTable[Int(min(65535, v.magnitude))]
                    }
                }
                if cost < bestCost {
                    bestCost = cost
                    best = p
                }
            }
            predictors[r] = UInt8(best)
            let residual = candidate[best]
            for x in 0..<width {
                for c in 0..<res {
                    let v = residual[x * 3 + c]
                    let encoded = UInt16(truncatingIfNeeded: (Int32(v.magnitude) << 1) | (v < 0 ? 1 : 0))
                    let at = (r * width + x) * res + c
                    high[at] = UInt8(encoded >> 8)
                    low[at] = UInt8(encoded & 0xFF)
                }
            }
            previous = row
        }
        var out = [UInt8]()
        out.reserveCapacity(pixelCount * (1 + 2 * res) + rows + 16)
        let start = firstRow * width  // every format here carries alpha
        out += alpha[start..<(start + pixelCount)]
        out += predictors
        out += high
        out += low
        while out.count % 16 != 0 { out.append(0) }
        return out
    }

    /// Residuals of `row` under `predictor`, given the previous row's values.
    static func predict(row: [Int32], previous: [Int32], predictor: Int, width: Int, into out: inout [Int32]) {
        switch predictor {
        case 0:
            out = row
        case 3:
            for i in 0..<row.count { out[i] = row[i] - previous[i] }
        case 2:
            for c in 0..<3 { out[c] = row[c] }
            for i in 3..<max(3, row.count) { out[i] = row[i] - row[i - 3] }
        case 1:
            for c in 0..<3 { out[c] = row[c] - previous[c] }
            if width > 1 {
                for x in 1..<width {
                    let i = x * 3
                    let up = (previous[i] - previous[i - 3]).magnitude
                    let left = (row[i - 3] - previous[i - 3]).magnitude
                    let source = up > left ? previous : row
                    let s = up > left ? i : i - 3
                    for c in 0..<3 { out[i + c] = row[i + c] - source[s + c] }
                }
            }
        case 4:
            for c in 0..<3 { out[c] = row[c] - previous[c] }
            for i in 3..<max(3, row.count) {
                var sum = row[i - 3] + previous[i] + 1
                if sum < 0 { sum += 1 }
                out[i] = row[i] - (sum >> 1)
            }
        default:
            preconditionFailure("deepmap2 predictor \(predictor)")
        }
    }
}
