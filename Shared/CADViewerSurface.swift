import AppKit
import SceneKit

/// Viewer content shared by the app and Quick Look extension. Draws nothing of
/// its own: it is transparent and sits on a `CADGlassBackdrop` supplied by the host.
@MainActor
final class CADViewerSurface: NSView {
    private let sceneView = InteractiveCADView()
    private let viewCube = CADOrientationWidgetView()
    private let resultCard = NSView()
    private let measureLabel = NSTextField(labelWithString: "")
    private let measureValue = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let detailValue = NSTextField(labelWithString: "")
    private let detailRow = NSStackView()
    private var measurementSession: SmartMeasurementSession?
    private var lastResult: SmartMeasurementResult?
    private let loadingLabel = NSTextField(labelWithString: "")
    private let loadingBar = NSProgressIndicator()
    private let buildStampLabel = NSTextField(labelWithString: CADBuildInfo.stamp)
    /// File icon + name in the title strip, inline with the traffic lights.
    /// Zero-width anchor that positions the file name. The Finder icon used
    /// to be drawn here, but for CAD files it is the cached Quick Look
    /// thumbnail (often stale and tiny), so only the name is shown.
    private let fileIcon = NSView()
    private let fileNameLabel = NSTextField(labelWithString: "")
    /// Left inset of the gear menu (then file name): past the traffic lights (app window) or
    /// flush with the panel edge (Quick Look has no traffic lights).
    private var fileNameLeading: NSLayoutConstraint?
    private var menuButtonTop: NSLayoutConstraint?
    /// Quick Look has no traffic lights, so the menu button sits in the
    /// panel's corner, inset the same from the top and the left so its
    /// circle reads as concentric with the rounded corner.
    private static let quickLookCornerInset: CGFloat = 10
    /// App window: the button sits just below the traffic lights (16 pt
    /// buttons 8 pt from the top and left), with the same 8 pt left inset.
    private static let appMenuButtonLeading: CGFloat = 8
    private static let appMenuButtonTop: CGFloat = 32
    /// App window: the file name stays on the traffic-light row.
    private static let appFileIconLeading: CGFloat = 84
    private var fileIconLeading: NSLayoutConstraint?

    /// Shows the build stamp in the bottom-left corner. The app draws its own
    /// (in every window state), so only Quick Look turns this on.
    var showsBuildStamp = false {
        didSet {
            buildStampLabel.isHidden = !showsBuildStamp
            updateTitleRow()
        }
    }

    /// Shows the file icon and name in the title strip. Quick Look's panel
    /// already titles itself with the file name, so the preview turns this off.
    var showsFileName = true {
        didSet {
            fileNameLabel.isHidden = !showsFileName
        }
    }

    /// Opens the full Settings window from the view menu (app only).
    var onOpenSettings: (() -> Void)? {
        get { viewCube.onOpenSettings }
        set { viewCube.onOpenSettings = newValue }
    }

    /// Quick Look: button in the panel corner, file name hidden. App: button
    /// under the traffic lights, file name beside them.
    private func updateTitleRow() {
        let quickLook = showsBuildStamp
        fileNameLeading?.constant = quickLook ? Self.quickLookCornerInset : Self.appMenuButtonLeading
        menuButtonTop?.constant = quickLook ? Self.quickLookCornerInset : Self.appMenuButtonTop
        fileIconLeading?.isActive = !quickLook
    }

    private(set) var representedURL: URL?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(cameraProjectionDidChange(_:)), name: .cadCameraProjectionDidChange, object: nil)
        center.addObserver(self, selector: #selector(measurementSettingsDidChange(_:)), name: .cadLengthUnitDidChange, object: nil)
        center.addObserver(self, selector: #selector(measurementSettingsDidChange(_:)), name: .cadMeasurementOptionsDidChange, object: nil)
        center.addObserver(self, selector: #selector(displayOptionsDidChange(_:)), name: .cadDisplayOptionsDidChange, object: nil)
        center.addObserver(self, selector: #selector(viewCommand(_:)), name: .cadViewCommand, object: nil)
    }

    /// Gives keyboard focus to the 3D view (Quick Look never clicks it first).
    func focusViewer() {
        window?.makeFirstResponder(sceneView)
    }

    @objc private func viewCommand(_ notification: Notification) {
        guard let command = notification.object as? CADViewCommand,
              window?.isKeyWindow == true || window?.isMainWindow == true else { return }
        sceneView.perform(command)
    }

    required init?(coder: NSCoder) { nil }

    /// Shows a loading status over the (empty) viewer; pass nil to hide it.
    func showLoading(_ status: String?, fraction: Double? = nil) {
        loadingLabel.isHidden = status == nil
        loadingBar.isHidden = status == nil
        guard let status else { return }
        loadingLabel.stringValue = status
        if let fraction {
            loadingBar.isIndeterminate = false
            loadingBar.doubleValue = fraction
        } else {
            loadingBar.isIndeterminate = true
            loadingBar.startAnimation(nil)
        }
    }

    func display(_ asset: CADModelAsset) {
        showLoading(nil)
        representedURL = asset.url
        fileNameLabel.stringValue = asset.url.lastPathComponent
        let options = CADPreferences.displayOptions
        let scene = CADSceneFactory.makeScene(for: asset, options: options)
        sceneView.scene = scene
        sceneView.asset = asset
        // After the asset: drawings are coloured for the current appearance.
        sceneView.applyDisplayOptions(options)
        sceneView.pointOfView = scene.rootNode.childNode(withName: "Camera", recursively: true)
        viewCube.isPlanar = asset.isPlanar
        if !asset.isPlanar {
            sceneView.setCameraProjection(CADPreferences.cameraProjection)
        }

        let session = SmartMeasurementSession(asset: asset)
        sceneView.onHover = session.hover
        sceneView.onSelect = session.select
        sceneView.onDeselect = session.deselect
        session.onResult = { [weak self, weak sceneView] result in
            self?.show(result)
            sceneView?.updateMeasurementOverlay(result)
        }
        measurementSession = session
        show(nil)

        viewCube.onSnap = sceneView.snap
        viewCube.onSnapCorner = sceneView.snap(toCameraOffset:)
        sceneView.onCopy = { [weak self] in self?.lastResult?.clipboardText }
        sceneView.onDidCopy = { [weak self] in self?.flashCopied() }
        viewCube.onProjectionChange = { [weak sceneView] in sceneView?.setCameraProjection($0) }
        sceneView.onCameraOrientationChanged = { [weak viewCube] orientation in
            viewCube?.cameraOrientation = orientation
        }
    }

    private func configureView() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        sceneView.translatesAutoresizingMaskIntoConstraints = false
        sceneView.allowsCameraControl = false
        sceneView.autoenablesDefaultLighting = false
        sceneView.antialiasingMode = .multisampling4X
        sceneView.backgroundColor = .clear
        sceneView.rendersContinuously = false
        addSubview(sceneView)

        viewCube.translatesAutoresizingMaskIntoConstraints = false
        addSubview(viewCube)
        configureResultCard()

        loadingLabel.translatesAutoresizingMaskIntoConstraints = false
        loadingLabel.font = helvetica(size: 13)
        loadingLabel.textColor = .secondaryLabelColor
        loadingLabel.alignment = .center
        loadingLabel.isHidden = true
        loadingBar.translatesAutoresizingMaskIntoConstraints = false
        loadingBar.style = .bar
        loadingBar.minValue = 0
        loadingBar.maxValue = 1
        loadingBar.isHidden = true
        addSubview(loadingBar)
        addSubview(loadingLabel)

        fileIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fileIcon)
        fileNameLabel.translatesAutoresizingMaskIntoConstraints = false
        fileNameLabel.font = helvetica(size: 13)
        fileNameLabel.textColor = .secondaryLabelColor
        fileNameLabel.lineBreakMode = .byTruncatingMiddle
        fileNameLabel.maximumNumberOfLines = 1
        addSubview(fileNameLabel)
        let menuButton = viewCube.menuButton
        addSubview(menuButton)
        // Gear menu first in the title strip, then the file icon and name.
        let leading = menuButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.appMenuButtonLeading)
        fileNameLeading = leading
        let menuTop = menuButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.appMenuButtonTop)
        menuButtonTop = menuTop

        fileIconLeading = fileIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.appFileIconLeading)

        buildStampLabel.translatesAutoresizingMaskIntoConstraints = false
        buildStampLabel.font = helvetica(size: 10)
        buildStampLabel.textColor = .tertiaryLabelColor
        buildStampLabel.alphaValue = 0.6
        buildStampLabel.isHidden = true
        addSubview(buildStampLabel)

        NSLayoutConstraint.activate([
            sceneView.leadingAnchor.constraint(equalTo: leadingAnchor),
            sceneView.trailingAnchor.constraint(equalTo: trailingAnchor),
            sceneView.topAnchor.constraint(equalTo: topAnchor),
            sceneView.bottomAnchor.constraint(equalTo: bottomAnchor),
            viewCube.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            viewCube.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            loadingBar.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingBar.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -8),
            loadingBar.widthAnchor.constraint(equalToConstant: 260),
            loadingLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingLabel.topAnchor.constraint(equalTo: loadingBar.bottomAnchor, constant: 10),
            buildStampLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            buildStampLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            leading,
            menuTop,
            fileIcon.leadingAnchor.constraint(equalTo: menuButton.trailingAnchor, constant: 6).withPriority(.defaultLow),
            fileIcon.centerYAnchor.constraint(equalTo: topAnchor, constant: 15),
            fileIcon.widthAnchor.constraint(equalToConstant: 0),
            fileIcon.heightAnchor.constraint(equalToConstant: 16),
            fileNameLabel.leadingAnchor.constraint(equalTo: fileIcon.trailingAnchor),
            fileNameLabel.centerYAnchor.constraint(equalTo: fileIcon.centerYAnchor),
            fileNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: viewCube.leadingAnchor, constant: -12)
        ])
        updateTitleRow()
    }

    /// One label and one value, bottom-right. Helvetica, no backing panel.
    private func configureResultCard() {
        resultCard.translatesAutoresizingMaskIntoConstraints = false
        resultCard.isHidden = true

        measureLabel.font = helvetica(size: 13)
        measureLabel.textColor = .secondaryLabelColor
        measureValue.font = helvetica(size: 17, bold: true)
        measureValue.textColor = .labelColor
        measureValue.alignment = .right
        detailLabel.font = helvetica(size: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailValue.font = helvetica(size: 14, bold: true)
        detailValue.textColor = .secondaryLabelColor
        detailValue.alignment = .right
        for label in [measureLabel, measureValue, detailLabel, detailValue] {
            label.wantsLayer = true
            label.layer?.shadowColor = NSColor.black.withAlphaComponent(0.55).cgColor
            label.layer?.shadowOpacity = 1
            label.layer?.shadowRadius = 2.5
            label.layer?.shadowOffset = CGSize(width: 0, height: -1)
        }

        let row = NSStackView(views: [measureLabel, measureValue])
        row.orientation = .horizontal
        row.alignment = .lastBaseline
        row.spacing = 18
        detailRow.setViews([detailLabel, detailValue], in: .leading)
        detailRow.orientation = .horizontal
        detailRow.alignment = .lastBaseline
        detailRow.spacing = 18
        detailRow.isHidden = true
        let rows = NSStackView(views: [row, detailRow])
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .trailing
        rows.spacing = 4
        resultCard.addSubview(rows)
        addSubview(resultCard)

        NSLayoutConstraint.activate([
            resultCard.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            resultCard.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            rows.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor),
            rows.topAnchor.constraint(equalTo: resultCard.topAnchor),
            rows.bottomAnchor.constraint(equalTo: resultCard.bottomAnchor)
        ])
    }

    private func helvetica(size: CGFloat, bold: Bool = false) -> NSFont {
        NSFont(name: bold ? "Helvetica-Bold" : "Helvetica", size: size)
            ?? .systemFont(ofSize: size, weight: bold ? .bold : .regular)
    }

    @objc private func cameraProjectionDidChange(_ notification: Notification) {
        guard let projection = notification.object as? CADCameraProjection,
              sceneView.asset?.isPlanar != true else { return }
        sceneView.setCameraProjection(projection)
    }

    @objc private func measurementSettingsDidChange(_ notification: Notification) {
        measurementSession?.refresh()
    }

    @objc private func displayOptionsDidChange(_ notification: Notification) {
        sceneView.applyDisplayOptions(CADPreferences.displayOptions)
    }

    private var copyFlashTimer: Timer?

    /// Cmd+C feedback: the value snaps to orange once the pasteboard has it,
    /// then eases back to white (cubic ease-out, about half a second).
    private func flashCopied() {
        guard !resultCard.isHidden else { return }
        copyFlashTimer?.invalidate()
        let from = resolved(.systemOrange)
        let to = resolved(.labelColor)
        let duration = 0.55
        let start = CACurrentMediaTime()
        measureValue.textColor = from
        copyFlashTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = min(1, (CACurrentMediaTime() - start) / duration)
                let eased = 1 - pow(1 - t, 3)
                self.measureValue.textColor = from.blended(withFraction: eased, of: to) ?? to
                if t >= 1 {
                    // The dynamic colour again, so it follows later appearance changes.
                    self.measureValue.textColor = .labelColor
                    self.copyFlashTimer?.invalidate()
                    self.copyFlashTimer = nil
                }
            }
        }
    }

    /// `color` as fixed sRGB in this view's appearance, which can differ from the app's.
    private func resolved(_ color: NSColor) -> NSColor {
        var result = color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB) ?? color
        }
        return result
    }

    private func show(_ result: SmartMeasurementResult?) {
        lastResult = result
        guard let result else {
            resultCard.isHidden = true
            return
        }
        measureLabel.stringValue = result.label
        measureValue.stringValue = result.value.formatted
        if let label = result.detailLabel, let value = result.detailValue {
            detailLabel.stringValue = label
            detailValue.stringValue = value.formatted
            detailRow.isHidden = false
        } else {
            detailRow.isHidden = true
        }
        copyFlashTimer?.invalidate()
        copyFlashTimer = nil
        measureValue.textColor = .labelColor
        resultCard.isHidden = false
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
