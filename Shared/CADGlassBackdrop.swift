import AppKit
import SwiftUI

/// The single background every CADQuickLook window sits on: the app window in
/// all of its states (empty, loading, viewing) and the Quick Look preview
/// panel. Hosts mount it once and never replace it. It shows Liquid Glass, or
/// an opaque canvas laid over the glass when the user turns the glass off or
/// macOS Reduce Transparency is on. The canvas has a dot grid unless the user
/// turns that off. Switching only updates the canvas, so the viewer above it
/// is never reparented.
@MainActor
final class CADGlassBackdrop: NSGlassEffectView {
    enum Host {
        /// The Quick Look panel: the glass draws its own rounded corners.
        case previewPanel
        /// The app window clips its own corners, so the glass runs edge to edge.
        case appWindow
    }

    private let host: Host
    private let container = BackdropContainer()
    private let grid: BackdropGridView
    private var preferenceObservations: [NSKeyValueObservation] = []

    init(host: Host) {
        self.host = host
        let radius: CGFloat = host == .previewPanel ? 22 : 0
        grid = BackdropGridView(rootView: BackdropGrid(
            cornerRadius: radius,
            showsDots: CADPreferences.showsGridDots
        ))
        super.init(frame: .zero)
        style = .regular
        cornerRadius = radius

        // Fill the backdrop, title bar included, without affecting its size.
        grid.safeAreaRegions = []
        grid.sizingOptions = []
        grid.setAccessibilityHidden(true)
        embed(grid)
        contentView = container

        updateBackground()
        // Also reports changes the app makes while a Quick Look panel is open.
        preferenceObservations = CADPreferences.observeAppearance { [weak self] in
            Task { @MainActor [weak self] in self?.updateBackground() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(updateBackground),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) { nil }

    /// Adds `view` above the background, filling it.
    func embed(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    @objc private func updateBackground() {
        // The app sets its appearance on NSApp, which covers every window.
        // Quick Look owns the panel's window, so the preview sets its own view.
        if host == .previewPanel {
            appearance = CADPreferences.appearance.nsAppearance
        }
        grid.rootView.showsDots = CADPreferences.showsGridDots
        grid.isHidden = CADPreferences.liquidGlassBackground
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureWindow()
        // Hosts (SwiftUI, Quick Look) may restyle the window after attaching
        // the view; re-apply once they are done.
        Task { @MainActor [weak self] in
            self?.configureWindow()
        }
    }

    /// Makes the window see-through so the glass samples what's behind it
    /// instead of an opaque window fill. Kept with the opaque canvas too: the
    /// preview panel's corners stay clear outside the canvas's rounded shape.
    private func configureWindow() {
        guard let window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear

        guard host == .appWindow else { return }
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
    }
}

extension CADAppearance {
    /// nil inherits, so choosing System returns to the macOS appearance.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Holds the grid and the embedded viewer; never a click target itself.
private final class BackdropContainer: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private struct BackdropGrid: View {
    let cornerRadius: CGFloat
    var showsDots: Bool

    var body: some View {
        CADGridBackground(showsDots: showsDots)
            .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
    }
}

private final class BackdropGridView: NSHostingView<BackdropGrid> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
