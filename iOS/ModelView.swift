import SceneKit
import SwiftUI

struct ModelView: UIViewRepresentable {
    let asset: CADModelAsset
    let options: CADDisplayOptions
    let perspective: Bool
    let snap: CADStandardView?
    let fitRequest: Int
    let selectionMode: CADSelectionMode
    /// Safe area measured by SwiftUI outside `ignoresSafeArea`, which can
    /// leave the UIKit view's own insets at zero.
    let controlInsets: EdgeInsets
    let measured: (SmartMeasurementResult?) -> Void

    func makeUIView(context: Context) -> TouchViewer {
        let view = TouchViewer(asset: asset)
        view.measured = measured
        return view
    }

    func updateUIView(_ view: TouchViewer, context: Context) {
        view.selectionMode = selectionMode
        let rightToLeft = context.environment.layoutDirection == .rightToLeft
        view.cubeOnLeft = rightToLeft
        view.controlInsets = UIEdgeInsets(top: controlInsets.top,
                                          left: rightToLeft ? controlInsets.trailing : controlInsets.leading,
                                          bottom: controlInsets.bottom,
                                          right: rightToLeft ? controlInsets.leading : controlInsets.trailing)
        view.configure(options: options, perspective: perspective, snap: snap, request: fitRequest)
    }
}

/// UIKit input adapter. The model scene, camera, picker, measurement
/// session, view cube and selection overlay are also used on the Mac.
final class TouchViewer: CADSceneView, UIGestureRecognizerDelegate {
    let measurements: SmartMeasurementSession
    var measured: ((SmartMeasurementResult?) -> Void)?
    /// Keeps the cube clear of the bars. The model and Fit use the full bounds.
    var controlInsets = UIEdgeInsets.zero {
        didSet { if controlInsets != oldValue { setNeedsLayout() } }
    }
    /// The SwiftUI menu over the cube is top trailing: left in right-to-left layouts.
    var cubeOnLeft = false {
        didSet { if cubeOnLeft != oldValue { setNeedsLayout() } }
    }
    private let cube = CADOrientationCubeSceneView(frame: .zero)
    private var lastSize = CGSize.zero
    private var lastRequest: Int?
    private var hasNavigated = false
    private var pinchAnchor: SIMD3<Float>?
    private var loupe: UITextLoupeSession?

    /// Bare lines and drawing ink follow the light/dark backdrop.
    override var drawingInk: CADDrawingInk {
        traitCollection.userInterfaceStyle == .dark ? .darkAppearance : .lightAppearance
    }

    init(asset: CADModelAsset) {
        measurements = SmartMeasurementSession(asset: asset)
        super.init(frame: .zero, options: nil)
        self.asset = asset
        backgroundColor = .clear
        antialiasingMode = .multisampling4X
        scene = CADSceneFactory.makeScene(for: asset)
        pointOfView = scene?.rootNode.childNode(withName: "Camera", recursively: true)
        if !asset.isPlanar {
            addSubview(cube)
            cube.isUserInteractionEnabled = false
            onCameraOrientationChanged = { [weak cube] in cube?.cameraOrientation = $0 }
            install(UIRotationGestureRecognizer(target: self, action: #selector(rolled)))
        }
        measurements.onResult = { [weak self] result in
            self?.updateMeasurementOverlay(result)
            self?.measured?(result)
        }
        onHover = measurements.hover
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.maximumNumberOfTouches = 2
        install(drag)
        install(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        install(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        if !asset.isMesh {
            install(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
            let preview = UILongPressGestureRecognizer(target: self, action: #selector(previewed))
            preview.minimumPressDuration = 0.25
            install(preview)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshMeasurement),
                                               name: .cadMeasurementOptionsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshMeasurement),
                                               name: .cadLengthUnitDidChange, object: nil)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TouchViewer, _: UITraitCollection) in
            view.applyDisplayOptions(view.displayOptions)
        }
    }

    required init?(coder: NSCoder) { nil }

    @objc private func refreshMeasurement() { measurements.refresh() }

    func configure(options: CADDisplayOptions, perspective: Bool, snap: CADStandardView?, request: Int) {
        if options != displayOptions || lastRequest == nil { applyDisplayOptions(options) }
        if pointOfView?.camera?.usesOrthographicProjection == perspective {
            setCameraProjection(perspective ? .perspective : .orthographic, keepDistance: true)
        }
        guard lastRequest != request else { return }
        defer { lastRequest = request }
        if let snap, lastRequest != nil {
            self.snap(to: snap)
        } else {
            if let snap { pointOfView?.simdOrientation = CADSceneFactory.cameraOrientation(for: snap) }
            resetView()
        }
    }

    static func cubeSide(in size: CGSize) -> CGFloat {
        min(158, min(size.width, size.height) * 0.36)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Same rectangle and size rule as the SwiftUI menu over the cube.
        let safe = bounds.inset(by: controlInsets)
        // Mid-resize, old insets can exceed the new bounds and leave a null or
        // negative rectangle. Read `size` directly: CGRect.width is never negative.
        if safe.size.width > 0, safe.size.height > 0 {
            let side = Self.cubeSide(in: safe.size)
            cube.frame = CGRect(x: cubeOnLeft ? safe.minX : safe.maxX - side, y: safe.minY,
                                width: side, height: side)
        } else {
            cube.frame = .zero
        }
        if bounds.size != lastSize {
            lastSize = bounds.size
            if !hasNavigated { fitView() }
            refreshVectorOverlay()
        }
    }

    private func install(_ gesture: UIGestureRecognizer) {
        gesture.delegate = self
        addGestureRecognizer(gesture)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        func navigation(_ gesture: UIGestureRecognizer) -> Bool {
            gesture is UIPanGestureRecognizer || gesture is UIPinchGestureRecognizer || gesture is UIRotationGestureRecognizer
        }
        return navigation(gestureRecognizer) && navigation(otherGestureRecognizer)
    }

    private func resetView() {
        hasNavigated = false
        if bounds.width > 0 && bounds.height > 0 { fitView() }
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { beginDrag(at: gesture.location(in: self)) }
        guard gesture.state == .changed else { return }
        hasNavigated = true
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        if gesture.numberOfTouches == 2 || isPlanar {
            pan(deltaX: delta.x, deltaY: delta.y, unitsPerPoint: viewportScale)
        } else {
            let speed = Float.pi / Float(min(bounds.width, bounds.height))
            rotateCamera(yaw: -Float(delta.x) * speed, pitch: -Float(delta.y) * speed, roll: 0)
        }
    }

    @objc private func rolled(_ gesture: UIRotationGestureRecognizer) {
        if gesture.state == .began { beginDrag(at: gesture.location(in: self)) }
        guard gesture.state == .changed else { return }
        hasNavigated = true
        rotateCamera(yaw: 0, pitch: 0, roll: -Float(gesture.rotation))
        gesture.rotation = 0
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { pinchAnchor = worldPoint(under: gesture.location(in: self)) }
        guard gesture.state == .changed else { return }
        magnify(by: Float(gesture.scale), anchor: pinchAnchor)
        gesture.scale = 1
    }

    func magnify(by scale: Float, anchor: SIMD3<Float>? = nil) {
        hasNavigated = true
        zoom(by: 1 / CGFloat(scale), anchor: anchor, useLens: true)
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        setHover(gesture.state == .ended || gesture.state == .cancelled ? nil : target(at: gesture.location(in: self)))
    }

    @objc private func previewed(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                loupe = UITextLoupeSession.begin(at: point, fromSelectionWidgetView: nil, in: self)
            }
            loupe?.move(to: point, withCaretRect: .null, trackingCaret: false)
            setHover(touchTarget(at: point))
        default:
            loupe?.invalidate()
            loupe = nil
            if gesture.state == .ended {
                select(at: point)
            } else {
                setHover(nil)
            }
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        select(at: gesture.location(in: self))
    }

    private func touchTarget(at point: CGPoint) -> SmartSelectionTarget? {
        target(at: point, vertexRadius: selectionMode == .vertices ? 22 : 13,
               edgeRadius: selectionMode == .edges ? 20 : 10)
    }

    func select(at point: CGPoint) {
        setHover(nil)
        if let selected = touchTarget(at: point) {
            measurements.select(selected)
        } else {
            measurements.deselect()
        }
    }
}
