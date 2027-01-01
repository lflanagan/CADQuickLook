import SceneKit
@preconcurrency import SpriteKit
import simd

// MARK: - Overlay threading
//
// The SpriteKit overlay is drawn by SceneKit on its render thread, right
// after `renderer(_:willRenderScene:atTime:)`, so that callback is the one
// place its nodes may be mutated:
//
// * Main thread: never touches an SKNode (or the SKScene) after
//   `install(in:)`. It only writes a `CADOverlayModel` (plain Sendable
//   values: world points, probe length, viewport size) into
//   `CADOverlayState` under a lock, then asks for a frame.
// * Render thread: takes the latest model under the lock, projects it
//   through the presentation camera SceneKit is about to draw with (pure
//   value code producing a `CADOverlayFrame`), then applies that frame to
//   the nodes. Mutation and SpriteKit's drawing of the overlay are both on
//   SceneKit's render pass, which SceneKit serialises, so no node is ever
//   accessed concurrently, and the triad tracks the exact camera rendered.

/// What the overlay draws, in world coordinates. Immutable snapshot handed
/// from the main thread to SceneKit's render thread.
struct CADOverlayModel: Sendable {
    var edgePolyline: [SIMD3<Float>] = []
    var vertex: SIMD3<Float>?
    var selectedEdges: [[SIMD3<Float>]] = []
    var selectedVertices: [SIMD3<Float>] = []
    var measurement: [SIMD3<Float>] = []
    var axisProbeLength: Float = 1
    var viewportSize: CGSize = .zero
}

final class CADOverlayState: @unchecked Sendable {
    private let lock = NSLock()
    private var model = CADOverlayModel()

    func set(_ model: CADOverlayModel) {
        lock.lock()
        self.model = model
        lock.unlock()
    }

    func get() -> CADOverlayModel {
        lock.lock()
        defer { lock.unlock() }
        return model
    }
}

/// One frame of the overlay in screen points: the model projected through
/// the camera being rendered. Plain values, built off the main actor.
struct CADOverlayFrame: Sendable {
    struct Axis: Sendable {
        var line: [CGPoint]
        var labelCenter: CGPoint
    }

    var size: CGSize
    var edge: [CGPoint] = []
    var selectedEdges: [[CGPoint]] = []
    var measurement: [CGPoint] = []
    var vertex: CGPoint?
    var selectedVertices: [CGPoint] = []
    /// nil hides the whole triad (origin behind the camera).
    var origin: CGPoint?
    /// One entry per `CADOverlayFrame.axisDirections`; nil hides that axis.
    var axes: [Axis?] = []

    /// X, Y, Z, in the order of the scene's axis nodes.
    static let axisDirections: [SIMD3<Float>] = [
        SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 0, 1)
    ]

    init(model: CADOverlayModel, projector: CADScreenProjector, cameraOrientation: simd_quatf) {
        size = projector.size
        edge = model.edgePolyline.compactMap { projector.project($0)?.point }
        selectedEdges = model.selectedEdges.map { edge in edge.compactMap { projector.project($0)?.point } }
        measurement = model.measurement.compactMap { projector.project($0)?.point }
        vertex = model.vertex.flatMap { projector.project($0)?.point }
        selectedVertices = model.selectedVertices.compactMap { projector.project($0)?.point }

        // The model origin and X/Y/Z axes as a screen-space triad: a fixed
        // on-screen length, foreshortened by how much each axis points at
        // the camera.
        guard let origin = projector.project(.zero)?.point,
              let reference = projector.project(cameraOrientation.act(SIMD3<Float>(1, 0, 0)) * model.axisProbeLength)
        else { return }
        self.origin = origin
        let referenceLength = hypot(reference.point.x - origin.x, reference.point.y - origin.y)
        let scale = 56 / max(referenceLength, 0.001)
        axes = Self.axisDirections.map { direction in
            guard let tip = projector.project(direction * model.axisProbeLength)?.point else { return nil }
            let end = CGPoint(x: origin.x + (tip.x - origin.x) * scale, y: origin.y + (tip.y - origin.y) * scale)
            let dx = end.x - origin.x
            let dy = end.y - origin.y
            let length = max(hypot(dx, dy), 0.001)
            return Axis(line: [origin, end], labelCenter: CGPoint(x: end.x + dx / length * 10, y: end.y + dy / length * 10))
        }
    }
}

/// SceneKit render delegate: just before each frame is drawn, projects the
/// overlay model through the camera SceneKit is about to render with and
/// applies the result to the SpriteKit nodes.
final class CADOverlayRenderer: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    let state = CADOverlayState()
    /// Only `install(in:)` (before rendering starts) and the render callback
    /// below touch this.
    private let hud: CADOverlayScene

    @MainActor
    override init() {
        hud = CADOverlayScene(size: .zero)
        super.init()
    }

    @MainActor
    func install(in view: SCNView) {
        view.overlaySKScene = hud
        view.delegate = self
    }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, willRenderScene scene: SCNScene, atTime time: TimeInterval) {
        let model = state.get()
        let size = model.viewportSize
        guard size.width > 0, size.height > 0,
              let camera = renderer.pointOfView?.presentation,
              let cameraGeometry = camera.camera else { return }
        let projector = CADScreenProjector(
            view: simd_inverse(camera.simdWorldTransform),
            projection: simd_float4x4(cameraGeometry.projectionTransform(withViewportSize: size)),
            size: size
        )
        let frame = CADOverlayFrame(model: model, projector: projector, cameraOrientation: camera.simdOrientation)
        let hud = self.hud
        Self.inRenderPass { hud.apply(frame) }
    }

    /// Runs `body` synchronously on the current (render) thread.
    ///
    /// SpriteKit marks every SKNode main-actor, but SceneKit draws an
    /// `overlaySKScene` on its render thread and documents updating it from
    /// the renderer-delegate callbacks. The overlay's nodes are confined to
    /// those callbacks (see "Overlay threading" above), which is the
    /// exclusivity the main-actor annotation otherwise provides, so the
    /// isolation check is skipped here and only here.
    /// `MainActor.assumeIsolated` would trap off the main thread.
    nonisolated private static func inRenderPass(_ body: @MainActor () -> Void) {
        withoutActuallyEscaping(body) { body in
            unsafeBitCast(body, to: (() -> Void).self)()
        }
    }
}

/// The overlay's SpriteKit nodes: orange strokes and dots, RGB axis triad
/// with labels. Built on the main thread before it is installed; afterwards
/// only `apply(_:)`, called from the render pass, touches the nodes.
final class CADOverlayScene: SKScene {
    private let edgeNode = SKShapeNode()
    private let selectedEdgeNodes = [SKShapeNode(), SKShapeNode()]
    private let measurementLine = SKShapeNode()
    private let selectedVertexDots = [SKShapeNode(circleOfRadius: 4), SKShapeNode(circleOfRadius: 4)]
    private let vertexDot = SKShapeNode(circleOfRadius: 4)
    private let originDot = SKShapeNode(circleOfRadius: 3)
    private var axisLines: [SKShapeNode] = []
    private var axisLabels: [SKLabelNode] = []
    private var axisShadows: [SKLabelNode] = []
    /// Points each shape node's path was last built from, so unchanged
    /// paths are not rebuilt every frame.
    private var lastPathPoints: [ObjectIdentifier: [CGPoint]] = [:]
    private static let pathTolerance: CGFloat = 0.25
    private static let axisStyles: [(label: String, color: SKColor)] = [
        ("X", .systemRed), ("Y", .systemGreen), ("Z", .systemBlue)
    ]

    override init(size: CGSize) {
        super.init(size: size)
        scaleMode = .resizeFill
        anchorPoint = .zero
        backgroundColor = .clear
        isUserInteractionEnabled = false

        for axis in Self.axisStyles {
            let line = SKShapeNode()
            line.strokeColor = axis.color
            line.lineWidth = 2
            line.lineCap = .round
            line.isAntialiased = true
            line.isHidden = true
            axisLines.append(line)
            addChild(line)
            let shadow = SKLabelNode(fontNamed: "Helvetica-Bold")
            shadow.fontSize = 12
            shadow.fontColor = SKColor.black.withAlphaComponent(0.6)
            shadow.verticalAlignmentMode = .center
            shadow.horizontalAlignmentMode = .center
            shadow.isHidden = true
            axisShadows.append(shadow)
            addChild(shadow)
            let label = SKLabelNode(fontNamed: "Helvetica-Bold")
            label.text = axis.label
            shadow.text = axis.label
            label.fontSize = 12
            label.fontColor = axis.color
            label.verticalAlignmentMode = .center
            label.horizontalAlignmentMode = .center
            label.isHidden = true
            axisLabels.append(label)
            addChild(label)
        }
        originDot.fillColor = .white
        originDot.strokeColor = .clear
        originDot.isHidden = true
        addChild(originDot)

        for node in [edgeNode, measurementLine] + selectedEdgeNodes {
            node.strokeColor = .systemOrange
            node.lineCap = .round
            node.lineJoin = .round
            node.isAntialiased = true
            node.isHidden = true
            addChild(node)
        }
        edgeNode.lineWidth = 4
        for node in selectedEdgeNodes { node.lineWidth = 4 }
        measurementLine.lineWidth = 2.5
        for dot in selectedVertexDots + [vertexDot] {
            dot.fillColor = .systemOrange
            dot.strokeColor = .clear
            dot.isHidden = true
            addChild(dot)
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Render pass only (`CADOverlayRenderer.inRenderPass`). Must not create
    /// closures (map, forEach, …): they inherit main-actor isolation, and
    /// Swift traps when one is entered off the main thread.
    func apply(_ frame: CADOverlayFrame) {
        if size != frame.size { size = frame.size }
        setPath(edgeNode, frame.edge)
        for (index, node) in selectedEdgeNodes.enumerated() {
            setPath(node, index < frame.selectedEdges.count ? frame.selectedEdges[index] : [])
        }
        setPath(measurementLine, frame.measurement)
        for (index, dot) in selectedVertexDots.enumerated() {
            place(dot, at: index < frame.selectedVertices.count ? frame.selectedVertices[index] : nil)
        }
        place(vertexDot, at: frame.vertex)

        place(originDot, at: frame.origin)
        for index in axisLines.indices {
            let axis = frame.origin == nil || index >= frame.axes.count ? nil : frame.axes[index]
            setPath(axisLines[index], axis?.line ?? [])
            place(axisLabels[index], at: axis?.labelCenter)
            // No closures here: this runs on the render thread, and a
            // main-actor closure checks its isolation on entry and traps.
            var shadowCenter: CGPoint?
            if let axis { shadowCenter = CGPoint(x: axis.labelCenter.x + 0.5, y: axis.labelCenter.y - 1) }
            place(axisShadows[index], at: shadowCenter)
        }
    }

    private func setPath(_ node: SKShapeNode, _ points: [CGPoint]) {
        guard points.count > 1 else {
            if !node.isHidden { node.isHidden = true }
            return
        }
        let key = ObjectIdentifier(node)
        if let last = lastPathPoints[key], node.path != nil, Self.isClose(last, points) {
            if node.isHidden { node.isHidden = false }
            return
        }
        let path = CGMutablePath()
        path.move(to: points[0])
        for point in points.dropFirst() { path.addLine(to: point) }
        node.path = path
        lastPathPoints[key] = points
        if node.isHidden { node.isHidden = false }
    }

    private static func isClose(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        guard a.count == b.count else { return false }
        for (p, q) in zip(a, b) where abs(p.x - q.x) > pathTolerance || abs(p.y - q.y) > pathTolerance {
            return false
        }
        return true
    }

    private func place(_ node: SKNode, at point: CGPoint?) {
        guard let point else {
            if !node.isHidden { node.isHidden = true }
            return
        }
        if node.position != point { node.position = point }
        if node.isHidden { node.isHidden = false }
    }
}

/// Projects world points to bottom-left view coordinates using the camera's
/// current (not last-rendered) transform.
struct CADScreenProjector {
    let view: simd_float4x4
    let projection: simd_float4x4
    let size: CGSize

    /// Screen point (origin bottom-left) and linear view-space depth, or nil
    /// when the point is behind the camera.
    func project(_ world: SIMD3<Float>) -> (point: CGPoint, depth: Float)? {
        let viewPosition = view * SIMD4<Float>(world, 1)
        let depth = -viewPosition.z
        guard depth > 0 else { return nil }
        let clip = projection * viewPosition
        guard clip.w > 0 else { return nil }
        let x = CGFloat((clip.x / clip.w + 1) * 0.5) * size.width
        let y = CGFloat((clip.y / clip.w + 1) * 0.5) * size.height
        return (CGPoint(x: x, y: y), depth)
    }

    func unproject(_ screen: CGPoint, atDepthOf world: SIMD3<Float>) -> SIMD3<Float> {
        let viewProjection = projection * view
        let reference = viewProjection * SIMD4<Float>(world, 1)
        let ndc = SIMD4<Float>(
            Float(screen.x / size.width) * 2 - 1,
            Float(screen.y / size.height) * 2 - 1,
            reference.z / reference.w,
            1
        )
        let result = simd_inverse(viewProjection) * ndc
        return SIMD3<Float>(result.x, result.y, result.z) / result.w
    }
}
