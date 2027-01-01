import SwiftUI
import UniformTypeIdentifiers

@main
struct CADQuickLookApp: App {
    init() {
        CADModelCache.performLaunchMaintenance()
    }

    var body: some Scene {
        WindowGroup {
            DocumentViewer()
        }
    }
}

private struct DocumentViewer: View {
    private static let formats = ["step", "stp", "iges", "igs", "brep", "stl", "dxf"]
    private static let types = formats.flatMap { UTType.types(tag: $0, tagClass: .filenameExtension, conformingTo: .data) }
    private static let sample = Bundle.main.url(forResource: "Flange", withExtension: "step")

    @State private var picking = false
    @State private var asset: CADModelAsset?
    @State private var loading: URL?
    @State private var failure: String?
    @State private var options = CADDisplayOptions.default
    @State private var perspective = CADPreferences.cameraProjection == .perspective
    @State private var pivot = CADPreferences.orbitPivot
    @State private var settings = false
    @State private var selectionMode = CADSelectionMode.automatic
    @State private var snap: CADStandardView?
    @State private var fitRequest = 0
    @State private var measurement: SmartMeasurementResult?
    @State private var appearanceControls = false
    @AppStorage(CADPreferences.appearanceKey) private var appearance: CADAppearance = .system
    @AppStorage(CADPreferences.liquidGlassBackgroundKey) private var liquidGlassBackground = false
    @AppStorage(CADPreferences.showsGridDotsKey) private var showsGridDots = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ZStack {
                ViewerBackdrop(glass: liquidGlassBackground, dots: showsGridDots)
                    .ignoresSafeArea()
                if let loading {
                    VStack(spacing: 18) {
                        ProgressView("Opening \(loading.lastPathComponent)")
                        Button("Cancel") { self.loading = nil }
                    }
                } else if let asset {
                    // The reader keeps the safe area for the controls overlaid on
                    // it, while the model view inside fills the screen under the bars.
                    GeometryReader { proxy in
                        ModelView(asset: asset, options: options, perspective: !asset.isPlanar && perspective,
                                  snap: snap, fitRequest: fitRequest, selectionMode: selectionMode,
                                  controlInsets: proxy.safeAreaInsets) { measurement = $0 }
                            .ignoresSafeArea()
                    }
                        .id(ObjectIdentifier(asset))
                        .overlay {
                            if !asset.isPlanar {
                                GeometryReader { proxy in
                                    viewMenu(side: TouchViewer.cubeSide(in: proxy.size))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                }
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if let measurement {
                                MeasurementReadout(result: measurement)
                                    .id(measurement.clipboardText)
                                    .padding()
                            }
                        }
                } else {
                    ContentUnavailableView {
                        Label("CADQuickLook", systemImage: "cube.transparent")
                    } description: {
                        Text("View STEP, IGES, BREP, STL and DXF files.")
                    } actions: {
                        // The always-present toolbar button owns Command-O.
                        Button("Open File", systemImage: "folder") { picking = true }
                            .buttonStyle(.glassProminent)
                        if let sample = Self.sample {
                            Button("Try Sample Model") { open(sample) }
                        }
                        if let drawing = Bundle.main.url(forResource: "Flange", withExtension: "dxf") {
                            Button("Try Sample Drawing") { open(drawing) }
                        }
                    }
                }
                // Build stamp, bottom-left as on the Mac. It stays inside
                // the safe area (above the bottom bar) and within the 16pt the
                // measurement readout keeps clear, and never takes touches.
                Text(CADBuildInfo.stamp)
                    .font(.custom("Helvetica", fixedSize: 10))
                    .foregroundStyle(.tertiary)
                    .opacity(0.6)
                    .fixedSize()
                    .padding(.leading, 14)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .allowsHitTesting(false)
            }
            .navigationTitle(asset?.url.lastPathComponent ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Appearance", systemImage: "circle.lefthalf.filled") { appearanceControls = true }
                        .popover(isPresented: $appearanceControls) {
                            AppearanceControls(appearance: $appearance, liquidGlassBackground: $liquidGlassBackground,
                                               showsGridDots: $showsGridDots)
                                // An open popover ignores a change back to nil, so
                                // System passes the scheme the window resolved to.
                                .preferredColorScheme(appearance.colorScheme ?? colorScheme)
                        }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Open File", systemImage: "folder") { picking = true }
                        .keyboardShortcut("o")
                }
                if let asset {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close", systemImage: "xmark") { self.asset = nil }
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("Fit", systemImage: "arrow.up.left.and.arrow.down.right") {
                            snap = nil
                            fitRequest += 1
                        }
                        .keyboardShortcut("0")
                        if !asset.isPlanar {
                            Spacer()
                            Menu("Display", systemImage: "square.3.layers.3d") {
                                Picker("Shading", selection: $options.shading) {
                                    ForEach(CADShadingMode.allCases) { mode in
                                        if !asset.isMesh || mode == .shadedWithoutEdges || mode == .unshaded || mode == .translucent {
                                            Text(mode.title).tag(mode)
                                        }
                                    }
                                }
                                if !asset.isMesh {
                                    Button("Toggle Edges") {
                                        options.shading = options.shading == .shadedWithoutEdges ? .shadedWithEdges : .shadedWithoutEdges
                                    }
                                    .keyboardShortcut("e", modifiers: [])
                                    Picker("Hidden edges", selection: $options.hiddenEdges) {
                                        ForEach(CADHiddenEdgeMode.allCases) { Text($0.title).tag($0) }
                                    }
                                    Picker("Tangent edges", selection: $options.tangentEdges) {
                                        ForEach(CADTangentEdgeMode.allCases) { Text($0.title).tag($0) }
                                    }
                                }
                            }
                        }
                        if !asset.isMesh {
                            Spacer()
                            Button("Measurement Settings", systemImage: "ruler") { settings = true }
                                .tint(selectionMode == .automatic ? nil : .orange)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $settings) {
            MeasurementSettings(mode: $selectionMode, isPlanar: asset?.isPlanar ?? false)
                .preferredColorScheme(appearance.colorScheme)
        }
        .preferredColorScheme(appearance.colorScheme)
        .onChange(of: options) { _, value in
            if let asset, !asset.isMesh, !asset.isPlanar { CADPreferences.setDisplayOptions(value) }
        }
        .onChange(of: perspective) { _, value in
            CADPreferences.setCameraProjection(value ? .perspective : .orthographic)
        }
        .onChange(of: pivot) { _, value in CADPreferences.setOrbitPivot(value) }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types) { result in
            do { open(try result.get()) }
            catch { failure = error.localizedDescription }
        }
        .onOpenURL(perform: open)
        #if DEBUG
        .onAppear {
            if CommandLine.arguments.contains("-openSample"), let sample = Self.sample {
                open(sample)
            }
        }
        #endif
        .task(id: loading) {
            guard let url = loading else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let model = try await CADImportGate.run { try await CADModelAsset.load(url: url) }
                try Task.checkCancellation()
                // Another file can be chosen mid-load, and SwiftUI cancels this
                // task only on its next update. Never finish for a stale URL.
                guard loading == url else { return }
                if model.isMesh {
                    options = CADDisplayOptions(shading: .shadedWithoutEdges)
                } else {
                    options = model.isPlanar ? .default : CADPreferences.displayOptions
                }
                asset = model
            } catch {
                guard !Task.isCancelled, loading == url else { return }
                failure = error.localizedDescription
            }
            loading = nil
        }
        .alert("Couldn’t Open File", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    // Keep the live SceneKit cube visible under one large touch target.
    private func viewMenu(side: CGFloat) -> some View {
        Menu {
            Toggle("Perspective", isOn: $perspective)
                .keyboardShortcut("p", modifiers: [])
            Menu("Orbit about") {
                Picker("Pivot", selection: $pivot) {
                    Text("Origin").tag(CADOrbitPivotMode.origin)
                    Text("Model centre").tag(CADOrbitPivotMode.modelCenter)
                    Text("Touch point").tag(CADOrbitPivotMode.cursor)
                }
            }
            Divider()
            ForEach(CADStandardView.shortcuts, id: \.view) { shortcut in
                Button(shortcut.view.title) {
                    snap = shortcut.view
                    fitRequest += 1
                }
                .keyboardShortcut(KeyEquivalent(shortcut.key))
            }
        } label: {
            Color.clear
                .frame(width: side, height: side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View")
    }

    private func open(_ url: URL) {
        guard url.isFileURL, Self.formats.contains(url.pathExtension.lowercased()) else {
            failure = "Choose a STEP, IGES, BREP, STL or DXF file."
            return
        }
        failure = nil
        asset = nil
        measurement = nil
        selectionMode = .automatic
        snap = nil
        loading = url
    }
}

/// Liquid Glass over a soft adaptive gradient, or the opaque canvas (with its
/// optional dot grid) when glass is off or Reduce Transparency is on. Never
/// takes touches.
private struct ViewerBackdrop: View {
    let glass: Bool
    let dots: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if glass && !reduceTransparency {
            let dark = colorScheme == .dark
            ZStack {
                RadialGradient(
                    colors: dark
                        ? [Color(white: 0.17), Color(white: 0.05)]
                        : [Color(white: 1), Color(white: 0.87)],
                    center: .center, startRadius: 0, endRadius: 700
                )
                Color.clear.glassEffect(.regular, in: .rect)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else {
            CADGridBackground(showsDots: dots)
        }
    }
}

private struct AppearanceControls: View {
    @Binding var appearance: CADAppearance
    @Binding var liquidGlassBackground: Bool
    @Binding var showsGridDots: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 16) {
            Picker("Appearance", selection: $appearance) {
                ForEach(CADAppearance.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle("Liquid Glass", isOn: $liquidGlassBackground)
                .disabled(reduceTransparency)
            // The grid only shows on the opaque canvas, so the control is
            // inert while glass is actually drawn; the preference is kept.
            Toggle("Dot Grid", isOn: $showsGridDots)
                .disabled(liquidGlassBackground && !reduceTransparency)
        }
        .padding()
        .frame(minWidth: 280)
        .presentationCompactAdaptation(.popover)
    }
}

private struct MeasurementReadout: View {
    let result: SmartMeasurementResult
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = result.clipboardText
            copied = true
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text("\(result.label)  \(result.value.formatted)")
                    if let label = result.detailLabel, let value = result.detailValue {
                        Text("\(label)  \(value.formatted)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .monospacedDigit()
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
        }
        .buttonStyle(.glass)
        .accessibilityHint("Copy measurement")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1))
            copied = false
        }
    }
}

private struct MeasurementSettings: View {
    @Binding var mode: CADSelectionMode
    let isPlanar: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var unit = CADPreferences.lengthUnit
    @State private var circular = CADPreferences.circularMeasure
    @State private var pair = CADPreferences.pairMeasure
    @State private var precision = CADPreferences.measurementPrecision
    @State private var details = CADPreferences.showsMeasurementDetails

    var body: some View {
        NavigationStack {
            Form {
                Picker("Select", selection: $mode) {
                    ForEach(CADSelectionMode.allCases, id: \.self) { mode in
                        if !isPlanar || mode != .faces { Text(mode.rawValue.capitalized).tag(mode) }
                    }
                }
                Picker("Units", selection: $unit) {
                    ForEach(CADLengthUnit.allCases) { Text($0.title).tag($0) }
                }
                Picker("Precision", selection: $precision) {
                    ForEach(CADMeasurementPrecision.allCases) { Text($0.title).tag($0) }
                }
                Picker("Circles and cylinders", selection: $circular) {
                    ForEach(CADCircularMeasure.allCases) { Text($0.title).tag($0) }
                }
                Picker("Two selections", selection: $pair) {
                    ForEach(CADPairMeasure.allCases) { Text($0.title).tag($0) }
                }
                Section {
                    Toggle("Show details", isOn: $details)
                } footer: {
                    Text("Tap an edge, vertex or face to measure it. Hold and drag to preview a selection. Tap a second feature to measure between them, or tap empty space to clear.")
                }
            }
            .navigationTitle("Measurements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: unit) { _, value in CADPreferences.setLengthUnit(value) }
        .onChange(of: circular) { _, value in CADPreferences.setCircularMeasure(value) }
        .onChange(of: pair) { _, value in CADPreferences.setPairMeasure(value) }
        .onChange(of: precision) { _, value in CADPreferences.setMeasurementPrecision(value) }
        .onChange(of: details) { _, value in CADPreferences.setShowsMeasurementDetails(value) }
    }
}
