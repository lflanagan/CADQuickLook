import SceneKit
import simd

extension SCNView {
    /// SceneKit hit tests take native view coordinates. The CAD projector
    /// and SpriteKit overlay both use a bottom-left origin.
    func cadScreenPoint(_ point: CGPoint) -> CGPoint {
        #if os(iOS)
        CGPoint(x: point.x, y: bounds.height - point.y)
        #else
        point
        #endif
    }

    /// Projects through the camera node's *model* transform rather than
    /// SCNView.projectPoint, which reads the renderer's last-drawn state and so
    /// lags one frame behind while the camera moves.
    var cadProjector: CADScreenProjector? {
        guard let camera = pointOfView, let cameraGeometry = camera.camera,
              bounds.width > 0, bounds.height > 0 else { return nil }
        return CADScreenProjector(
            view: simd_inverse(camera.simdWorldTransform),
            projection: simd_float4x4(cameraGeometry.projectionTransform(withViewportSize: bounds.size)),
            size: bounds.size
        )
    }
}

extension CADModelAsset {
    func edgePoints(index: Int) -> [SCNVector3] {
        guard edges.indices.contains(index) else { return [] }
        let edge = edges[index]
        let first = Int(edge.firstPoint)
        let count = Int(edge.pointCount)
        guard count > 1, first + count <= polylinePoints.count else { return [] }
        return polylinePoints[first..<(first + count)].map(\.sceneVector)
    }
}

enum CADSelectionMode: String, CaseIterable {
    case automatic, edges, vertices, faces
}

/// The same vertex, edge and face priority for touch, mouse and Quick Look.
struct CADPicker {
    let asset: CADModelAsset
    let displayOptions: CADDisplayOptions
    let depthTolerance: Float
    var mode: CADSelectionMode = .automatic
    var vertexRadius: CGFloat = 9
    var edgeRadius: CGFloat = 4

    @MainActor
    func target(in view: SCNView, at point: CGPoint) -> SmartSelectionTarget? {
        guard !asset.isMesh, let projector = view.cadProjector else { return nil }
        let screenPoint = view.cadScreenPoint(point)
        // Only the front surface is used for occlusion and face selection.
        // A drawing has no surfaces, so skip the mesh hit test altogether.
        let faceHit = asset.isPlanar ? nil : view.hitTest(point, options: [
            .categoryBitMask: 1,
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: false,
            .backFaceCulling: false,
            .boundingBoxOnly: false
        ]).first
        let visibleDepth = faceHit.flatMap { projector.project($0.worldCoordinates.simdVector)?.depth }
        if asset.isPlanar, mode == .automatic {
            return drawingTarget(at: screenPoint, projector: projector)
        }
        if mode == .automatic || mode == .vertices,
           let vertex = nearestVertex(to: screenPoint, noFartherThan: visibleDepth, projector: projector)?.target {
            return vertex
        }
        if mode == .automatic || mode == .edges,
           let edge = nearestEdge(to: screenPoint, noFartherThan: visibleDepth, projector: projector) { return edge }
        guard mode == .automatic || mode == .faces, let faceHit,
              let triangle = asset.triangleIndex(element: faceHit.geometryIndex, primitive: faceHit.faceIndex)
        else { return nil }
        return .face(index: Int(asset.triangles[triangle].faceIndex), position: faceHit.worldCoordinates)
    }

    /// Drawing dashes are often shorter on screen than the vertex snap circle,
    /// so a vertex-first rule would never let their middles through. With a
    /// line under the pointer, an end point only wins within a third of that
    /// line's screen length, which leaves the middle third to the line.
    private func drawingTarget(at screenPoint: CGPoint, projector: CADScreenProjector) -> SmartSelectionTarget? {
        let vertex = nearestVertex(to: screenPoint, noFartherThan: nil, projector: projector)
        let edge = nearestEdge(to: screenPoint, noFartherThan: nil, projector: projector)
        guard let vertex else { return edge }
        guard let edge, case .edge(let index, _) = edge else { return vertex.target }
        let capture = min(vertexRadius, screenLength(ofEdge: index, projector: projector) / 3)
        return vertex.distance <= capture ? vertex.target : edge
    }

    private func nearestVertex(
        to screenPoint: CGPoint,
        noFartherThan visibleDepth: Float?,
        projector: CADScreenProjector
    ) -> (target: SmartSelectionTarget, distance: CGFloat)? {
        let tolerance = depthTolerance
        var bestDistance = vertexRadius
        var best: SmartSelectionTarget?
        for (index, vertex) in asset.topologicalVertices.enumerated() {
            guard let projected = projector.project(vertex.simdVector) else { continue }
            if let visibleDepth, projected.depth > visibleDepth + tolerance { continue }
            let distance = hypot(projected.point.x - screenPoint.x, projected.point.y - screenPoint.y)
            guard distance < bestDistance else { continue }
            bestDistance = distance
            best = .vertex(index: index, position: vertex)
        }
        return best.map { ($0, bestDistance) }
    }

    /// Screen length of an edge, measured only until it exceeds
    /// `3 * vertexRadius`: past that the caller's capture radius is
    /// `vertexRadius` whatever the rest adds.
    private func screenLength(ofEdge index: Int, projector: CADScreenProjector) -> CGFloat {
        let edge = asset.edges[index]
        let points = asset.polylineSimd
        let first = Int(edge.firstPoint)
        let count = Int(edge.pointCount)
        guard count > 1, first + count <= points.count else { return 0 }
        var length: CGFloat = 0
        var previous = projector.project(points[first])?.point
        for offset in (first + 1)..<(first + count) {
            let next = projector.project(points[offset])?.point
            if let previous, let next { length += hypot(next.x - previous.x, next.y - previous.y) }
            if length > 3 * vertexRadius { return length }
            previous = next
        }
        return length
    }

    private func nearestEdge(
        to screenPoint: CGPoint,
        noFartherThan visibleDepth: Float?,
        projector: CADScreenProjector
    ) -> SmartSelectionTarget? {
        let tolerance = depthTolerance
        var bestDistance = CGFloat.greatestFiniteMagnitude
        var bestEdge: Int?
        var bestPoint = SCNVector3Zero
        let points = asset.polylineSimd

        let skipsTangent = displayOptions.tangentEdges == .removed
        for (edgeIndex, edge) in asset.edges.enumerated() {
            // Seams and degenerated edges aren't drawn, so they don't snap.
            if edge.isHidden != 0 { continue }
            if skipsTangent, edge.isTangent != 0 { continue }
            let first = Int(edge.firstPoint)
            let count = Int(edge.pointCount)
            guard count > 1, first + count <= points.count else { continue }
            // Adjacent segments share an endpoint. Project each point once.
            var previous = projector.project(points[first])
            for index in (first + 1)..<(first + count) {
                let worldA = points[index - 1]
                let worldB = points[index]
                let next = projector.project(worldB)
                defer { previous = next }
                guard let projectedA = previous, let projectedB = next else { continue }
                let radius = min(edgeRadius, bestDistance)
                guard screenPoint.x >= min(projectedA.point.x, projectedB.point.x) - radius,
                      screenPoint.x <= max(projectedA.point.x, projectedB.point.x) + radius,
                      screenPoint.y >= min(projectedA.point.y, projectedB.point.y) - radius,
                      screenPoint.y <= max(projectedA.point.y, projectedB.point.y) + radius else { continue }
                let result = distance(from: screenPoint, toSegmentFrom: projectedA.point, to: projectedB.point)
                let projectedDepth = projectedA.depth + (projectedB.depth - projectedA.depth) * Float(result.fraction)
                if let visibleDepth, projectedDepth > visibleDepth + tolerance { continue }
                if result.distance < bestDistance {
                    bestDistance = result.distance
                    bestEdge = edgeIndex
                    bestPoint = SCNVector3(simd_mix(worldA, worldB, SIMD3<Float>(repeating: Float(result.fraction))))
                }
            }
        }
        guard bestDistance <= edgeRadius, let bestEdge else { return nil }
        return .edge(index: bestEdge, position: bestPoint)
    }

    private func distance(from point: CGPoint, toSegmentFrom a: CGPoint, to b: CGPoint) -> (distance: CGFloat, fraction: CGFloat) {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return (hypot(point.x - a.x, point.y - a.y), 0) }
        let fraction = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        let closest = CGPoint(x: a.x + fraction * dx, y: a.y + fraction * dy)
        return (hypot(point.x - closest.x, point.y - closest.y), fraction)
    }
}
