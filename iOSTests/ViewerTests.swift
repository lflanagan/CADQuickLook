import SceneKit
import XCTest
@testable import CADQuickLook

/// Wraps the overlay's render delegate and records which selection state each
/// rendered frame carried. It never touches SpriteKit nodes, which belong to
/// the render thread.
private final class OverlayFrameProbe: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let overlay: CADOverlayRenderer
    private let lock = NSLock()
    private var frameCount = 0
    private var lastFrameHadEdge: Bool?

    init(_ overlay: CADOverlayRenderer) {
        self.overlay = overlay
        super.init()
    }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, willRenderScene scene: SCNScene, atTime time: TimeInterval) {
        // Read before forwarding, so the overlay draws this state or a newer one.
        let hasEdge = !overlay.state.get().selectedEdges.isEmpty
        overlay.renderer(renderer, willRenderScene: scene, atTime: time)
        lock.withLock {
            frameCount += 1
            lastFrameHadEdge = hasEdge
        }
    }

    /// Lets frames queued by earlier work drain, so they cannot pass for a
    /// redraw caused by the next tap. Gives up quietly if the view renders
    /// continuously, which is a valid way to keep the highlight current.
    @MainActor
    func waitUntilIdle() async {
        var count = lock.withLock { frameCount }
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(300))
            let latest = lock.withLock { frameCount }
            if latest == count { return }
            count = latest
        }
    }

    @MainActor
    func waitForFrame(edgeSelected: Bool) async -> Bool {
        for _ in 0..<100 {
            if lock.withLock({ lastFrameHadEdge }) == edgeSelected { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

final class ViewerTests: XCTestCase {
    @MainActor
    private func makeViewer(_ model: CADModelAsset, size: CGSize = CGSize(width: 390, height: 700)) throws -> TouchViewer {
        let viewer = TouchViewer(asset: model)
        viewer.frame = CGRect(origin: .zero, size: size)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first(where: { $0.isKeyWindow }))
        window.addSubview(viewer)
        viewer.layoutIfNeeded()
        viewer.configure(options: .default, perspective: false, snap: .top, request: 1)
        _ = viewer.snapshot()
        return viewer
    }

    @MainActor
    func testTapCircularEdgeAndAnchorZoom() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let model = try await CADModelAsset.load(url: file)
        let viewer = try makeViewer(model)
        defer { viewer.removeFromSuperview() }
        let point = SIMD3<Float>(0, 15, 26)
        let pixel = try XCTUnwrap(viewer.cadProjector?.project(point)?.point)
        let touch = CGPoint(x: pixel.x + 1, y: viewer.bounds.height - pixel.y - 3)
        var result: SmartMeasurementResult?
        viewer.measured = { result = $0 }
        viewer.select(at: touch)
        guard case .length(let value) = result?.value else { return XCTFail("Expected a circular edge") }
        XCTAssertEqual(value, CADPreferences.circularMeasure == .diameter ? 30 : 15, accuracy: 0.001)
        viewer.magnify(by: 2, anchor: point)
        let after = try XCTUnwrap(viewer.cadProjector?.project(point)?.point)
        XCTAssertEqual(after.x, pixel.x, accuracy: 0.1)
        XCTAssertEqual(after.y, pixel.y, accuracy: 0.1)
        viewer.select(at: .zero)
        XCTAssertNil(result)
    }

    /// The tap must trigger an on-screen frame. Read the presented pixels
    /// without SCNView.snapshot(), which would force another render.
    @MainActor
    func testStationaryEdgeTapRedrawsHighlight() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let viewer = try makeViewer(try await CADModelAsset.load(url: file))
        defer { viewer.removeFromSuperview() }
        viewer.selectionMode = .edges
        let overlay = try XCTUnwrap(viewer.delegate as? CADOverlayRenderer)
        let probe = OverlayFrameProbe(overlay)
        viewer.delegate = probe
        defer { viewer.delegate = overlay }
        viewer.setNeedsDisplay()
        let appeared = await probe.waitForFrame(edgeSelected: false)
        XCTAssertTrue(appeared, "The initial unselected frame was never drawn")

        // On the bore rim, diagonal so the axis triad does not cover it.
        let offset = 15 / Float(2).squareRoot()
        let pixel = try XCTUnwrap(viewer.cadProjector?.project(SIMD3(offset, offset, 26))?.point)
        let touch = CGPoint(x: pixel.x, y: viewer.bounds.height - pixel.y)
        let camera = try XCTUnwrap(viewer.pointOfView)
        let transform = camera.simdWorldTransform
        let scale = camera.camera?.orthographicScale
        await probe.waitUntilIdle()
        XCTAssertEqual(try orangePixelCount(in: viewer, around: touch), 0)

        viewer.select(at: touch)
        XCTAssertFalse(overlay.state.get().selectedEdges.isEmpty, "The tap should select an edge")
        let drewSelection = await probe.waitForFrame(edgeSelected: true)
        XCTAssertTrue(drewSelection, "Selecting an edge did not render a frame")
        XCTAssertGreaterThan(try orangePixelCount(in: viewer, around: touch), 10)

        await probe.waitUntilIdle()
        viewer.select(at: .zero)
        XCTAssertTrue(overlay.state.get().selectedEdges.isEmpty, "The tap should clear the selection")
        let drewDeselection = await probe.waitForFrame(edgeSelected: false)
        XCTAssertTrue(drewDeselection, "Deselecting did not render a frame")
        XCTAssertEqual(try orangePixelCount(in: viewer, around: touch), 0)

        XCTAssertEqual(camera.simdWorldTransform, transform)
        XCTAssertEqual(camera.camera?.orthographicScale, scale)
    }

    /// Read the last displayed frame, including SpriteKit, without requesting a redraw.
    @MainActor
    private func orangePixelCount(in viewer: UIView, around point: CGPoint) throws -> Int {
        let side = 21
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let half = CGFloat(side) / 2
        let crop = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            viewer.drawHierarchy(in: viewer.bounds.offsetBy(dx: half - point.x, dy: half - point.y),
                                 afterScreenUpdates: false)
        }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(try XCTUnwrap(crop.cgImage), in: CGRect(x: 0, y: 0, width: side, height: side))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        for index in 0..<side * side {
            let red = Int(bytes[index * 4])
            let green = Int(bytes[index * 4 + 1])
            let blue = Int(bytes[index * 4 + 2])
            if red > 180 && red - green > 40 && green - blue > 40 { count += 1 }
        }
        return count
    }

    @MainActor
    func testEdgeFilterAndViewSnap() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let viewer = try makeViewer(try await CADModelAsset.load(url: file))
        defer { viewer.removeFromSuperview() }
        let projector = try XCTUnwrap(viewer.cadProjector)
        let pixel = try XCTUnwrap(projector.project(SIMD3(0, 15, 26))?.point)
        let touch = CGPoint(x: pixel.x, y: viewer.bounds.height - pixel.y - 16)
        var result: SmartMeasurementResult?
        viewer.measured = { result = $0 }
        viewer.selectionMode = .faces
        viewer.select(at: touch)
        XCTAssertEqual(result?.label, "Area")
        viewer.measurements.deselect()
        viewer.selectionMode = .edges
        viewer.select(at: touch)
        XCTAssertEqual(result?.label, CADPreferences.circularMeasure.title)
        viewer.magnify(by: 2)
        let camera = try XCTUnwrap(viewer.pointOfView)
        let scale = camera.camera?.orthographicScale
        viewer.snap(to: .front)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(camera.camera?.orthographicScale, scale)
        let front = CADSceneFactory.cameraOrientation(for: .front)
        XCTAssertEqual(abs(simd_dot(camera.simdOrientation.vector, front.vector)), 1, accuracy: 0.001)
    }

    /// Full bleed: the bars move the view cube only, never the model view or its fit.
    @MainActor
    func testViewCubeFollowsControlInsetsWhileModelFillsView() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let viewer = try makeViewer(try await CADModelAsset.load(url: file))
        defer { viewer.removeFromSuperview() }
        let cube = try XCTUnwrap(viewer.subviews.first { $0 is CADOrientationCubeSceneView })
        let camera = try XCTUnwrap(viewer.pointOfView?.camera)

        func framing() throws -> (scale: Double, origin: CGPoint) {
            let pixel = try XCTUnwrap(viewer.cadProjector?.project(SIMD3<Float>(0, 0, 0))?.point)
            return (camera.orthographicScale, CGPoint(x: pixel.x, y: pixel.y))
        }
        func assertFraming(_ expected: (scale: Double, origin: CGPoint), line: UInt = #line) throws {
            let actual = try framing()
            XCTAssertEqual(actual.scale, expected.scale, accuracy: 1e-6, line: line)
            XCTAssertEqual(actual.origin.x, expected.origin.x, accuracy: 0.01, line: line)
            XCTAssertEqual(actual.origin.y, expected.origin.y, accuracy: 0.01, line: line)
        }
        /// Lays out, checks the cube against the SwiftUI menu's screen rectangle
        /// (top trailing of the safe area, side from the safe size), and returns it.
        func cubeFrame(_ insets: UIEdgeInsets, size: CGSize, line: UInt = #line) -> CGRect {
            viewer.controlInsets = insets
            viewer.frame.size = size
            viewer.layoutIfNeeded()
            let screen = viewer.convert(viewer.bounds, to: nil)
            XCTAssertEqual(screen.size, size, "The bars must not shrink the model view", line: line)
            let safe = screen.inset(by: insets)
            let side = TouchViewer.cubeSide(in: safe.size)
            let frame = cube.convert(cube.bounds, to: nil)
            XCTAssertEqual(frame.minX, safe.maxX - side, accuracy: 0.01, line: line)
            XCTAssertEqual(frame.minY, safe.minY, accuracy: 0.01, line: line)
            XCTAssertEqual(frame.width, side, accuracy: 0.01, line: line)
            XCTAssertEqual(frame.height, side, accuracy: 0.01, line: line)
            XCTAssertTrue(safe.insetBy(dx: -0.01, dy: -0.01).contains(frame), "The cube left the safe area", line: line)
            return frame
        }

        let landscape = CGSize(width: 844, height: 390)
        _ = cubeFrame(UIEdgeInsets(top: 103, left: 0, bottom: 83, right: 0), size: CGSize(width: 390, height: 700))
        let portrait = try framing()

        // Rotate under asymmetric bars. Safe area 765 x 319, so the side is 0.36 * 319.
        let first = cubeFrame(UIEdgeInsets(top: 50, left: 59, bottom: 21, right: 20), size: landscape)
        XCTAssertEqual(first.minX, 709.16, accuracy: 0.01)
        XCTAssertEqual(first.minY, 50, accuracy: 0.01)
        XCTAssertEqual(first.width, 114.84, accuracy: 0.01)
        let rotated = try framing()
        XCTAssertNotEqual(rotated.scale, portrait.scale, accuracy: 1e-3, "Rotating should refit the model")

        // Flip the bars at a fixed size: the cube moves, the camera does not.
        let flipped = cubeFrame(UIEdgeInsets(top: 50, left: 20, bottom: 21, right: 59), size: landscape)
        XCTAssertEqual(flipped.minX, first.minX - 39, accuracy: 0.01)
        try assertFraming(rotated)

        // Fit under the bars, then with none: both frame the model in the full view.
        viewer.configure(options: .default, perspective: false, snap: nil, request: 2)
        try assertFraming(rotated)
        _ = cubeFrame(.zero, size: landscape)
        viewer.configure(options: .default, perspective: false, snap: nil, request: 3)
        try assertFraming(rotated)
    }

    @MainActor
    private func drawing(_ entities: String) async throws -> CADModelAsset {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dxf")
        defer { try? FileManager.default.removeItem(at: file) }
        try "0\nSECTION\n2\nENTITIES\n\(entities)0\nENDSEC\n0\nEOF\n"
            .write(to: file, atomically: true, encoding: .utf8)
        return try await CADModelAsset.load(url: file)
    }

    @MainActor
    func testDrawingSideSelections() async throws {
        let previous = CADPreferences.pairMeasure
        defer { CADPreferences.setPairMeasure(previous) }
        CADPreferences.setPairMeasure(.distance)
        let model = try await drawing(
            "0\nLWPOLYLINE\n90\n4\n70\n1\n10\n0\n20\n0\n10\n80\n20\n0\n10\n80\n20\n40\n10\n0\n20\n40\n"
        )
        XCTAssertEqual(model.edges.count, 4)
        let viewer = try makeViewer(model)
        defer { viewer.removeFromSuperview() }
        let state = try XCTUnwrap(viewer.delegate as? CADOverlayRenderer).state
        var result: SmartMeasurementResult?
        viewer.measured = { result = $0 }
        func screen(_ x: Float, _ y: Float) throws -> CGPoint {
            let pixel = try XCTUnwrap(viewer.cadProjector?.project(SIMD3(x, y, 0))?.point)
            return CGPoint(x: pixel.x, y: viewer.bounds.height - pixel.y)
        }

        viewer.select(at: try screen(20, 0))
        XCTAssertEqual(result?.label, "Length")
        viewer.select(at: try screen(60, 40))
        guard case .length(let gap) = result?.value else { return XCTFail("Expected side distance") }
        XCTAssertEqual(result?.label, "Distance")
        XCTAssertEqual(gap, 40, accuracy: 1e-6)
        XCTAssertEqual(state.get().selectedEdges.count, 2)
        XCTAssertTrue(state.get().selectedVertices.isEmpty)
        XCTAssertEqual(state.get().measurement.count, 2)
        // Check both strokes away from the taps, without moving the camera.
        let bottom = try screen(40, 0), top = try screen(40, 40)
        for _ in 0..<40 {
            if try orangePixelCount(in: viewer, around: bottom) > 10,
               try orangePixelCount(in: viewer, around: top) > 10 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(try orangePixelCount(in: viewer, around: bottom), 10)
        XCTAssertGreaterThan(try orangePixelCount(in: viewer, around: top), 10)
        CADPreferences.setPairMeasure(.angle)
        guard case .angle(let angle) = result?.value else { return XCTFail("Expected angle") }
        XCTAssertEqual(angle, 0, accuracy: 1e-6)
        XCTAssertEqual(state.get().selectedEdges.count, 2)
        XCTAssertTrue(state.get().measurement.isEmpty)

        viewer.select(at: try screen(0, 20))
        XCTAssertEqual(state.get().selectedEdges.count, 1)
        viewer.select(at: try screen(80, 40))
        guard case .length(let offset) = result?.value else { return XCTFail("Expected point-to-line distance") }
        XCTAssertEqual(offset, 80, accuracy: 1e-6)
        XCTAssertEqual(state.get().selectedVertices.count, 1)
        XCTAssertEqual(state.get().selectedEdges.count, 1)
        viewer.select(at: .zero)
        XCTAssertTrue(state.get().selectedVertices.isEmpty)
        XCTAssertTrue(state.get().selectedEdges.isEmpty)
        XCTAssertNil(result)
    }

    /// The Mac's window size and mouse radii, on the shared picker.
    @MainActor
    func testDrawingShortDashAndCircleSeamPicks() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "dxf"))
        let model = try await CADModelAsset.load(url: file)
        let viewer = try makeViewer(model, size: CGSize(width: 720, height: 650))
        defer { viewer.removeFromSuperview() }
        func world(_ edge: Int, _ offset: Int) -> SIMD3<Float> {
            model.polylineSimd[Int(model.edges[edge].firstPoint) + offset]
        }
        func touch(_ point: SIMD3<Float>) throws -> CGPoint {
            let pixel = try XCTUnwrap(viewer.cadProjector?.project(point)?.point)
            return CGPoint(x: pixel.x, y: viewer.bounds.height - pixel.y)
        }
        func pick(_ point: SIMD3<Float>) throws -> SmartSelectionTarget? {
            viewer.target(at: try touch(point), vertexRadius: 9, edgeRadius: 4)
        }
        func edge(diameter: Double, where matches: (SIMD3<Float>) -> Bool) throws -> Int {
            try XCTUnwrap(model.edges.indices.first {
                model.edges[$0].isCircular != 0 && abs(model.edges[$0].exactDiameter - diameter) < 0.001
                    && matches(world($0, 0))
            })
        }

        // The pitch circle dash from 30 to 33.5 degrees, clear of the holes and axes.
        let dash = try edge(diameter: 70) { abs(atan2($0.y, $0.x) * 180 / .pi - 30) < 0.01 }
        let last = Int(model.edges[dash].pointCount) - 1
        let start = try touch(world(dash, 0)), end = try touch(world(dash, last))
        XCTAssertLessThan(hypot(end.x - start.x, end.y - start.y), 18, "The dash must fit inside the vertex snap circle")
        guard case .edge(let middle, _) = try pick(world(dash, last / 2)) else {
            return XCTFail("The middle of a short dash should pick the dash")
        }
        XCTAssertEqual(middle, dash)
        for offset in [0, last] {
            guard case .vertex(_, let position) = try pick(world(dash, offset)) else {
                return XCTFail("The ends of a short dash should stay pickable")
            }
            XCTAssertLessThan(simd_distance(position.simdVector, world(dash, offset)), 0.001)
        }

        // A counterbore circle starts and ends at its right-hand point, away from every other line.
        let counterbore = try edge(diameter: 13) { $0.x > 1 && $0.y > 1 }
        guard case .edge(let seam, _) = try pick(world(counterbore, 0)) else {
            return XCTFail("A circle's seam should pick the circle")
        }
        XCTAssertEqual(seam, counterbore)
        XCTAssertFalse(model.topologicalVertices.contains {
            simd_distance($0.simdVector, world(counterbore, 0)) < 0.001
        })

        // The outer circle's seam at 45,0 also lies on the centre line, so either line may win.
        let outer = try edge(diameter: 90) { _ in true }
        guard case .edge = try pick(world(outer, 0)) else {
            return XCTFail("45,0 is not a vertex of the drawing")
        }
        guard case .edge(let rim, _) = try pick(world(outer, Int(model.edges[outer].pointCount) / 8)) else {
            return XCTFail("The outer circle should be pickable")
        }
        XCTAssertEqual(rim, outer)

        // A frame corner is a real end point of two long lines.
        let corner = try XCTUnwrap(model.edges.indices.first {
            model.edges[$0].isCircular == 0 && model.edges[$0].exactLength > 100
        })
        guard case .vertex = try pick(world(corner, 0)) else {
            return XCTFail("A long line's end point should pick the vertex")
        }
        viewer.selectionMode = .vertices
        XCTAssertNil(try pick(world(counterbore, 0)))
    }

    @MainActor
    func testFiniteDrawingDistances() async throws {
        let model = try await drawing(
            "0\nLINE\n10\n0\n20\n0\n11\n10\n21\n0\n" +
            "0\nLINE\n10\n13\n20\n4\n11\n13\n21\n9\n" +
            "0\nLINE\n10\n5\n20\n-3\n11\n5\n21\n3\n" +
            "0\nLINE\n10\n4\n20\n0\n11\n11\n21\n0\n" +
            "0\nCIRCLE\n10\n5\n20\n10\n40\n2\n" +
            "0\nARC\n10\n5\n20\n10\n40\n2\n50\n0\n51\n180\n"
        )
        func edge(_ index: UInt32) -> CADMeasureEntity {
            CADMeasureEntity(kind: UInt8(CADMeasureEntityKindEdge.rawValue), index: index, point: CADPoint3D())
        }
        let point = CADMeasureEntity(kind: UInt8(CADMeasureEntityKindPoint.rawValue), index: 0,
                                     point: CADPoint3D(x: 6, y: 3, z: 0))
        let gap = try model.distance(from: edge(0), to: edge(1))
        XCTAssertEqual(gap.distance, 5, accuracy: 1e-6)
        XCTAssertEqual(gap.pointOnFaceA.x, 10, accuracy: 1e-6)
        XCTAssertEqual(gap.pointOnFaceB.y, 4, accuracy: 1e-6)
        XCTAssertEqual(try model.distance(from: edge(0), to: edge(2)).distance, 0, accuracy: 1e-6)
        XCTAssertEqual(try model.distance(from: edge(0), to: edge(3)).distance, 0, accuracy: 1e-6)
        XCTAssertEqual(try model.distance(from: point, to: edge(0)).distance, 3, accuracy: 1e-6)
        XCTAssertEqual(try model.distance(from: point, to: edge(4)).distance, sqrt(50) - 2, accuracy: 1e-6)
        XCTAssertEqual(try model.distance(from: edge(0), to: edge(5)).distance, 10, accuracy: 1e-6)
        XCTAssertThrowsError(try model.distance(from: edge(0), to: edge(99)))
    }

    @MainActor
    func testFacePairStaysHighlightedWithoutPointMarkers() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let model = try await CADModelAsset.load(url: file)
        let viewer = try makeViewer(model)
        defer { viewer.removeFromSuperview() }
        let state = try XCTUnwrap(viewer.delegate as? CADOverlayRenderer).state
        let root = try XCTUnwrap(viewer.scene?.rootNode.childNode(withName: CADSceneFactory.modelNodeName, recursively: false))
        let planes = model.faceRanges.indices.filter {
            let face = model.faceRanges[$0]
            return face.surfaceType == CADSurfaceTypePlane.rawValue && face.triangleCount > 0
        }
        XCTAssertGreaterThanOrEqual(planes.count, 2)
        for index in planes.prefix(2) {
            let face = SmartSelectionTarget.face(index: index, position: SCNVector3Zero)
            viewer.setHover(face)
            viewer.measurements.select(face)
        }
        viewer.setHover(nil)
        viewer.measurements.refresh()
        XCTAssertEqual(root.childNodes.filter { $0.name == "CADSelectedFaceHighlight" }.count, 2)
        XCTAssertTrue(state.get().selectedVertices.isEmpty)
        XCTAssertTrue(state.get().measurement.isEmpty)
        viewer.measurements.deselect()
        XCTAssertFalse(root.childNodes.contains { $0.name == "CADSelectedFaceHighlight" })
    }

    @MainActor
    func testDrawingTouchAndVertexDistance() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dxf")
        defer { try? FileManager.default.removeItem(at: file) }
        try "0\nSECTION\n2\nENTITIES\n0\nLINE\n10\n0\n20\n0\n11\n3\n21\n4\n0\nENDSEC\n0\nEOF\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let model = try await CADModelAsset.load(url: file)
        let viewer = try makeViewer(model)
        defer { viewer.removeFromSuperview() }
        var result: SmartMeasurementResult?
        viewer.measured = { result = $0 }
        viewer.select(at: CGPoint(x: 195, y: 350))
        XCTAssertEqual(result?.label, "Length")
        viewer.measurements.deselect()
        for vertex in model.topologicalVertices {
            let pixel = try XCTUnwrap(viewer.cadProjector?.project(vertex.simdVector)?.point)
            viewer.select(at: CGPoint(x: pixel.x, y: viewer.bounds.height - pixel.y))
        }
        XCTAssertEqual(result?.label, "Distance")
        XCTAssertEqual(result?.points.count, 2)
        guard case .length(let distance) = result?.value else { return XCTFail("Expected vertex distance") }
        XCTAssertEqual(distance, 5, accuracy: 0.001)
    }

    @MainActor
    func testFlange() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "step"))
        let model = try await CADModelAsset.load(url: url)
        XCTAssertFalse(model.triangles.isEmpty)
        XCTAssertFalse(model.edges.isEmpty)
        XCTAssertEqual(model.bounds.maximum.z - model.bounds.minimum.z, 26, accuracy: 0.01)
        let bore = try XCTUnwrap(model.faceRanges.firstIndex { abs($0.radius - 15) < 0.001 })
        XCTAssertEqual(model.faceArea(bore), 30 * Double.pi * 26, accuracy: 0.01)

        let viewer = try makeViewer(model)
        defer { viewer.removeFromSuperview() }
        let camera = try XCTUnwrap(viewer.pointOfView?.camera)
        XCTAssertTrue(camera.usesOrthographicProjection)
        _ = viewer.snapshot()
        let hits = viewer.hitTest(CGPoint(x: 195, y: 350), options: [.categoryBitMask: 1])
        XCTAssertTrue(hits.isEmpty, "The bore should be open")
        let rim = viewer.hitTest(CGPoint(x: 195 + 20 * 350 / camera.orthographicScale, y: 350),
                                 options: [.categoryBitMask: 1])
        XCTAssertFalse(rim.isEmpty)
        var measurement: SmartMeasurementResult?
        viewer.measured = { measurement = $0 }
        viewer.configure(options: CADDisplayOptions(shading: .wireframe), perspective: false, snap: nil, request: 1)
        viewer.select(at: CGPoint(x: 195 + 20 * 350 / camera.orthographicScale, y: 350))
        XCTAssertEqual(measurement?.label, "Area")
        viewer.measurements.deselect()
        viewer.configure(options: .default, perspective: true, snap: .isometric, request: 2)
        XCTAssertFalse(camera.usesOrthographicProjection)
        let image = viewer.snapshot()
        let attachment = XCTAttachment(image: image)
        attachment.lifetime = .keepAlways
        add(attachment)

        let position = try XCTUnwrap(viewer.pointOfView?.simdPosition)
        let initialFOV = camera.fieldOfView
        viewer.magnify(by: 5)
        XCTAssertEqual(viewer.pointOfView?.simdPosition, position)
        XCTAssertLessThan(camera.fieldOfView, initialFOV)
        viewer.configure(options: .default, perspective: false, snap: nil, request: 2)
        let scale = camera.orthographicScale
        viewer.configure(options: .default, perspective: false, snap: nil, request: 3)
        XCTAssertEqual(camera.orthographicScale, 5 * scale, accuracy: 0.01)
    }

    @MainActor
    func testSampleDrawing() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Flange", withExtension: "dxf"))
        let model = try await CADModelAsset.load(url: file)
        XCTAssertTrue(model.isPlanar)
        XCTAssertEqual(model.drawingTexts.count, 5)
        XCTAssertTrue(model.edges.contains { abs($0.exactDiameter - 90) < 0.001 })
        let scene = CADSceneFactory.makeScene(for: model)
        XCTAssertNotNil(scene.rootNode.childNode(withName: CADSceneFactory.edgeNodeName, recursively: true))
    }

    func testSTL() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).stl")
        defer { try? FileManager.default.removeItem(at: file) }
        let mesh = """
        solid triangle
          facet normal 0 0 1
            outer loop
              vertex 0 0 0
              vertex 1 0 0
              vertex 0 1 0
            endloop
          endfacet
        endsolid triangle

        """
        try mesh.write(to: file, atomically: true, encoding: .utf8)
        let model = try await CADModelAsset.load(url: file)
        XCTAssertTrue(model.isMesh)
        XCTAssertEqual(model.triangles.count, 1)
    }

    func testDrawing() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dxf")
        defer { try? FileManager.default.removeItem(at: file) }
        try "0\nSECTION\n2\nENTITIES\n0\nLINE\n10\n0\n20\n0\n11\n3\n21\n4\n0\nENDSEC\n0\nEOF\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let model = try await CADModelAsset.load(url: file)
        XCTAssertTrue(model.isPlanar)
        XCTAssertEqual(model.edges.count, 1)
        XCTAssertEqual(model.edgeLength(0), 5, accuracy: 0.001)
    }
}
