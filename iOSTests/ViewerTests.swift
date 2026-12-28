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
        let hasEdge = !overlay.state.get().pendingEdgePolyline.isEmpty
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
    private func makeViewer(_ model: CADModelAsset) throws -> TouchViewer {
        let viewer = TouchViewer(asset: model)
        viewer.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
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
        XCTAssertFalse(overlay.state.get().pendingEdgePolyline.isEmpty, "The tap should select an edge")
        let drewSelection = await probe.waitForFrame(edgeSelected: true)
        XCTAssertTrue(drewSelection, "Selecting an edge did not render a frame")
        XCTAssertGreaterThan(try orangePixelCount(in: viewer, around: touch), 10)

        await probe.waitUntilIdle()
        viewer.select(at: .zero)
        XCTAssertTrue(overlay.state.get().pendingEdgePolyline.isEmpty, "The tap should clear the selection")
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
