import Foundation

/// FACETKEYS maps human-readable asset names to a list of attribute pairs that
/// CoreUI uses to seed a rendition lookup.
///
/// Value layout (verified against actool output, Xcode 26 / CoreUI 970):
/// - `cursorHotSpotX u16`, `cursorHotSpotY u16`
/// - `numberOfAttributes u16`
/// - array of `(attributeName u16, attributeValue u16)`
enum FacetKeys {
    static func value(for name: String, kind: Kind) -> Data {
        var w = ByteWriter()
        w.writeLE(UInt16(0))            // cursorHotSpotX
        w.writeLE(UInt16(0))            // cursorHotSpotY
        let identifier = UInt16(nameHash(name) & 0xFFFF)
        let pairs = kind.pairs(identifier: identifier)
        w.writeLE(UInt16(pairs.count))
        for (attrName, attrValue) in pairs {
            w.writeLE(attrName)
            w.writeLE(attrValue)
        }
        return w.data
    }

    enum Kind {
        case appIcon
        case image
        case color
        /// `.symbolset` assets. Apple keys the facet at the generic-image
        /// part and adds the symbol deployment-target pair (Apple symbol
        /// oracle: (1,85),(2,181),(17,hash),(25,5)).
        case symbol
        /// Icon Composer group ("AppIcon/Group", part 246).
        case iconGroup
        /// Icon Composer named gradient (part 247).
        case namedGradient

        func pairs(identifier: UInt16) -> [(UInt16, UInt16)] {
            switch self {
            case .appIcon:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.appIcon.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                ]
            case .symbol:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.image.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                    (UInt16(AttributeID.deploymentTarget.rawValue), 5),
                ]
            case .image:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.image.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                ]
            case .color:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.color.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                ]
            case .iconGroup:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.iconGroup.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                ]
            case .namedGradient:
                return [
                    (UInt16(AttributeID.element.rawValue), RenditionKey.Element.bitmap.rawValue),
                    (UInt16(AttributeID.part.rawValue), RenditionKey.Part.namedGradient.rawValue),
                    (UInt16(AttributeID.identifier.rawValue), identifier),
                ]
            }
        }
    }

    /// The asset's NameIdentifier, the rendition key's identifier token.
    ///
    /// actool numbers names with `+[IBICCoreThemeDocumentImageIDGenerator
    /// mapImageNamesToIDs:]` (AssetCatalogFoundation, Xcode 26.6): the hash below,
    /// with a colliding name moved to a probe sequence. `CARWriter` resolves the
    /// collisions over the whole catalog (`identifiers(for:)`) and publishes the
    /// result in `resolvedIdentifiers`; outside it a name gets its first choice.
    static func nameHash(_ name: String) -> UInt32 {
        if let resolved = resolvedIdentifiers?[name] { return UInt32(resolved) }
        return UInt32(firstChoice(hashImageName(name)))
    }

    /// Identifiers `CARWriter.write` resolved for the car it is writing.
    @TaskLocal static var resolvedIdentifiers: [String: UInt16]?

    /// `IBHashImageName`: h = h * 33 + c over the name's UTF-16 code units, from 100823.
    static func hashImageName(_ name: String) -> UInt64 {
        var h: UInt64 = 100_823
        for unit in name.utf16 { h = h &* 33 &+ UInt64(unit) }
        return h
    }

    /// The identifier a name takes when it is free: the four 16-bit lanes of the hash
    /// folded with the same multiply-by-33.
    static func firstChoice(_ h: UInt64) -> UInt16 {
        var w = UInt32(truncatingIfNeeded: h) &* 33
        w = w &+ UInt32(truncatingIfNeeded: h >> 16)
        w = w &* 33 &+ UInt32(truncatingIfNeeded: h >> 32)
        w = w &* 33 &+ UInt32(truncatingIfNeeded: h >> 48)
        return UInt16(truncatingIfNeeded: w)
    }

    /// actool's name-to-identifier map: names in `compare:` order, each taking its first
    /// choice unless an earlier name holds it, then probing (lanes XORed, plus the
    /// attempt number, wrapped past 0xFFFF) until a free value turns up.
    static func identifiers(for names: [String]) -> [String: UInt16] {
        var taken = Set<UInt16>()
        var out: [String: UInt16] = [:]
        // `compare:` without options orders ASCII names by code unit, as here.
        for name in Set(names).sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) {
            let h = hashImageName(name)
            var id = firstChoice(h)
            var attempt: UInt64 = 1
            while taken.contains(id) {
                var probe = ((h >> 32) ^ h ^ (h >> 16)) & 0xFFFF ^ (h >> 48)
                probe = attempt &+ probe
                if probe >> 16 != 0 { probe = probe &- 0xFFFF }
                id = UInt16(truncatingIfNeeded: probe)
                attempt += 1
            }
            taken.insert(id)
            out[name] = id
        }
        return out
    }
}
