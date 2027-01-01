import AppKit
import SceneKit
import simd

@MainActor
final class InteractiveCADView: CADSceneView {
    private var trackingAreaReference: NSTrackingArea?
    private var navigationPreset: CADNavigationPreset {
        CADPreferences.navigationPreset
    }

    override var drawingInk: CADDrawingInk {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .darkAppearance : .lightAppearance
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions(displayOptions)
    }

    override func hoverDidChange(_ target: SmartSelectionTarget?) {
        // Crosshair over a snappable vertex or edge confirms the snap.
        switch target {
        case .vertex, .edge: NSCursor.crosshair.set()
        default: NSCursor.arrow.set()
        }
    }

    override var acceptsFirstResponder: Bool { true }

    /// Text placed on the pasteboard by Cmd+C / Edit > Copy; nil when there is
    /// nothing to copy.
    var onCopy: (() -> String?)?
    /// Called only after the pasteboard confirms it holds the copied text.
    var onDidCopy: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        guard let text = onCopy?() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let written = pasteboard.setString(text, forType: .string)
        if written, pasteboard.string(forType: .string) == text {
            onDidCopy?()
        }
    }

    /// Quick Look hosts the view remotely, where the Edit menu is Finder's;
    /// handle the key equivalent directly so copying works there too.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c", onCopy?() != nil {
            copy(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private var lastLayoutSize = CGSize.zero

    override func layout() {
        super.layout()
        // Only a resize needs a new frame, so a layout pass can never keep
        // itself going through the frame it requests.
        guard bounds.size != lastLayoutSize else { return }
        lastLayoutSize = bounds.size
        // The render thread resizes the overlay scene from this snapshot;
        // the main thread never touches the SpriteKit nodes.
        refreshVectorOverlay()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingAreaReference = area
    }

    // MARK: - Mouse

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        setHover(target(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        setHover(nil)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // CATIA: middle + left drag rotates, so a left press during a middle drag is not a pick.
        if navigationPreset == .catia, NSEvent.pressedMouseButtons & (1 << 2) != 0 { return }
        let point = convert(event.locationInWindow, from: nil)
        if let target = target(at: point) {
            setHover(target)
            onSelect?(target)
        } else {
            // First, so deselecting does not highlight the old hover again.
            setHover(nil)
            onDeselect?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // With both buttons held AppKit reports left-button drags, so CATIA's
        // middle + left rotate arrives here rather than in otherMouseDragged.
        guard navigationPreset == .catia, NSEvent.pressedMouseButtons & (1 << 2) != 0 else { return }
        orbit(deltaX: event.deltaX, deltaY: event.deltaY)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        beginDrag(at: convert(event.locationInWindow, from: nil))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard navigationPreset == .onshape else { return }
        if event.modifierFlags.contains(.control) {
            pan(deltaX: event.deltaX, deltaY: event.deltaY)
        } else {
            orbit(deltaX: event.deltaX, deltaY: event.deltaY)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        beginDrag(at: convert(event.locationInWindow, from: nil))
    }

    override func otherMouseDragged(with event: NSEvent) {
        switch navigationPreset {
        case .onshape:
            pan(deltaX: event.deltaX, deltaY: event.deltaY)
        case .solidWorks:
            if event.modifierFlags.contains(.shift) {
                dragZoom(deltaY: event.deltaY)
            } else if event.modifierFlags.contains(.control) {
                pan(deltaX: event.deltaX, deltaY: event.deltaY)
            } else {
                orbit(deltaX: event.deltaX, deltaY: event.deltaY)
            }
        case .nx, .creo:
            if event.modifierFlags.contains(.shift) {
                pan(deltaX: event.deltaX, deltaY: event.deltaY)
            } else if event.modifierFlags.contains(.control) {
                if navigationPreset == .creo, abs(event.deltaX) > abs(event.deltaY) {
                    // Creo "turn": spin about the axis pointing out of the screen.
                    rotateCamera(yaw: 0, pitch: 0, roll: Float(-event.deltaX * 0.008))
                } else {
                    dragZoom(deltaY: event.deltaY)
                }
            } else {
                orbit(deltaX: event.deltaX, deltaY: event.deltaY)
            }
        case .catia:
            if NSEvent.pressedMouseButtons & 1 != 0 {
                orbit(deltaX: event.deltaX, deltaY: event.deltaY)
            } else if event.modifierFlags.contains(.control) {
                dragZoom(deltaY: event.deltaY)
            } else {
                pan(deltaX: event.deltaX, deltaY: event.deltaY)
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // No inertial zoom: CAD viewers stop when the fingers lift, and the
        // momentum events would otherwise keep the zoom running late.
        if event.momentumPhase != [] {
            cachedZoomAnchor = nil
            return
        }
        let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.10
        let point = convert(event.locationInWindow, from: nil)
        zoom(by: exp(-event.scrollingDeltaY * sensitivity), anchor: zoomAnchor(at: point, event: event))
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        zoom(by: max(0.2, 1 - event.magnification), anchor: zoomAnchor(at: point, event: event))
    }

    private func zoomAnchor(at point: CGPoint, event: NSEvent) -> SIMD3<Float> {
        var ending = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        if event.type == .scrollWheel {
            ending = ending || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)
        }
        defer { if ending { cachedZoomAnchor = nil } }
        if event.phase.contains(.began) { cachedZoomAnchor = nil }
        if let cached = cachedZoomAnchor,
           event.timestamp - cached.time < 0.3,
           hypot(point.x - cached.point.x, point.y - cached.point.y) <= 4 {
            cachedZoomAnchor?.time = event.timestamp
            return cached.world
        }
        let world = worldPoint(under: point)
        cachedZoomAnchor = (world, point, event.timestamp)
        return world
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onDeselect?()
            return
        }
        let step: Float
        if event.modifierFlags.contains(.shift) {
            step = .pi / 2
        } else if event.modifierFlags.contains(.control) {
            step = .pi / 36
        } else {
            step = .pi / 12
        }

        if event.modifierFlags.contains([.control, .shift]) {
            switch event.keyCode {
            case 123: pan(deltaX: -30, deltaY: 0)
            case 124: pan(deltaX: 30, deltaY: 0)
            case 125: pan(deltaX: 0, deltaY: 30)
            case 126: pan(deltaX: 0, deltaY: -30)
            default: super.keyDown(with: event)
            }
            return
        }

        if event.modifierFlags.contains(.option) {
            switch event.keyCode {
            case 123: rotateCamera(yaw: 0, pitch: 0, roll: step)
            case 124: rotateCamera(yaw: 0, pitch: 0, roll: -step)
            default: super.keyDown(with: event)
            }
            return
        }

        if isPlanar {
            switch event.keyCode {
            case 123: pan(deltaX: -30, deltaY: 0)
            case 124: pan(deltaX: 30, deltaY: 0)
            case 125: pan(deltaX: 0, deltaY: 30)
            case 126: pan(deltaX: 0, deltaY: -30)
            case _ where event.charactersIgnoringModifiers?.lowercased() == "f": fitView()
            default: super.keyDown(with: event)
            }
            return
        }

        // Arrow keys turn the model the way the arrow points, about the screen axes.
        if [123, 124, 125, 126].contains(event.keyCode), CADPreferences.orbitPivot != .cursor {
            beginDrag(at: .zero)
        }
        switch event.keyCode {
        case 123: rotateCamera(yaw: step, pitch: 0, roll: 0)
        case 124: rotateCamera(yaw: -step, pitch: 0, roll: 0)
        case 125: rotateCamera(yaw: 0, pitch: -step, roll: 0)
        case 126: rotateCamera(yaw: 0, pitch: step, roll: 0)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": fitView()
            case "z": zoom(by: event.modifierFlags.contains(.shift) ? 0.8 : 1.25)
            case "p": perform(.toggleProjection)
            case "e": perform(.toggleEdges)
            default: super.keyDown(with: event)
            }
        }
    }
}
