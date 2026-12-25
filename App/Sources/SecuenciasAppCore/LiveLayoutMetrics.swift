import CoreGraphics
import Foundation

/// Métricas adaptativas de altura y ancho para la pantalla principal y la consola (Punto 2 y Entrega 3C punto F).
/// Comprime primero la forma de onda, los márgenes, las tarjetas de canción/siguiente y los botones de transporte;
/// por último comprime el fader respetando un mínimo de al menos 90 puntos de recorrido útil.
/// Reserva altura para la barra de desplazamiento horizontal fija de macOS (`NSScroller.Style.legacy`, ~15-17 pt)
/// y para la barra compacta de indicaciones sobre la forma de onda.
public struct LiveLayoutMetrics: Equatable, Sendable {
    public static let minimumWindowWidth: CGFloat = 1120
    public static let minimumWindowHeight: CGFloat = 700
    public static let defaultWindowWidth: CGFloat = 1440
    public static let defaultWindowHeight: CGFloat = 790

    /// Altura reservada para barras de desplazamiento fijas de macOS (`NSScroller.Style.legacy`, 15 pt + margen).
    public static let legacyHorizontalScrollerAllowance: CGFloat = 18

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

    // Forma de onda, relojes e indicaciones
    public let clockFontSize: CGFloat
    public let waveformHeight: CGFloat
    public let waveformCardPadding: CGFloat
    public let waveformInnerSpacing: CGFloat
    public let cueToolbarHeight: CGFloat
    public let liveCueTitleFontSize: CGFloat
    public let liveCueNextFontSize: CGFloat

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
    /// Margen reservado dentro del contenedor horizontal de la consola para barra fija (`legacy`).
    public let consoleScrollerAllowance: CGFloat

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

        let noticeAllowance = CGFloat(clampedNotices) * 30.0
        // Reservar siempre la altura de la barra horizontal fija de macOS (`NSScroller.Style.legacy` ~15 pt)
        // para que ni con 17+ canales (incluyendo «Indicaciones») ni a 1120×700 se recorten la barra superior o la base.
        let availableWithoutNotices = availableHeight - noticeAllowance - legacyHorizontalScrollerAllowance

        // Presupuesto real medido en AppKit/SwiftUI sin avisos (incluyendo barra compacta de indicaciones de ~22 pt):
        // - Con forma de onda, márgenes, tarjetas y transporte comprimidos + fader en mínimo (106 pt = 90 pt recorrido): ~602 pt.
        // - Con lo superior comprimido + fader a tope (216 pt = 200 pt recorrido): ~712 pt.
        // - En modo holgado total (forma de onda 86, transporte 60, fader 216): ~952 pt.
        let compactBaseWithoutFaderDelta: CGFloat = 602.0
        let faderDeltaMax = maximumFaderHeight - minimumFaderHeight // 110 pt
        let stage1Threshold = compactBaseWithoutFaderDelta + faderDeltaMax // 712 pt
        let spaciousThreshold: CGFloat = 952.0

        // Fase B (comprime ÚLTIMO el fader, manteniendo siempre >= 90 pt de recorrido útil):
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
            sectionVerticalSpacing: lerp(4, 10, upperRatio),
            noticeTopPadding: lerp(3, 6, upperRatio),
            noticeVerticalPadding: lerp(3, 5, upperRatio),
            sidebarWidth: isNarrow ? 250 : 288,
            nextCardWidth: isNarrow ? 216 : 268,
            cardPadding: lerp(6, 12, upperRatio),
            cardInnerSpacing: lerp(3, 7, upperRatio),
            songTitleFontSize: lerp(16, 25, upperRatio),
            nextTitleFontSize: lerp(13, 18, upperRatio),
            clockFontSize: lerp(21, 34, upperRatio),
            waveformHeight: lerp(38, 86, upperRatio),
            waveformCardPadding: lerp(6, 12, upperRatio),
            waveformInnerSpacing: lerp(3, 8, upperRatio),
            cueToolbarHeight: lerp(22, 26, upperRatio),
            liveCueTitleFontSize: isNarrow ? 26 : lerp(28, 30, upperRatio),
            liveCueNextFontSize: isNarrow ? 20 : lerp(22, 24, upperRatio),
            transportButtonHeight: lerp(40, 60, upperRatio),
            transportReturnWidth: isNarrow ? 90 : 114,
            transportFadeMinWidth: isNarrow ? 168 : 204,
            transportNextWidth: isNarrow ? 100 : 124,
            isCompactTransport: upperRatio < 0.35,
            consoleOuterVerticalPadding: lerp(4, 9, upperRatio),
            consoleCardPadding: lerp(5, 9, upperRatio),
            consoleHeaderSpacing: lerp(4, 8, upperRatio),
            stripVerticalPadding: lerp(4, 6, upperRatio),
            stripSpacing: lerp(3, 5, upperRatio),
            stripHeaderHeight: lerp(44, 52, upperRatio),
            gainKnobSize: lerp(23, 27, upperRatio),
            faderHeight: faderHeight,
            dbLabelHeight: 12,
            msButtonHeight: lerp(20, 22, upperRatio),
            outputButtonHeight: lerp(21, 22, upperRatio),
            footerHeight: lerp(38, 46, upperRatio),
            consoleScrollerAllowance: legacyHorizontalScrollerAllowance
        )
    }

    /// Métricas compactas mínimas (usadas al medir la altura mínima intrínseca antes de recibir geometría).
    public static func minimumCompact(width: CGFloat = minimumWindowWidth, noticeCount: Int = 2) -> LiveLayoutMetrics {
        compute(availableWidth: width, availableHeight: minimumWindowHeight, noticeCount: noticeCount)
    }
}
