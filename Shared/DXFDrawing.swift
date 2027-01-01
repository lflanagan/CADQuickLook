#if os(iOS)
import UIKit
#else
import AppKit
#endif
import Foundation
import simd

/// A 2D curve from a DXF drawing, sampled to a polyline in drawing units.
struct DXFEdge {
    var points: [SIMD2<Double>]
    /// True for CIRCLE/ARC entities (and 2-vertex bulge circles) so the viewer
    /// can report a diameter.
    var isCircular: Bool
    var diameter: Double
    /// Analytic length where the entity has one (lines, arcs, bulge
    /// polylines); polyline length otherwise.
    var length: Double
    /// Resolved layer/entity colour (RGB 0...1), nil for the default.
    var color: SIMD3<Float>? = nil
}

/// A TEXT/MTEXT entity, in drawing units.
struct DXFText {
    var text: String
    /// Insertion point after alignment: the point the anchor refers to.
    var position: SIMD2<Double>
    /// Cap height.
    var height: Double
    /// Radians, counter-clockwise.
    var rotation: Double
    /// 0 left, 1 centre, 2 right.
    var horizontalAnchor: Int
    /// 0 baseline/bottom, 1 middle, 2 top.
    var verticalAnchor: Int
    var color: SIMD3<Float>? = nil
}

/// Minimal ASCII DXF reader: LINE, CIRCLE, ARC, LWPOLYLINE, POLYLINE/VERTEX,
/// ELLIPSE, SPLINE and INSERT (block references). Text, dimensions and hatches
/// are ignored. Everything is projected onto the XY plane.
struct DXFDrawing {
    private(set) var edges: [DXFEdge] = []
    private(set) var texts: [DXFText] = []
    /// Multiplier from drawing units to millimetres, from $INSUNITS (1 when unset).
    private(set) var unitScaleToMillimeters: Double = 1
    /// Layer name → colour, from the TABLES section.
    private var layerColors: [String: SIMD3<Float>] = [:]
    private static let maximumTexts = 5_000
    /// Each glyph costs several KB of SceneKit geometry, so text is capped by
    /// length as well as count.
    private static let maximumCharactersPerText = 10_000
    private static let maximumTextCharacters = 200_000
    private var textCharacters = 0

    enum ParseError: LocalizedError {
        case unreadable
        case empty
        var errorDescription: String? {
            switch self {
            case .unreadable: "The DXF file could not be read as text."
            case .empty: "The DXF file does not contain any drawable entities."
            }
        }
    }

    private typealias Pair = (code: Int, value: String)
    private struct Entity {
        let type: String
        var pairs: [Pair]
        /// POLYLINE only: its VERTEX records.
        var vertices: [[Pair]] = []

        /// Finite numeric value for a group code (NaN/inf in the file fall back to the default).
        func value(_ code: Int, default fallback: Double = 0) -> Double {
            guard let parsed = pairs.first(where: { $0.code == code }).flatMap({ Double($0.value) }),
                  parsed.isFinite else { return fallback }
            return parsed
        }
        func string(_ code: Int) -> String? { pairs.first { $0.code == code }?.value }
        func values(_ code: Int) -> [Double] {
            pairs.filter { $0.code == code }.compactMap { Double($0.value) }.filter(\.isFinite)
        }
    }
    private struct Block {
        var base: SIMD2<Double>
        var entities: [Entity]
    }

    private var blocks: [String: Block] = [:]

    /// Upper bounds so a malformed or hostile file cannot exhaust memory.
    private static let maximumEdges = 500_000
    private static let maximumPoints = 20_000_000
    /// Entities visited, including block contents once per INSERT, so that
    /// nested inserts of point-less entities (text, unsupported types) cannot
    /// fan out without bound.
    private static let maximumEntityVisits = 2_000_000
    private var pointCount = 0
    private var entityVisits = 0
    /// Blocks being expanded, to skip an INSERT that would recurse into itself.
    private var activeBlocks: Set<String> = []

    /// True once any budget is spent: no further geometry is parsed.
    private var budgetExhausted: Bool {
        edges.count >= Self.maximumEdges || pointCount >= Self.maximumPoints || entityVisits >= Self.maximumEntityVisits
    }

    /// Int conversion that never traps: non-finite values map to the lower bound.
    private static func clampedInt(_ value: Double, _ range: ClosedRange<Int>) -> Int {
        guard value.isFinite else { return range.lowerBound }
        return Int(min(max(value, Double(range.lowerBound)), Double(range.upperBound)))
    }

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ParseError.unreadable
        }
        let pairs = Self.pairs(in: text)
        var index = 0
        var section = ""
        var entities: [Entity] = []

        while index < pairs.count {
            let pair = pairs[index]
            if pair.code == 0, pair.value == "SECTION", index + 1 < pairs.count {
                section = pairs[index + 1].value
                index += 2
                continue
            }
            if pair.code == 0, pair.value == "ENDSEC" {
                section = ""
                index += 1
                continue
            }
            switch section {
            case "HEADER":
                if pair.code == 9, pair.value == "$INSUNITS", index + 1 < pairs.count,
                   let code = Int(pairs[index + 1].value) {
                    unitScaleToMillimeters = Self.unitScale(insunits: code)
                }
                index += 1
            case "TABLES":
                if pair.code == 0, pair.value == "LAYER" {
                    index += 1
                    var name: String?
                    var color: SIMD3<Float>?
                    while index < pairs.count, pairs[index].code != 0 {
                        switch pairs[index].code {
                        case 2: name = pairs[index].value
                        case 62: if color == nil, let aci = Int(pairs[index].value) { color = Self.color(aci: Int(clamping: aci.magnitude)) }
                        case 420: if let rgb = Int(pairs[index].value) { color = Self.color(trueColor: rgb) }
                        default: break
                        }
                        index += 1
                    }
                    if let name, let color { layerColors[name] = color }
                } else {
                    index += 1
                }
            case "BLOCKS":
                if pair.code == 0, pair.value == "BLOCK" {
                    index += 1
                    var name = ""
                    var base = SIMD2<Double>(0, 0)
                    while index < pairs.count, pairs[index].code != 0 {
                        switch pairs[index].code {
                        case 2: name = pairs[index].value
                        case 10: base.x = Double(pairs[index].value) ?? 0
                        case 20: base.y = Double(pairs[index].value) ?? 0
                        default: break
                        }
                        index += 1
                    }
                    var blockEntities: [Entity] = []
                    while index < pairs.count, !(pairs[index].code == 0 && pairs[index].value == "ENDBLK") {
                        if let entity = Self.readEntity(pairs, &index) {
                            blockEntities.append(entity)
                        } else {
                            index += 1
                        }
                    }
                    blocks[name] = Block(base: base, entities: blockEntities)
                } else {
                    index += 1
                }
            case "ENTITIES":
                if let entity = Self.readEntity(pairs, &index) {
                    entities.append(entity)
                } else {
                    index += 1
                }
            default:
                index += 1
            }
        }

        for entity in entities {
            append(entity, transform: .identity, depth: 0)
        }
        guard !edges.isEmpty else { throw ParseError.empty }
    }

    // MARK: - Tokenizing

    private static func pairs(in text: String) -> [Pair] {
        var result: [Pair] = []
        var pendingCode: Int?
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let code = pendingCode {
                result.append((code, trimmed))
                pendingCode = nil
            } else {
                pendingCode = Int(trimmed)
            }
        }
        return result
    }

    /// Reads one entity starting at a `0` pair; POLYLINE consumes its VERTEX
    /// records through SEQEND. Returns nil if `index` is not at an entity start.
    private static func readEntity(_ pairs: [Pair], _ index: inout Int) -> Entity? {
        guard index < pairs.count, pairs[index].code == 0 else { return nil }
        var entity = Entity(type: pairs[index].value, pairs: [])
        index += 1
        while index < pairs.count, pairs[index].code != 0 {
            entity.pairs.append(pairs[index])
            index += 1
        }
        if entity.type == "POLYLINE" {
            while index < pairs.count, pairs[index].code == 0, pairs[index].value == "VERTEX" {
                index += 1
                var vertex: [Pair] = []
                while index < pairs.count, pairs[index].code != 0 {
                    vertex.append(pairs[index])
                    index += 1
                }
                entity.vertices.append(vertex)
            }
            if index < pairs.count, pairs[index].code == 0, pairs[index].value == "SEQEND" {
                index += 1
                while index < pairs.count, pairs[index].code != 0 { index += 1 }
            }
        }
        return entity
    }

    private static func unitScale(insunits: Int) -> Double {
        switch insunits {
        case 1: 25.4            // inches
        case 2: 304.8           // feet
        case 3: 1_609_344       // miles
        case 4: 1               // millimetres
        case 5: 10              // centimetres
        case 6: 1_000           // metres
        case 7: 1_000_000       // kilometres
        case 8: 0.0000254       // microinches
        case 9: 0.0254          // mils
        case 10: 914.4          // yards
        case 11: 1e-7           // angstroms
        case 12: 1e-6           // nanometres
        case 13: 0.001          // microns
        case 14: 100            // decimetres
        case 15: 10_000         // decametres
        case 16: 100_000        // hectometres
        case 17: 1e12           // gigametres
        default: 1
        }
    }

    // MARK: - Entities → edges

    private struct Transform {
        var origin = SIMD2<Double>(0, 0)
        var scale = SIMD2<Double>(1, 1)
        var rotation = 0.0
        var base = SIMD2<Double>(0, 0)
        /// Colour of the enclosing INSERT, for BYBLOCK entities and layer "0"
        /// inside blocks.
        var blockColor: SIMD3<Float>?
        static let identity = Transform()

        func apply(_ p: SIMD2<Double>) -> SIMD2<Double> {
            let scaled = (p - base) * scale
            let c = cos(rotation), s = sin(rotation)
            return origin + SIMD2<Double>(scaled.x * c - scaled.y * s, scaled.x * s + scaled.y * c)
        }
        var lengthScale: Double { sqrt(abs(scale.x * scale.y)) }
        var isUniform: Bool { abs(abs(scale.x) - abs(scale.y)) < 1e-9 }
    }

    /// Entity colour: true colour (420), else ACI (62): 0 = BYBLOCK, 256 or
    /// absent = BYLAYER (layer "0" inside a block also takes the block's colour).
    private func color(of entity: Entity, transform: Transform) -> SIMD3<Float>? {
        if let rgb = entity.string(420).flatMap(Int.init) { return Self.color(trueColor: rgb) }
        let aci = entity.string(62).flatMap(Int.init) ?? 256
        if aci == 0 { return transform.blockColor }
        if aci > 0, aci < 256 { return Self.color(aci: aci) }
        let layer = entity.string(8) ?? "0"
        if layer == "0", let blockColor = transform.blockColor { return blockColor }
        return layerColors[layer]
    }

    private mutating func append(_ entity: Entity, transform: Transform, depth: Int) {
        // Budget against block-reference fan-out (a block inserting itself N times
        // is N^depth entities) and absurd sample counts.
        guard !budgetExhausted else { return }
        entityVisits += 1
        // Entities with a flipped extrusion direction (OCS Z = -1) are mirrored in X.
        let mirrored = entity.value(230, default: 1) < 0
        let entityColor = color(of: entity, transform: transform)
        // Points the budget still allows; generators stop once they reach it.
        let pointLimit = Self.maximumPoints - pointCount
        func emit(_ points: [SIMD2<Double>], circular: Bool = false, diameter: Double = 0, length: Double? = nil) {
            let remaining = Self.maximumPoints - pointCount
            guard edges.count < Self.maximumEdges, points.count > 1, remaining > 1 else { return }
            // Keep what fits in the point budget; a cut-off edge spends it all.
            let truncated = points.count > remaining
            let kept = points.prefix(remaining)
            guard kept.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
            let mapped = kept.map { transform.apply(mirrored ? SIMD2<Double>(-$0.x, $0.y) : $0) }
            let polylineLength = zip(mapped, mapped.dropFirst()).reduce(0.0) { $0 + simd_length($1.1 - $1.0) }
            let exact = truncated ? polylineLength : ((length.map { $0 * transform.lengthScale }) ?? polylineLength)
            guard mapped.allSatisfy({ $0.x.isFinite && $0.y.isFinite }), exact.isFinite else { return }
            let keepCircular = circular && !truncated && transform.isUniform
            pointCount = truncated ? Self.maximumPoints : pointCount + mapped.count
            edges.append(DXFEdge(
                points: mapped,
                isCircular: keepCircular,
                diameter: keepCircular ? diameter * transform.lengthScale : 0,
                length: exact,
                color: entityColor
            ))
        }

        switch entity.type {
        case "LINE":
            let a = SIMD2<Double>(entity.value(10), entity.value(20))
            let b = SIMD2<Double>(entity.value(11), entity.value(21))
            emit([a, b], length: simd_length(b - a))

        case "CIRCLE":
            let center = SIMD2<Double>(entity.value(10), entity.value(20))
            let radius = entity.value(40)
            emit(Self.arcPoints(center: center, radius: radius, start: 0, sweep: 2 * .pi),
                 circular: true, diameter: radius * 2, length: 2 * .pi * radius)

        case "ARC":
            let center = SIMD2<Double>(entity.value(10), entity.value(20))
            let radius = entity.value(40)
            let start = entity.value(50) * .pi / 180
            var end = entity.value(51) * .pi / 180
            if end <= start { end += 2 * .pi }
            // Angles near 1e300 swamp the 2π correction; keep the sweep a real arc.
            let sweep = min(max(end - start, 0), 2 * .pi)
            emit(Self.arcPoints(center: center, radius: radius, start: start, sweep: sweep),
                 circular: true, diameter: radius * 2, length: radius * sweep)

        case "LWPOLYLINE":
            var vertices: [(SIMD2<Double>, Double)] = []
            var current: SIMD2<Double>?
            for pair in entity.pairs {
                switch pair.code {
                case 10:
                    if let current { vertices.append((current, 0)) }
                    current = SIMD2<Double>(Double(pair.value) ?? 0, 0)
                case 20:
                    current?.y = Double(pair.value) ?? 0
                case 42:
                    if let point = current {
                        vertices.append((point, Double(pair.value) ?? 0))
                        current = nil
                    }
                default: break
                }
            }
            if let current { vertices.append((current, 0)) }
            let closed = (Self.clampedInt(entity.value(70), 0...Int(Int32.max)) & 1) != 0
            Self.appendPolyline(vertices, closed: closed, limit: pointLimit,
                                edgeLimit: Self.maximumEdges - edges.count, emit: emit)

        case "POLYLINE":
            let vertices: [(SIMD2<Double>, Double)] = entity.vertices.compactMap { vertex in
                let x = vertex.first { $0.code == 10 }.flatMap { Double($0.value) }
                let y = vertex.first { $0.code == 20 }.flatMap { Double($0.value) }
                let bulge = vertex.first { $0.code == 42 }.flatMap { Double($0.value) } ?? 0
                let flags = vertex.first { $0.code == 70 }.flatMap { Double($0.value) }.map { Self.clampedInt($0, 0...Int(Int32.max)) } ?? 0
                // Skip spline frame control points (bit 4) — the fit vertices (bit 8) follow.
                guard let x, let y, flags & 16 == 0 else { return nil }
                return (SIMD2<Double>(x, y), bulge)
            }
            let closed = (Self.clampedInt(entity.value(70), 0...Int(Int32.max)) & 1) != 0
            Self.appendPolyline(vertices, closed: closed, limit: pointLimit,
                                edgeLimit: Self.maximumEdges - edges.count, emit: emit)

        case "ELLIPSE":
            let center = SIMD2<Double>(entity.value(10), entity.value(20))
            let major = SIMD2<Double>(entity.value(11), entity.value(21))
            let ratio = entity.value(40, default: 1)
            let start = entity.value(41)
            var end = entity.value(42, default: 2 * .pi)
            if end <= start { end += 2 * .pi }
            end = min(end, start + 2 * .pi)
            let minor = SIMD2<Double>(-major.y, major.x) * ratio
            let steps = Self.clampedInt(ceil((end - start) / (2 * .pi) * 128), 16...720)
            let points = (0...steps).map { i -> SIMD2<Double> in
                let t = start + (end - start) * Double(i) / Double(steps)
                return center + major * cos(t) + minor * sin(t)
            }
            emit(points)

        case "SPLINE":
            emit(Self.splinePoints(entity, limit: pointLimit))

        case "INSERT":
            guard depth < 8, let name = entity.string(2), let block = blocks[name],
                  !activeBlocks.contains(name) else { return }
            activeBlocks.insert(name)
            defer { activeBlocks.remove(name) }
            var nested = Transform()
            nested.base = block.base
            nested.origin = SIMD2<Double>(entity.value(10), entity.value(20))
            nested.scale = SIMD2<Double>(entity.value(41, default: 1), entity.value(42, default: 1))
            nested.rotation = entity.value(50) * .pi / 180
            // Compose with the enclosing transform by mapping through both.
            let outer = transform
            var composed = Transform()
            composed.origin = outer.apply(nested.origin)
            composed.scale = nested.scale * outer.scale
            composed.rotation = nested.rotation + outer.rotation
            composed.base = block.base
            composed.blockColor = entityColor ?? transform.blockColor
            for child in block.entities {
                guard !budgetExhausted else { break }
                append(child, transform: composed, depth: depth + 1)
            }

        case "DIMENSION":
            // A dimension's lines, arrows and text live in its anonymous block
            // (*D12), already in drawing coordinates.
            guard depth < 8, let name = entity.string(2), let block = blocks[name],
                  !activeBlocks.contains(name) else { return }
            activeBlocks.insert(name)
            defer { activeBlocks.remove(name) }
            var composed = transform
            composed.blockColor = entityColor ?? transform.blockColor
            for child in block.entities {
                guard !budgetExhausted else { break }
                append(child, transform: composed, depth: depth + 1)
            }

        case "TEXT", "ATTRIB":
            appendText(entity, transform: transform, mirrored: mirrored, color: entityColor)

        case "MTEXT":
            appendMText(entity, transform: transform, color: entityColor)

        case "HATCH":
            for loop in Self.hatchBoundaries(entity, limit: pointLimit) {
                emit(loop)
            }

        default:
            break
        }
    }

    // MARK: - Text

    private mutating func appendText(_ entity: Entity, transform: Transform, mirrored: Bool, color: SIMD3<Float>?) {
        guard texts.count < Self.maximumTexts, let raw = entity.string(1), !raw.isEmpty,
              let text = limitedText(raw) else { return }
        let height = entity.value(40) * transform.lengthScale
        guard height > 0, height.isFinite else { return }
        let horizontal = Self.clampedInt(entity.value(72), Int(Int32.min)...Int(Int32.max))
        let vertical = Self.clampedInt(entity.value(73), Int(Int32.min)...Int(Int32.max))
        // Left-baseline text anchors at 10/20; every other justification at 11/21.
        let aligned = horizontal != 0 || vertical != 0
        var point = aligned
            ? SIMD2<Double>(entity.value(11), entity.value(21))
            : SIMD2<Double>(entity.value(10), entity.value(20))
        if mirrored { point.x = -point.x }
        let anchorH: Int = switch horizontal {
        case 1, 4: 1        // centre, middle
        case 2: 2           // right
        case 3, 5: 1        // aligned / fit: treat as centred between the points
        default: 0
        }
        let anchorV: Int = switch vertical {
        case 2: 1           // middle
        case 3: 2           // top
        default: 0          // baseline / bottom
        }
        textCharacters += text.count
        texts.append(DXFText(
            text: text,
            position: transform.apply(point),
            height: height,
            rotation: entity.value(50) * .pi / 180 + transform.rotation,
            horizontalAnchor: anchorH,
            verticalAnchor: anchorV,
            color: color
        ))
    }

    private mutating func appendMText(_ entity: Entity, transform: Transform, color: SIMD3<Float>?) {
        guard texts.count < Self.maximumTexts, textCharacters < Self.maximumTextCharacters else { return }
        // Long MTEXT is split into 250-character chunks in code 3, then code 1.
        // Stop joining once there is more raw text than could be displayed.
        let rawLimit = Self.maximumCharactersPerText * 4
        var raw = ""
        for pair in entity.pairs where pair.code == 3 {
            guard raw.utf8.count < rawLimit else { break }
            raw += pair.value
        }
        if raw.utf8.count < rawLimit { raw += entity.string(1) ?? "" }
        guard let text = limitedText(raw), !text.isEmpty else { return }
        let height = entity.value(40) * transform.lengthScale
        guard height > 0, height.isFinite else { return }
        let attachment = Self.clampedInt(entity.value(71, default: 1), 1...9)
        let anchorH = (attachment - 1) % 3          // 0 left, 1 centre, 2 right
        let row = (attachment - 1) / 3               // 0 top, 1 middle, 2 bottom
        let anchorV = row == 0 ? 2 : (row == 1 ? 1 : 0)
        // Rotation: the X-axis direction vector (11/21) wins over code 50.
        var rotation = entity.value(50) * .pi / 180
        let axis = SIMD2<Double>(entity.value(11), entity.value(21))
        if simd_length(axis) > 1e-9 { rotation = atan2(axis.y, axis.x) }
        textCharacters += text.count
        texts.append(DXFText(
            text: text,
            position: transform.apply(SIMD2<Double>(entity.value(10), entity.value(20))),
            height: height,
            rotation: rotation + transform.rotation,
            horizontalAnchor: anchorH,
            verticalAnchor: anchorV,
            color: color
        ))
    }

    /// Display text for `raw`, cut to the per-text and remaining total
    /// character budgets; nil once the total budget is spent.
    private func limitedText(_ raw: String) -> String? {
        let allowed = min(Self.maximumCharactersPerText, Self.maximumTextCharacters - textCharacters)
        guard allowed > 0 else { return nil }
        // Formatting codes shrink the text, so only bound the raw input loosely.
        var text = Self.plainText(String(raw.prefix(Self.maximumCharactersPerText * 4)))
        if text.count > allowed { text = String(text.prefix(allowed)) }
        return text
    }

    /// Strips MTEXT inline formatting (\P paragraph, \f font, \H height, {}
    /// groups, %%c diameter...) down to displayable text.
    private static func plainText(_ raw: String) -> String {
        var result = ""
        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]
            if character == "\\", raw.index(after: index) < raw.endIndex {
                let code = raw[raw.index(after: index)]
                index = raw.index(index, offsetBy: 2)
                switch code {
                case "P": result += "\n"
                case "~": result += " "
                case "\\", "{", "}": result.append(code)
                case "f", "F", "H", "W", "C", "T", "Q", "A", "p", "L", "l", "O", "o", "K", "k", "S":
                    // Parameterised codes run to the next ';' (\S stacked text keeps its content).
                    if let end = raw[index...].firstIndex(of: ";") {
                        if code == "S" {
                            result += raw[index..<end].replacingOccurrences(of: "^", with: "/").replacingOccurrences(of: "#", with: "/")
                        }
                        index = raw.index(after: end)
                    }
                default: break
                }
                continue
            }
            if character == "{" || character == "}" {
                index = raw.index(after: index)
                continue
            }
            if character == "%", raw.distance(from: index, to: raw.endIndex) >= 3, raw[raw.index(after: index)] == "%" {
                let code = raw[raw.index(index, offsetBy: 2)]
                index = raw.index(index, offsetBy: 3)
                switch code {
                case "c", "C": result += "⌀"
                case "d", "D": result += "°"
                case "p", "P": result += "±"
                case "%": result += "%"
                default: break
                }
                continue
            }
            result.append(character)
            index = raw.index(after: index)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Hatch

    /// Boundary loops of a HATCH as polylines (no fill), stopping once about
    /// `limit` points have been produced.
    private static func hatchBoundaries(_ entity: Entity, limit: Int) -> [[SIMD2<Double>]] {
        var loops: [[SIMD2<Double>]] = []
        var total = 0
        let pairs = entity.pairs
        var i = 0
        func next(_ code: Int) -> Double? {
            while i < pairs.count {
                let pair = pairs[i]
                i += 1
                if pair.code == code { return Double(pair.value) }
            }
            return nil
        }
        // Skip to the boundary-path count.
        guard let pathCount = next(91) else { return [] }
        paths: for _ in 0..<clampedInt(pathCount, 0...10_000) {
            guard total < limit, let flags = next(92) else { break }
            let isPolyline = clampedInt(flags, 0...Int(Int32.max)) & 2 != 0
            if isPolyline {
                let hasBulge = (next(72) ?? 0) != 0
                guard let count = next(93) else { break }
                var vertices: [(SIMD2<Double>, Double)] = []
                for _ in 0..<clampedInt(count, 0...100_000) {
                    guard let x = next(10), let y = next(20) else { break }
                    let bulge = hasBulge ? (next(42) ?? 0) : 0
                    vertices.append((SIMD2<Double>(x, y), bulge))
                }
                var points: [SIMD2<Double>] = []
                for (index, (a, bulge)) in vertices.enumerated() {
                    if total + points.count >= limit {
                        loops.append(points)
                        break paths
                    }
                    let b = vertices[(index + 1) % vertices.count].0
                    if abs(bulge) < 1e-12 || simd_length(b - a) == 0 {
                        points.append(a)
                    } else {
                        let theta = 4 * atan(bulge)
                        let chord = simd_length(b - a)
                        let radius = chord / (2 * sin(abs(theta) / 2))
                        let midpoint = (a + b) / 2
                        let normal = SIMD2<Double>(-(b.y - a.y), b.x - a.x) / chord
                        let sagitta = abs(bulge) * chord / 2
                        let center = midpoint + normal * (radius - sagitta) * (bulge > 0 ? 1 : -1)
                        points.append(contentsOf: arcPoints(center: center, radius: radius,
                                                            start: atan2(a.y - center.y, a.x - center.x), sweep: theta).dropLast())
                    }
                }
                if let first = points.first { points.append(first) }
                total += points.count
                loops.append(points)
            } else {
                guard let edgeCount = next(93) else { break }
                var points: [SIMD2<Double>] = []
                for _ in 0..<clampedInt(edgeCount, 0...100_000) {
                    if total + points.count >= limit {
                        if points.count > 1 { loops.append(points) }
                        break paths
                    }
                    guard let type = next(72) else { break }
                    switch clampedInt(type, 0...255) {
                    case 1:
                        guard let x0 = next(10), let y0 = next(20), let x1 = next(11), let y1 = next(21) else { break }
                        points.append(SIMD2<Double>(x0, y0))
                        points.append(SIMD2<Double>(x1, y1))
                    case 2:
                        guard let cx = next(10), let cy = next(20), let radius = next(40),
                              let start = next(50), let end = next(51) else { break }
                        let ccw = (next(73) ?? 1) != 0
                        var sweep = (end - start) * .pi / 180
                        if sweep <= 0 { sweep += 2 * .pi }
                        if !ccw { sweep = -sweep }
                        points.append(contentsOf: arcPoints(center: SIMD2<Double>(cx, cy), radius: radius,
                                                            start: start * .pi / 180, sweep: sweep))
                    case 3:
                        guard let cx = next(10), let cy = next(20), let mx = next(11), let my = next(21),
                              let ratio = next(40), let start = next(50), let end = next(51) else { break }
                        let ccw = (next(73) ?? 1) != 0
                        let major = SIMD2<Double>(mx, my)
                        let minor = SIMD2<Double>(-major.y, major.x) * ratio
                        var sweep = (end - start) * .pi / 180
                        if sweep <= 0 { sweep += 2 * .pi }
                        if !ccw { sweep = -sweep }
                        sweep = min(max(sweep, -2 * .pi), 2 * .pi)
                        let steps = clampedInt(abs(sweep) / (.pi / 24), 8...720)
                        for step in 0...steps {
                            let t = start * .pi / 180 + sweep * Double(step) / Double(steps)
                            points.append(SIMD2<Double>(cx, cy) + major * cos(t) + minor * sin(t))
                        }
                    case 4:
                        // Spline edge: degree, rational, periodic, knot count, control count, then knots/controls.
                        _ = next(94); _ = next(73); _ = next(74)
                        let knotCount = clampedInt(next(95) ?? 0, 0...100_000)
                        let controlCount = clampedInt(next(96) ?? 0, 0...100_000)
                        for _ in 0..<knotCount { _ = next(40) }
                        for _ in 0..<controlCount {
                            guard let x = next(10), let y = next(20) else { break }
                            points.append(SIMD2<Double>(x, y))
                        }
                    default:
                        break
                    }
                }
                total += points.count
                if points.count > 1 { loops.append(points) }
            }
            // Skip this path's source-boundary object handles.
            if let count = next(97) { for _ in 0..<clampedInt(count, 0...100_000) { _ = next(330) } }
        }
        return loops
    }

    // MARK: - Colours

    private static func color(trueColor rgb: Int) -> SIMD3<Float> {
        SIMD3<Float>(Float((rgb >> 16) & 0xFF), Float((rgb >> 8) & 0xFF), Float(rgb & 0xFF)) / 255
    }

    /// AutoCAD Color Index → RGB. 7 is "white/black" (foreground), drawn white here.
    private static func color(aci: Int) -> SIMD3<Float>? {
        switch aci {
        case 1: return SIMD3<Float>(1, 0, 0)
        case 2: return SIMD3<Float>(1, 1, 0)
        case 3: return SIMD3<Float>(0, 1, 0)
        case 4: return SIMD3<Float>(0, 1, 1)
        case 5: return SIMD3<Float>(0.25, 0.45, 1)
        case 6: return SIMD3<Float>(1, 0, 1)
        case 7: return nil
        case 8: return SIMD3<Float>(repeating: 0.5)
        case 9: return SIMD3<Float>(repeating: 0.75)
        case 10...249:
            let group = (aci - 10) / 10
            let step = (aci - 10) % 10
            let hue = Double(group) * 15 / 360
            let value = [1.0, 0.65, 0.5, 0.35, 0.2][step / 2]
            let saturation = step % 2 == 0 ? 1.0 : 0.5
            #if os(iOS)
            let color = UIColor(hue: hue, saturation: saturation, brightness: value, alpha: 1)
            var red, green, blue: CGFloat
            (red, green, blue) = (0, 0, 0)
            color.getRed(&red, green: &green, blue: &blue, alpha: nil)
            return SIMD3(Float(red), Float(green), Float(blue))
            #else
            let color = NSColor(calibratedHue: hue, saturation: saturation, brightness: value, alpha: 1)
            return SIMD3<Float>(Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent))
            #endif
        case 250...255:
            return SIMD3<Float>(repeating: Float(0.2 + 0.16 * Double(aci - 250)))
        default:
            return nil
        }
    }

    /// Keep the sides of an outline individually selectable, including its closing side.
    private static func appendPolyline(
        _ vertices: [(SIMD2<Double>, Double)],
        closed: Bool,
        limit: Int,
        edgeLimit: Int,
        emit: ([SIMD2<Double>], Bool, Double, Double?) -> Void
    ) {
        guard vertices.count > 1 else { return }
        // A closed two-vertex polyline with unit bulges is how many exporters write a full circle.
        if closed, vertices.count == 2, abs(abs(vertices[0].1) - 1) < 1e-6, abs(abs(vertices[1].1) - 1) < 1e-6 {
            let a = vertices[0].0, b = vertices[1].0
            let center = (a + b) / 2
            let radius = simd_length(b - a) / 2
            emit(Self.arcPoints(center: center, radius: radius, start: atan2(a.y - center.y, a.x - center.x), sweep: 2 * .pi),
                 true, radius * 2, 2 * .pi * radius)
            return
        }
        var remaining = limit
        let count = closed ? vertices.count : vertices.count - 1
        for i in 0..<min(count, edgeLimit) {
            guard remaining >= 2 else { break }
            let (a, bulge) = vertices[i]
            let b = vertices[(i + 1) % vertices.count].0
            if abs(bulge) < 1e-12 {
                guard a != b else { continue }
                emit([a, b], false, 0, simd_length(b - a))
                remaining -= 2
            } else {
                let theta = 4 * atan(bulge)
                let chord = simd_length(b - a)
                guard chord > 0 else { continue }
                let radius = chord / (2 * sin(abs(theta) / 2))
                let midpoint = (a + b) / 2
                let normal = SIMD2<Double>(-(b.y - a.y), b.x - a.x) / chord
                let sagitta = abs(bulge) * chord / 2
                let center = midpoint + normal * (radius - sagitta) * (bulge > 0 ? 1 : -1)
                let start = atan2(a.y - center.y, a.x - center.x)
                let arc = Self.arcPoints(center: center, radius: radius, start: start, sweep: theta)
                emit(arc, true, radius * 2, radius * abs(theta))
                remaining -= arc.count
            }
        }
    }

    private static func arcPoints(center: SIMD2<Double>, radius: Double, start: Double, sweep: Double) -> [SIMD2<Double>] {
        guard radius.isFinite, sweep.isFinite, start.isFinite else { return [] }
        let steps = clampedInt(ceil(abs(sweep) / (2 * .pi) * 128), 8...720)
        return (0...steps).map { i in
            let angle = start + sweep * Double(i) / Double(steps)
            return center + SIMD2<Double>(cos(angle), sin(angle)) * radius
        }
    }

    /// Evaluates a NURBS spline from its control points and knots; falls back
    /// to the fit points when no control data is present.
    private static func splinePoints(_ entity: Entity, limit: Int) -> [SIMD2<Double>] {
        guard limit > 1 else { return [] }
        let degree = Self.clampedInt(entity.value(71, default: 3), 1...11)
        let knots = entity.values(40)
        let xs = entity.values(10), ys = entity.values(20)
        let control = zip(xs, ys).map { SIMD2<Double>($0, $1) }
        var weights = entity.values(41)
        if weights.count != control.count { weights = Array(repeating: 1, count: control.count) }

        guard control.count > degree, knots.count == control.count + degree + 1 else {
            let fx = entity.values(11), fy = entity.values(21)
            return zip(fx, fy).prefix(limit).map { SIMD2<Double>($0, $1) }
        }

        let spans = control.count - degree
        let samples = min(max(16, spans * 12), 20_000)
        let tMin = knots[degree], tMax = knots[control.count]
        // The first `limit` samples when the budget is short (emit would cut them anyway).
        return (0...min(samples, limit - 1)).map { i in
            let t = tMin + (tMax - tMin) * Double(i) / Double(samples)
            return deBoor(t: t, degree: degree, knots: knots, control: control, weights: weights)
        }
    }

    private static func deBoor(t: Double, degree: Int, knots: [Double], control: [SIMD2<Double>], weights: [Double]) -> SIMD2<Double> {
        let n = control.count
        // Knot span: the first k in degree..<n-1 with t < knots[k + 1], else n - 1
        // (binary search over the non-decreasing knots).
        var k = degree, upper = n - 1
        while k < upper {
            let mid = (k + upper) / 2
            if t >= knots[mid + 1] { k = mid + 1 } else { upper = mid }
        }
        var d: [SIMD3<Double>] = (0...degree).map { j in
            let index = k - degree + j
            return SIMD3<Double>(control[index].x * weights[index], control[index].y * weights[index], weights[index])
        }
        for r in 1...degree {
            for j in stride(from: degree, through: r, by: -1) {
                let i = k - degree + j
                let denominator = knots[i + degree - r + 1] - knots[i]
                let alpha = denominator > 0 ? (t - knots[i]) / denominator : 0
                d[j] = d[j - 1] * (1 - alpha) + d[j] * alpha
            }
        }
        let w = d[degree].z == 0 ? 1 : d[degree].z
        return SIMD2<Double>(d[degree].x / w, d[degree].y / w)
    }
}
