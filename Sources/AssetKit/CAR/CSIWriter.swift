import Foundation

/// Builds the per-rendition CSI ("CTSI") record CoreUI binary-searches at
/// runtime: 184-byte header + TVL metadata block + body bytes.
///
/// Three orchestrators, one per rendition body kind. Each composes a header
/// (`CSIHeader`), a list of TVL entries (`TVLEntry` + `CSITVL`), and a body
/// (`MLECBody` for bitmaps, `DWAREnvelope` for preserved-source, an inline
/// COLR block for color).
enum CSIWriter {
    /// LE multi-char constant: the first string char lands in the HIGH
    /// byte, so the on-disk field reads the string reversed ("ARGB" is
    /// stored as 0x41524742, bytes 'B','G','R','A').
    static func pixelFormatCode(_ fourCC: String) -> UInt32 {
        var pixelFormat: UInt32 = 0
        for (index, byte) in Array(fourCC.utf8).prefix(4).enumerated() {
            pixelFormat |= UInt32(byte) << (8 * (3 - index))
        }
        return pixelFormat
    }

    /// Gray renditions carry actool's gray color-space ids regardless of
    /// the body's RGB space: GA8 is gray gamma 22 (2), GA16 is extended
    /// gray (6). Verified against the NNW oracle CSI headers.
    static func colorSpace(of body: BitmapBody) -> UInt32 {
        switch body.pixelFormat {
        case .bgra8: return UInt32(body.colorSpaceID)
        case .gray8: return 2
        case .gray16: return 6
        case .argb16: return 4
        }
    }

    static func bitmap(name: String, body: BitmapBody, scaleFactor: UInt32) -> Data {
        let pixelFormat = pixelFormatCode(body.pixelFormat.fourCC)
        let colorSpace = colorSpace(of: body)
        // actool compresses imageset bitmaps with deepmap2 and app icons with LZFSE.
        let deepmap2: Deepmap2.Format?
        switch (body.kind, body.pixelFormat) {
        case (.image, .bgra8): deepmap2 = .bgra8
        case (.image, .gray8): deepmap2 = .gray8
        case (.image, .argb16): deepmap2 = .rgbaHalf
        default: deepmap2 = nil
        }
        let opaque = body.isOpaque
        // The 1007 stride: LZFSE rows are stored unpadded, so it is their exact width.
        // A deepmap2 rendition records the row width of actool's drawing buffer, 32-byte
        // aligned: 4 bytes per pixel for color and gray-with-alpha (gray content is
        // drawn as RGBA), 8 for RGBW, 2 for opaque gray (Capture QR oracle: 50 of 50).
        let bytesPerRow: UInt32
        switch deepmap2 {
        case nil: bytesPerRow = body.width * body.pixelFormat.bytesPerPixel
        case .rgbaHalf?: bytesPerRow = (body.width * 8 + 31) & ~31
        case .gray8? where opaque: bytesPerRow = (body.width * 2 + 31) & ~31
        default: bytesPerRow = (body.width * 4 + 31) & ~31
        }
        let tvl = CSITVL.encode([
            .bitmapDescriptor(width: body.width, height: body.height),
            .destRect(width: body.width, height: body.height),
            .sliceScale,
            .bitmapFlag,
            .bytesPerRow(width: bytesPerRow, bytesPerPixel: 1),
        ])
        let payload: Data
        if let deepmap2 {
            payload = MLECBody.encodeDeepmap2(
                width: body.width, height: body.height, format: deepmap2, opaque: opaque, pixels: body.pixelsBGRA)
        } else {
            payload = MLECBody.encode(
                width: body.width,
                height: body.height,
                bytesPerPixel: body.pixelFormat.bytesPerPixel,
                opaque: opaque,
                pixels: body.pixelsBGRA
            )
        }
        let header = CSIHeader.encode(
            renditionFlags: renditionFlags(of: body),
            width: body.width,
            height: body.height,
            scaleFactor: scaleFactor,
            pixelFormat: pixelFormat,
            colorSpace: colorSpace,
            layout: .bitmapIcon,
            name: body.renditionName,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(payload.count)
        )
        return header + tvl + payload
    }

    /// A symbol cache entry left out of every atlas (the only one of its group):
    /// a loose GA8 bitmap with the cache entry's flags (0x04). No Apple sample of
    /// this case; actool packs every cache entry that has a partner.
    static func symbolCached(body: SymbolCachedBody, scaleFactor: UInt32) -> Data {
        bitmap(name: body.renditionName, body: BitmapBody(
            width: body.width,
            height: body.height,
            pixelsBGRA: body.pixelsGA,
            colorSpaceID: 2,
            kind: .image,
            pixelFormat: .gray8,
            derivedFromVector: true,
            renderingIntent: .original,
            renditionName: body.renditionName
        ), scaleFactor: scaleFactor)
    }

    static func renditionFlags(of body: BitmapBody) -> UInt32 {
        // Native-bitmap category bit (0x10): set for `.image`, cleared for
        // `.appIcon`.
        //
        // Vector-rasterised bitmaps drop the category bit; their flag bits
        // are 0x04 ("raster derived from a vector source"), 0x100 when the
        // vector data is also preserved in the car, and the
        // template-rendering-intent in the low bits (template 0x8,
        // automatic/unspecified 0x10, original none). Verified against the
        // NNW oracle: preserving original-intent sets 0x104, non-preserving
        // ones 0x4, faviconTemplateImage (automatic) 0x14, disclosure
        // (template) 0xc. SVG imagesets follow the same rule (Xcode 26.6,
        // Capture QR: 0x114 when preserving, 0x14 when not; unspecified
        // intent behaves as automatic).
        //
        // Native image bitmaps carry the same intent bits on their own, so
        // the category bit is the automatic intent: an Xcode-built car keys
        // template PNG toolbar images (GA8) 0x8 and other PNGs 0x10. Without
        // 0x8 UIKit draws a template PNG in its original colors, untinted in
        // a tab bar. App icons stay 0x0.
        let intentBits: UInt32
        switch body.renderingIntent {
        case .template: intentBits = 0x8
        case .original: intentBits = 0x0
        case .automatic, .unspecified: intentBits = 0x10
        }
        if body.derivedFromVector {
            return 0x4
                | intentBits
                | (body.preservesVectorRepresentation ? 0x100 : 0)
        }
        // A PNG in a preserving imageset carries 0x100 as well (Xcode 26.6,
        // Capture QR capture-logo-txt.png: 0x110).
        return (body.kind == .image)
            ? intentBits | (body.preservesVectorRepresentation ? 0x100 : 0)
            : 0x00
    }

    /// Preserved-source rendition for `.svg` and `.jpg`. The CSI header is
    /// the same shape as for bitmaps (184 bytes) but several fields encode
    /// "not a decoded bitmap": dimensions, scaleFactor (for SVG), and
    /// colorSpace are all zero. The body is a DWAR envelope wrapping the
    /// original source bytes, with LZFSE compression for SVG and raw
    /// passthrough for JPG. Layout, pixelFormat, renditionFlags, and TVL
    /// shape all differ by source format.
    static func preservedSource(body: PreservedSourceBody, scaleFactor: UInt32) -> Data {
        let layout: CSIHeader.Layout
        let pixelFormat: UInt32
        let renditionFlags: UInt32
        let tvl: Data
        let envelope: Data
        switch body.format {
        case .svg:
            layout = .vector
            pixelFormat = CSIHeader.pixelFormatSVG
            // Bit 2 set; this distinguishes the vector category from the
            // generic-image bitmap category (bit 4) in the reference output.
            renditionFlags = 0x04
            // Trimmed TVL for vector renditions: only slice/scale and the
            // bitmap-count flag. Width, height, and bytes-per-row are not
            // meaningful for a scale-free vector source.
            tvl = CSITVL.encode([.sliceScale, .bitmapFlag])
            // actool leaves the payload raw when LZFSE does not shrink it
            // (Alt2 Path 2.svg). assetutil then reports no Compression.
            let raw = [UInt8](body.sourceData)
            let compressed = LZFSE.encode(raw)
            envelope = compressed.count < raw.count
                ? DWAREnvelope.encode(flags: 1, payload: compressed)
                : DWAREnvelope.encode(flags: 0, payload: raw)
        case .jpeg(let width, let height):
            layout = .bitmapIcon
            pixelFormat = CSIHeader.pixelFormatJPEG
            // Same bit as generic-image bitmap; JPEG lives in the bitmap
            // category from CoreUI's classification standpoint.
            renditionFlags = 0x10
            // JPG TVL is the bitmap shape with bytes-per-row omitted: stride
            // is a strided-bitmap concept that has no analogue in a JPEG
            // bitstream (CoreUI consumes the JPG by decoding the SOS markers
            // itself).
            tvl = CSITVL.encode([
                .bitmapDescriptor(width: width, height: height),
                .destRect(width: width, height: height),
                .sliceScale,
                .bitmapFlag,
            ])
            envelope = DWAREnvelope.encode(flags: 0, payload: [UInt8](body.sourceData))
        case .heif(let width, let height):
            // Avatar probe: the HEIF rendition is the JPEG shape with the
            // HEIF pixel format — same trimmed TVL (no bytes-per-row), DWAR
            // envelope flags 0 around the untouched source bytes, colorSpace
            // 0, layout 12, flags 0x10.
            layout = .bitmapIcon
            pixelFormat = CSIHeader.pixelFormatHEIF
            renditionFlags = 0x10
            tvl = CSITVL.encode([
                .bitmapDescriptor(width: width, height: height),
                .destRect(width: width, height: height),
                .sliceScale,
                .bitmapFlag,
            ])
            envelope = DWAREnvelope.encode(flags: 0, payload: [UInt8](body.sourceData))
        case .pdf:
            // Same shape as SVG (NNW oracle: PDF vector renditions carry
            // flags 0x04, pixelFormat 'PDF ', the trimmed vector TVL, and a
            // DWAR envelope with flags 0 — the raw PDF bytes, uncompressed
            // unlike SVG's LZFSE payload).
            layout = .vector
            pixelFormat = CSIHeader.pixelFormatPDF
            renditionFlags = 0x04
            tvl = CSITVL.encode([.sliceScale, .bitmapFlag])
            envelope = DWAREnvelope.encode(flags: 0, payload: [UInt8](body.sourceData))
        }
        let header = CSIHeader.encode(
            renditionFlags: renditionFlags,
            // Width / height live in TVL 1001 for JPG; the CSI header carries
            // zeros for both preserved-source variants in the reference.
            width: 0,
            height: 0,
            scaleFactor: scaleFactor,
            pixelFormat: pixelFormat,
            colorSpace: 0,
            layout: layout,
            name: body.renditionName,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(envelope.count)
        )
        return header + tvl + envelope
    }

    /// Symbol-set vector glyph (layout 1017, pixelFormat 'SVG ', flags
    /// 0x04). Header dimensions are zero and the scale factor is 100 (the
    /// template's "typeset at 100 points"); the body is a DWAR envelope
    /// wrapping the LZFSE-compressed rewritten SVG.
    static func symbolVector(body: SymbolVectorBody) -> Data {
        let tvl = CSITVL.encode([
            .sliceScale,
            .bitmapFlag,
            .glyphMetrics(
                pointSize: 17,
                baseline: body.baseline,
                capline: body.capline,
                left: body.leftMargin,
                right: body.rightMargin,
                sizes: body.availableSizes.map { pairs in
                    pairs.map { (index: $0.index, pointSize: $0.pointSize) }
                }
            ),
            .glyphSizes,
        ])
        let envelope = DWAREnvelope.encode(flags: 1, payload: LZFSE.encode([UInt8](body.svg)))
        let header = CSIHeader.encode(
            renditionFlags: 0x04,
            width: 0,
            height: 0,
            scaleFactor: 100,
            pixelFormat: CSIHeader.pixelFormatSVG,
            colorSpace: 0,
            layout: .symbolGlyph,
            name: body.renditionName,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(envelope.count)
        )
        return header + tvl + envelope
    }

    /// A packed image (layout 1003): the header the image had loose (flags,
    /// size, pixel format, color space, name) with no body; the 1010 link keys
    /// the atlas and places the image in it (Capture QR, Xcode 26.6: 199 of 199).
    static func packedLink(body: PackedLinkBody, scaleFactor: UInt32) -> Data {
        let width: UInt32, height: UInt32, flags: UInt32, pixelFormat: UInt32, colorSpace: UInt32
        let name: String, linkedLayout: UInt16
        switch body.member {
        case .bitmap(let bitmap):
            (width, height) = (bitmap.width, bitmap.height)
            flags = renditionFlags(of: bitmap)
            pixelFormat = pixelFormatCode(bitmap.pixelFormat.fourCC)
            colorSpace = Self.colorSpace(of: bitmap)
            name = bitmap.renditionName
            linkedLayout = UInt16(CSIHeader.Layout.bitmapIcon.rawValue)
        case .symbolCached(let cached):
            // Symbol cache entries: gray gamma 22 GA8, flags 0x04, link layout 0.
            (width, height) = (cached.width, cached.height)
            flags = 0x04
            pixelFormat = CSIHeader.pixelFormatGray8
            colorSpace = 2
            name = cached.renditionName
            linkedLayout = 0
        default:
            preconditionFailure("only bitmaps and symbol cache entries are packed")
        }
        let tvl = CSITVL.encode([
            .bitmapDescriptor(width: width, height: height),
            .destRect(width: width, height: height),
            .symbolLink(
                x: body.x, y: body.y, width: width, height: height,
                layout: linkedLayout, keyPairs: body.atlasKey.map { ($0.attribute, $0.value) }
            ),
            .sliceScale,
            .bitmapFlag,
        ])
        let header = CSIHeader.encode(
            renditionFlags: flags,
            width: width,
            height: height,
            scaleFactor: scaleFactor,
            pixelFormat: pixelFormat,
            colorSpace: colorSpace,
            layout: .symbolCache,
            name: name,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: 0
        )
        return header + tvl
    }

    /// An atlas of packed images (layout 1004, flags 0): a 1001 entry of zeros,
    /// the 32-byte-aligned stride of the drawing buffer, and the pixels as a
    /// loose image of the same kind stores them, deepmap2 for imageset bitmaps
    /// and LZFSE for app icons (Capture QR, Xcode 26.6: 29 of 29).
    static func packedAtlas(body: PackedAtlasBody, scaleFactor: UInt32) -> Data {
        let gray = body.format == .gray8
        let opaque = gray
            ? stride(from: 1, to: body.pixels.count, by: 2).allSatisfy { body.pixels[$0] == 0xFF }
            : stride(from: 3, to: body.pixels.count, by: 4).allSatisfy { body.pixels[$0] == 0xFF }
        let bytesPerRow = (body.width * (gray && opaque ? 2 : 4) + 31) & ~31
        let tvl = CSITVL.encode([
            .atlasDescriptor,
            .sliceScale,
            .bitmapFlag,
            .bytesPerRow(width: bytesPerRow, bytesPerPixel: 1),
        ])
        let payload: Data
        switch body.compression {
        case .deepmap2:
            payload = MLECBody.encodeDeepmap2(
                width: body.width, height: body.height, format: gray ? .gray8 : .bgra8,
                opaque: opaque, pixels: body.pixels)
        case .lzfse:
            // LZFSE keeps the drawing buffer's rows, padding included (Capture QR:
            // a 44 px icon atlas holds 192-byte rows).
            let rowBytes = Int(body.width) * (gray ? 2 : 4)
            var padded = [UInt8](repeating: 0, count: Int(bytesPerRow) * Int(body.height))
            for row in 0..<Int(body.height) {
                padded.replaceSubrange(
                    row * Int(bytesPerRow)..<row * Int(bytesPerRow) + rowBytes,
                    with: body.pixels[row * rowBytes..<(row + 1) * rowBytes])
            }
            payload = MLECBody.encode(
                width: body.width, height: body.height, bytesPerPixel: gray ? 2 : 4,
                bytesPerRow: Int(bytesPerRow), opaque: opaque, pixels: padded)
        }
        let header = CSIHeader.encode(
            renditionFlags: 0,
            width: body.width,
            height: body.height,
            scaleFactor: scaleFactor,
            pixelFormat: gray ? CSIHeader.pixelFormatGray8 : pixelFormatCode("ARGB"),
            colorSpace: gray ? 2 : 1,
            layout: .symbolPacked,
            name: body.renditionName,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(payload.count)
        )
        return header + tvl + payload
    }

    /// MultiSized icon container (layout 1010). Header dimensions, scale,
    /// pixelFormat and colorSpace are all zero like named colors; TVL is the
    /// same all-zero 1004 + 1006:1 pair. The name is the ASSET name (not a
    /// source filename), and the body lists point sizes — 83.5 pt truncates
    /// to 83, as in the reference output.
    static func multiSized(name: String, body: MultiSizedBody) -> Data {
        let tvl = CSITVL.encode([.colorSlice, .bitmapFlag])
        var w = ByteWriter()
        w.writeLE(UInt32(0x4D53_4953))          // 'MSIS' (file bytes SISM)
        w.writeLE(UInt32(1))                    // version
        w.writeLE(UInt32(body.sizes.count))
        for size in body.sizes {
            w.writeLE(size.pointWidth)
            w.writeLE(size.pointHeight)
            w.writeLE(size.iconIndex)
        }
        let payload = w.data
        let header = CSIHeader.encode(
            renditionFlags: 0,
            width: 0,
            height: 0,
            scaleFactor: 0,
            pixelFormat: 0,
            colorSpace: 0,
            layout: .multiSized,
            name: name,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(payload.count)
        )
        return header + tvl + payload
    }

    /// Named color, in the layout actool 27.0 writes: header scale, colorSpace
    /// and pixelFormat all zero; TVL (1004: zeros, 1006: 1); one body.
    static func color(name: String, body: ColorBody) -> Data {
        let tvl = CSITVL.encode([.colorSlice, .bitmapFlag])
        let payload = colorBody(body: body)
        let header = CSIHeader.encode(
            renditionFlags: 0,
            width: 0,
            height: 0,
            scaleFactor: 0,
            pixelFormat: 0,
            colorSpace: 0,
            layout: .namedColor,
            name: name,
            tvlLength: UInt32(tvl.count),
            bitmapCount: 1,
            renditionLength: UInt32(payload.count)
        )
        return header + tvl + payload
    }

    /// 'COLR' as an LE multi-char constant (file bytes R,L,O,C), version 1,
    /// colorSpaceID, component count, then Float64 components. Components
    /// arrive in actool's final precision (parsed through Float32 in
    /// `Contents.Components.parse`), so they are written verbatim; the
    /// system-color fallback below keeps its own Float32 pass because its
    /// placeholder decimals were transcribed from Apple's output.
    private static func colorBody(body: ColorBody) -> Data {
        var w = ByteWriter()
        w.writeLE(UInt32(0x434F_4C52))
        w.writeLE(UInt32(1))                    // version
        if let name = body.systemName {
            w.writeLE(body.systemColorSpaceID)  // system space + 0x100 flag
            w.writeLE(UInt32(body.components.count))
            for component in body.components {
                w.writeLE(Double(Float(component)).bitPattern)
            }
            w.writeLE(UInt32(0x434F_4C52))
            w.writeLE(UInt32(1))
            w.writeLE(UInt32(name.utf8.count))
            w.write(Array(name.utf8))
            return w.data
        }
        w.writeLE(UInt32(body.colorSpaceID))    // colorSpaceID with flag bits
        w.writeLE(UInt32(body.components.count))
        for component in body.components {
            w.writeLE(component.bitPattern)
        }
        return w.data
    }
}
