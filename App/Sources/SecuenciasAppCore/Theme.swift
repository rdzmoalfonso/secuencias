import SequenceCore
import SwiftUI

/// Paleta oscura plana de alto contraste diseñada para operación en vivo en escenario o cabina.
/// - Fondo plano casi negro (`#0B0B0C`) separado por líneas de 1 pt (blanco al 14 %).
/// - Verde (`#4ADE80`) como único color de acento (reproducir, selección, cabezal, estado correcto y modo en vivo).
/// - Naranja solo para avisos y pausa; rojo solo para errores, saturación y borrado.
/// - Los colores distintivos por instrumento se conservan en los canales del mezclador.
public enum LiveTheme {
    /// Fondo principal plano casi negro (`#0B0B0C`) para toda la ventana.
    public static let canvasBackground = Color(red: 0.043, green: 0.043, blue: 0.047)
    /// Superficie oscura neutra para hojas modales y paneles secundarios.
    public static let panelBackground = Color(red: 0.067, green: 0.067, blue: 0.075)
    /// Superficie neutra ligeramente elevada para controles en hojas modales.
    public static let elevatedSurface = Color(red: 0.094, green: 0.094, blue: 0.106)
    /// Fondo continuo sutilmente más claro para el Grupo de Dirección en el mezclador (sin borde ni tinte).
    public static let directionGroupSurface = Color(red: 0.125, green: 0.125, blue: 0.14)
    /// Fondo gris suave para la canción actual en el setlist.
    public static let selectedRowSurface = Color.white.opacity(0.08)
    /// Fondo gris muy sutil al pasar el cursor sobre una fila plana.
    public static let hoverRowSurface = Color.white.opacity(0.04)

    /// Líneas divisorias de 1 pt entre zonas (blanco al 14 %).
    public static let borderSubtle = Color.white.opacity(0.14)
    /// Separadores más marcados (p. ej. borde de controles o división previa al MAESTRO).
    public static let borderStrong = Color.white.opacity(0.26)
    /// Separador vertical marcado entre los canales de pista y el MAESTRO fijo.
    public static let masterSeparator = Color.white.opacity(0.28)

    /// Opacidades de texto calibradas para lectura a distancia en cabina/escenario.
    public static let textSecondaryOpacity: Double = 0.84
    public static let textMutedOpacity: Double = 0.68

    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(textSecondaryOpacity)
    public static let textMuted = Color.white.opacity(textMutedOpacity)

    /// Verde único de acento (`#4ADE80`): reproducir, selección, cabezal, estado correcto y modo en vivo.
    public static let accentGreen = Color(red: 0.290, green: 0.871, blue: 0.502)

    public static let accentPlay = accentGreen
    public static let accentPause = Color(red: 0.96, green: 0.62, blue: 0.14)
    public static let accentFade = accentGreen
    public static let accentCue = accentGreen
    public static let accentLive = accentGreen
    public static let accentWarning = Color(red: 0.96, green: 0.62, blue: 0.14)
    public static let accentDanger = Color(red: 0.94, green: 0.27, blue: 0.27)

    /// Color distintivo propio por tipo de instrumento para la base y el recorrido del fader de cada canal.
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

/// Escala tipográfica central en SF Pro (fuente del sistema) para la pantalla principal en vivo,
/// la consola, la columna izquierda y la forma de onda.
/// Reglas de legibilidad:
/// - Ningún texto visible en la pantalla principal baja de 11 pt (`minimumPointSize`).
/// - Nombre de canal >= 13 pt semibold, valor en dB >= 12 pt, botones M y S = 13 pt bold.
/// - Todos los valores numéricos usan SF Pro con `.monospacedDigit()` (sin `design: .monospaced`).
public enum LiveTypography {
    /// Tamaño mínimo absoluto permitido para cualquier texto visible en la pantalla principal.
    public static let minimumPointSize: CGFloat = 11

    /// Tamaños en puntos de la escala tipográfica central.
    public enum Sizes {
        /// Etiquetas compactas: escala del fader, regla de tiempo, ganancia dB, metadatos y badges.
        public static let microLabel: CGFloat = 11
        /// Metadatos, avisos compactos, barra de indicaciones y marcadores sobre la forma de onda.
        public static let caption: CGFloat = 11
        /// Texto de apoyo, barra superior y etiquetas compactas de salida.
        public static let bodySmall: CGFloat = 12
        /// Valor en dB de cada canal y del maestro (>= 12 pt).
        public static let channelDB: CGFloat = 12
        /// Nombre de cada canal de consola (>= 13 pt semibold).
        public static let channelName: CGFloat = 13
        /// Botones M y S de cada canal (13 pt bold).
        public static let muteSolo: CGFloat = 13
        /// Texto de cuerpo en listas y controles de la barra lateral.
        public static let body: CGFloat = 13
        /// Encabezados secundarios y títulos de canciones en el setlist.
        public static let subheadline: CGFloat = 14
        /// Relojes de tiempo transcurrido y restante (rango adaptativo).
        public static let clockCompact: CGFloat = 22
        public static let clockRegular: CGFloat = 34
        /// Indicación actual y siguiente en Modo en vivo.
        public static let liveCueCurrentMin: CGFloat = 26
        public static let liveCueCurrentMax: CGFloat = 30
        public static let liveCueNextMin: CGFloat = 20
        public static let liveCueNextMax: CGFloat = 24

        /// Lista completa de tamaños definidos en la escala para verificación automática en pruebas.
        public static let allDefinedSizes: [CGFloat] = [
            microLabel,
            caption,
            bodySmall,
            channelDB,
            channelName,
            muteSolo,
            body,
            subheadline,
            clockCompact,
            clockRegular,
            liveCueCurrentMin,
            liveCueCurrentMax,
            liveCueNextMin,
            liveCueNextMax
        ]
    }

    // MARK: - Estilos de texto (11 pt mínimo, SF Pro)

    public static var microRegular: Font { Font.system(size: Sizes.microLabel, weight: .regular) }
    public static var microMedium: Font { Font.system(size: Sizes.microLabel, weight: .medium) }
    public static var microSemibold: Font { Font.system(size: Sizes.microLabel, weight: .semibold) }
    public static var microBold: Font { Font.system(size: Sizes.microLabel, weight: .bold) }
    public static var microHeavy: Font { Font.system(size: Sizes.microLabel, weight: .black) }

    /// Números compactos en SF Pro con dígitos tabulares (11 pt): escala del fader, regla, GAIN dB, salida, tiempos.
    public static var microNumeric: Font { Font.system(size: Sizes.microLabel, weight: .regular).monospacedDigit() }
    public static var microNumericMedium: Font { Font.system(size: Sizes.microLabel, weight: .medium).monospacedDigit() }
    public static var microNumericSemibold: Font { Font.system(size: Sizes.microLabel, weight: .semibold).monospacedDigit() }
    public static var microNumericBold: Font { Font.system(size: Sizes.microLabel, weight: .bold).monospacedDigit() }

    // MARK: - Estilos de soporte y barra superior (12 pt)

    public static var bodySmallRegular: Font { Font.system(size: Sizes.bodySmall, weight: .regular) }
    public static var bodySmallMedium: Font { Font.system(size: Sizes.bodySmall, weight: .medium) }
    public static var bodySmallSemibold: Font { Font.system(size: Sizes.bodySmall, weight: .semibold) }
    public static var bodySmallBold: Font { Font.system(size: Sizes.bodySmall, weight: .bold) }
    public static var bodySmallNumeric: Font { Font.system(size: Sizes.bodySmall, weight: .semibold).monospacedDigit() }

    // MARK: - Estilos específicos de consola

    /// Valor en dB de cada canal y maestro (12 pt, SF Pro + monospacedDigit).
    public static var channelDB: Font { Font.system(size: Sizes.channelDB, weight: .medium).monospacedDigit() }
    public static var channelDBSemibold: Font { Font.system(size: Sizes.channelDB, weight: .semibold).monospacedDigit() }
    public static var channelDBActive: Font { Font.system(size: Sizes.channelDB, weight: .bold).monospacedDigit() }

    /// Nombre de cada canal (13 pt semibold / bold).
    public static var channelName: Font { Font.system(size: Sizes.channelName, weight: .semibold) }
    public static var channelNameBold: Font { Font.system(size: Sizes.channelName, weight: .bold) }

    /// Botones M y S de cada canal (13 pt bold).
    public static var muteSolo: Font { Font.system(size: Sizes.muteSolo, weight: .bold) }

    // MARK: - Cuerpo, listas y transporte (13–18 pt)

    public static var bodyRegular: Font { Font.system(size: Sizes.body, weight: .regular) }
    public static var bodySemibold: Font { Font.system(size: Sizes.body, weight: .semibold) }
    public static var bodyBold: Font { Font.system(size: Sizes.body, weight: .bold) }
    public static var bodyNumericBold: Font { Font.system(size: Sizes.body, weight: .bold).monospacedDigit() }

    public static var subheadlineSemibold: Font { Font.system(size: Sizes.subheadline, weight: .semibold) }
    public static var subheadlineBold: Font { Font.system(size: Sizes.subheadline, weight: .bold) }

    // MARK: - Fuentes dinámicas con mínimo garantizado de 11 pt

    public static func dynamicTitle(size: CGFloat, weight: Font.Weight = .bold) -> Font {
        Font.system(size: max(minimumPointSize, size), weight: weight)
    }

    public static func dynamicNumeric(size: CGFloat, weight: Font.Weight = .bold) -> Font {
        Font.system(size: max(minimumPointSize, size), weight: weight).monospacedDigit()
    }
}

/// Contenedor plano con borde sutil de 1 pt usado por hojas modales secundarias.
public struct StageCardModifier: ViewModifier {
    public var padding: CGFloat = 14
    public var borderColor: Color = LiveTheme.borderSubtle

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LiveTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
    }
}

public extension View {
    func stageCard(padding: CGFloat = 14, borderColor: Color = LiveTheme.borderSubtle) -> some View {
        modifier(StageCardModifier(padding: padding, borderColor: borderColor))
    }
}
