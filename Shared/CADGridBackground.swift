import SwiftUI

/// The opaque viewer backdrop: a warm canvas with a very faint dot grid that
/// follows the light/dark appearance and Increase Contrast. It is fixed to
/// the view, not the model, so it never moves when the camera does, and it is
/// invisible to hit testing and accessibility.
struct CADGridBackground: View {
    /// When false only the opaque canvas is drawn.
    var showsDots = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    /// Distance between dot centres; the first centre is half a step in.
    nonisolated private static let spacing: CGFloat = 32
    nonisolated private static let dotDiameter: CGFloat = 2

    var body: some View {
        let dark = colorScheme == .dark
        let increased = contrast == .increased
        let canvas = dark
            ? Color(.sRGB, red: 0.075, green: 0.067, blue: 0.063, opacity: 1)
            : Color(.sRGB, red: 0.961, green: 0.953, blue: 0.941, opacity: 1)
        let dot = dark
            ? Color(.sRGB, white: 1, opacity: increased ? 0.13 : 0.075)
            : Color(.sRGB, white: 0, opacity: increased ? 0.14 : 0.085)
        let scale = max(displayScale, 1)
        let showsDots = showsDots

        Canvas(opaque: true, rendersAsynchronously: false) { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(canvas))
            guard showsDots else { return }
            // Snap each dot's origin to a device pixel so every dot is
            // rasterised identically.
            func origins(upTo limit: CGFloat) -> [CGFloat] {
                let first = (Self.spacing - Self.dotDiameter) / 2
                return stride(from: first, to: limit, by: Self.spacing).map { ($0 * scale).rounded() / scale }
            }
            let columns = origins(upTo: size.width)
            var dots = Path()
            for y in origins(upTo: size.height) {
                for x in columns {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: Self.dotDiameter, height: Self.dotDiameter))
                }
            }
            context.fill(dots, with: .color(dot))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
