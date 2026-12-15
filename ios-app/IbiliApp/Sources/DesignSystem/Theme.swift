import SwiftUI

enum IbiliTheme {
    // Resolve in the presenting window so SwiftUI and UIKit use the same ink,
    // even when the app appearance differs from the device setting.
    static let accentUIColor = UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 0.98, green: 0.36, blue: 0.55, alpha: 1)
        }
        return UIColor(red: 0.76, green: 0.12, blue: 0.33, alpha: 1)
    }
    // Card metadata sits on an image-tinted background. Opaque ink avoids
    // picking up the artwork's hue and losing contrast on pale thumbnails.
    static let cardMetadataUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.72, alpha: 1)
            : UIColor(red: 0.29, green: 0.30, blue: 0.33, alpha: 1)
    }
    static let accent = Color(uiColor: accentUIColor)
    static let refreshIndicatorUIColor = accentUIColor
    static let hairline = Color.primary.opacity(0.10)
    static let subtleFill = Color(uiColor: .quaternarySystemFill)
    // Resolve the page and card colors in the same traits as the artwork.
    // Keep the system's dark and increased-contrast palettes intact.
    static let backgroundUIColor = adaptiveBackground(.systemBackground, light: (242, 243, 245))
    static let surfaceUIColor = adaptiveBackground(.secondarySystemBackground, light: (230, 232, 236))
    static let background = Color(uiColor: backgroundUIColor)
    static let surface = Color(uiColor: surfaceUIColor)
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary

    private static func adaptiveBackground(_ system: UIColor, light: (CGFloat, CGFloat, CGFloat)) -> UIColor {
        let soft = UIColor(red: light.0 / 255, green: light.1 / 255, blue: light.2 / 255, alpha: 1)
        return UIColor { traits in
            if traits.userInterfaceStyle == .dark || traits.accessibilityContrast == .high {
                return system.resolvedColor(with: traits)
            }
            return soft
        }
    }
}

/// Centralized glass surface. iOS 26+ uses the new liquid-glass material; older
/// versions fall back to `.ultraThinMaterial` blur.
struct GlassSurface<Content: View>: View {
    let cornerRadius: CGFloat
    @ViewBuilder var content: () -> Content

    init(cornerRadius: CGFloat = 16, @ViewBuilder content: @escaping () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            content()
                .glassEffect(
                    .regular,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
        } else {
            content()
                .background(GlassBackground(cornerRadius: cornerRadius))
        }
    }
}

private struct GlassBackground: View {
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(.ultraThinMaterial)
            .overlay(shape.stroke(IbiliTheme.hairline, lineWidth: 0.5))
    }
}
