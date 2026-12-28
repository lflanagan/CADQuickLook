#if os(iOS)
import UIKit
private typealias CubeColor = UIColor
#else
import AppKit
private typealias CubeColor = NSColor
#endif
import SceneKit
import simd

#if os(macOS)
@MainActor
final class CADOrientationWidgetView: NSView, NSMenuDelegate {
    var onSnap: ((CADStandardView) -> Void)? {
        didSet { cubeView.onSnap = onSnap }
    }
    /// Called with the cube-corner direction (each component ±1) to look from.
    var onSnapCorner: ((SIMD3<Float>) -> Void)? {
        didSet { cubeView.onSnapCorner = onSnapCorner }
    }
    var onProjectionChange: ((CADCameraProjection) -> Void)?
    /// Opens the full Settings window. When set, the menu ends with a
    /// "Settings…" item; Quick Look leaves it nil (the app's Settings window
    /// isn't reachable from the preview panel).
    var onOpenSettings: (() -> Void)? {
        didSet { rebuildMenu() }
    }
    /// 2D drawings have a fixed top-down view, so the cube is hidden.
    var isPlanar = false {
        didSet { cubeView.isHidden = isPlanar }
    }

    var cameraOrientation = CADSceneFactory.cameraOrientation(offset: CADSceneFactory.defaultCameraOffset) {
        didSet { cubeView.cameraOrientation = cameraOrientation }
    }

    private let cubeView = CADOrientationCubeSceneView(frame: .zero, options: nil)
    private let viewsButton = NSButton(frame: .zero)
    private var viewsMenu: NSMenu?
    /// The gear button that opens the views and settings menu. The host
    /// places it (top-left corner); the cube only owns the menu.
    var menuButton: NSView { viewsButton }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        cubeView.translatesAutoresizingMaskIntoConstraints = false
        viewsButton.translatesAutoresizingMaskIntoConstraints = false
        cubeView.wantsLayer = true
        cubeView.layer?.isOpaque = false
        cubeView.layer?.backgroundColor = NSColor.clear.cgColor
        cubeView.layer?.zPosition = 0
        addSubview(cubeView)

        configureViewsMenu()
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 130),
            heightAnchor.constraint(equalToConstant: 140),
            cubeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            cubeView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            cubeView.topAnchor.constraint(equalTo: topAnchor),
            cubeView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            viewsButton.widthAnchor.constraint(equalToConstant: 28),
            viewsButton.heightAnchor.constraint(equalToConstant: 28)
        ])
        cubeView.cameraOrientation = cameraOrientation
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 130, height: 140) }

    private func configureViewsMenu() {
        // A round glass button with the gear centred in it; clicking pops
        // the menu up just below.
        viewsButton.title = ""
        viewsButton.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Views and settings")
        viewsButton.imagePosition = .imageOnly
        viewsButton.imageScaling = .scaleNone
        viewsButton.bezelStyle = .glass
        viewsButton.borderShape = .circle
        viewsButton.controlSize = .regular
        viewsButton.contentTintColor = .labelColor
        viewsButton.focusRingType = .none
        viewsButton.toolTip = "Views and settings"
        viewsButton.setAccessibilityLabel("Views and settings")
        viewsButton.target = self
        viewsButton.action = #selector(showMenu(_:))
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu(title: "Views and Settings")
        menu.delegate = self
        // Every setting is one item with the choices in a submenu, so the
        // menu stays short.
        addSubmenu(to: menu, title: "Standard Views", prefix: "view",
                   choices: CADStandardView.allCases.map { ($0.rawValue, $0.title) })
        menu.addItem(.separator())
        addSubmenu(to: menu, title: "Shading", prefix: "shading",
                   choices: CADShadingMode.allCases.map { ($0.rawValue, $0.title) })
        addSubmenu(to: menu, title: "Hidden Edges", prefix: "hidden",
                   choices: CADHiddenEdgeMode.allCases.map { ($0.rawValue, $0.title) })
        addSubmenu(to: menu, title: "Tangent Edges", prefix: "tangent",
                   choices: CADTangentEdgeMode.allCases.map { ($0.rawValue, $0.title) })
        addSubmenu(to: menu, title: "Projection", prefix: "projection",
                   choices: CADCameraProjection.allCases.map { ($0.rawValue, $0.title) })
        menu.addItem(.separator())
        addSubmenu(to: menu, title: "Units", prefix: "unit",
                   choices: CADLengthUnit.allCases.map { ($0.rawValue, "\($0.title) (\($0.symbol))") })
        let measure = addSubmenu(to: menu, title: "Measure", prefix: "circular",
                                 choices: CADCircularMeasure.allCases.map { ($0.rawValue, $0.title) },
                                 header: "Circles and cylinders")
        measure.submenu?.addItem(.separator())
        measure.submenu?.addItem(.sectionHeader(title: "Two selections"))
        for choice in CADPairMeasure.allCases {
            measure.submenu?.addItem(choiceItem(prefix: "pair", rawValue: choice.rawValue, title: choice.title))
        }
        measure.submenu?.addItem(.separator())
        measure.submenu?.addItem(.sectionHeader(title: "Precision"))
        for choice in CADMeasurementPrecision.allCases {
            measure.submenu?.addItem(choiceItem(prefix: "precision", rawValue: choice.rawValue, title: choice.title))
        }
        measure.submenu?.addItem(.separator())
        measure.submenu?.addItem(choiceItem(prefix: "details", rawValue: "toggle", title: "Show Details"))
        menu.addItem(.separator())
        let navigation = addSubmenu(to: menu, title: "Navigation", prefix: "preset",
                                    choices: CADNavigationPreset.allCases.map { ($0.rawValue, $0.title) })
        navigation.submenu?.addItem(.separator())
        for choice in CADOrbitPivotMode.allCases {
            navigation.submenu?.addItem(choiceItem(prefix: "pivot", rawValue: choice.rawValue, title: choice.title))
        }
        if onOpenSettings != nil {
            menu.addItem(.separator())
            let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: "")
            settings.target = self
            settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
            menu.addItem(settings)
        }

        refreshChecks(in: menu)
        viewsMenu = menu
    }

    @discardableResult
    private func addSubmenu(
        to menu: NSMenu,
        title: String,
        prefix: String,
        choices: [(rawValue: String, title: String)],
        header: String? = nil
    ) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        if let header { submenu.addItem(.sectionHeader(title: header)) }
        for choice in choices {
            submenu.addItem(choiceItem(prefix: prefix, rawValue: choice.rawValue, title: choice.title))
        }
        parent.submenu = submenu
        menu.addItem(parent)
        return parent
    }

    private func choiceItem(prefix: String, rawValue: String, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(selectChoice(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = "\(prefix):\(rawValue)"
        // Settings apply without closing the menu, so several can be tried
        // in a row. Standard views move the camera, so they close it.
        if prefix != "view" {
            item.view = CADMenuChoiceView(title: title) { [weak self] in self?.apply("\(prefix):\(rawValue)") }
        }
        return item
    }

    /// The raw value currently selected for each setting prefix; nil for
    /// actions (standard views).
    private func selectedRawValue(for prefix: String) -> String? {
        let options = CADPreferences.displayOptions
        switch prefix {
        case "shading": return options.shading.rawValue
        case "hidden": return options.hiddenEdges.rawValue
        case "tangent": return options.tangentEdges.rawValue
        case "projection": return CADPreferences.cameraProjection.rawValue
        case "unit": return CADPreferences.lengthUnit.rawValue
        case "circular": return CADPreferences.circularMeasure.rawValue
        case "pair": return CADPreferences.pairMeasure.rawValue
        case "precision": return CADPreferences.measurementPrecision.rawValue
        case "details": return CADPreferences.showsMeasurementDetails ? "toggle" : "off"
        case "preset": return CADPreferences.navigationPreset.rawValue
        case "pivot": return CADPreferences.orbitPivot.rawValue
        default: return nil
        }
    }

    private func refreshChecks(in menu: NSMenu) {
        for item in menu.items {
            if let submenu = item.submenu {
                refreshChecks(in: submenu)
                continue
            }
            guard let identifier = item.representedObject as? String,
                  let separator = identifier.firstIndex(of: ":") else { continue }
            let prefix = String(identifier[..<separator])
            let rawValue = String(identifier[identifier.index(after: separator)...])
            guard let selected = selectedRawValue(for: prefix) else { continue }
            item.state = rawValue == selected ? .on : .off
            item.view?.needsDisplay = true
        }
    }

    /// Applies a "prefix:rawValue" choice.
    private func apply(_ identifier: String) {
        guard let separator = identifier.firstIndex(of: ":") else { return }
        let prefix = String(identifier[..<separator])
        let rawValue = String(identifier[identifier.index(after: separator)...])
        var options = CADPreferences.displayOptions
        switch prefix {
        case "view":
            if let view = CADStandardView(rawValue: rawValue) { onSnap?(view) }
        case "shading":
            if let mode = CADShadingMode(rawValue: rawValue) { options.shading = mode }
            CADPreferences.setDisplayOptions(options)
        case "hidden":
            if let mode = CADHiddenEdgeMode(rawValue: rawValue) { options.hiddenEdges = mode }
            CADPreferences.setDisplayOptions(options)
        case "tangent":
            if let mode = CADTangentEdgeMode(rawValue: rawValue) { options.tangentEdges = mode }
            CADPreferences.setDisplayOptions(options)
        case "projection":
            if let projection = CADCameraProjection(rawValue: rawValue) {
                CADPreferences.setCameraProjection(projection)
                onProjectionChange?(projection)
            }
        case "unit":
            if let unit = CADLengthUnit(rawValue: rawValue) { CADPreferences.setLengthUnit(unit) }
        case "circular":
            if let measure = CADCircularMeasure(rawValue: rawValue) { CADPreferences.setCircularMeasure(measure) }
        case "pair":
            if let measure = CADPairMeasure(rawValue: rawValue) { CADPreferences.setPairMeasure(measure) }
        case "precision":
            if let precision = CADMeasurementPrecision(rawValue: rawValue) { CADPreferences.setMeasurementPrecision(precision) }
        case "details":
            CADPreferences.setShowsMeasurementDetails(!CADPreferences.showsMeasurementDetails)
        case "preset":
            if let preset = CADNavigationPreset(rawValue: rawValue) { CADPreferences.setNavigationPreset(preset) }
        case "pivot":
            if let mode = CADOrbitPivotMode(rawValue: rawValue) { CADPreferences.setOrbitPivot(mode) }
        default:
            break
        }
        if let menu = viewsMenu { refreshChecks(in: menu) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        onProjectionChange?(CADPreferences.cameraProjection)
        refreshChecks(in: menu)
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        onOpenSettings?()
    }

    @objc private func selectChoice(_ sender: NSMenuItem) {
        if let identifier = sender.representedObject as? String { apply(identifier) }
    }

    @objc private func showMenu(_ sender: NSButton) {
        guard let menu = viewsMenu else { return }
        let below = sender.isFlipped ? sender.bounds.maxY + 4 : sender.bounds.minY - 4
        // Pop up after the click finishes, so the button shows a brief press
        // and returns to normal instead of staying pressed while the menu is
        // open (popUp runs its own tracking loop inside this call).
        DispatchQueue.main.async { [weak sender] in
            guard let sender else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: below), in: sender)
        }
    }
}

#endif

@MainActor
final class CADOrientationCubeSceneView: SCNView {
    var onSnap: ((CADStandardView) -> Void)?
    var onSnapCorner: ((SIMD3<Float>) -> Void)?
    var cameraOrientation = CADSceneFactory.cameraOrientation(offset: CADSceneFactory.defaultCameraOffset) {
        didSet { updateCamera() }
    }

    private let cameraNode = SCNNode()
    private let cubeCenter = SCNVector3(0.67, 0.67, 0.67)
    private let halfSize: Float = 0.67
    private let cornerRadius: CGFloat = 0.3

    override init(frame frameRect: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frameRect, options: options)
        configureScene()
    }

    required init?(coder: NSCoder) { nil }

    #if os(macOS)
    private var trackingArea: NSTrackingArea?
    private var hoveredNode: SCNNode?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        setHovered(clickableNode(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
    }

    override func mouseDown(with event: NSEvent) {
        // The cube turns under the cursor after a snap, so drop the highlight
        // now; the next mouse move re-evaluates it.
        setHovered(nil)
        snap(at: convert(event.locationInWindow, from: nil))
    }

    private func snap(at point: CGPoint) {
        guard let hit = clickableNode(at: point), let name = hit.name else { return }
        if name.hasPrefix("view:"), let view = CADStandardView(rawValue: String(name.dropFirst(5))) {
            onSnap?(view)
        } else if name == "corner" {
            onSnapCorner?(simd_normalize(hit.simdPosition - cubeCenter.simdVector))
        }
    }

    /// The face or corner pad under the cursor, if any.
    private func clickableNode(at point: CGPoint) -> SCNNode? {
        let hits = hitTest(point, options: [
            .categoryBitMask: 2,
            .searchMode: SCNHitTestSearchMode.closest.rawValue
        ])
        return hits.first?.node
    }

    /// Tints the hovered face/pad with the accent colour so it reads as clickable.
    private func setHovered(_ node: SCNNode?) {
        guard node !== hoveredNode else { return }
        // Black is SceneKit's "no emission"; nil is not.
        hoveredNode?.geometry?.firstMaterial?.emission.contents = NSColor.black
        hoveredNode = node
        node?.geometry?.firstMaterial?.emission.contents = NSColor.controlAccentColor.withAlphaComponent(0.55)
        if node != nil { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        needsDisplay = true
    }

    #endif

    private func configureScene() {
        let scene = SCNScene()
        scene.background.contents = CubeColor.clear
        backgroundColor = .clear
        allowsCameraControl = false
        autoenablesDefaultLighting = false
        antialiasingMode = .multisampling4X
        self.scene = scene

        addCube(to: scene)
        addAxis(label: "X", direction: SIMD3<Float>(1, 0, 0), color: .systemRed, to: scene)
        addAxis(label: "Y", direction: SIMD3<Float>(0, 1, 0), color: .systemGreen, to: scene)
        addAxis(label: "Z", direction: SIMD3<Float>(0, 0, 1), color: .systemBlue, to: scene)

        cameraNode.camera = SCNCamera()
        cameraNode.camera?.usesOrthographicProjection = true
        cameraNode.camera?.orthographicScale = 2.2
        cameraNode.camera?.automaticallyAdjustsZRange = true
        scene.rootNode.addChildNode(cameraNode)
        pointOfView = cameraNode
        updateCamera()
    }

    private func addCube(to scene: SCNScene) {
        // A heavily rounded body, Onshape-style: flat face pads in the middle
        // of each side and small round pads on the corners.
        let cube = SCNBox(width: 1.34, height: 1.34, length: 1.34, chamferRadius: cornerRadius)
        let baseMaterial = SCNMaterial()
        baseMaterial.diffuse.contents = CubeColor(white: 0.20, alpha: 1)
        baseMaterial.metalness.contents = 0.1
        baseMaterial.roughness.contents = 0.64
        cube.materials = [baseMaterial]
        let cubeNode = SCNNode(geometry: cube)
        cubeNode.position = cubeCenter
        cubeNode.categoryBitMask = 1
        scene.rootNode.addChildNode(cubeNode)

        // Each face's (right, up, normal) matches the standard view that looks at
        // it, so the labels read upright with Z up (Top/Bottom use ±Y as up).
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)
        addFace("Top", view: .top, position: SCNVector3(0.67, 0.67, 1.36), right: x, up: y, normal: z, to: scene)
        addFace("Bottom", view: .bottom, position: SCNVector3(0.67, 0.67, -0.02), right: x, up: -y, normal: -z, to: scene)
        addFace("Front", view: .front, position: SCNVector3(0.67, -0.02, 0.67), right: x, up: z, normal: -y, to: scene)
        addFace("Back", view: .back, position: SCNVector3(0.67, 1.36, 0.67), right: -x, up: z, normal: y, to: scene)
        addFace("Right", view: .right, position: SCNVector3(1.36, 0.67, 0.67), right: y, up: z, normal: x, to: scene)
        addFace("Left", view: .left, position: SCNVector3(-0.02, 0.67, 0.67), right: -y, up: z, normal: -x, to: scene)
        addCorners(to: scene)
    }

    /// A round pad sitting on each of the eight rounded corners; clicking one
    /// snaps to the isometric view looking from that corner.
    private func addCorners(to scene: SCNScene) {
        let radius = Float(cornerRadius)
        for sx: Float in [-1, 1] {
            for sy: Float in [-1, 1] {
                for sz: Float in [-1, 1] {
                    let sign = SIMD3<Float>(sx, sy, sz)
                    let normal = simd_normalize(sign)
                    let pad = SCNPlane(width: 0.3, height: 0.3)
                    pad.cornerRadius = 0.15
                    let material = SCNMaterial()
                    material.diffuse.contents = CubeColor(white: 0.34, alpha: 1)
                    material.roughness.contents = 0.72
                    material.isDoubleSided = false
                    pad.materials = [material]
                    let node = SCNNode(geometry: pad)
                    node.name = "corner"
                    // The corner is a sphere octant of `radius` centred `radius`
                    // inside the corner; the pad sits just off its surface.
                    let sphereCenter = cubeCenter.simdVector + sign * (halfSize - radius)
                    node.simdPosition = sphereCenter + normal * (radius + 0.012)
                    node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 0, 1), to: normal)
                    node.categoryBitMask = 2
                    scene.rootNode.addChildNode(node)
                }
            }
        }
    }

    private func addFace(
        _ title: String,
        view: CADStandardView,
        position: SCNVector3,
        right: SIMD3<Float>,
        up: SIMD3<Float>,
        normal: SIMD3<Float>,
        to scene: SCNScene
    ) {
        let plane = SCNPlane(width: 0.8, height: 0.8)
        plane.cornerRadius = 0.12
        let material = SCNMaterial()
        material.diffuse.contents = faceImage(title)
        material.roughness.contents = 0.72
        material.isDoubleSided = false
        plane.materials = [material]
        let node = SCNNode(geometry: plane)
        node.name = "view:\(view.rawValue)"
        node.position = position
        node.simdOrientation = simd_quatf(simd_float3x3(columns: (right, up, normal)))
        node.categoryBitMask = 2
        scene.rootNode.addChildNode(node)
    }

    private func addAxis(label: String, direction: SIMD3<Float>, color: CubeColor, to scene: SCNScene) {
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.emission.contents = color
        material.lightingModel = .constant
        material.readsFromDepthBuffer = false
        material.writesToDepthBuffer = false

        let length: Float = 1.72
        let line = SCNCylinder(radius: 0.018, height: CGFloat(length))
        line.radialSegmentCount = 8
        line.materials = [material]
        let lineNode = SCNNode(geometry: line)
        lineNode.simdPosition = direction * (length * 0.5)
        lineNode.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: direction)
        lineNode.renderingOrder = 20
        scene.rootNode.addChildNode(lineNode)

        let text = SCNText(string: label, extrusionDepth: 0.006)
        text.font = .systemFont(ofSize: 1, weight: .heavy)
        text.flatness = 0.04
        text.materials = [material]
        let textNode = SCNNode(geometry: text)
        textNode.simdPosition = direction * 1.88
        textNode.scale = SCNVector3(0.36, 0.36, 0.36)
        let bounds = textNode.boundingBox
        textNode.pivot = SCNMatrix4MakeTranslation(
            (bounds.min.x + bounds.max.x) * 0.5,
            (bounds.min.y + bounds.max.y) * 0.5,
            0
        )
        let billboard = SCNBillboardConstraint()
        billboard.freeAxes = .all
        textNode.constraints = [billboard]
        textNode.renderingOrder = 30
        scene.rootNode.addChildNode(textNode)
    }

    #if os(iOS)
    private func faceImage(_ title: String) -> UIImage {
        let size = CGSize(width: 160, height: 160)
        return UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(white: 0.28, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 14).fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: title.count > 5 ? 34 : 40, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            let label = title as NSString
            let textSize = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
                       withAttributes: attributes)
        }
    }
    #else
    private func faceImage(_ title: String) -> NSImage {
        let size = NSSize(width: 160, height: 160)
        let image = NSImage(size: size)
        image.lockFocus()
        CubeColor(white: 0.28, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 14, yRadius: 14).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: title.count > 5 ? 25 : 30, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = title.size(withAttributes: attributes)
        title.draw(
            at: NSPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
            withAttributes: attributes
        )
        image.unlockFocus()
        return image
    }

    #endif

    /// Mirrors the main camera's orientation (including roll) so the cube
    /// always shows exactly how the model is oriented on screen.
    private func updateCamera() {
        let backward = cameraOrientation.act(SIMD3<Float>(0, 0, 1))
        cameraNode.simdOrientation = cameraOrientation
        cameraNode.simdPosition = cubeCenter.simdVector + backward * 5
        setNeedsDisplay(bounds)
    }
}

#if os(macOS)
/// A menu row that applies its choice on click and leaves the menu open.
/// NSMenu closes after any ordinary item is chosen; an item with a custom
/// view handles its own clicks, so this one draws like a standard row
/// (checkmark, title, rounded highlight) and runs `onChoose` in place.
@MainActor
private final class CADMenuChoiceView: NSView {
    private let title: String
    private let onChoose: () -> Void
    private static let font = NSFont.menuFont(ofSize: 0)
    private static let checkWidth: CGFloat = 22
    private static let horizontalInset: CGFloat = 5

    init(title: String, onChoose: @escaping () -> Void) {
        self.title = title
        self.onChoose = onChoose
        let textWidth = (title as NSString).size(withAttributes: [.font: Self.font]).width
        super.init(frame: NSRect(x: 0, y: 0, width: ceil(textWidth) + Self.checkWidth + 40, height: 24))
        autoresizingMask = [.width]
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let item = enclosingMenuItem
        let highlighted = item?.isHighlighted ?? false
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: Self.horizontalInset, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        let color: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let textHeight = (title as NSString).size(withAttributes: attributes).height
        let baseline = (bounds.height - textHeight) / 2
        if item?.state == .on {
            ("✓" as NSString).draw(at: NSPoint(x: Self.horizontalInset + 6, y: baseline), withAttributes: attributes)
        }
        (title as NSString).draw(at: NSPoint(x: Self.horizontalInset + Self.checkWidth, y: baseline), withAttributes: attributes)
    }

    override func mouseUp(with event: NSEvent) {
        onChoose()
    }

    override func accessibilityPerformPress() -> Bool {
        onChoose()
        return true
    }
}
#endif
