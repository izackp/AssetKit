import Foundation

/// kThemeRenditionAttribute IDs for CoreUI 970 (StorageVersion 17, Xcode 26).
///
/// Values determined by dumping the KEYFORMAT block of an actool-produced
/// Assets.car (`xcrun assetutil --info`). Older CoreUI versions used a
/// different numbering; do not rely on writeups that predate Xcode 14.
enum AttributeID: UInt32 {
    case element = 1
    case part = 2
    case appearance = 7
    case dimension2 = 9
    case dimension1 = 8
    case scale = 12
    case localization = 13
    case idiom = 15
    case subtype = 16
    case identifier = 17
    case deploymentTarget = 25
    case displayGamut = 24
    case glyphWeight = 26
    case glyphSize = 27
}

/// Attribute order CoreUI emits in `KEYFORMAT` (and which the rendition key
/// tuple positions mirror exactly). Order is significant: CoreUI binary-searches
/// rendition keys by raw byte comparison after packing them into this slot
/// layout.
///
/// KEYFORMAT is per-catalog: actool emits the base eight attributes and adds
/// `dimension2` only when some rendition uses it (app icons carry an Icon
/// Index there). Verified against actool 27.0: an icon-only catalog gets 9
/// attributes, a color-only catalog gets 8, and rendition keys pack exactly
/// that many tokens in this order.
let baseKeyFormat: [AttributeID] = [
    .appearance,
    .localization,
    .scale,
    .idiom,
    .subtype,
    .identifier,
    .element,
    .part,
]

/// Key format for catalogs that use the Icon Index slot (app icons).
let v1KeyFormat: [AttributeID] = [
    .appearance,
    .localization,
    .scale,
    .idiom,
    .subtype,
    .dimension2,
    .identifier,
    .element,
    .part,
]

/// Attribute order actool widens the key tuple in: the classic order with
/// each optional attribute inserted at its fixed rank. Dumped from the NNW
/// single-size-with-appearances oracle car, whose 14-attribute KEYFORMAT is
/// [7, 13, 12, 15, 16, 26, 27, 9, 8, 25, 24, 17, 1, 2].
let canonicalKeyOrder: [AttributeID] = [
    .appearance,
    .localization,
    .scale,
    .idiom,
    .subtype,
    .glyphWeight,
    .glyphSize,
    .dimension2,
    .dimension1,
    .deploymentTarget,
    .displayGamut,
    .identifier,
    .element,
    .part,
]

enum KeyFormat {
    /// The catalog's KEYFORMAT: the attributes this catalog's renditions
    /// actually use, in `canonicalKeyOrder`. actool includes `dimension2`
    /// when app icons are present, `displayGamut` when a rendition carries a
    /// non-default gamut (tinted icons re-key their 16-bit gray variant as
    /// P3), and `appearance` when any rendition has a named appearance.
    /// Verified: the NNW oracle car keys its dark/tinted renditions through
    /// exactly these slots.
    ///
    /// `macSchema: true` adds `dimension1` at its canonical rank: actool
    /// 27.0 compiled NetNewsWire's Mac catalog to a 13-attribute KEYFORMAT
    /// [7, 13, 12, 15, 16, 26, 27, 9, 8, 25, 17, 1, 2] — the canonical
    /// order minus `displayGamut` — for both `--platform macosx` and
    /// `--platform iphoneos`. macOS 26 CoreUI resolves no rendition at all
    /// from a Mac car in the 12-attribute iOS schema (`Bundle.image(forRe
    /// source:)` returns nil for every name), so the mac build must carry
    /// the extra token.
    static func format(for renditions: [Rendition], macSchema: Bool = false) -> [AttributeID] {
        // A packed image keys as the image it was.
        let renditions = renditions.map { rendition in
            guard case .packedLink(let link) = rendition.body else { return rendition }
            var member = rendition
            member.body = link.member
            return member
        }
        let usesIconIndex = renditions.contains { rendition in
            if case .bitmap(let body) = rendition.body, body.kind == .appIcon {
                return true
            }
            // Symbol cache entries key their Glyph Cached Index in the
            // dimension2 slot (Apple symbol oracle: 12-attribute format).
            if case .symbolCached = rendition.body {
                return true
            }
            return false
        }
        let usesAppearance = renditions.contains { $0.appearance?.keyToken != nil }
        let usesGamut = renditions.contains { rendition in
            guard let gamut = rendition.gamut else { return false }
            return gamut != .sRGB
        }
        var used: Set<AttributeID> = [
            .appearance, .localization, .scale, .idiom, .subtype,
            .identifier, .element, .part,
        ]
        if usesIconIndex { used.insert(.dimension2) }
        if usesAppearance { used.insert(.appearance) }
        if usesGamut { used.insert(.displayGamut) }
        // Atlases number themselves in dimension1. A catalog whose atlases all
        // carry 0 there leaves the slot out (Apple symbol oracle: one atlas per
        // scale, 12 attributes).
        let numbersAtlases = renditions.contains {
            if case .packedAtlas(let atlas) = $0.body { return atlas.dimension1 != 0 }
            return false
        }
        if macSchema || numbersAtlases { used.insert(.dimension1) }
        // Symbol renditions widen the tuple with their weight, size, and
        // deployment-target slots (Apple symbol oracle: a symbol-only
        // catalog keys 12 attributes; the full NNW catalog 14 once the
        // icon's dimension1 pack joins). A preserved-HEIF rendition widens
        // it with the deployment-target slot alone (avatar probe: 9
        // attributes, deploymentTarget included, no symbols).
        let usesGlyphs = renditions.contains {
            switch $0.body {
            case .symbolVector, .symbolCached: return true
            default: return false
            }
        }
        if usesGlyphs {
            used.insert(.glyphWeight)
            used.insert(.glyphSize)
        }
        if usesGlyphs || renditions.contains(where: { $0.deploymentTarget != nil }) {
            used.insert(.deploymentTarget)
        }
        return canonicalKeyOrder.filter { used.contains($0) }
    }
}

/// `kfmt` block payload.
enum KeyFormatBlock {
    static let magic: UInt32 = 0x6B666D74 // 'kfmt' as LE multi-char constant

    static func data(attributes: [AttributeID] = v1KeyFormat) -> Data {
        var w = ByteWriter()
        w.writeLE(magic)
        w.writeLE(UInt32(0))                            // version
        w.writeLE(UInt32(attributes.count))             // maximumRenditionKeyTokenCount
        for attr in attributes {
            w.writeLE(attr.rawValue)
        }
        return w.data
    }
}
