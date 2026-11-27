import Foundation

/// Builds the renditions actool emits for a catalog's `.symbolset`s (Apple
/// symbol oracle: Xcode 27.0 on NetNewsWire's markAllAsRead and
/// markAboveAsRead):
///
/// * one vector-glyph rendition (part 59) per set and -S/-M/-L template
///   layer, keyed weight Regular (4) and the layer's size class;
/// * nine cached-bitmap renditions (part 181) per set, keyed Glyph Cached
///   Index 0..2 (point sizes 15/17/20) × scale 1/2/3, all sized from the
///   Medium layer's bounding box (`ceil(bbox × size/100 × scale)`),
///   metadata-only with the atlas-link TVL;
/// * ONE packed ZZZZPackedAsset atlas (element 9 / part 181) per scale
///   holding every set's cached sprites, as actool does (NNW oracle: one
///   atlas per scale for the whole catalog);
/// * every symbol rendition keyed at deployment-target token 5 (iOS 13).
enum SymbolRenderer {
    /// Reference point size the vector metrics are expressed at.
    static let referencePointSize = 17.0
    /// Template em size ("Typeset at 100 points").
    static let templateSize = 100.0
    /// Point sizes of the Medium size class, by Glyph Cached Index.
    static let cachedSizes: [Double] = [15, 17, 20]
    /// Glyph-weight token the cache bitmaps key on: Regular.
    static let regularWeightToken: UInt16 = 4
    /// Factor that sizes a Small-only template's cache bitmaps up to the
    /// Medium class the cache entries key on. Fitted to Apple's IceCubes
    /// oracle for the rocket and rocket.fill symbols: with 14/11 all 18
    /// rocket sprite dimensions match and 17 of 18 rocket.fill ones do
    /// (2x at 20 pt is 39x41 here, 40x42 in Apple's car). No single
    /// factor fits both symbols, so the rule is not exact.
    static let smallToMediumScale = 14.0 / 11.0
    /// Symbol renditions key at the OS that introduced symbol sets.
    static let deploymentTargetToken: UInt16 = 5
    /// Side margins reported in TVL 1018, observed as a template constant
    /// pair on both NetNewsWire symbols (identical across S/M/L vectors),
    /// at the 17 pt reference size. Pinned to Apple's exact Float32 bits
    /// (0x3FBE2FFA, 0x3F94C000).
    static let leftMarginPoints = Float(bitPattern: 0x3FBE2FFA)
    static let rightMarginPoints = Float(bitPattern: 0x3F94C000)
    /// One `.symbolset` prepared for atlas assembly: the set's vector
    /// renditions plus, per scale factor (1, 2, 3) and cached point size,
    /// the rasterized gray-alpha sprite.
    struct PreparedSymbolSet: Sendable {
        let vectors: [Rendition]
        let name: String
        let filename: String
        let identifier: UInt16
        /// Sprites per scale-factor index, each per cached point size.
        var sprites: [[(width: UInt32, height: UInt32, plane: [UInt8])]]
    }

    /// Parses one `.symbolset`, builds its vector renditions and rasterizes
    /// its cached sprites. Atlas placement happens catalog-wide in
    /// `renditions(for:)`.
    static func prepare(for set: LoadedSymbolSet, svgRasterizer: any SVGRasterizer) throws -> PreparedSymbolSet {
        let svgData: Data
        do {
            svgData = try Data(contentsOf: set.svgURL)
        } catch {
            throw XCAssetCompilerError.missingReferencedFile(asset: set.name, filename: set.filename)
        }
        let template = try SymbolTemplate.parse(svgData, asset: set.name, filename: set.filename)
        let identifier = UInt16(FacetKeys.nameHash(set.name) & 0xFFFF)
        let scale = Double(referencePointSize) / templateSize

        var vectors: [Rendition] = []

        // Vector glyph per template layer. The Medium vector carries the
        // available-sizes list the cache entries key into.
        for layer in template.layers {
            let layerBounds = SymbolTemplate.bounds(of: layer.children)
            // Baseline distance below the drawing bottom, in the layer's
            // local space: the guides sit relative to the Symbols origin
            // and the rewrite drops the layer's own translate, so the
            // baseline's local height is originOffset minus the dropped
            // translate y.
            guard let originOffset = template.baselineOffset[layer.sizeClass],
                  let capHeight = template.capHeight[layer.sizeClass] else {
                throw XCAssetCompilerError.unsupportedAssetType(
                    "\(set.name): no Guides lines for size class \(layer.sizeClass)")
            }
            let baselineUnits = layerBounds.maxY - (originOffset - layer.translation.dy)
            // Apple computes the metrics in Float32 arithmetic (the
            // baseline bit pattern matches Float(39.6094) * Float(0.17)
            // exactly, not the Double product rounded).
            let baseline = Float(baselineUnits) * Float(scale)
            let capline = Float(capHeight) * Float(scale)
            let vector = SymbolVectorBody(
                glyphWeight: layer.weight,
                glyphSize: UInt16(layer.sizeClass),
                identifier: identifier,
                baseline: baseline,
                capline: capline,
                leftMargin: leftMarginPoints,
                rightMargin: rightMarginPoints,
                availableSizes: layer.sizeClass == 2
                    ? [(0, 15), (1, 17), (2, 20)].map { (index: UInt32($0.0), pointSize: UInt32($0.1)) }
                    : nil,
                svg: SymbolTemplate.rewrittenSVG(layer: layer, bounds: layerBounds, scale: scale),
                renditionName: set.filename
            )
            vectors.append(Rendition(
                name: set.name,
                idiom: .universal,
                scale: .x1,
                deploymentTarget: deploymentTargetToken,
                body: .symbolVector(vector)
            ))
        }

        // Cached bitmaps come from the Regular weight, Medium layer. A
        // template with only Small layers is sized up to Medium.
        let regular = template.layers.filter { $0.weight == regularWeightToken }
        let cacheLayer = regular.first { $0.sizeClass == 2 } ?? regular.first
            ?? template.layers.first { $0.sizeClass == 2 } ?? template.layers[0]
        let sizeUp = cacheLayer.sizeClass == 1 ? smallToMediumScale : 1.0
        let cacheBounds = SymbolTemplate.bounds(of: cacheLayer.children)
        let cacheSVG = SymbolTemplate.rewrittenSVG(layer: cacheLayer, bounds: cacheBounds, scale: scale)
        var sprites: [[(width: UInt32, height: UInt32, plane: [UInt8])]] = []
        for factor in [1, 2, 3] {
            var perFactor: [(width: UInt32, height: UInt32, plane: [UInt8])] = []
            for pointSize in cachedSizes {
                let width = UInt32((cacheBounds.width * sizeUp * pointSize / templateSize * Double(factor)).rounded(.up))
                let height = UInt32((cacheBounds.height * sizeUp * pointSize / templateSize * Double(factor)).rounded(.up))
                let png = try rasterizeCached(
                    cacheSVG, svgRasterizer: svgRasterizer, asset: set.name,
                    filename: set.filename, width: width, height: height
                )
                let d = try PNGSource.decodeBGRA(png)
                var plane = [UInt8](repeating: 0, count: Int(width * height) * 2)
                for row in 0..<Int(height) {
                    for col in 0..<Int(width) {
                        let src = (row * Int(width) + col) * 4
                        // Template glyphs are black: the gray plane is 0,
                        // alpha carries the coverage.
                        plane[(row * Int(width) + col) * 2 + 1] = d.bgra8[src + 3]
                    }
                }
                perFactor.append((width, height, plane))
            }
            sprites.append(perFactor)
        }
        return PreparedSymbolSet(
            vectors: vectors, name: set.name, filename: set.filename,
            identifier: identifier, sprites: sprites)
    }

    /// Renditions for every `.symbolset` in the catalog: the vectors, then the
    /// cached bitmaps per scale. `CARWriter` packs the cached bitmaps into
    /// atlases (`AtlasPacker`), as actool does with every small image.
    static func renditions(for sets: [PreparedSymbolSet]) -> [Rendition] {
        var out: [Rendition] = []
        let scaleNames = [1: Scale.x1, 2: Scale.x2, 3: Scale.x3]
        for (factorIndex, factor) in [1, 2, 3].enumerated() {
            let dims = sets.enumerated().flatMap { setIndex, set in
                set.sprites[factorIndex].indices.map { index in
                    (setIndex: setIndex, cachedIndex: index,
                     width: set.sprites[factorIndex][index].width,
                     height: set.sprites[factorIndex][index].height)
                }
            }
            guard !dims.isEmpty else { continue }
            if factor == 1 {
                for prepared in sets {
                    out.append(contentsOf: prepared.vectors)
                }
            }
            for sprite in dims {
                let set = sets[sprite.setIndex]
                let cached = SymbolCachedBody(
                    glyphWeight: regularWeightToken,
                    glyphSize: 2,
                    cachedIndex: UInt16(sprite.cachedIndex),
                    identifier: set.identifier,
                    width: sprite.width,
                    height: sprite.height,
                    pixelsGA: set.sprites[factorIndex][sprite.cachedIndex].plane,
                    renditionName: set.filename
                )
                out.append(Rendition(
                    name: set.name,
                    idiom: .universal,
                    scale: scaleNames[factor]!,
                    deploymentTarget: deploymentTargetToken,
                    body: .symbolCached(cached)
                ))
            }
        }
        return out
    }

    /// Rasterises the cached-bitmap drawing at one exact pixel size,
    /// mapping rasteriser failures to the catalog error surface.
    static func rasterizeCached(
        _ svg: Data,
        svgRasterizer: any SVGRasterizer,
        asset: String,
        filename: String,
        width: UInt32,
        height: UInt32
    ) throws -> Data {
        do {
            return try svgRasterizer.rasterize(svgData: svg, pixelWidth: width, pixelHeight: height)
        } catch {
            throw XCAssetCompilerError.svgRasterizationFailed(
                asset: asset, filename: filename, underlying: String(describing: error))
        }
    }
}
