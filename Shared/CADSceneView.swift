import Foundation
import SceneKit
import simd

@MainActor
class CADSceneView: SCNView {
    var asset: CADModelAsset? {
        didSet {
            axisProbeLength = asset.map {
                max(Float(CADSceneFactory.fittingRadius(for: $0, around: CADSceneFactory.orbitPivot(for: $0))) * 0.02, 1e-3)
            } ?? 1
            discardModelState()
        }
    }
    /// Mirrors the scene's display options so picking ignores tangent edges
    /// when they are removed. (Edges hidden by "Shaded without edges" stay
    /// pickable, as in Onshape.)
    private(set) var displayOptions = CADDisplayOptions.default

    /// The Mac viewer overrides this to follow the system appearance.
    var drawingInk: CADDrawingInk { .fixed }

    func applyDisplayOptions(_ options: CADDisplayOptions) {
        displayOptions = options
        if let scene { CADSceneFactory.apply(options, to: scene, drawingInk: drawingInk) }
    }

    var onHover: ((SmartSelectionTarget?) -> Void)?
    var onSelect: ((SmartSelectionTarget) -> Void)?
    /// Left click on empty space, or Escape.
    var onDeselect: (() -> Void)?
    var onCameraOrientationChanged: ((simd_quatf) -> Void)? {
        didSet {
            publishedOrientation = nil
            publishCameraOrientation()
        }
    }

    private var currentHover: SmartSelectionTarget?
    private var faceHighlightNode: SCNNode?
    private var highlightedEdgePoints: [SCNVector3] = []
    private var highlightedVertex: SCNVector3?
    private var selection: [SmartSelectionTarget] = []
    private var selectedFaces: [SCNNode] = []
    private var selectedEdges: [[SIMD3<Float>]] = []
    private var selectedVertices: [SIMD3<Float>] = []
    private var measurementPoints: [SCNVector3] = []
    /// Pivot for the drag in progress, chosen when the drag starts from the
    /// "Orbit about" setting: the part origin, the model's centre, or the
    /// point under the cursor (falling back to the centre off the model).
    private var dragPivot = SIMD3<Float>.zero

    func beginDrag(at screenPoint: CGPoint) {
        switch CADPreferences.orbitPivot {
        case .origin:
            dragPivot = .zero
        case .modelCenter:
            dragPivot = asset.map { CADSceneFactory.orbitPivot(for: $0).simdVector } ?? .zero
        case .cursor:
            let hits = hitTest(screenPoint, options: [
                .categoryBitMask: 1,
                .searchMode: SCNHitTestSearchMode.closest.rawValue,
                .ignoreHiddenNodes: false
            ])
            dragPivot = hits.first?.worldCoordinates.simdVector
                ?? asset.map { CADSceneFactory.orbitPivot(for: $0).simdVector } ?? .zero
        }
    }

    isolated deinit {
        cameraAnimation?.invalidate()
    }

    /// World point the zoom keeps under the cursor. Finding it means a
    /// hit-test against the whole mesh, which is far too slow to repeat for
    /// every one of the ~120 scroll events a second a trackpad delivers, so
    /// it is computed once per gesture (or whenever the cursor moves) and
    /// reused. Orbit never hit-tests, which is why it always felt fast.
    var cachedZoomAnchor: (world: SIMD3<Float>, point: CGPoint, time: TimeInterval)?

    private var cameraAnimation: Timer?
    private var axisProbeLength: Float = 1
    /// Dynamic graphics (edge/vertex highlight, measurement line, axis triad)
    /// are drawn in a SpriteKit overlay that SceneKit composites into the same
    /// frame as the model, positioned from the camera actually being rendered.
    /// A plain NSView on top of the SCNView is presented by a separate
    /// pipeline and visibly drifts from the model while zooming or orbiting.
    private let overlayRenderer = CADOverlayRenderer()
    #if os(macOS)
    /// Empty node, never drawn or picked; see `requestOverlayFrame()`.
    private let frameRequestNode = SCNNode()
    #endif

    convenience init() {
        self.init(frame: .zero, options: nil)
    }

    override init(frame: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frame, options: options)
        overlayRenderer.install(in: self)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        overlayRenderer.install(in: self)
    }

    /// A new scene means a new model: drop everything that refers to the old
    /// one so its geometry is freed now rather than at the next hover.
    override var scene: SCNScene? {
        didSet {
            if scene !== oldValue { discardModelState() }
        }
    }

    /// Clears all per-model state: hover and selection highlights (whose nodes
    /// hold the old model's vertex data), measurement points, the zoom
    /// anchor, and the overlay snapshot the render thread draws from.
    private func discardModelState() {
        cameraAnimation?.invalidate()
        cameraAnimation = nil
        cachedZoomAnchor = nil
        if currentHover != nil { hoverDidChange(nil) }
        currentHover = nil
        faceHighlightNode?.removeFromParentNode()
        faceHighlightNode = nil
        highlightedEdgePoints = []
        highlightedVertex = nil
        clearSelection()
        measurementPoints = []
        dragPivot = .zero
        refreshVectorOverlay()
    }

    // MARK: - Public camera API

    /// View menu / keyboard commands.
    func perform(_ command: CADViewCommand) {
        switch command {
        case .standardView(let view):
            snap(to: view)
        case .fit:
            fitView()
        case .toggleProjection:
            guard !isPlanar else { return }
            let next: CADCameraProjection = CADPreferences.cameraProjection == .orthographic ? .perspective : .orthographic
            CADPreferences.setCameraProjection(next)
            setCameraProjection(next)
        case .toggleEdges:
            var options = CADPreferences.displayOptions
            options.shading = options.shading == .shadedWithoutEdges ? .shadedWithEdges : .shadedWithoutEdges
            CADPreferences.setDisplayOptions(options)
        }
    }

    private func clearSelection() {
        selectedFaces.forEach { $0.removeFromParentNode() }
        selectedFaces = []
        selectedEdges = []
        selectedVertices = []
        selection = []
    }

    func updateMeasurementOverlay(_ result: SmartMeasurementResult?) {
        let targets = result?.selection ?? []
        if targets != selection {
            clearSelection()
            selection = targets
            for target in targets {
                switch target {
                case .face(let index, _):
                    if let node = addFaceHighlightNode(index: index, name: "CADSelectedFaceHighlight") {
                        selectedFaces.append(node)
                    }
                case .edge(let index, _):
                    if let asset { selectedEdges.append(asset.edgePoints(index: index).map(\.simdVector)) }
                case .vertex(_, let position):
                    selectedVertices.append(position.simdVector)
                }
            }
            // Avoid drawing a face twice when the pointer is still over it.
            applyHighlight(currentHover)
        }
        // Closest points on two faces can be arbitrary. The faces alone identify the pair.
        measurementPoints = selectedFaces.count == 2 ? [] : (result?.points ?? [])
        refreshVectorOverlay()
    }

    func setCameraProjection(_ projection: CADCameraProjection, keepDistance: Bool = false) {
        guard let cameraNode, let camera = cameraNode.camera, let targetNode else { return }
        let offset = cameraNode.simdPosition - targetNode.simdPosition
        let distance = max(simd_length(offset), 0.001)
        let fieldOfViewRadians = Float(camera.fieldOfView) * .pi / 180

        switch projection {
        case .orthographic where !camera.usesOrthographicProjection:
            camera.orthographicScale = Double(distance * tan(fieldOfViewRadians * 0.5))
            camera.usesOrthographicProjection = true
        case .perspective where camera.usesOrthographicProjection:
            if keepDistance {
                camera.fieldOfView = 360 / .pi * atan(camera.orthographicScale / Double(distance))
            }
            let matchingDistance = keepDistance ? distance : Float(camera.orthographicScale) / tan(fieldOfViewRadians * 0.5)
            cameraNode.simdPosition = targetNode.simdPosition
                + simd_normalize(offset) * max(matchingDistance, 0.001)
            camera.usesOrthographicProjection = false
        default:
            break
        }

        cameraDidMove()
    }

    func snap(to standardView: CADStandardView) {
        snap(to: CADSceneFactory.cameraOrientation(for: isPlanar ? .top : standardView))
    }

    /// Snaps to the view looking from `offset` (a corner of the view cube) at the part.
    func snap(toCameraOffset offset: SIMD3<Float>) {
        guard !isPlanar else { return }
        snap(to: CADSceneFactory.cameraOrientation(offset: offset))
    }

    private func snap(to targetOrientation: simd_quatf) {
        guard let camera = cameraNode, let target = targetNode else { return }
        let radius = max(simd_length(camera.simdPosition - target.simdPosition), 1)
        var orientation = targetOrientation
        // Take the short way round when interpolating.
        if simd_dot(orientation.vector, camera.simdOrientation.vector) < 0 {
            orientation = simd_quatf(vector: -orientation.vector)
        }
        animateCamera(around: target.simdPosition, radius: radius, orientation: orientation, duration: 0.22)
    }

    /// Drives the camera from the main run loop instead of an implicit
    /// SceneKit animation, so every frame the 2D overlay and the view cube are
    /// computed from exactly the transform being rendered.
    private func animateCamera(around center: SIMD3<Float>, radius: Float, orientation: simd_quatf, duration: TimeInterval) {
        cameraAnimation?.invalidate()
        cachedZoomAnchor = nil
        guard let camera = cameraNode else { return }
        let startOrientation = camera.simdOrientation
        let startTime = CACurrentMediaTime()
        cameraAnimation = Timer.scheduledTimer(withTimeInterval: 1 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let camera = self.cameraNode else {
                    self.cameraAnimation?.invalidate()
                    self.cameraAnimation = nil
                    return
                }
                let t = Float(min(1, (CACurrentMediaTime() - startTime) / duration))
                let eased = t * t * (3 - 2 * t)
                // Interpolate on the orbit so opposite views never cross the part.
                camera.simdOrientation = simd_slerp(startOrientation, orientation, eased)
                camera.simdPosition = center + camera.simdOrientation.act(SIMD3(0, 0, radius))
                self.cameraDidMove()
                if t >= 1 {
                    self.cameraAnimation?.invalidate()
                    self.cameraAnimation = nil
                }
            }
        }
    }

    private var publishedOrientation: simd_quatf?

    func publishCameraOrientation() {
        guard let camera = cameraNode else { return }
        let orientation = camera.simdOrientation
        if let published = publishedOrientation, published.vector == orientation.vector { return }
        publishedOrientation = orientation
        onCameraOrientationChanged?(orientation)
    }

    // MARK: - Navigation

    var isPlanar: Bool { asset?.isPlanar ?? false }

    func orbit(deltaX: CGFloat, deltaY: CGFloat) {
        // 2D drawings never rotate; the orbit gesture pans instead.
        if isPlanar {
            pan(deltaX: deltaX, deltaY: deltaY)
            return
        }
        rotateCamera(yaw: Float(-deltaX * 0.006), pitch: Float(-deltaY * 0.006), roll: 0)
    }

    /// Rotates the camera about the part origin using the *screen* axes: yaw about the screen's vertical axis, pitch about its
    /// horizontal axis and roll about the axis pointing out of the screen. This
    /// is how Onshape, SolidWorks, NX, CATIA and Creo all orbit — there is no
    /// locked "up" direction, so the model can be viewed from any angle.
    func rotateCamera(yaw: Float, pitch: Float, roll: Float) {
        guard let camera = cameraNode, let target = targetNode, !isPlanar else { return }
        cameraAnimation?.invalidate()
        cachedZoomAnchor = nil
        let pivot = dragPivot
        let orientation = camera.simdOrientation
        let right = orientation.act(SIMD3<Float>(1, 0, 0))
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))

        var rotation = simd_quatf(angle: yaw, axis: up)
        rotation = simd_quatf(angle: pitch, axis: right) * rotation
        if roll != 0 {
            rotation = simd_quatf(angle: roll, axis: forward) * rotation
        }
        rotation = simd_normalize(rotation)

        camera.simdPosition = pivot + rotation.act(camera.simdPosition - pivot)
        target.simdPosition = pivot + rotation.act(target.simdPosition - pivot)
        camera.simdOrientation = simd_normalize(rotation * orientation)
        cameraDidMove()
    }

    var viewportScale: Float {
        guard let node = cameraNode, let camera = node.camera, let targetNode else { return 1 }
        let halfHeight = camera.usesOrthographicProjection ? Float(camera.orthographicScale)
            : simd_distance(node.simdPosition, targetNode.simdPosition) * tan(Float(camera.fieldOfView) * .pi / 360)
        return 2 * halfHeight / Float(max(bounds.height, 1))
    }

    func pan(deltaX: CGFloat, deltaY: CGFloat, unitsPerPoint: Float? = nil) {
        guard let camera = cameraNode, let target = targetNode else { return }
        cameraAnimation?.invalidate()
        cachedZoomAnchor = nil
        let scale: Float
        if let unitsPerPoint {
            scale = unitsPerPoint
        } else if let cameraGeometry = camera.camera, cameraGeometry.usesOrthographicProjection {
            scale = Float(cameraGeometry.orthographicScale) * 0.0026
        } else {
            let distance = max(simd_length(camera.simdPosition - target.simdPosition), 0.001)
            scale = distance * 0.0018
        }
        let right = camera.simdOrientation.act(SIMD3<Float>(1, 0, 0))
        let up = camera.simdOrientation.act(SIMD3<Float>(0, 1, 0))
        let translation = right * Float(-deltaX) * scale + up * Float(deltaY) * scale
        camera.simdPosition += translation
        target.simdPosition += translation
        cameraDidMove()
    }

    /// Zooms so that `anchor` (the world point under the cursor) stays put
    /// on screen (zoom-to-cursor). Without one, zooms about the view centre.
    func zoom(by factor: CGFloat, anchor suppliedAnchor: SIMD3<Float>? = nil, useLens: Bool = false) {
        guard let camera = cameraNode, let target = targetNode else { return }
        cameraAnimation?.invalidate()
        let boundedFactor = Float(max(0.08, min(12, factor)))
        let anchor = suppliedAnchor ?? target.simdPosition

        if let lens = camera.camera, lens.usesOrthographicProjection || useLens {
            let scale: Float
            if lens.usesOrthographicProjection {
                let previous = max(lens.orthographicScale, 0.0001)
                lens.orthographicScale = max(0.0001, previous * Double(boundedFactor))
                scale = Float(lens.orthographicScale / previous)
            } else {
                // Touch zoom keeps the camera outside solids, even over a bore.
                let previous = tan(Double(lens.fieldOfView) * .pi / 360)
                let next = min(2, max(0.0001, previous * Double(boundedFactor)))
                lens.fieldOfView = 360 / .pi * atan(next)
                scale = Float(next / previous)
            }
            let forward = camera.simdOrientation.act(SIMD3<Float>(0, 0, -1))
            let offset = anchor - camera.simdPosition
            let lateral = offset - simd_dot(offset, forward) * forward
            let shift = lateral * (1 - scale)
            camera.simdPosition += shift
            target.simdPosition += shift
        } else {
            camera.simdPosition = anchor + (camera.simdPosition - anchor) * boundedFactor
            target.simdPosition = anchor + (target.simdPosition - anchor) * boundedFactor
        }
        cameraDidMove()
    }

    func dragZoom(deltaY: CGFloat) {
        zoom(by: exp(deltaY * 0.012))
    }

    func fitView() {
        cameraAnimation?.invalidate()
        cachedZoomAnchor = nil
        guard let asset, let camera = cameraNode, let target = targetNode else { return }
        let orthographic = camera.camera?.usesOrthographicProjection ?? false
        camera.camera?.fieldOfView = CADSceneFactory.cameraFieldOfView
        let fit = CADSceneFactory.cameraFit(
            for: asset,
            orientation: camera.simdOrientation,
            aspect: bounds.height > 0 ? Float(bounds.width / bounds.height) : 1,
            orthographic: orthographic
        )
        target.simdPosition = fit.target
        camera.simdPosition = fit.target + camera.simdOrientation.act(SIMD3<Float>(0, 0, 1)) * fit.distance
        if orthographic { camera.camera?.orthographicScale = fit.orthographicScale }
        cameraDidMove()
    }

    private func cameraDidMove() {
        publishCameraOrientation()
        // The overlay projects itself from the rendered camera each frame,
        // so a camera move only needs a new frame.
        setNeedsDisplay(bounds)
    }

    /// World point under a screen location: the surface under the cursor if
    /// there is one, otherwise the point on the focal plane through the target.
    func worldPoint(under screenPoint: CGPoint) -> SIMD3<Float> {
        let hits = hitTest(screenPoint, options: [
            .categoryBitMask: 1,
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: false
        ])
        if let hit = hits.first {
            return hit.worldCoordinates.simdVector
        }
        let target = targetNode?.simdPosition ?? .zero
        return cadProjector?.unproject(cadScreenPoint(screenPoint), atDepthOf: target) ?? target
    }

    /// Depth slack (in view-space units) when deciding whether an edge or
    /// vertex is hidden behind the face under the cursor.
    private var depthTolerance: Float {
        guard let camera = cameraNode, let target = targetNode else { return 0.01 }
        return 0.005 * max(simd_length(camera.simdPosition - target.simdPosition), 1)
    }

    private var cameraNode: SCNNode? {
        pointOfView ?? scene?.rootNode.childNode(withName: "Camera", recursively: true)
    }

    private var targetNode: SCNNode? {
        scene?.rootNode.childNode(withName: "CameraTarget", recursively: true)
    }

    // MARK: - Picking and highlighting

    var selectionMode = CADSelectionMode.automatic

    func target(at screenPoint: CGPoint, vertexRadius: CGFloat = 9, edgeRadius: CGFloat = 4) -> SmartSelectionTarget? {
        guard let asset else { return nil }
        return CADPicker(asset: asset, displayOptions: displayOptions, depthTolerance: depthTolerance,
                         mode: selectionMode, vertexRadius: vertexRadius, edgeRadius: edgeRadius)
            .target(in: self, at: screenPoint)
    }

    func setHover(_ target: SmartSelectionTarget?) {
        guard target != currentHover else { return }
        currentHover = target
        applyHighlight(target)
        refreshVectorOverlay()
        hoverDidChange(target)
        onHover?(target)
    }

    func hoverDidChange(_ target: SmartSelectionTarget?) {}

    /// Faces are highlighted with a separate overlay node holding just that
    /// face's triangles; the model geometry itself is never mutated (mutating
    /// its materials races SceneKit's render thread). Edges are highlighted
    /// only in the 2D overlay.
    private func applyHighlight(_ target: SmartSelectionTarget?) {
        faceHighlightNode?.removeFromParentNode()
        faceHighlightNode = nil
        highlightedEdgePoints = []
        highlightedVertex = nil

        guard let target, !selection.contains(target) else { return }
        switch target {
        case .face(let index, _):
            faceHighlightNode = addFaceHighlightNode(index: index, name: "CADFaceHighlight")
        case .edge(let index, _):
            highlightedEdgePoints = asset?.edgePoints(index: index) ?? []
        case .vertex(_, let position):
            highlightedVertex = position
        }
    }

    private func addFaceHighlightNode(index: Int, name: String) -> SCNNode? {
        guard let asset,
              let geometry = CADSceneFactory.makeFaceHighlightGeometry(for: asset, faceIndex: index),
              let modelRoot = scene?.rootNode.childNode(withName: CADSceneFactory.modelNodeName, recursively: false)
        else { return nil }
        let node = SCNNode(geometry: geometry)
        node.name = name
        node.categoryBitMask = 8
        modelRoot.addChildNode(node)
        return node
    }

    /// Publishes the current highlight/measurement state for the render
    /// thread; projection happens there, per frame.
    func refreshVectorOverlay() {
        overlayRenderer.state.set(CADOverlayModel(
            edgePolyline: highlightedEdgePoints.map(\.simdVector),
            vertex: highlightedVertex?.simdVector,
            selectedEdges: selectedEdges,
            selectedVertices: selectedVertices,
            measurement: measurementPoints.map(\.simdVector),
            axisProbeLength: axisProbeLength,
            viewportSize: bounds.size
        ))
        requestOverlayFrame()
    }

    /// Asks for one frame after an overlay-only change, which leaves the scene
    /// graph untouched. On the Mac, invalidating the view does not reliably
    /// wake an idle SCNView. A transform change does, as camera moves show, so
    /// nudge an empty node: SceneKit then draws on demand, with no continuous
    /// rendering.
    private func requestOverlayFrame() {
        #if os(iOS)
        setNeedsDisplay()
        #else
        if let root = scene?.rootNode {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0
            SCNTransaction.disableActions = true
            if frameRequestNode.parent !== root { root.addChildNode(frameRequestNode) }
            frameRequestNode.simdPosition.x = frameRequestNode.simdPosition.x == 0 ? 0.001 : 0
            SCNTransaction.commit()
        } else {
            frameRequestNode.removeFromParentNode()
        }
        needsDisplay = true
        #endif
    }
}
