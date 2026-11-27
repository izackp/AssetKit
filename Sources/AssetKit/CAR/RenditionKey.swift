import Foundation

/// Packed rendition key matching `v1KeyFormat` (CoreUI 970, 9 attributes).
///
/// Encoded as a sequence of little-endian `UInt16` tokens, one per attribute,
/// in the order declared by `KEYFORMAT`. The pair `(attributeID, attributeValue)`
/// is implicit: the position in the tuple selects which attribute the token
/// belongs to. Total size is 18 bytes (9 × u16).
struct RenditionKey: Hashable, Sendable {
    var appearance: UInt16
    var localization: UInt16
    var scale: UInt16
    var idiom: UInt16
    var subtype: UInt16
    var dimension2: UInt16
    /// Nonzero only on an atlas of packed images: its number among the atlases
    /// that share the rest of its key.
    var dimension1: UInt16 = 0
    var displayGamut: UInt16
    var identifier: UInt16
    var element: UInt16
    var part: UInt16
    /// Glyph-weight / glyph-size / deployment-target key tokens. Non-zero
    /// only on symbol renditions (Regular = 4, Medium = 2, target = 5);
    /// every other kind leaves them zero, matching actool.
    var glyphWeight: UInt16
    var glyphSize: UInt16
    var deploymentTarget: UInt16

    /// CoreUI element IDs that v1 emits. Values dumped from reference
    /// `Assets.car` produced by actool (Xcode 26 / CoreUI 970).
    enum Element: UInt16 {
        /// Element used by both `.image` (imageset) and `.appIcon` bitmap
        /// renditions. The category is differentiated by `Part` below.
        case bitmap = 85
    }

    /// CoreUI part IDs that v1 emits.
    enum Part: UInt16 {
        /// Vector-glyph renditions of `.symbolset` assets (element 85,
        /// part 59; Apple symbol-oracle key).
        case vectorGlyph = 59
        /// Used by SpringBoard's icon-render pipeline (`.appiconset`).
        case appIcon = 220
        /// Named colors (`.colorset`). actool keys every color rendition —
        /// system references included — at element 85 / part 217.
        case color = 217
        /// MultiSized icon container (CSI layout 1010, 'MSIS' body). actool
        /// emits one per (idiom, subtype) group of icon renditions; CoreUI
        /// resolves an icon request's point size through it.
        case multiSized = 218
        /// Used by UIImage(named:) for generic `.imageset` assets.
        case image = 181
        /// Slot for preserved-source vector renditions (SVG). Reference
        /// `actool` output places the SVG source rendition under this part
        /// rather than `image`; bitmap variants rasterised from the SVG
        /// (which `UIImage(named:)` actually returns) live under `image`.
        case vectorSource = 42
        /// Icon Composer icon image stack ("AppIcon.iconstack"). IceCubes
        /// oracle FACETKEYS/rendition keys.
        case iconImageStack = 245
        /// Icon Composer group ("AppIcon/Group").
        case iconGroup = 246
        /// Icon Composer named gradient ("AppIcon_Assets/system-light").
        case namedGradient = 247
    }

    init(rendition: Rendition) {
        self.appearance = rendition.appearance?.keyToken ?? 0
        self.localization = 0
        self.scale = rendition.scale?.rawValueByte ?? 0
        self.idiom = rendition.idiom.rawValueByte
        self.subtype = rendition.subtype ?? 0
        self.glyphWeight = 0
        self.glyphSize = 0
        self.deploymentTarget = rendition.deploymentTarget ?? 0
        // Tinted icons re-key their 16-bit gray variant as display-P3
        // (NNW oracle: tint8 gamut token 0, tint16 gamut token 1).
        self.displayGamut = (rendition.gamut == .displayP3) ? 1 : 0
        self.identifier = UInt16(FacetKeys.nameHash(rendition.name) & 0xFFFF)
        switch rendition.body {
        case .symbolVector(let body):
            self.element = Element.bitmap.rawValue
            self.part = Part.vectorGlyph.rawValue
            self.glyphWeight = body.glyphWeight
            self.glyphSize = body.glyphSize
            self.dimension2 = 0
        case .symbolCached(let body):
            self.element = Element.bitmap.rawValue
            self.part = Part.image.rawValue
            self.glyphWeight = body.glyphWeight
            self.glyphSize = body.glyphSize
            // Dimension2 is the Glyph Cached Index: the rank of this
            // entry's point size among the vector's available sizes.
            self.dimension2 = body.cachedIndex
        case .packedLink(let body):
            // A packed image keeps the key it had before packing.
            var member = rendition
            member.body = body.member
            self = RenditionKey(rendition: member)
        case .packedAtlas(let body):
            // Atlas: its own element category (9), generic image part, no
            // identifier, numbered in dimension1.
            self.element = 9
            self.part = Part.image.rawValue
            self.identifier = 0
            self.dimension2 = 0
            self.dimension1 = body.dimension1
        case .bitmap(let body):
            self.element = Element.bitmap.rawValue
            switch body.kind {
            case .appIcon:
                self.part = Part.appIcon.rawValue
                // Dimension2 is the appicon "Icon Index" slot: the rank of
                // this rendition's point size among the appiconset's
                // distinct point sizes (assetutil surfaces it as
                // "Icon Index").
                self.dimension2 = rendition.iconIndex ?? 0
            case .image:
                self.part = Part.image.rawValue
                // Generic image assets don't use Dimension2 at all.
                self.dimension2 = 0
            }
        case .multiSized:
            self.element = Element.bitmap.rawValue
            self.part = Part.multiSized.rawValue
            self.dimension2 = 0
        case .namedGradient:
            self.element = Element.bitmap.rawValue
            self.part = Part.namedGradient.rawValue
            self.dimension2 = 0
            // Layered renditions are keyed at scale 1 (IceCubes oracle keys).
            self.scale = 1
        case .iconGroup:
            self.element = Element.bitmap.rawValue
            self.part = Part.iconGroup.rawValue
            self.dimension2 = 0
            self.scale = 1
        case .iconImageStack:
            self.element = Element.bitmap.rawValue
            self.part = Part.iconImageStack.rawValue
            self.dimension2 = 0
            self.scale = 1
        case .color:
            self.element = Element.bitmap.rawValue
            self.part = Part.color.rawValue
            self.dimension2 = 0
            // actool keys named colors at scale 1 (assetutil: "Scale": 1).
            self.scale = 1
        case .preservedSource(let body):
            self.element = Element.bitmap.rawValue
            self.dimension2 = 0
            switch body.format {
            case .svg:
                // Imageset SVG lives on the vector-source part; the rasters
                // sit on Part.image. Icon Composer layers have no rasters, so
                // the vector itself is keyed as Part.image (oracle 181).
                // A non-preserving imageset keys it like a non-preserving PDF.
                self.part = rendition.iconComposerSource || !body.preservesVector
                    ? Part.image.rawValue
                    : Part.vectorSource.rawValue
            case .pdf(let preservesVector):
                // Preserving imagesets pack the PDF into the vector-source
                // part at scale 1, like SVG. Non-preserving ones keep the
                // PDF in the generic-image part at scale 0 — assetutil
                // surfaces those as Vector rows without a Scale (NNW
                // oracle: accountNewsBlur vs accountBazQux).
                self.part = preservesVector
                    ? Part.vectorSource.rawValue
                    : Part.image.rawValue
            case .jpeg, .heif:
                // JPEG and the preserved HEIF sit in the generic-image
                // lookup category — CoreUI decodes those bodies itself at
                // runtime and returns the resulting bitmap from
                // UIImage(named:) (avatar probe: HEIF key element 85,
                // part 181, like JPEG).
                self.part = Part.image.rawValue
            }
        }
    }

    init(
        appearance: UInt16 = 0,
        localization: UInt16 = 0,
        scale: UInt16 = 0,
        idiom: UInt16 = 0,
        subtype: UInt16 = 0,
        dimension2: UInt16 = 0,
        displayGamut: UInt16 = 0,
        identifier: UInt16 = 0,
        element: UInt16 = 0,
        part: UInt16 = 0,
        glyphWeight: UInt16 = 0,
        glyphSize: UInt16 = 0,
        deploymentTarget: UInt16 = 0
    ) {
        self.appearance = appearance
        self.localization = localization
        self.scale = scale
        self.idiom = idiom
        self.subtype = subtype
        self.dimension2 = dimension2
        self.displayGamut = displayGamut
        self.identifier = identifier
        self.element = element
        self.part = part
        self.glyphWeight = glyphWeight
        self.glyphSize = glyphSize
        self.deploymentTarget = deploymentTarget
    }

    /// Packs the key as little-endian UInt16 tokens, one per attribute in
    /// `format` (the catalog's KEYFORMAT). Token count = format count: a
    /// color-only catalog's 8-attribute format yields 16-byte keys, an
    /// icon catalog's 9-attribute format yields 18-byte keys, matching
    /// actool 27.0.
    func encode(format: [AttributeID]) -> Data {
        var w = ByteWriter()
        for token in tokens(format: format) { w.writeLE(token) }
        return w.data
    }

    /// The key's tokens, one per attribute of `format`.
    func tokens(format: [AttributeID]) -> [UInt16] {
        format.map { attribute in
            switch attribute {
            case .appearance: appearance
            case .localization: localization
            case .scale: scale
            case .idiom: idiom
            case .subtype: subtype
            case .dimension2: dimension2
            case .dimension1: dimension1
            case .deploymentTarget: deploymentTarget
            case .glyphWeight: glyphWeight
            case .glyphSize: glyphSize
            case .displayGamut: displayGamut
            case .identifier: identifier
            case .element: element
            case .part: part
            }
        }
    }

    /// Decodes a key packed in `v1KeyFormat` order. Returns nil for other
    /// formats (token count and positions differ).
    static func decode(_ data: Data) -> RenditionKey? {
        guard data.count == 18 else { return nil }
        func u16(_ offset: Int) -> UInt16 {
            let lo = UInt16(data[data.index(data.startIndex, offsetBy: offset)])
            let hi = UInt16(data[data.index(data.startIndex, offsetBy: offset + 1)])
            return lo | (hi << 8)
        }
        return RenditionKey(
            appearance: u16(0),
            localization: u16(2),
            scale: u16(4),
            idiom: u16(6),
            subtype: u16(8),
            dimension2: u16(10),
            identifier: u16(12),
            element: u16(14),
            part: u16(16)
        )
    }
}
