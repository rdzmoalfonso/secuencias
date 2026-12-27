import CoreGraphics
import Foundation

/// Métricas adaptativas de altura y ancho para la pantalla principal y la consola plana.
///
/// Diseño de estabilidad, proporción ajustable y compresión:
/// 1. Los botones de transporte son compactos y viven DENTRO de la barra superior (`topStatusBar`), antes de los avisos
///    y con tamaño fijo (32×32 mín. / círculo 34 pt en reproducir), de modo que jamás cambian de posición ni de tamaño
///    cuando aparece o desaparece un aviso.
/// 2. Sin tarjetas ni bordes dobles: las zonas se separan con líneas de 1 pt sobre fondo plano `#0B0B0C`.
/// 3. La proporción vertical entre la forma de onda y el mezclador es ajustable con separador arrastrable (por defecto
///    ~41 % onda / ~45 % mezclador) y persistida entre sesiones. El arrastre queda acotado para que nunca se recorten
///    ni la forma de onda (`waveformHeight >= 56 pt`) ni el fader (`faderHeight >= 106 pt`, es decir `>= 90 pt` de
///    recorrido útil). El fader no tiene tope superior artificial, aprovechando pantallas grandes (1080p, 1440p, 4K).
/// 4. En Modo en vivo se ocultan la ganancia, el selector de salida y la barra de acciones de indicaciones; todo ese
///    alto recuperado pasa directamente al fader y a la forma de onda sin mover el separador.
/// 5. Se reserva siempre la altura de la barra horizontal fija de macOS (`NSScroller.Style.legacy`, ~15 pt + margen = 18 pt).
/// 6. Los canales se reparten dinámicamente en todo el ancho disponible sin tope superior y sin hueco antes del MAESTRO
///    (mínimo 74 pt por canal, con desplazamiento horizontal cuando no caben todos). A 1440 pt caben completos 17 canales
///    (incluyendo la separación de 8 pt tras el Grupo de Dirección y divisores de 1 pt) más el MAESTRO fijo (86 pt + 2 pt).
///
/// PRESUPUESTO VERTICAL DE ARRIBA A ABAJO (ventana en 4 franjas + separador arrastrable + avisos al pie):
/// 1. Barra superior (transporte, información musical y sistema): 44 pt fijos, nunca dependen de los avisos.
/// 2. Setlist horizontal compacto (contraíble): 42 pt (40 pt expandido / 36 pt contraído + 1 pt divisor).
/// 3. Forma de onda e indicaciones: ~41 % inicial del alto total (`waveformChrome` + `waveformHeight`).
///    - Edición: ~80–98 pt de cromo (márgenes, regla 18 pt, franja de indicaciones 26 pt, barra de acciones 22–26 pt).
///    - En vivo: ~53–61 pt de cromo (sin barra de acciones de indicaciones; +27–37 pt extra para la onda).
/// 4. Separador arrastrable entre onda y mezclador: 8 pt (línea de 1 pt + área de agarre, doble clic restablece).
/// 5. Mezclador plano a todo el ancho: ~45 % inicial del alto total (`mixerChrome` + `faderHeight`).
///    - Edición: ~175–201 pt de cromo (ganancia, dB, M/S, salida, nombre + línea 3 pt, márgenes y scroller `.legacy` 18 pt).
///    - En vivo: ~113–129 pt de cromo (sin ganancia ni salida; +62–72 pt extra directos al fader).
/// 6. Avisos al pie (`noticesFooter`): ~36 pt por aviso (+6 pt de margen inferior cuando hay avisos).
public struct LiveLayoutMetrics: Equatable, Sendable {
    public static let minimumWindowWidth: CGFloat = 1120
    public static let minimumWindowHeight: CGFloat = 700
    public static let defaultWindowWidth: CGFloat = 1440
    public static let defaultWindowHeight: CGFloat = 790

    /// Clave de almacenamiento persistente (`@AppStorage`) para la proporción vertical entre la forma de onda y el mezclador.
    public static let waveformSplitRatioStorageKey = "secuencias.layout.waveformSplitRatio"

    /// Proporción inicial de la zona compartida asignada a la forma de onda (~41 % onda / ~45 % mezclador).
    public static let defaultWaveformSplitRatio: Double = 41.0 / 86.0

    /// Altura del separador arrastrable entre la forma de onda y el mezclador.
    public static let waveformMixerSplitterHeight: CGFloat = 8

    /// Altura reservada para barras de desplazamiento fijas de macOS (`NSScroller.Style.legacy`, 15 pt + margen).
    public static let legacyHorizontalScrollerAllowance: CGFloat = 18

    /// Altura fija de la regla de tiempo situada encima de la forma de onda.
    public static let waveformRulerHeight: CGFloat = 18

    /// Altura mínima útil del lienzo de forma de onda (sin contar regla, franja de indicaciones ni barra de acciones).
    public static let minimumWaveformHeight: CGFloat = 56

    /// Altura mínima del fader para garantizar >= 90 pt de recorrido (`106 - 16 = 90 pt`).
    /// Ya no existe tope máximo artificial: en ventanas grandes el fader aprovecha todo el espacio disponible.
    public static let minimumFaderHeight: CGFloat = 106

    /// Ancho mínimo por canal de pista (74 pt) para garantizar legibilidad y operación cómoda.
    /// No existe tope máximo: los canales se reparten uniformemente en todo el ancho disponible sin dejar hueco
    /// antes del MAESTRO fijo (86 pt + separador de 2 pt). A 1440 pt caben 17 canales + MAESTRO sin desplazamiento.
    public static let minTrackStripWidth: CGFloat = 74
    /// Conservado únicamente por compatibilidad binaria/fuente con pruebas heredadas; ya no limita el ancho de canal.
    public static let maxTrackStripWidth: CGFloat = 96
    public static let masterStripWidth: CGFloat = 86
    /// Ancho máximo de los botones M/S dentro de cada canal para mantenerlos centrados sin estirarse con pocas pistas.
    public static let maxChannelControlsWidth: CGFloat = 76
    /// Ancho máximo del selector de salida dentro de cada canal en Edición para evitar botones desproporcionados.
    public static let maxChannelOutputWidth: CGFloat = 88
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

    // Franja de canciones
    public let songStripHeight: CGFloat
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

    // Proporción ajustable entre forma de onda y mezclador
    public let sharedVerticalBudget: CGFloat
    public let waveformSectionHeight: CGFloat
    public let mixerSectionHeight: CGFloat
    public let waveformSplitRatio: Double
    public let minWaveformSplitRatio: Double
    public let maxWaveformSplitRatio: Double
    public let isLiveMode: Bool

    /// Recorrido útil del fader en puntos (`faderHeight - faderCapHeight`).
    public var faderUsableTravel: CGFloat {
        ConsoleFaderMath.usableTravel(forHeight: faderHeight)
    }

    /// Calcula la proporción resultante al arrastrar el separador verticalmente `verticalDelta` puntos
    /// desde `startRatio`, respetando siempre los límites mínimo y máximo vigentes para esta ventana y modo.
    public func adjustedSplitRatio(from startRatio: Double, verticalDelta: CGFloat) -> Double {
        guard sharedVerticalBudget > 0, startRatio.isFinite, verticalDelta.isFinite else {
            return waveformSplitRatio
        }
        let raw = startRatio + Double(verticalDelta / sharedVerticalBudget)
        return min(maxWaveformSplitRatio, max(minWaveformSplitRatio, raw))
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

    /// Calcula el ancho adaptativo por canal de pista (mínimo 74 pt, sin tope máximo) para repartir todos los
    /// canales uniformemente en el ancho disponible sin dejar hueco antes del MAESTRO.
    /// A 1440 pt con 17 pistas y Grupo de Dirección devuelve ~78.17 pt (`17×78.17 + 15×1 + 8 = 1351.89 pt <= 1352 pt`),
    /// cabiendo completo sin desplazamiento horizontal ni hueco vacío.
    public func trackStripWidth(
        forTrackCount trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> CGFloat {
        guard trackCount > 0 else { return Self.minTrackStripWidth }
        let totalSeparators = Self.totalTrackSeparatorsWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        let available = consoleTracksViewportWidth - totalSeparators
        let exact = available / CGFloat(trackCount)
        // Redondeo hacia abajo a 0.01 pt para llenar el ancho sin disparar desbordamiento por punto flotante.
        let safeExact = floor(exact * 100.0) / 100.0
        return max(Self.minTrackStripWidth, safeExact)
    }

    /// Ancho en puntos enteros de cada canal. SwiftUI redondea cada canal al píxel: con anchos fraccionarios la suma
    /// se pasaba unos puntos y aparecía una barra de desplazamiento. El sobrante va de 1 en 1 pt a los primeros canales.
    public func trackStripWidths(forTrackCount trackCount: Int, hasDirectionGroupSeparator: Bool = true) -> [CGFloat] {
        guard trackCount > 0 else { return [] }
        let exact = trackStripWidth(forTrackCount: trackCount, hasDirectionGroupSeparator: hasDirectionGroupSeparator)
        let base = exact.rounded(.down)
        let extra = Int(((exact - base) * CGFloat(trackCount) + 0.2).rounded(.down))
        return (0..<trackCount).map { $0 < extra ? base + 1 : base }
    }

    /// Ancho total ocupado por las `trackCount` pistas más sus separadores internos.
    public func totalTracksContentWidth(
        forTrackCount trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> CGFloat {
        guard trackCount > 0 else { return 0 }
        let stripWidth = trackStripWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        let totalSeparators = Self.totalTrackSeparatorsWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        return CGFloat(trackCount) * stripWidth + totalSeparators
    }

    /// Hueco residual en puntos entre el último canal y el separador del MAESTRO (0 cuando hay desplazamiento o encaje exacto).
    public func remainingGapBeforeMaster(
        forTrackCount trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> CGFloat {
        max(
            0,
            consoleTracksViewportWidth - totalTracksContentWidth(
                forTrackCount: trackCount,
                hasDirectionGroupSeparator: hasDirectionGroupSeparator
            )
        )
    }

    /// Indica si `trackCount` canales caben en el ancho visible de la consola junto al maestro sin desplazamiento horizontal.
    public func fitsAllTracksWithoutHorizontalScroll(
        trackCount: Int,
        hasDirectionGroupSeparator: Bool = true
    ) -> Bool {
        guard trackCount > 0 else { return true }
        let requiredWidth = totalTracksContentWidth(
            forTrackCount: trackCount,
            hasDirectionGroupSeparator: hasDirectionGroupSeparator
        )
        return requiredWidth <= consoleTracksViewportWidth
    }

    /// Calcula las métricas adaptativas para el tamaño disponible, el número de avisos visibles,
    /// la proporción del separador onda/mezclador y el modo de operación (Edición o En vivo).
    public static func compute(
        availableWidth: CGFloat,
        availableHeight: CGFloat,
        noticeCount: Int,
        waveformSplitRatio: Double = defaultWaveformSplitRatio,
        isLiveMode: Bool = false
    ) -> LiveLayoutMetrics {
        let clampedNotices = max(0, noticeCount)
        let effectiveWidth = max(minimumWindowWidth, availableWidth)
        let isNarrow = effectiveWidth < 1260

        func lerp(_ minVal: CGFloat, _ maxVal: CGFloat, _ t: CGFloat) -> CGFloat {
            (minVal + (maxVal - minVal) * max(0.0, min(1.0, t))).rounded()
        }

        // Factor de holgura vertical para márgenes y controles secundarios (compacto en 700 pt, holgado desde 960 pt).
        let upperRatio = max(0.0, min(1.0, (availableHeight - minimumWindowHeight) / 260.0))

        // 1) Barra superior con el transporte compacto: tamaño fijo, nunca depende de `noticeCount`.
        let topBarVerticalPadding: CGFloat = 4
        let transportButtonHeight: CGFloat = 34

        // 2) Presupuesto de franjas fijas (barra superior, setlist, separador arrastrable y avisos al pie).
        let topBarBudget: CGFloat = 44.0
        let setlistBudget: CGFloat = 42.0
        let splitterBudget: CGFloat = waveformMixerSplitterHeight
        let noticeAllowance: CGFloat = clampedNotices > 0 ? (CGFloat(clampedNotices) * 36.0 + 6.0) : 0.0
        let sharedVerticalBudget = max(
            0.0,
            availableHeight - topBarBudget - setlistBudget - splitterBudget - noticeAllowance
        )

        // 3) Dimensiones de cromo de forma de onda y consola (según modo Edición vs. En vivo).
        let waveformCardPadding = lerp(4, 8, upperRatio)
        let waveformInnerSpacing = lerp(2, 5, upperRatio)
        let cueToolbarHeight = lerp(22, 26, upperRatio)
        let reservedCueStripHeight: CGFloat = 26.0 // CueMarkerLayout.singleRowStripHeight

        let waveformChrome: CGFloat
        if isLiveMode {
            // En Modo en vivo se oculta la barra de herramientas de edición de indicaciones.
            waveformChrome = (waveformCardPadding * 2.0) + waveformRulerHeight + 1.0 + reservedCueStripHeight
        } else {
            waveformChrome = (waveformCardPadding * 2.0)
                + waveformRulerHeight
                + 1.0
                + reservedCueStripHeight
                + cueToolbarHeight
                + 1.0
                + (waveformInnerSpacing * 2.0)
        }

        let stripVerticalPadding = lerp(4, 6, upperRatio)
        let stripSpacing = lerp(3, 5, upperRatio)
        let stripHeaderHeight = lerp(36, 40, upperRatio)
        let gainKnobSize = lerp(19, 23, upperRatio)
        let dbLabelHeight: CGFloat = 15
        let msButtonHeight = lerp(24, 26, upperRatio)
        let outputButtonHeight = lerp(20, 22, upperRatio)
        let footerHeight = lerp(39, 42, upperRatio) // dos renglones de nombre + línea de color

        // Reserva de 2 pt de margen inferior del ScrollView + 18 pt para barra horizontal fija (.legacy).
        let mixerBaseChrome: CGFloat = 2.0 + legacyHorizontalScrollerAllowance + (stripVerticalPadding * 2.0)
        let mixerChrome: CGFloat
        if isLiveMode {
            // En Modo en vivo se ocultan la ganancia y el selector de salida: todo ese alto pasa al fader.
            // Orden vertical: dB, fader+medidor, M/S, nombre+línea de color (4 bloques -> 3 separaciones).
            mixerChrome = mixerBaseChrome
                + dbLabelHeight
                + msButtonHeight
                + footerHeight
                + (stripSpacing * 3.0)
        } else {
            // En Edición se ven los 6 bloques (ganancia, fader+medidor, dB, M/S, salida, nombre+línea -> 5 separaciones).
            mixerChrome = mixerBaseChrome
                + stripHeaderHeight
                + dbLabelHeight
                + msButtonHeight
                + outputButtonHeight
                + footerHeight
                + (stripSpacing * 5.0)
        }

        // 4) Distribución de la zona compartida respetando límites de arrastre (sin recortar onda ni fader >= 90 pt).
        let sanitizedRatio = waveformSplitRatio.isFinite ? waveformSplitRatio : defaultWaveformSplitRatio
        let minWaveformSection = waveformChrome + minimumWaveformHeight
        let minMixerSection = mixerChrome + minimumFaderHeight

        let minSplitRatio: Double
        let maxSplitRatio: Double
        let effectiveSplitRatio: Double
        let waveformSectionHeight: CGFloat
        let mixerSectionHeight: CGFloat

        if sharedVerticalBudget <= 0 {
            minSplitRatio = defaultWaveformSplitRatio
            maxSplitRatio = defaultWaveformSplitRatio
            effectiveSplitRatio = defaultWaveformSplitRatio
            waveformSectionHeight = minWaveformSection
            mixerSectionHeight = minMixerSection
        } else if sharedVerticalBudget <= minWaveformSection + minMixerSection {
            // Al límite extremo de altura, protege el fader (>= 90 pt útiles) y comprime primero la onda.
            mixerSectionHeight = minMixerSection
            waveformSectionHeight = max(waveformChrome + 34.0, sharedVerticalBudget - mixerSectionHeight)
            let ratio = Double(waveformSectionHeight / max(1.0, waveformSectionHeight + mixerSectionHeight))
            minSplitRatio = ratio
            maxSplitRatio = ratio
            effectiveSplitRatio = ratio
        } else {
            minSplitRatio = Double(minWaveformSection / sharedVerticalBudget)
            maxSplitRatio = Double((sharedVerticalBudget - minMixerSection) / sharedVerticalBudget)
            effectiveSplitRatio = min(maxSplitRatio, max(minSplitRatio, sanitizedRatio))
            let rawWaveformSection = (sharedVerticalBudget * CGFloat(effectiveSplitRatio)).rounded()
            waveformSectionHeight = min(
                sharedVerticalBudget - minMixerSection,
                max(minWaveformSection, rawWaveformSection)
            )
            mixerSectionHeight = sharedVerticalBudget - waveformSectionHeight
        }

        let waveformHeight = max(34.0, (waveformSectionHeight - waveformChrome).rounded(.down))
        let faderHeight = max(minimumFaderHeight, (mixerSectionHeight - mixerChrome).rounded(.down))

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
            songStripHeight: 40,
            cardPadding: lerp(6, 10, upperRatio),
            clockFontSize: lerp(LiveTypography.Sizes.clockCompact, LiveTypography.Sizes.clockRegular, upperRatio),
            waveformHeight: waveformHeight,
            waveformCardPadding: waveformCardPadding,
            waveformInnerSpacing: waveformInnerSpacing,
            cueToolbarHeight: cueToolbarHeight,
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
            stripVerticalPadding: stripVerticalPadding,
            stripSpacing: stripSpacing,
            stripHeaderHeight: stripHeaderHeight,
            gainKnobSize: gainKnobSize,
            faderHeight: faderHeight,
            dbLabelHeight: dbLabelHeight,
            msButtonHeight: msButtonHeight,
            outputButtonHeight: outputButtonHeight,
            footerHeight: footerHeight,
            consoleScrollerAllowance: legacyHorizontalScrollerAllowance,
            consoleTracksViewportWidth: consoleTracksViewportWidth,
            sharedVerticalBudget: sharedVerticalBudget,
            waveformSectionHeight: waveformSectionHeight,
            mixerSectionHeight: mixerSectionHeight,
            waveformSplitRatio: effectiveSplitRatio,
            minWaveformSplitRatio: minSplitRatio,
            maxWaveformSplitRatio: maxSplitRatio,
            isLiveMode: isLiveMode
        )
    }

    /// Métricas compactas mínimas (usadas al medir la altura mínima intrínseca antes de recibir geometría).
    public static func minimumCompact(
        width: CGFloat = minimumWindowWidth,
        noticeCount: Int = 2,
        waveformSplitRatio: Double = defaultWaveformSplitRatio,
        isLiveMode: Bool = false
    ) -> LiveLayoutMetrics {
        compute(
            availableWidth: width,
            availableHeight: minimumWindowHeight,
            noticeCount: noticeCount,
            waveformSplitRatio: waveformSplitRatio,
            isLiveMode: isLiveMode
        )
    }
}
