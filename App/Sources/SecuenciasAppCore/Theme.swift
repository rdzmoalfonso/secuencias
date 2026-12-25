import SequenceCore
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

    /// Color distintivo propio por tipo de instrumento para la base de cada canal de consola (E2).
    public static func categoryColor(for category: TrackCategory) -> Color {
        switch category {
        case .click:
            return Color(red: 0.16, green: 0.74, blue: 0.92)
        case .guide:
            return Color(red: 0.24, green: 0.58, blue: 0.96)
        case .drums:
            return Color(red: 0.90, green: 0.36, blue: 0.28)
        case .percussion:
            return Color(red: 0.92, green: 0.50, blue: 0.24)
        case .bass:
            return Color(red: 0.58, green: 0.36, blue: 0.92)
        case .loops:
            return Color(red: 0.72, green: 0.38, blue: 0.84)
        case .piano:
            return Color(red: 0.16, green: 0.74, blue: 0.50)
        case .keys:
            return Color(red: 0.14, green: 0.68, blue: 0.60)
        case .pads:
            return Color(red: 0.26, green: 0.66, blue: 0.74)
        case .guitars:
            return Color(red: 0.90, green: 0.68, blue: 0.18)
        case .vocals:
            return Color(red: 0.88, green: 0.34, blue: 0.58)
        case .strings:
            return Color(red: 0.44, green: 0.68, blue: 0.32)
        case .brass:
            return Color(red: 0.84, green: 0.56, blue: 0.26)
        case .effects:
            return Color(red: 0.46, green: 0.54, blue: 0.86)
        case .other:
            return Color(red: 0.46, green: 0.52, blue: 0.60)
        }
    }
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
