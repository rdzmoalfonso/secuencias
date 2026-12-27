import CoreGraphics
import Foundation

/// Métricas adaptativas de altura y ancho para la pantalla principal y la consola plana.
///
/// Diseño de estabilidad y compresión:
/// 1. Los botones de transporte son compactos y viven DENTRO de la barra superior (`topStatusBar`), antes de los avisos
///    y con tamaño fijo (32×32 mín. / círculo 34 pt en reproducir), de modo que jamás cambian de posición ni de tamaño
///    cuando aparece o desaparece un aviso.
/// 2. Sin tarjetas ni bordes dobles: las zonas se separan con líneas de 1 pt sobre fondo plano `#0B0B0C`.
/// 3. Al faltar altura, se comprimen primero márgenes y forma de onda (nunca los tamaños mínimos de letra >= 11 pt);
///    por último se comprime el fader respetando siempre >= 90 pt de recorrido útil (`faderHeight >= 106 pt`).
/// 4. Se reserva siempre la altura de la barra horizontal fija de macOS (`NSScroller.Style.legacy`, ~15 pt + margen = 18 pt).
/// 5. A 1440 pt de ancho caben completos 17 canales (incluyendo la separación de 8 pt tras el Grupo de Dirección y las
///    líneas de 1 pt entre canales) más el MAESTRO fijo (86 pt + separador de 2 pt) sin desplazamiento horizontal.
///
/// PRESUPUESTO VERTICAL CALCULADO (estimado en AppKit/SwiftUI con SF Pro >= 11 pt, nombre de canal 13 pt a 2 líneas,
/// dB 12 pt, M/S 13 pt bold, 17 canales, regla de tiempo sobre la onda y barra horizontal `.legacy`):
/// - Barra superior (`topStatusBar`, padding vertical 4+4, círculo reproducir 34 pt + línea 1 pt): ~43 pt (fijo ante avisos)
/// - Cada aviso compacto de 1 línea (botón `.small` 20 pt + padding 3+3 + top 3 + borde 2):       ~31 pt (2 avisos = 62 pt; reserva 64 pt)
/// - Sección intermedia compacta (columna Setlist/Biblioteca | forma de onda + regla + línea 1 pt): ~121 pt
///     * Forma de onda: pad 4+4 (8) + gaps 2+2 (4) + relojes sin rótulo / indicación (32)
///                      + regla de tiempo (18) + onda mín (34) + cueActionsToolbar (22) = 118 pt
///     * Columna izquierda (pestañas 28 + encabezado setlist 30 + lista mín 62) = 120 pt
/// - Mezclador plano sin fader y sin barra `.legacy`:                                              ~177 pt
///     * Pad superior 4 + encabezado 22 + gap 4 + pad inferior 2 = 32 pt
///     * Canal: pad vert 3+3 (6) + 5 gaps×2 (10) + ganancia sin rótulo GAIN (36) + dB 12 pt (15)
///              + M/S 13 pt (20) + salida 11 pt (20) + nombre 2 líneas 13 pt + barra 4 pt (38) = 145 pt
/// - Reserva barra horizontal fija `.legacy` (2 pt pad inferior + 15 pt scroller + 1 pt):          18 pt
/// - Subtotal compacto sin fader y sin avisos: 43 + 121 + 177 + 18 = 359 pt.
///   En 1120×700 con 2 avisos: 359 + 64 = 423 pt; quedan 277 pt para el fader (el fader alcanza ~214 pt,
///   recorrido útil ~198 pt >> 90 pt mínimo).
///   En 1440×790 sin avisos: el mezclador completo ocupa ~425 pt y la sección intermedia recibe ~320 pt
///   (mostrando 5+ canciones en el setlist y una forma de onda amplia con regla de tiempo).
///   Se añade colchón de seguridad en `compactContentWithoutFader = 360 pt` (vs ~298 pt de intermedia + mezclador).
public struct LiveLayoutMetrics: Equatable, Sendable {
    public static let minimumWindowWidth: CGFloat = 1120
    public static let minimumWindowHeight: CGFloat = 700
    public static let defaultWindowWidth: CGFloat = 1440
    public static let defaultWindowHeight: CGFloat = 790

    /// Altura reservada para barras de desplazamiento fijas de macOS (`NSScroller.Style.legacy`, 15 pt + margen).
    public static let legacyHorizontalScrollerAllowance: CGFloat = 18

    /// Altura fija de la regla de tiempo situada encima de la forma de onda.
    public static let waveformRulerHeight: CGFloat = 18

    /// Altura mínima del fader para garantizar >= 90 pt de recorrido (`106 - 16 = 90 pt`).
    public static let minimumFaderHeight: CGFloat = 106
    public static let maximumFaderHeight: CGFloat = 216

    /// Anchos de canales de consola: cada pista crece hasta 96 pt si sobra espacio (mínimo 74 pt),
    /// garantizando 17 pistas (con separación de 8 pt tras el Grupo de Dirección y divisores de 1 pt)
    /// más el MAESTRO fijo (86 pt + separador de 2 pt) sin desplazamiento horizontal a 1440 pt.
    public static let minTrackStripWidth: CGFloat = 74
    public static let maxTrackStripWidth: CGFloat = 96
    public static let masterStripWidth: CGFloat = 86
    /// Línea divisoria vertical de 1 pt entre canales adyacentes.
    public static let stripHorizontalSpacing: CGFloat = 1
    /// Separación horizontal entre el Grupo de Dirección (Guía/Indicaciones/Click) y el primer canal musical.
    public static let directionGroupSpacing: CGFloat = 8
    /// Ancho del separador vertical marcado entre los canales de pista y el MAESTRO fijo.
    public static let masterSeparatorWidth: CGFloat = 2

    // Barra superior y avisos compactos de una línea
    public let topBarVerticalPadding: CGFloat
    public let outerHorizontalPadding: CGFloat
    public let sectionVerticalSpacing: CGFloat
    public let noticeTopPadding: CGFloat
    public let noticeVerticalPadding: CGFloat

    // Columna izquierda
    public let sidebarWidth: CGFloat
    public let cardPadding: CGFloat

    // Forma de onda, relojes e indicaciones
    public let clockFontSize: CGFloat
    public let waveformHeight: CGFloat
    public let waveformCardPadding: CGFloat
    public let waveformInnerSpacing: CGFloat
    public let cueToolbarHeight: CGFloat
    public let liveCueTitleFontSize: CGFloat
    public let liveCueNextFontSize: CGFloat

    // Botones de transporte (tamaño fijo en cualquier ventana; círculo reproducir 34 pt)
    public let transportButtonHeight: CGFloat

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
    /// Ancho útil disponible para el área horizontal de pistas (descontando maestro fijo y separador).
    public let consoleTracksViewportWidth: CGFloat

    /// Recorrido útil del fader en puntos (`faderHeight - faderCapHeight`).
    public var faderUsableTravel: CGFloat {
        ConsoleFaderMath.usableTravel(forHeight: faderHeight)
    }

    /// Ancho total ocupado por separadores entre canales (`1 pt` entre canales adyacentes y `directionGroupSpacing`
    /// entre el Grupo de Dirección y el primer canal musical cuando existen ambos grupos).
    public static func totalTrackSeparatorsWidth(
        forTrackCount trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> CGFloat {
        guard trackCount > 1 else { return 0 }
        if hasDirectionGroupSeparator {
            return CGFloat(trackCount - 2) * stripHorizontalSpacing + directionGroupSpacing
        }
        return CGFloat(trackCount - 1) * stripHorizontalSpacing
    }

    /// Calcula el ancho adaptativo por canal de pista entre 74 y 96 pt según el ancho disponible, el número de pistas
    /// y si existe separación tras el Grupo de Dirección.
    /// A 1440 pt con 17 pistas y Grupo de Dirección devuelve 78 pt (`17×78 + 15×1 + 8 = 1349 pt <= 1352 pt`),
    /// cabiendo completo sin desplazamiento horizontal.
    public func trackStripWidth(
        forTrackCount trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> CGFloat {
        guard trackCount > 0 else { return Self.minTrackStripWidth }
        let totalSeparators = Self.totalTrackSeparatorsWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        let ideal = floor((consoleTracksViewportWidth - totalSeparators) / CGFloat(trackCount))
        return min(Self.maxTrackStripWidth, max(Self.minTrackStripWidth, ideal))
    }

    /// Indica si `trackCount` canales caben en el ancho visible de la consola junto al maestro sin desplazamiento horizontal.
    public func fitsAllTracksWithoutHorizontalScroll(
        trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> Bool {
        guard trackCount > 0 else { return true }
        let stripWidth = trackStripWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        let totalSeparators = Self.totalTrackSeparatorsWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        let requiredWidth = CGFloat(trackCount) * stripWidth + totalSeparators
        return requiredWidth <= consoleTracksViewportWidth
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

        func lerp(_ minVal: CGFloat, _ maxVal: CGFloat, _ t: CGFloat) -> CGFloat {
            (minVal + (maxVal - minVal) * max(0.0, min(1.0, t))).rounded()
        }

        // 1) Barra superior con el transporte compacto: tamaño fijo, nunca depende de `noticeCount`.
        let topBarVerticalPadding: CGFloat = 4
        let transportButtonHeight: CGFloat = 34

        // 2) Presupuesto fijo antes del cuerpo y la consola (barra superior con transporte, avisos y scroller `.legacy`).
        let topBarBudget: CGFloat = 44.0
        let noticeAllowance: CGFloat = CGFloat(clampedNotices) * 32.0
        let availableForContent = availableHeight
            - topBarBudget
            - noticeAllowance
            - legacyHorizontalScrollerAllowance

        // 3) Presupuesto del cuerpo (setlist / forma de onda con regla) y consola plana (sin fader ni scroller `.legacy`).
        //    ~121 pt sección intermedia compacta + ~177 pt mezclador compacto + ~62 pt colchón = 360 pt.
        let compactContentWithoutFader: CGFloat = 360.0
        let faderDeltaMax = maximumFaderHeight - minimumFaderHeight // 110 pt
        let stage1Threshold = compactContentWithoutFader + maximumFaderHeight // 576 pt
        let spaciousThreshold = stage1Threshold + 180.0 // 756 pt

        // Fase B (comprime ÚLTIMO el fader, respetando mínimo 106 pt = 90 pt de recorrido útil):
        let faderRatio: CGFloat
        if availableForContent <= compactContentWithoutFader + minimumFaderHeight {
            faderRatio = 0.0
        } else if availableForContent >= stage1Threshold {
            faderRatio = 1.0
        } else {
            faderRatio = (availableForContent - (compactContentWithoutFader + minimumFaderHeight)) / max(1.0, faderDeltaMax)
        }

        // Fase A (comprime PRIMERO forma de onda y márgenes; expande la forma de onda y relojes al liberar espacio):
        let upperRatio: CGFloat
        if availableForContent <= stage1Threshold {
            upperRatio = 0.0
        } else if availableForContent >= spaciousThreshold {
            upperRatio = 1.0
        } else {
            upperRatio = (availableForContent - stage1Threshold) / max(1.0, spaciousThreshold - stage1Threshold)
        }

        let faderHeight = lerp(minimumFaderHeight, maximumFaderHeight, faderRatio)
        let outerHorizontalPadding: CGFloat = isNarrow ? 10 : 12
        let consoleCardPadding = lerp(4, 6, upperRatio)
        // Consola plana a todo el ancho: solo descuenta la tira MAESTRO fija y el separador vertical marcado.
        let consoleTracksViewportWidth = max(
            minTrackStripWidth,
            effectiveWidth - masterStripWidth - masterSeparatorWidth
        )

        return LiveLayoutMetrics(
            topBarVerticalPadding: topBarVerticalPadding,
            outerHorizontalPadding: outerHorizontalPadding,
            sectionVerticalSpacing: lerp(3, 6, upperRatio),
            noticeTopPadding: lerp(3, 5, upperRatio),
            noticeVerticalPadding: lerp(3, 4, upperRatio),
            sidebarWidth: isNarrow ? 250 : 284,
            cardPadding: lerp(6, 10, upperRatio),
            clockFontSize: lerp(LiveTypography.Sizes.clockCompact, LiveTypography.Sizes.clockRegular, upperRatio),
            waveformHeight: lerp(34, 90, upperRatio),
            waveformCardPadding: lerp(4, 8, upperRatio),
            waveformInnerSpacing: lerp(2, 5, upperRatio),
            cueToolbarHeight: lerp(22, 26, upperRatio),
            liveCueTitleFontSize: isNarrow
                ? LiveTypography.Sizes.liveCueCurrentMin
                : lerp(28, LiveTypography.Sizes.liveCueCurrentMax, upperRatio),
            liveCueNextFontSize: isNarrow
                ? LiveTypography.Sizes.liveCueNextMin
                : lerp(22, LiveTypography.Sizes.liveCueNextMax, upperRatio),
            transportButtonHeight: transportButtonHeight,
            consoleOuterVerticalPadding: 0,
            consoleCardPadding: consoleCardPadding,
            consoleHeaderSpacing: lerp(4, 6, upperRatio),
            stripVerticalPadding: lerp(3, 5, upperRatio),
            stripSpacing: lerp(2, 4, upperRatio),
            stripHeaderHeight: lerp(36, 40, upperRatio),
            gainKnobSize: lerp(19, 23, upperRatio),
            faderHeight: faderHeight,
            dbLabelHeight: 15,
            msButtonHeight: lerp(20, 22, upperRatio),
            outputButtonHeight: lerp(20, 22, upperRatio),
            footerHeight: lerp(38, 40, upperRatio),
            consoleScrollerAllowance: legacyHorizontalScrollerAllowance,
            consoleTracksViewportWidth: consoleTracksViewportWidth
        )
    }

    /// Métricas compactas mínimas (usadas al medir la altura mínima intrínseca antes de recibir geometría).
    public static func minimumCompact(width: CGFloat = minimumWindowWidth, noticeCount: Int = 2) -> LiveLayoutMetrics {
        compute(availableWidth: width, availableHeight: minimumWindowHeight, noticeCount: noticeCount)
    }
}
