import CoreGraphics
import Foundation

/// Métricas adaptativas de altura y ancho para la pantalla principal y la consola (Punto 2).
/// Comprime primero la forma de onda, los márgenes, las tarjetas de canción/siguiente y los botones de transporte;
/// por último comprime el fader respetando un mínimo de al menos 90 puntos de recorrido útil.
public struct LiveLayoutMetrics: Equatable, Sendable {
    public static let minimumWindowWidth: CGFloat = 1120
    public static let minimumWindowHeight: CGFloat = 700
    public static let defaultWindowWidth: CGFloat = 1440
    public static let defaultWindowHeight: CGFloat = 790

    /// Altura mínima del fader para garantizar >= 90 pt de recorrido (`106 - 16 = 90 pt`).
    public static let minimumFaderHeight: CGFloat = 106
    public static let maximumFaderHeight: CGFloat = 216

    // Barra superior y avisos compactos de una línea
    public let topBarVerticalPadding: CGFloat
    public let outerHorizontalPadding: CGFloat
    public let sectionVerticalSpacing: CGFloat
    public let noticeTopPadding: CGFloat
    public let noticeVerticalPadding: CGFloat

    // Columna izquierda y tarjetas superiores
    public let sidebarWidth: CGFloat
    public let nextCardWidth: CGFloat
    public let cardPadding: CGFloat
    public let cardInnerSpacing: CGFloat
    public let songTitleFontSize: CGFloat
    public let nextTitleFontSize: CGFloat

    // Forma de onda y relojes
    public let clockFontSize: CGFloat
    public let waveformHeight: CGFloat
    public let waveformCardPadding: CGFloat
    public let waveformInnerSpacing: CGFloat

    // Botones de transporte
    public let transportButtonHeight: CGFloat
    public let transportReturnWidth: CGFloat
    public let transportFadeMinWidth: CGFloat
    public let transportNextWidth: CGFloat
    public let isCompactTransport: Bool

    // Consola vertical por pista y maestro (alineados)
    public let consoleOuterVerticalPadding: CGFloat
    public let consoleCardPadding: CGFloat
    public let consoleHeaderSpacing: CGFloat
    public let stripVerticalPadding: CGFloat
    public let stripSpacing: CGFloat
    public let stripHeaderHeight: CGFloat
    public let gainKnobSize: CGFloat
    public let faderHeight: CGFloat
    public let dbLabelHeight: CGFloat
    public let msButtonHeight: CGFloat
    public let outputButtonHeight: CGFloat
    public let footerHeight: CGFloat

    /// Recorrido útil del fader en puntos (`faderHeight - faderCapHeight`).
    public var faderUsableTravel: CGFloat {
        ConsoleFaderMath.usableTravel(forHeight: faderHeight)
    }

    /// Calcula las métricas adaptativas para el tamaño disponible y el número de avisos visibles.
    public static func compute(
        availableWidth: CGFloat,
        availableHeight: CGFloat,
        noticeCount: Int
    ) -> LiveLayoutMetrics {
        let clampedNotices = max(0, noticeCount)
        let effectiveWidth = max(minimumWindowWidth, availableWidth)
        let isNarrow = effectiveWidth < 1260

        // Presupuesto aproximado de la app en su modo compacto mínimo (fader en 106 pt = 90 pt de recorrido)
        // vs modo de transición (upper/waveform comprimidos, fader a tope 152 pt)
        // vs modo holgado (todo a tamaño máximo).
        let noticeAllowance = CGFloat(clampedNotices) * 30.0
        let availableWithoutNotices = availableHeight - noticeAllowance

        // 1) Altura real medida en AppKit/SwiftUI sin avisos:
        //    - Con forma de onda, márgenes, tarjetas y transporte comprimidos + fader en mínimo (106 pt = 90 pt recorrido): ~580 pt.
        //    - Con lo superior comprimido + fader a tope (216 pt = 200 pt recorrido): ~690 pt.
        //    - En modo holgado total (forma de onda 86, transporte 60, fader 216): ~930 pt.
        let compactBaseWithoutFaderDelta: CGFloat = 580.0
        let faderDeltaMax = maximumFaderHeight - minimumFaderHeight // 110 pt
        let stage1Threshold = compactBaseWithoutFaderDelta + faderDeltaMax // 690 pt
        let spaciousThreshold: CGFloat = 930.0

        // Fase B (comprime ÚLTIMO el fader, solo si ni siquiera comprimido todo lo demás cabe con fader 152):
        let faderRatio: CGFloat
        if availableWithoutNotices <= compactBaseWithoutFaderDelta {
            faderRatio = 0.0
        } else if availableWithoutNotices >= stage1Threshold {
            faderRatio = 1.0
        } else {
            faderRatio = (availableWithoutNotices - compactBaseWithoutFaderDelta) / max(1.0, faderDeltaMax)
        }

        // Fase A (comprime PRIMERO forma de onda, márgenes, tarjetas y botones de transporte):
        let upperRatio: CGFloat
        if availableWithoutNotices <= stage1Threshold {
            upperRatio = 0.0
        } else if availableWithoutNotices >= spaciousThreshold {
            upperRatio = 1.0
        } else {
            upperRatio = (availableWithoutNotices - stage1Threshold) / max(1.0, spaciousThreshold - stage1Threshold)
        }

        func lerp(_ minVal: CGFloat, _ maxVal: CGFloat, _ t: CGFloat) -> CGFloat {
            (minVal + (maxVal - minVal) * max(0.0, min(1.0, t))).rounded()
        }

        let faderHeight = lerp(minimumFaderHeight, maximumFaderHeight, faderRatio)

        return LiveLayoutMetrics(
            topBarVerticalPadding: lerp(4, 8, upperRatio),
            outerHorizontalPadding: isNarrow ? 10 : 12,
            sectionVerticalSpacing: lerp(5, 10, upperRatio),
            noticeTopPadding: lerp(4, 6, upperRatio),
            noticeVerticalPadding: lerp(3, 5, upperRatio),
            sidebarWidth: isNarrow ? 250 : 288,
            nextCardWidth: isNarrow ? 216 : 268,
            cardPadding: lerp(7, 12, upperRatio),
            cardInnerSpacing: lerp(3, 7, upperRatio),
            songTitleFontSize: lerp(17, 25, upperRatio),
            nextTitleFontSize: lerp(14, 18, upperRatio),
            clockFontSize: lerp(22, 34, upperRatio),
            waveformHeight: lerp(38, 86, upperRatio),
            waveformCardPadding: lerp(7, 12, upperRatio),
            waveformInnerSpacing: lerp(4, 9, upperRatio),
            transportButtonHeight: lerp(42, 60, upperRatio),
            transportReturnWidth: isNarrow ? 90 : 114,
            transportFadeMinWidth: isNarrow ? 168 : 204,
            transportNextWidth: isNarrow ? 100 : 124,
            isCompactTransport: upperRatio < 0.35,
            consoleOuterVerticalPadding: lerp(5, 9, upperRatio),
            consoleCardPadding: lerp(6, 9, upperRatio),
            consoleHeaderSpacing: lerp(4, 8, upperRatio),
            stripVerticalPadding: lerp(4, 6, upperRatio),
            stripSpacing: lerp(3, 5, upperRatio),
            stripHeaderHeight: lerp(44, 52, upperRatio),
            gainKnobSize: lerp(23, 27, upperRatio),
            faderHeight: faderHeight,
            dbLabelHeight: 12,
            msButtonHeight: lerp(20, 22, upperRatio),
            outputButtonHeight: lerp(21, 22, upperRatio),
            footerHeight: lerp(38, 46, upperRatio)
        )
    }

    /// Métricas compactas mínimas (usadas al medir la altura mínima intrínseca antes de recibir geometría).
    public static func minimumCompact(width: CGFloat = minimumWindowWidth, noticeCount: Int = 2) -> LiveLayoutMetrics {
        compute(availableWidth: width, availableHeight: minimumWindowHeight, noticeCount: noticeCount)
    }
}
