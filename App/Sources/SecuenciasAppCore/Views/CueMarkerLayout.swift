import AppKit
import CoreGraphics
import Foundation
import SequenceCore

// MARK: - Clasificación visual por identificador (estructural vs. auxiliar)

/// Rol visual de una indicación para diferenciar secciones estructurales de indicaciones auxiliares.
/// Se determina estrictamente a partir del identificador (`CuePhraseSource`), nunca del texto mostrado.
public enum CueVisualRole: Equatable, Sendable {
    case structural
    case auxiliary

    /// Raíces de identificadores universales considerados estructurales (más sus variantes `-2`, `-3`, `-4` y legado `-1`).
    public static let structuralBaseIDs: Set<String> = [
        "intro",
        "verso",
        "precoro",
        "coro",
        "puente",
        "instrumental",
        "solo",
        "interludio",
        "final"
    ]

    private static let allowedStructuralVariants: Set<String> = ["1", "2", "3", "4"]

    /// Clasifica una `CuePhraseSource` por su identificador. Las frases propias y «Solo conteo» son siempre auxiliares.
    public static func classify(phrase: CuePhraseSource) -> CueVisualRole {
        switch phrase {
        case .universal(let rawID):
            return classify(universalID: rawID)
        case .custom, .countOnly:
            return .auxiliary
        }
    }

    /// Clasifica un identificador universal (`"coro"`, `"verso-2"`, `"solo-voces"`, etc.).
    public static func classify(universalID rawID: String) -> CueVisualRole {
        let normalized = rawID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if structuralBaseIDs.contains(normalized) {
            return .structural
        }
        let parts = normalized.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 2,
           structuralBaseIDs.contains(String(parts[0])),
           allowedStructuralVariants.contains(String(parts[1])) {
            return .structural
        }
        return .auxiliary
    }
}

// MARK: - Estado temporal de indicaciones (actual, próxima y anteriores)

/// Instantánea liviana de qué indicación es actual, cuál es próxima y cuáles ya pasaron.
/// Cambia únicamente al cruzar una indicación (no en los sondeos intermedios de 50 ms),
/// permitiendo que la franja de indicaciones y las líneas verticales omitan recomputar el acomodo.
public struct CuePlaybackHighlight: Equatable, Sendable {
    public let currentCueID: UUID?
    public let nextCueID: UUID?
    public let pastCueIDs: Set<UUID>

    public init(
        currentCueID: UUID?,
        nextCueID: UUID?,
        pastCueIDs: Set<UUID>
    ) {
        self.currentCueID = currentCueID
        self.nextCueID = nextCueID
        self.pastCueIDs = pastCueIDs
    }

    public static let empty = CuePlaybackHighlight(
        currentCueID: nil,
        nextCueID: nil,
        pastCueIDs: []
    )

    /// Calcula qué indicación es actual, cuál es próxima y cuáles quedaron atrás usando la misma
    /// tolerancia de 20 ms que `MusicalStatusCalculator` y `AppSessionStore.liveCueDisplayState(at:)`.
    public static func compute(
        cues: [CueEvent],
        currentFrame: Int64,
        sampleRate: Double
    ) -> CuePlaybackHighlight {
        guard !cues.isEmpty, sampleRate.isFinite, sampleRate > 0 else {
            return .empty
        }

        let isAlreadySorted: Bool = {
            guard cues.count > 1 else { return true }
            for i in 1..<cues.count {
                let prev = cues[i - 1]
                let curr = cues[i]
                if prev.targetFrame > curr.targetFrame {
                    return false
                }
                if prev.targetFrame == curr.targetFrame && prev.id.uuidString > curr.id.uuidString {
                    return false
                }
            }
            return true
        }()

        let sorted: [CueEvent] = isAlreadySorted ? cues : cues.sorted { lhs, rhs in
            if lhs.targetFrame != rhs.targetFrame { return lhs.targetFrame < rhs.targetFrame }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        let tolerance = Int64(MusicalStatusCalculator.transitionToleranceSeconds * sampleRate)
        let threshold = currentFrame &+ tolerance

        let currentIndex = sorted.lastIndex(where: { $0.targetFrame <= threshold })
        let nextIndex = sorted.firstIndex(where: { $0.targetFrame > threshold })

        let currentID = currentIndex.map { sorted[$0].id }
        let nextID = nextIndex.map { sorted[$0].id }

        var pastIDs = Set<UUID>()
        if let currentIndex, currentIndex > 0 {
            pastIDs.reserveCapacity(currentIndex)
            for idx in 0..<currentIndex {
                pastIDs.insert(sorted[idx].id)
            }
        }

        return CuePlaybackHighlight(
            currentCueID: currentID,
            nextCueID: nextID,
            pastCueIDs: pastIDs
        )
    }
}

// MARK: - Geometría exacta al sub-pixel del cabezal y la máscara verde reproducida

/// Geometría compartida por la máscara de la onda verde reproducida (`IsolatedPlayedWaveformMask`)
/// y el cabezal blanco (`IsolatedPlayheadOverlay`), garantizando coincidencia exacta al sub-pixel
/// con zoom, recorte inicial, salto y arrastre.
public struct WaveformPlayheadGeometry: Equatable, Sendable {
    /// Frame efectivo del cabezal (considerando arrastre acotado al recorte o posición real del motor).
    public let playheadFrame: Int64
    /// Coordenada X exacta (sin redondear) del cabezal dentro del ancho visible.
    public let rawPlayheadX: CGFloat
    /// Coordenada X del cabezal acotada a `[0, width]` cuando está visible.
    public let playheadX: CGFloat
    /// `true` si el cabezal cae dentro del rango visible `[viewport.visibleStartFrame, viewport.visibleEndFrame]`.
    public let isPlayheadVisible: Bool
    /// Borde izquierdo en puntos de la máscara de onda reproducida (respeta `trimStartFrame` y zoom).
    public let playedLeft: CGFloat
    /// Borde derecho en puntos de la máscara de onda reproducida (coincide al sub-pixel con `playheadX` cuando es visible).
    public let playedRight: CGFloat
    /// Ancho en puntos de la máscara de onda reproducida (`max(0, playedRight - playedLeft)`).
    public var playedWidth: CGFloat {
        max(0, playedRight - playedLeft)
    }

    public static let empty = WaveformPlayheadGeometry(
        playheadFrame: 0,
        rawPlayheadX: 0,
        playheadX: 0,
        isPlayheadVisible: false,
        playedLeft: 0,
        playedRight: 0
    )

    public static func compute(
        durationFrames: Int64,
        trimStartFrame: Int64,
        trimEndFrame: Int64,
        viewport: WaveformViewport,
        width: CGFloat,
        currentFrame: Int64,
        dragNormalizedPosition: Double?
    ) -> WaveformPlayheadGeometry {
        guard durationFrames > 0,
              viewport.durationFrames > 0,
              viewport.visibleFrameCount > 0,
              width.isFinite,
              width > 0 else {
            return .empty
        }

        let safeTrimStart = max(Int64(0), min(durationFrames, trimStartFrame))
        let safeTrimEnd = max(safeTrimStart, min(durationFrames, trimEndFrame))

        let effectiveFrame: Int64
        if let dragNorm = dragNormalizedPosition {
            let clampedNorm = max(0.0, min(1.0, dragNorm.isFinite ? dragNorm : 0.0))
            let raw = Int64((clampedNorm * Double(durationFrames)).rounded())
            effectiveFrame = max(safeTrimStart, min(safeTrimEnd, raw))
        } else {
            effectiveFrame = max(Int64(0), min(durationFrames, currentFrame))
        }

        let rawStartX = viewport.x(forFrame: safeTrimStart, width: width)
        let rawEndX = viewport.x(forFrame: safeTrimEnd, width: width)
        let rawHeadX = viewport.x(forFrame: effectiveFrame, width: width)

        let playedLeft = max(0, min(width, rawStartX))
        let maxTrimRight = max(playedLeft, min(width, rawEndX))
        let clampedHeadX = max(0, min(width, rawHeadX))
        let playedRight = max(playedLeft, min(maxTrimRight, clampedHeadX))
        let isVisible = viewport.contains(frame: effectiveFrame)

        return WaveformPlayheadGeometry(
            playheadFrame: effectiveFrame,
            rawPlayheadX: rawHeadX,
            playheadX: clampedHeadX,
            isPlayheadVisible: isVisible,
            playedLeft: playedLeft,
            playedRight: playedRight
        )
    }
}

// MARK: - Modelos de compatibilidad (usados por pruebas previas de CueMarkerLayout.compute)

public struct CueMarkerLayoutInput: Equatable, Sendable {
    public let id: UUID
    public let x: CGFloat
    public let label: String

    public init(id: UUID, x: CGFloat, label: String) {
        self.id = id
        self.x = x
        self.label = label
    }
}

public struct CueMarkerLayoutItem: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let anchorX: CGFloat
    public let fullLabel: String
    public let lane: Int
    public let pillRect: CGRect

    public var pillCenterX: CGFloat { pillRect.midX }
    public var pillCenterY: CGFloat { pillRect.midY }
    public var pillWidth: CGFloat { pillRect.width }
    public var pillHeight: CGFloat { pillRect.height }
}

// MARK: - Modelos de la franja dedicada de indicaciones (hasta 2 filas + abreviación + grupos «+N»)

public struct CueStripLayoutInput: Equatable, Sendable {
    public let id: UUID
    public let anchorX: CGFloat
    public let fullLabel: String
    public let role: CueVisualRole
    public let isCurrent: Bool
    public let isNext: Bool
    public let isPast: Bool
    public let isSelected: Bool
    public let hasWarning: Bool
    public let isMissingRecording: Bool
    /// `true` cuando la indicación se está arrastrando manualmente para evitar que entre a un grupo.
    public let isPinned: Bool

    public init(
        id: UUID,
        anchorX: CGFloat,
        fullLabel: String,
        role: CueVisualRole = .structural,
        isCurrent: Bool = false,
        isNext: Bool = false,
        isPast: Bool = false,
        isSelected: Bool = false,
        hasWarning: Bool = false,
        isMissingRecording: Bool = false,
        isPinned: Bool = false
    ) {
        self.id = id
        self.anchorX = anchorX
        self.fullLabel = fullLabel
        self.role = role
        self.isCurrent = isCurrent
        self.isNext = isNext
        self.isPast = isPast
        self.isSelected = isSelected
        self.hasWarning = hasWarning
        self.isMissingRecording = isMissingRecording
        self.isPinned = isPinned
    }

    public var isPriority: Bool {
        isCurrent || isNext || isPinned
    }
}

public struct CueStripPill: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let anchorX: CGFloat
    public let fullLabel: String
    public let displayLabel: String
    public let isAbbreviated: Bool
    public let role: CueVisualRole
    public let isCurrent: Bool
    public let isNext: Bool
    public let isPast: Bool
    public let isSelected: Bool
    public let hasWarning: Bool
    public let isMissingRecording: Bool
    public let row: Int
    public let rect: CGRect

    public var centerX: CGFloat { rect.midX }
    public var centerY: CGFloat { rect.midY }
}

public struct CueStripGroup: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let anchorX: CGFloat
    public let members: [CueStripLayoutInput]
    public let row: Int
    public let rect: CGRect

    public var count: Int { members.count }
    public var badgeLabel: String { "+\(members.count)" }
    public var hasWarning: Bool { members.contains(where: \.hasWarning) }
    public var hasMissingRecording: Bool { members.contains(where: \.isMissingRecording) }
    public var hasSelectedMember: Bool { members.contains(where: \.isSelected) }
    public var centerX: CGFloat { rect.midX }
    public var centerY: CGFloat { rect.midY }
}

public struct CueStripLayoutResult: Equatable, Sendable {
    public let pills: [CueStripPill]
    public let groups: [CueStripGroup]
    public let rowCount: Int
    public let stripHeight: CGFloat

    public static let empty = CueStripLayoutResult(
        pills: [],
        groups: [],
        rowCount: 0,
        stripHeight: 0
    )

    /// Todos los rectángulos visibles en la franja (etiquetas individuales + botones `+N`).
    public var allRects: [CGRect] {
        pills.map(\.rect) + groups.map(\.rect)
    }

    /// Conjunto de todos los identificadores de indicaciones representados como etiqueta o dentro de un grupo.
    public var allRepresentedCueIDs: Set<UUID> {
        var result = Set<UUID>()
        result.reserveCapacity(pills.count + groups.reduce(0) { $0 + $1.count })
        for pill in pills {
            result.insert(pill.id)
        }
        for group in groups {
            for member in group.members {
                result.insert(member.id)
            }
        }
        return result
    }

    /// Número total de indicaciones representadas contando etiquetas individuales y miembros de grupos.
    public var totalRepresentedCount: Int {
        pills.count + groups.reduce(0) { $0 + $1.count }
    }
}

// MARK: - Motor puro de acomodo de indicaciones

public enum CueMarkerLayout {
    // Constantes heredadas (conservadas para compatibilidad con `compute(inputs:containerWidth:containerHeight:)`)
    public static let maxPillWidth: CGFloat = 108
    public static let minPillWidth: CGFloat = 32
    public static let horizontalGap: CGFloat = 4
    public static let edgePadding: CGFloat = 2

    // Constantes de la franja dedicada de indicaciones (hasta 2 filas de altura uniforme)
    public static let maxStripRows: Int = 2
    public static let stripRowHeight: CGFloat = 20
    public static let stripAuxiliaryPillHeight: CGFloat = 18
    public static let stripRowSpacing: CGFloat = 3
    public static let stripVerticalPadding: CGFloat = 3
    public static let stripMaxPillWidth: CGFloat = 124
    public static let stripMinPillWidth: CGFloat = 34
    public static let stripMaxAbbreviatedWidth: CGFloat = 68
    public static let stripMinGroupWidth: CGFloat = 30
    public static let stripSingleRowMaxShift: CGFloat = 28
    public static let stripTwoRowMaxShift: CGFloat = 28
    public static let stripGroupMaxShift: CGFloat = 48
    public static let stripClusterRadius: CGFloat = 42

    public static var singleRowStripHeight: CGFloat {
        stripVerticalPadding * 2 + stripRowHeight
    }

    public static var doubleRowStripHeight: CGFloat {
        stripVerticalPadding * 2 + stripRowHeight * 2 + stripRowSpacing
    }

    public static func stripHeight(forRowCount rowCount: Int) -> CGFloat {
        switch rowCount {
        case ...0:
            return 0
        case 1:
            return singleRowStripHeight
        default:
            return doubleRowStripHeight
        }
    }

    // MARK: - Abreviación legible en español (conservando siempre el nombre completo para `.help`)

    private static let knownAbbreviations: [String: String] = [
        "precoro": "Pre.",
        "puente": "Pte.",
        "instrumental": "Inst.",
        "interludio": "Inter.",
        "segundo verso": "2º V",
        "tercer verso": "3º V",
        "cuarto verso": "4º V",
        "segundo coro": "2º C",
        "tercer coro": "3º C",
        "cuarto coro": "4º C",
        "segundo puente": "2º Pte",
        "tercer puente": "3º Pte",
        "entra batería": "Ent. Bat.",
        "entra bateria": "Ent. Bat.",
        "sale batería": "Sal. Bat.",
        "sale bateria": "Sal. Bat.",
        "entra banda": "Ent. Bda.",
        "solo voces": "S. Voc.",
        "última vez": "Últ. vez",
        "ultima vez": "Últ. vez",
        "acapella": "Acap.",
        "repetir": "Rep.",
        "otra vez": "Otra",
        "conteo (1 compás)": "Cont. 1",
        "conteo (2 compases)": "Cont. 2",
        "conteo": "Cont."
    ]

    /// Genera una versión corta legible de `fullLabel` para cuando el espacio horizontal no alcanza.
    public static func abbreviateLabel(_ fullLabel: String) -> String {
        let trimmed = fullLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fullLabel }

        let lowered = trimmed.lowercased()
        if let mapped = knownAbbreviations[lowered] {
            return mapped
        }

        if trimmed.count <= 5 {
            return trimmed
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if words.count >= 2 {
            let first = String(words[0])
            let second = String(words[1])
            let fPart = first.count > 3 ? "\(first.prefix(3))." : first
            let sPart = second.count > 3 ? "\(second.prefix(3))." : second
            let combined = "\(fPart) \(sPart)"
            if combined.count < trimmed.count {
                return combined
            }
        }

        return "\(trimmed.prefix(4))."
    }

    // MARK: - Altura requerida invariante al cabezal

    /// Determina si el conjunto visible cabe en 1 fila o necesita 2 filas, independientemente de cuál
    /// indicación sea la actual o la próxima, para que el alto de la franja nunca salte durante la reproducción.
    public static func requiredStripHeight(
        inputs: [CueStripLayoutInput],
        containerWidth: CGFloat
    ) -> CGFloat {
        guard !inputs.isEmpty, containerWidth.isFinite, containerWidth > 20 else {
            return 0
        }
        let sorted = sortInputs(inputs)
        let metrics = measureInputs(sorted, containerWidth: containerWidth)
        if trySingleRowFull(metrics: metrics, containerWidth: containerWidth) != nil {
            return singleRowStripHeight
        }
        return doubleRowStripHeight
    }

    // MARK: - Cálculo principal de la franja dedicada (1 fila -> 2 filas -> abreviar -> agrupar en «+N»)

    /// Acomoda indicaciones en una franja dedicada de hasta 2 filas de altura uniforme:
    /// 1. Si todas caben en 1 fila con nombre completo -> 1 fila.
    /// 2. Si no caben -> 2 filas con nombre completo.
    /// 3. Si no caben -> 2 filas abreviando (conservando `fullLabel` para tooltip).
    /// 4. Si aún no caben -> agrupa excedentes en «+N» sin agrupar jamás la actual ni la próxima
    ///    ni perder ninguna indicación ni alterar su `anchorX`.
    public static func computeStrip(
        inputs: [CueStripLayoutInput],
        containerWidth: CGFloat
    ) -> CueStripLayoutResult {
        guard !inputs.isEmpty, containerWidth.isFinite, containerWidth > 20 else {
            return .empty
        }

        let sorted = sortInputs(inputs)
        let metrics = measureInputs(sorted, containerWidth: containerWidth)

        // Etapa 1: 1 fila, nombres completos
        if let singleRow = trySingleRowFull(metrics: metrics, containerWidth: containerWidth) {
            return singleRow
        }

        // Etapa 2: 2 filas, nombres completos
        if let twoRowsFull = tryTwoRowsFull(metrics: metrics, containerWidth: containerWidth) {
            return twoRowsFull
        }

        // Etapa 3: 2 filas, abreviando (con expansión posterior donde sobre espacio)
        if let twoRowsAbbrev = tryTwoRowsAbbreviated(metrics: metrics, containerWidth: containerWidth) {
            return twoRowsAbbrev
        }

        // Etapa 4: 2 filas, prioridad absoluta a actual/próxima/arrastrada + etiquetas + grupos «+N»
        return layoutWithGrouping(metrics: metrics, containerWidth: containerWidth)
    }

    // MARK: - Estructuras internas de medición y ocupación de filas

    private struct MeasuredCue {
        let input: CueStripLayoutInput
        let clampedAnchorX: CGFloat
        let abbrevLabel: String
        let fullWidth: CGFloat
        let abbrevWidth: CGFloat
    }

    private struct RowInterval {
        let id: UUID
        let minX: CGFloat
        let maxX: CGFloat
    }

    private struct RowOccupancy {
        let edgePadding: CGFloat
        let maxRight: CGFloat
        let horizontalGap: CGFloat
        var rows: [[RowInterval]]

        init(rowCount: Int, containerWidth: CGFloat, edgePadding: CGFloat, horizontalGap: CGFloat) {
            self.edgePadding = edgePadding
            self.maxRight = max(edgePadding, containerWidth - edgePadding)
            self.horizontalGap = horizontalGap
            self.rows = Array(repeating: [], count: max(1, rowCount))
        }

        func isFree(left: CGFloat, width: CGFloat, inRow row: Int) -> Bool {
            guard row >= 0, row < rows.count, width > 0 else { return false }
            let right = left + width
            guard left >= edgePadding, right <= maxRight else { return false }
            for interval in rows[row] {
                if !(right + horizontalGap <= interval.minX || left >= interval.maxX + horizontalGap) {
                    return false
                }
            }
            return true
        }

        func findBestLeft(idealLeft: CGFloat, width: CGFloat, maxShift: CGFloat, inRow row: Int) -> CGFloat? {
            guard row >= 0, row < rows.count, width > 0, width <= maxRight - edgePadding else {
                return nil
            }
            let clampedIdeal = max(edgePadding, min(maxRight - width, idealLeft))
            if isFree(left: clampedIdeal, width: width, inRow: row) {
                return clampedIdeal
            }

            let intervals = rows[row]
            var bestLeft: CGFloat?
            var bestDistance = CGFloat.greatestFiniteMagnitude

            func considerGap(start: CGFloat, end: CGFloat) {
                guard end - start >= width else { return }
                let usableEnd = max(start, end - width)
                let candidate = max(start, min(usableEnd, clampedIdeal))
                guard candidate >= edgePadding, candidate + width <= maxRight else { return }
                let distance = abs(candidate - clampedIdeal)
                if distance <= maxShift + 1e-4 && distance < bestDistance {
                    bestDistance = distance
                    bestLeft = candidate
                }
            }

            if intervals.isEmpty {
                considerGap(start: edgePadding, end: maxRight)
            } else {
                considerGap(start: edgePadding, end: intervals[0].minX - horizontalGap)
                if intervals.count > 1 {
                    for i in 0..<(intervals.count - 1) {
                        considerGap(
                            start: intervals[i].maxX + horizontalGap,
                            end: intervals[i + 1].minX - horizontalGap
                        )
                    }
                }
                considerGap(start: intervals[intervals.count - 1].maxX + horizontalGap, end: maxRight)
            }

            return bestLeft
        }

        mutating func insert(id: UUID, left: CGFloat, width: CGFloat, inRow row: Int) {
            let clampedLeft = max(edgePadding, min(maxRight - width, left))
            let interval = RowInterval(id: id, minX: clampedLeft, maxX: clampedLeft + width)
            rows[row].append(interval)
            rows[row].sort { $0.minX < $1.minX }
        }

        mutating func remove(id: UUID, inRow row: Int) {
            guard row >= 0, row < rows.count else { return }
            rows[row].removeAll { $0.id == id }
        }

        func availableBounds(aroundID id: UUID, inRow row: Int) -> (minX: CGFloat, maxX: CGFloat)? {
            guard row >= 0, row < rows.count,
                  let idx = rows[row].firstIndex(where: { $0.id == id }) else {
                return nil
            }
            let minX = idx > 0 ? (rows[row][idx - 1].maxX + horizontalGap) : edgePadding
            let maxX = idx + 1 < rows[row].count ? (rows[row][idx + 1].minX - horizontalGap) : maxRight
            return (minX, maxX)
        }
    }

    private struct PlacedPillDraft {
        let measured: MeasuredCue
        var displayLabel: String
        var isAbbreviated: Bool
        var row: Int
        var left: CGFloat
        var width: CGFloat
    }

    private struct PlacedGroupDraft {
        let id: UUID
        var members: [MeasuredCue]
        var row: Int
        var left: CGFloat
        var width: CGFloat

        var centerX: CGFloat {
            guard !members.isEmpty else { return 0 }
            let sum = members.reduce(CGFloat(0)) { $0 + $1.clampedAnchorX }
            return sum / CGFloat(members.count)
        }

        var hasWarning: Bool {
            members.contains(where: \.input.hasWarning)
        }

        var hasMissingRecording: Bool {
            members.contains(where: \.input.isMissingRecording)
        }
    }

    // MARK: - Helpers de medición y geometría

    private static func sortInputs(_ inputs: [CueStripLayoutInput]) -> [CueStripLayoutInput] {
        inputs.sorted { lhs, rhs in
            if lhs.anchorX != rhs.anchorX { return lhs.anchorX < rhs.anchorX }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func measureTextWidth(_ text: String, weight: NSFont.Weight = .semibold) -> CGFloat {
        let font = NSFont.systemFont(ofSize: LiveTypography.Sizes.caption, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        return ceil((text as NSString).size(withAttributes: attrs).width)
    }

    private static func badgeIconAllowance(hasWarning: Bool, isMissingRecording: Bool) -> CGFloat {
        (hasWarning ? 13 : 0) + (isMissingRecording ? 13 : 0)
    }

    private static func measureInputs(
        _ sorted: [CueStripLayoutInput],
        containerWidth: CGFloat
    ) -> [MeasuredCue] {
        let usableWidth = max(stripMinPillWidth, containerWidth - edgePadding * 2)
        // Si la ventana es extremadamente estrecha, reservar espacio para que quepa un badge «+N» junto a actual/próxima.
        let safeMaxPill: CGFloat = usableWidth < 200
            ? max(stripMinPillWidth, min(stripMaxPillWidth, floor(usableWidth - 48 - horizontalGap)))
            : min(stripMaxPillWidth, usableWidth)

        return sorted.map { input in
            let clampedX = max(edgePadding, min(containerWidth - edgePadding, input.anchorX))
            let iconExtra = badgeIconAllowance(
                hasWarning: input.hasWarning,
                isMissingRecording: input.isMissingRecording
            )
            let fullTextW = measureTextWidth(input.fullLabel, weight: .semibold)
            let fullWidth = max(stripMinPillWidth, min(safeMaxPill, fullTextW + iconExtra + 14))

            let abbrev = abbreviateLabel(input.fullLabel)
            let abbrevTextW = measureTextWidth(abbrev, weight: .semibold)
            let maxAbbrev = min(fullWidth, min(safeMaxPill, stripMaxAbbreviatedWidth + iconExtra))
            let abbrevWidth = max(stripMinPillWidth, min(maxAbbrev, abbrevTextW + iconExtra + 12))

            return MeasuredCue(
                input: input,
                clampedAnchorX: clampedX,
                abbrevLabel: abbrev,
                fullWidth: fullWidth,
                abbrevWidth: abbrevWidth
            )
        }
    }

    private static func measureGroupWidth(
        count: Int,
        hasWarning: Bool,
        hasMissingRecording: Bool,
        containerWidth: CGFloat
    ) -> CGFloat {
        let label = "+\(max(1, count))"
        let textW = measureTextWidth(label, weight: .semibold)
        let iconExtra: CGFloat = (hasWarning || hasMissingRecording) ? 12 : 0
        let raw = max(stripMinGroupWidth, textW + iconExtra + 12)
        return min(raw, max(stripMinGroupWidth, containerWidth - edgePadding * 2))
    }

    private static func rowYOrigin(forRow row: Int) -> CGFloat {
        stripVerticalPadding + CGFloat(row) * (stripRowHeight + stripRowSpacing)
    }

    private static func idealLeft(for anchorX: CGFloat, width: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let maxLeft = max(edgePadding, containerWidth - edgePadding - width)
        return max(edgePadding, min(maxLeft, anchorX - width * 0.5))
    }

    private static func makePill(from draft: PlacedPillDraft) -> CueStripPill {
        let y = rowYOrigin(forRow: draft.row)
        let rect = CGRect(x: draft.left, y: y, width: draft.width, height: stripRowHeight)
        return CueStripPill(
            id: draft.measured.input.id,
            anchorX: draft.measured.input.anchorX,
            fullLabel: draft.measured.input.fullLabel,
            displayLabel: draft.displayLabel,
            isAbbreviated: draft.isAbbreviated,
            role: draft.measured.input.role,
            isCurrent: draft.measured.input.isCurrent,
            isNext: draft.measured.input.isNext,
            isPast: draft.measured.input.isPast,
            isSelected: draft.measured.input.isSelected,
            hasWarning: draft.measured.input.hasWarning,
            isMissingRecording: draft.measured.input.isMissingRecording,
            row: draft.row,
            rect: rect
        )
    }

    private static func makeGroup(from draft: PlacedGroupDraft) -> CueStripGroup {
        let sortedMembers = draft.members.map(\.input).sorted { lhs, rhs in
            if lhs.anchorX != rhs.anchorX { return lhs.anchorX < rhs.anchorX }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let y = rowYOrigin(forRow: draft.row)
        let rect = CGRect(x: draft.left, y: y, width: draft.width, height: stripRowHeight)
        let repAnchor = sortedMembers.isEmpty
            ? 0
            : sortedMembers.reduce(CGFloat(0)) { $0 + $1.anchorX } / CGFloat(sortedMembers.count)
        return CueStripGroup(
            id: sortedMembers.first?.id ?? draft.id,
            anchorX: repAnchor,
            members: sortedMembers,
            row: draft.row,
            rect: rect
        )
    }

    // MARK: - Etapas 1, 2, 3 y 4

    private static func trySingleRowFull(
        metrics: [MeasuredCue],
        containerWidth: CGFloat
    ) -> CueStripLayoutResult? {
        var occupancy = RowOccupancy(
            rowCount: 1,
            containerWidth: containerWidth,
            edgePadding: edgePadding,
            horizontalGap: horizontalGap
        )
        var drafts: [PlacedPillDraft] = []
        drafts.reserveCapacity(metrics.count)

        for item in metrics {
            let ideal = idealLeft(for: item.clampedAnchorX, width: item.fullWidth, containerWidth: containerWidth)
            guard let left = occupancy.findBestLeft(
                idealLeft: ideal,
                width: item.fullWidth,
                maxShift: stripSingleRowMaxShift,
                inRow: 0
            ) else {
                return nil
            }
            occupancy.insert(id: item.input.id, left: left, width: item.fullWidth, inRow: 0)
            drafts.append(
                PlacedPillDraft(
                    measured: item,
                    displayLabel: item.input.fullLabel,
                    isAbbreviated: false,
                    row: 0,
                    left: left,
                    width: item.fullWidth
                )
            )
        }

        let pills = drafts.map(makePill(from:))
        return CueStripLayoutResult(
            pills: pills,
            groups: [],
            rowCount: 1,
            stripHeight: singleRowStripHeight
        )
    }

    private static func bestRowPlacement(
        idealLeft: CGFloat,
        width: CGFloat,
        maxShift: CGFloat,
        preferRow: Int,
        occupancy: RowOccupancy
    ) -> (row: Int, left: CGFloat)? {
        let primaryRow = preferRow == 0 ? 0 : 1
        let secondaryRow = primaryRow == 0 ? 1 : 0

        let primaryLeft = occupancy.findBestLeft(
            idealLeft: idealLeft,
            width: width,
            maxShift: maxShift,
            inRow: primaryRow
        )
        let secondaryLeft = occupancy.findBestLeft(
            idealLeft: idealLeft,
            width: width,
            maxShift: maxShift,
            inRow: secondaryRow
        )

        switch (primaryLeft, secondaryLeft) {
        case let (p?, s?):
            let pDist = abs(p - idealLeft)
            let sDist = abs(s - idealLeft)
            if pDist <= sDist + 4 {
                return (primaryRow, p)
            }
            return (secondaryRow, s)
        case let (p?, nil):
            return (primaryRow, p)
        case let (nil, s?):
            return (secondaryRow, s)
        case (nil, nil):
            return nil
        }
    }

    private static func orderedPriorityFirst(_ metrics: [MeasuredCue]) -> [MeasuredCue] {
        let current = metrics.filter(\.input.isCurrent)
        let next = metrics.filter { !$0.input.isCurrent && $0.input.isNext }
        let pinned = metrics.filter { !$0.input.isCurrent && !$0.input.isNext && $0.input.isPinned }
        let rest = metrics.filter { !$0.input.isPriority }
        return current + next + pinned + rest
    }

    private static func tryTwoRowsFull(
        metrics: [MeasuredCue],
        containerWidth: CGFloat
    ) -> CueStripLayoutResult? {
        var occupancy = RowOccupancy(
            rowCount: maxStripRows,
            containerWidth: containerWidth,
            edgePadding: edgePadding,
            horizontalGap: horizontalGap
        )
        var drafts: [PlacedPillDraft] = []
        drafts.reserveCapacity(metrics.count)

        for item in orderedPriorityFirst(metrics) {
            let ideal = idealLeft(for: item.clampedAnchorX, width: item.fullWidth, containerWidth: containerWidth)
            guard let placed = bestRowPlacement(
                idealLeft: ideal,
                width: item.fullWidth,
                maxShift: stripTwoRowMaxShift,
                preferRow: 0,
                occupancy: occupancy
            ) else {
                return nil
            }
            occupancy.insert(id: item.input.id, left: placed.left, width: item.fullWidth, inRow: placed.row)
            drafts.append(
                PlacedPillDraft(
                    measured: item,
                    displayLabel: item.input.fullLabel,
                    isAbbreviated: false,
                    row: placed.row,
                    left: placed.left,
                    width: item.fullWidth
                )
            )
        }

        let pills = drafts
            .sorted { ($0.measured.input.anchorX, $0.measured.input.id.uuidString) < ($1.measured.input.anchorX, $1.measured.input.id.uuidString) }
            .map(makePill(from:))
        let usedRows = pills.contains(where: { $0.row == 1 }) ? 2 : 1
        return CueStripLayoutResult(
            pills: pills,
            groups: [],
            rowCount: usedRows,
            stripHeight: stripHeight(forRowCount: usedRows)
        )
    }

    private static func tryTwoRowsAbbreviated(
        metrics: [MeasuredCue],
        containerWidth: CGFloat
    ) -> CueStripLayoutResult? {
        var occupancy = RowOccupancy(
            rowCount: maxStripRows,
            containerWidth: containerWidth,
            edgePadding: edgePadding,
            horizontalGap: horizontalGap
        )
        var drafts: [PlacedPillDraft] = []
        drafts.reserveCapacity(metrics.count)

        for item in orderedPriorityFirst(metrics) {
            let useFullFirst = item.input.isPriority
            let primaryW = useFullFirst ? item.fullWidth : item.abbrevWidth
            let primaryIdeal = idealLeft(for: item.clampedAnchorX, width: primaryW, containerWidth: containerWidth)

            if let placed = bestRowPlacement(
                idealLeft: primaryIdeal,
                width: primaryW,
                maxShift: stripTwoRowMaxShift,
                preferRow: 0,
                occupancy: occupancy
            ) {
                occupancy.insert(id: item.input.id, left: placed.left, width: primaryW, inRow: placed.row)
                let label = useFullFirst ? item.input.fullLabel : item.abbrevLabel
                let isAbbrev = !useFullFirst && (item.abbrevLabel != item.input.fullLabel)
                drafts.append(
                    PlacedPillDraft(
                        measured: item,
                        displayLabel: label,
                        isAbbreviated: isAbbrev,
                        row: placed.row,
                        left: placed.left,
                        width: primaryW
                    )
                )
            } else if useFullFirst {
                let fallbackIdeal = idealLeft(for: item.clampedAnchorX, width: item.abbrevWidth, containerWidth: containerWidth)
                guard let placed = bestRowPlacement(
                    idealLeft: fallbackIdeal,
                    width: item.abbrevWidth,
                    maxShift: stripTwoRowMaxShift,
                    preferRow: 0,
                    occupancy: occupancy
                ) else {
                    return nil
                }
                occupancy.insert(id: item.input.id, left: placed.left, width: item.abbrevWidth, inRow: placed.row)
                drafts.append(
                    PlacedPillDraft(
                        measured: item,
                        displayLabel: item.abbrevLabel,
                        isAbbreviated: item.abbrevLabel != item.input.fullLabel,
                        row: placed.row,
                        left: placed.left,
                        width: item.abbrevWidth
                    )
                )
            } else {
                return nil
            }
        }

        expandAbbreviatedPillsIfRoomAllows(drafts: &drafts, occupancy: &occupancy)

        let pills = drafts
            .sorted { ($0.measured.input.anchorX, $0.measured.input.id.uuidString) < ($1.measured.input.anchorX, $1.measured.input.id.uuidString) }
            .map(makePill(from:))
        let usedRows = pills.contains(where: { $0.row == 1 }) ? 2 : 1
        return CueStripLayoutResult(
            pills: pills,
            groups: [],
            rowCount: usedRows,
            stripHeight: stripHeight(forRowCount: usedRows)
        )
    }

    private static func layoutWithGrouping(
        metrics: [MeasuredCue],
        containerWidth: CGFloat
    ) -> CueStripLayoutResult {
        var occupancy = RowOccupancy(
            rowCount: maxStripRows,
            containerWidth: containerWidth,
            edgePadding: edgePadding,
            horizontalGap: horizontalGap
        )
        var drafts: [PlacedPillDraft] = []
        drafts.reserveCapacity(metrics.count)

        let priorityItems = metrics.filter(\.input.isPriority).sorted { lhs, rhs in
            // Orden de reserva: actual -> próxima -> arrastrada
            func rank(_ m: MeasuredCue) -> Int {
                if m.input.isCurrent { return 0 }
                if m.input.isNext { return 1 }
                return 2
            }
            let rL = rank(lhs)
            let rR = rank(rhs)
            if rL != rR { return rL < rR }
            if lhs.input.anchorX != rhs.input.anchorX { return lhs.input.anchorX < rhs.input.anchorX }
            return lhs.input.id.uuidString < rhs.input.id.uuidString
        }

        // 4a) Reservar primero actual, próxima y arrastrada: JAMÁS se agrupan.
        for item in priorityItems {
            let fullIdeal = idealLeft(for: item.clampedAnchorX, width: item.fullWidth, containerWidth: containerWidth)
            let abbrevIdeal = idealLeft(for: item.clampedAnchorX, width: item.abbrevWidth, containerWidth: containerWidth)

            if let placed = bestRowPlacement(
                idealLeft: fullIdeal,
                width: item.fullWidth,
                maxShift: stripTwoRowMaxShift,
                preferRow: 0,
                occupancy: occupancy
            ) {
                occupancy.insert(id: item.input.id, left: placed.left, width: item.fullWidth, inRow: placed.row)
                drafts.append(
                    PlacedPillDraft(
                        measured: item,
                        displayLabel: item.input.fullLabel,
                        isAbbreviated: false,
                        row: placed.row,
                        left: placed.left,
                        width: item.fullWidth
                    )
                )
            } else if let placed = bestRowPlacement(
                idealLeft: abbrevIdeal,
                width: item.abbrevWidth,
                maxShift: containerWidth,
                preferRow: 0,
                occupancy: occupancy
            ) {
                occupancy.insert(id: item.input.id, left: placed.left, width: item.abbrevWidth, inRow: placed.row)
                drafts.append(
                    PlacedPillDraft(
                        measured: item,
                        displayLabel: item.abbrevLabel,
                        isAbbreviated: item.abbrevLabel != item.input.fullLabel,
                        row: placed.row,
                        left: placed.left,
                        width: item.abbrevWidth
                    )
                )
            } else {
                // Caso extremo de contenedor diminuto: reducir ancho de prioridad lo mínimo necesario para caber sin solapar.
                let minW = max(20, min(item.abbrevWidth, (containerWidth - edgePadding * 2) * 0.45))
                let fallbackIdeal = idealLeft(for: item.clampedAnchorX, width: minW, containerWidth: containerWidth)
                if let placed = bestRowPlacement(
                    idealLeft: fallbackIdeal,
                    width: minW,
                    maxShift: containerWidth,
                    preferRow: 0,
                    occupancy: occupancy
                ) {
                    occupancy.insert(id: item.input.id, left: placed.left, width: minW, inRow: placed.row)
                    drafts.append(
                        PlacedPillDraft(
                            measured: item,
                            displayLabel: item.abbrevLabel,
                            isAbbreviated: item.abbrevLabel != item.input.fullLabel,
                            row: placed.row,
                            left: placed.left,
                            width: minW
                        )
                    )
                }
            }
        }

        // 4b) Colocar indicaciones regulares (seleccionada -> estructurales -> auxiliares, en orden temporal).
        let regularItems = metrics.filter { !$0.input.isPriority }
        let orderedRegular = regularItems.sorted { lhs, rhs in
            func tier(_ m: MeasuredCue) -> Int {
                if m.input.isSelected { return 0 }
                if m.input.role == .structural { return 1 }
                return 2
            }
            let tL = tier(lhs)
            let tR = tier(rhs)
            if tL != tR { return tL < tR }
            if lhs.input.anchorX != rhs.input.anchorX { return lhs.input.anchorX < rhs.input.anchorX }
            return lhs.input.id.uuidString < rhs.input.id.uuidString
        }

        var overflow: [MeasuredCue] = []
        for item in orderedRegular {
            let ideal = idealLeft(for: item.clampedAnchorX, width: item.abbrevWidth, containerWidth: containerWidth)
            if let placed = bestRowPlacement(
                idealLeft: ideal,
                width: item.abbrevWidth,
                maxShift: stripTwoRowMaxShift,
                preferRow: 0,
                occupancy: occupancy
            ) {
                occupancy.insert(id: item.input.id, left: placed.left, width: item.abbrevWidth, inRow: placed.row)
                drafts.append(
                    PlacedPillDraft(
                        measured: item,
                        displayLabel: item.abbrevLabel,
                        isAbbreviated: item.abbrevLabel != item.input.fullLabel,
                        row: placed.row,
                        left: placed.left,
                        width: item.abbrevWidth
                    )
                )
            } else {
                overflow.append(item)
            }
        }

        // 4c) Agrupar excedentes cercanos en grupos «+N» sin solapar con ninguna etiqueta ni grupo.
        let sortedOverflow = overflow.sorted { lhs, rhs in
            if lhs.clampedAnchorX != rhs.clampedAnchorX { return lhs.clampedAnchorX < rhs.clampedAnchorX }
            return lhs.input.id.uuidString < rhs.input.id.uuidString
        }

        var pendingClusters: [[MeasuredCue]] = []
        for item in sortedOverflow {
            if var last = pendingClusters.last,
               let prev = last.last,
               abs(item.clampedAnchorX - prev.clampedAnchorX) <= stripClusterRadius {
                last.append(item)
                pendingClusters[pendingClusters.count - 1] = last
            } else {
                pendingClusters.append([item])
            }
        }

        var placedGroups: [PlacedGroupDraft] = []

        for initialCluster in pendingClusters {
            var cluster = initialCluster

            // Si quedó un grupo solitario de 1 elemento y existe ya un grupo colocado muy cerca, combinarlos.
            if cluster.count == 1,
               let nearestGroupIdx = nearestGroupIndex(
                toX: cluster[0].clampedAnchorX,
                within: 64,
                groups: placedGroups
               ) {
                if tryMerge(members: cluster, intoGroupAt: nearestGroupIdx, groups: &placedGroups, occupancy: &occupancy, containerWidth: containerWidth) {
                    continue
                }
            }

            var placed = false
            while !placed {
                let centerX = cluster.reduce(CGFloat(0)) { $0 + $1.clampedAnchorX } / CGFloat(cluster.count)
                let hasWarning = cluster.contains(where: \.input.hasWarning)
                let hasMissing = cluster.contains(where: \.input.isMissingRecording)
                let badgeW = measureGroupWidth(
                    count: cluster.count,
                    hasWarning: hasWarning,
                    hasMissingRecording: hasMissing,
                    containerWidth: containerWidth
                )
                let ideal = idealLeft(for: centerX, width: badgeW, containerWidth: containerWidth)

                if let slot = bestRowPlacement(
                    idealLeft: ideal,
                    width: badgeW,
                    maxShift: stripGroupMaxShift,
                    preferRow: 1,
                    occupancy: occupancy
                ) {
                    let groupID = cluster.first?.input.id ?? UUID()
                    occupancy.insert(id: groupID, left: slot.left, width: badgeW, inRow: slot.row)
                    placedGroups.append(
                        PlacedGroupDraft(
                            id: groupID,
                            members: cluster,
                            row: slot.row,
                            left: slot.left,
                            width: badgeW
                        )
                    )
                    placed = true
                    break
                }

                // Intentar fusionar en un grupo cercano ya colocado.
                if let nearestGroupIdx = nearestGroupIndex(toX: centerX, within: 72, groups: placedGroups),
                   tryMerge(members: cluster, intoGroupAt: nearestGroupIdx, groups: &placedGroups, occupancy: &occupancy, containerWidth: containerWidth) {
                    placed = true
                    break
                }

                // Desalojar la etiqueta no-prioritaria más cercana para abrir espacio local y absorberla en el grupo.
                if let evictIdx = bestEvictablePillIndex(nearX: centerX, drafts: drafts) {
                    let evicted = drafts.remove(at: evictIdx)
                    occupancy.remove(id: evicted.measured.input.id, inRow: evicted.row)
                    cluster.append(evicted.measured)
                    continue
                }

                // Si ya no quedan etiquetas desalojables, permitir buscar hueco en todo el ancho disponible.
                if let slot = bestRowPlacement(
                    idealLeft: ideal,
                    width: badgeW,
                    maxShift: containerWidth,
                    preferRow: 1,
                    occupancy: occupancy
                ) {
                    let groupID = cluster.first?.input.id ?? UUID()
                    occupancy.insert(id: groupID, left: slot.left, width: badgeW, inRow: slot.row)
                    placedGroups.append(
                        PlacedGroupDraft(
                            id: groupID,
                            members: cluster,
                            row: slot.row,
                            left: slot.left,
                            width: badgeW
                        )
                    )
                    placed = true
                    break
                }

                // Último recurso garantizado: absorber el grupo más cercano y reintentar (reduce el número de grupos).
                if let nearestGroupIdx = nearestGroupIndex(toX: centerX, within: containerWidth, groups: placedGroups) {
                    let existing = placedGroups.remove(at: nearestGroupIdx)
                    occupancy.remove(id: existing.id, inRow: existing.row)
                    cluster.append(contentsOf: existing.members)
                    continue
                }

                // Contenedor degenerado (sin espacio ni para 1 badge): acotar al borde libre.
                break
            }
        }

        // 4d) Expandir de vuelta a nombre completo cualquier etiqueta abreviada que tenga hueco libre en su fila.
        expandAbbreviatedPillsIfRoomAllows(drafts: &drafts, occupancy: &occupancy)

        let finalPills = drafts
            .sorted { ($0.measured.input.anchorX, $0.measured.input.id.uuidString) < ($1.measured.input.anchorX, $1.measured.input.id.uuidString) }
            .map(makePill(from:))
        let finalGroups = placedGroups
            .sorted { ($0.centerX, $0.id.uuidString) < ($1.centerX, $1.id.uuidString) }
            .map(makeGroup(from:))

        let usedRow1 = finalPills.contains(where: { $0.row == 1 }) || finalGroups.contains(where: { $0.row == 1 })
        let rowCount = usedRow1 ? 2 : 1
        return CueStripLayoutResult(
            pills: finalPills,
            groups: finalGroups,
            rowCount: rowCount,
            stripHeight: stripHeight(forRowCount: rowCount)
        )
    }

    private static func nearestGroupIndex(
        toX x: CGFloat,
        within maxDistance: CGFloat,
        groups: [PlacedGroupDraft]
    ) -> Int? {
        var bestIdx: Int?
        var bestDist = maxDistance + 1e-4
        for (idx, group) in groups.enumerated() {
            let dist = abs(group.centerX - x)
            if dist <= bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private static func tryMerge(
        members: [MeasuredCue],
        intoGroupAt idx: Int,
        groups: inout [PlacedGroupDraft],
        occupancy: inout RowOccupancy,
        containerWidth: CGFloat
    ) -> Bool {
        let original = groups[idx]
        let combined = original.members + members
        let newCenterX = combined.reduce(CGFloat(0)) { $0 + $1.clampedAnchorX } / CGFloat(combined.count)
        let newW = measureGroupWidth(
            count: combined.count,
            hasWarning: combined.contains(where: \.input.hasWarning),
            hasMissingRecording: combined.contains(where: \.input.isMissingRecording),
            containerWidth: containerWidth
        )

        occupancy.remove(id: original.id, inRow: original.row)
        let ideal = idealLeft(for: newCenterX, width: newW, containerWidth: containerWidth)
        if let slot = bestRowPlacement(
            idealLeft: ideal,
            width: newW,
            maxShift: stripGroupMaxShift,
            preferRow: original.row,
            occupancy: occupancy
        ) {
            occupancy.insert(id: original.id, left: slot.left, width: newW, inRow: slot.row)
            groups[idx] = PlacedGroupDraft(
                id: original.id,
                members: combined,
                row: slot.row,
                left: slot.left,
                width: newW
            )
            return true
        }

        // Restaurar si no cupo expandido en su entorno inmediato.
        occupancy.insert(id: original.id, left: original.left, width: original.width, inRow: original.row)
        return false
    }

    private static func bestEvictablePillIndex(
        nearX x: CGFloat,
        drafts: [PlacedPillDraft]
    ) -> Int? {
        var bestIdx: Int?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for (idx, draft) in drafts.enumerated() {
            guard !draft.measured.input.isPriority else { continue }
            let pillCenter = draft.left + draft.width * 0.5
            let distance = abs(pillCenter - x)
            // Preferir desalojar auxiliares antes que estructurales o seleccionadas cuando están a distancia similar.
            let penalty: CGFloat
            if draft.measured.input.isSelected {
                penalty = 30
            } else if draft.measured.input.role == .structural {
                penalty = 14
            } else {
                penalty = 0
            }
            let score = distance + penalty
            if score < bestScore {
                bestScore = score
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private static func expandAbbreviatedPillsIfRoomAllows(
        drafts: inout [PlacedPillDraft],
        occupancy: inout RowOccupancy
    ) {
        for idx in drafts.indices {
            guard drafts[idx].isAbbreviated else { continue }
            let item = drafts[idx].measured
            let fullW = item.fullWidth
            let row = drafts[idx].row
            guard let bounds = occupancy.availableBounds(aroundID: item.input.id, inRow: row),
                  bounds.maxX - bounds.minX >= fullW else {
                continue
            }
            let preferredLeft = item.clampedAnchorX - fullW * 0.5
            let newLeft = max(bounds.minX, min(bounds.maxX - fullW, preferredLeft))
            occupancy.remove(id: item.input.id, inRow: row)
            occupancy.insert(id: item.input.id, left: newLeft, width: fullW, inRow: row)
            drafts[idx].left = newLeft
            drafts[idx].width = fullW
            drafts[idx].displayLabel = item.input.fullLabel
            drafts[idx].isAbbreviated = false
        }
    }

    // MARK: - API heredada conservada para compatibilidad (`CuesCorrection1Tests`)

    /// Calcula carriles y rectángulos acotados para los marcadores de indicaciones de modo que
    /// los nombres largos se trunquen con puntos suspensivos y ninguna etiqueta tape a otra.
    public static func compute(
        inputs: [CueMarkerLayoutInput],
        containerWidth: CGFloat,
        containerHeight: CGFloat
    ) -> [CueMarkerLayoutItem] {
        guard !inputs.isEmpty, containerWidth > 10, containerHeight > 10 else { return [] }

        let laneCount = containerHeight >= 60 ? 3 : 2
        let pillHeight: CGFloat = containerHeight >= 60 ? 16 : 15
        let laneStep: CGFloat = containerHeight >= 60 ? 18 : 16
        let font = NSFont.systemFont(ofSize: LiveTypography.Sizes.caption, weight: .bold)
        let textAttrs: [NSAttributedString.Key: Any] = [.font: font]

        let sorted = inputs.sorted { lhs, rhs in
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        var laneIndices = Array(repeating: [Int](), count: laneCount)
        var laneLastRightX = Array(repeating: CGFloat(-1000), count: laneCount)
        var result: [CueMarkerLayoutItem] = []
        result.reserveCapacity(sorted.count)

        let maxRightBound = containerWidth - edgePadding

        for input in sorted {
            let measuredTextWidth = ceil((input.label as NSString).size(withAttributes: textAttrs).width)
            let desiredWidth = max(minPillWidth, min(maxPillWidth, measuredTextWidth + 12))
            let idealLeft = max(edgePadding, min(maxRightBound - desiredWidth, input.x - desiredWidth * 0.5))

            var chosenLane: Int?
            var chosenLeft = idealLeft
            var chosenWidth = desiredWidth

            for lane in 0..<laneCount {
                if idealLeft >= laneLastRightX[lane] + horizontalGap {
                    chosenLane = lane
                    chosenLeft = idealLeft
                    chosenWidth = desiredWidth
                    break
                }
            }

            if chosenLane == nil {
                let bestLane = laneLastRightX.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
                chosenLane = bestLane

                let minNonOverlappingLeft = max(edgePadding, laneLastRightX[bestLane] + horizontalGap)
                if minNonOverlappingLeft + minPillWidth <= maxRightBound {
                    chosenLeft = minNonOverlappingLeft
                    chosenWidth = min(desiredWidth, maxRightBound - chosenLeft)
                } else {
                    if let prevResultIdx = laneIndices[bestLane].last {
                        let prev = result[prevResultIdx]
                        let availablePairWidth = maxRightBound - prev.pillRect.minX - horizontalGap
                        if availablePairWidth >= 16 {
                            let prevNewWidth = max(8, floor(availablePairWidth * 0.5))
                            let newPrevRect = CGRect(
                                x: prev.pillRect.minX,
                                y: prev.pillRect.minY,
                                width: prevNewWidth,
                                height: prev.pillRect.height
                            )
                            result[prevResultIdx] = CueMarkerLayoutItem(
                                id: prev.id,
                                anchorX: prev.anchorX,
                                fullLabel: prev.fullLabel,
                                lane: prev.lane,
                                pillRect: newPrevRect
                            )
                            laneLastRightX[bestLane] = newPrevRect.maxX
                            chosenLeft = newPrevRect.maxX + horizontalGap
                            chosenWidth = max(8, min(desiredWidth, maxRightBound - chosenLeft))
                        } else {
                            chosenLeft = min(maxRightBound - 8, minNonOverlappingLeft)
                            chosenWidth = max(8, maxRightBound - chosenLeft)
                        }
                    } else {
                        chosenLeft = max(edgePadding, maxRightBound - desiredWidth)
                        chosenWidth = min(desiredWidth, maxRightBound - chosenLeft)
                    }
                }
            }

            let lane = chosenLane ?? 0
            let yOrigin = min(containerHeight - pillHeight - 1, CGFloat(lane) * laneStep + 2)
            let rect = CGRect(x: chosenLeft, y: yOrigin, width: max(8, chosenWidth), height: pillHeight)
            laneIndices[lane].append(result.count)
            laneLastRightX[lane] = rect.maxX

            result.append(
                CueMarkerLayoutItem(
                    id: input.id,
                    anchorX: input.x,
                    fullLabel: input.label,
                    lane: lane,
                    pillRect: rect
                )
            )
        }

        return result
    }
}
