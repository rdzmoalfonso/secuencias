import SwiftUI

/// Paleta oscura de alto contraste diseñada para operación en vivo en escenario o cabina.
public enum LiveTheme {
    public static let canvasBackground = Color(red: 0.065, green: 0.075, blue: 0.095)
    public static let panelBackground = Color(red: 0.105, green: 0.12, blue: 0.15)
    public static let elevatedSurface = Color(red: 0.145, green: 0.165, blue: 0.205)
    public static let borderSubtle = Color.white.opacity(0.09)
    public static let borderStrong = Color.white.opacity(0.18)

    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.68)
    public static let textMuted = Color.white.opacity(0.45)

    public static let accentPlay = Color(red: 0.14, green: 0.78, blue: 0.45)
    public static let accentPause = Color(red: 0.96, green: 0.62, blue: 0.14)
    public static let accentFade = Color(red: 0.56, green: 0.42, blue: 0.96)
    public static let accentCue = Color(red: 0.20, green: 0.76, blue: 0.92)
    public static let accentLive = Color(red: 0.12, green: 0.76, blue: 0.48)
    public static let accentWarning = Color(red: 0.96, green: 0.66, blue: 0.18)
    public static let accentDanger = Color(red: 0.92, green: 0.27, blue: 0.29)
}

/// Contenedor de tarjeta con borde sutil y fondo oscuro limpio.
public struct StageCardModifier: ViewModifier {
    public var padding: CGFloat = 14
    public var borderColor: Color = LiveTheme.borderSubtle

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LiveTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
    }
}

public extension View {
    func stageCard(padding: CGFloat = 14, borderColor: Color = LiveTheme.borderSubtle) -> some View {
        modifier(StageCardModifier(padding: padding, borderColor: borderColor))
    }
}
