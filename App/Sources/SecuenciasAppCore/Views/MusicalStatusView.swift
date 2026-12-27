import AppKit
import Foundation
import SequenceCore
import SwiftUI

/// Clave liviana para detectar si cambió la indicación activa, la siguiente o el segundo redondeado de la cuenta regresiva.
/// Permite evitar recalcular `liveCueDisplayState(at:)` y redibujar texto en los sondeos de 50 ms donde nada cambió.
public struct MusicalStatusTickKey: Equatable, Sendable {
    public let currentCueID: UUID?
    public let nextCueID: UUID?
    public let countdownSeconds: Int?
    public let hasCues: Bool

    public init(
        currentCueID: UUID?,
        nextCueID: UUID?,
        countdownSeconds: Int?,
        hasCues: Bool
    ) {
        self.currentCueID = currentCueID
        self.nextCueID = nextCueID
        self.countdownSeconds = countdownSeconds
        self.hasCues = hasCues
    }

    public static let empty = MusicalStatusTickKey(
        currentCueID: nil,
        nextCueID: nil,
        countdownSeconds: nil,
        hasCues: false
    )
}

/// Estado visual resuelto para la zona central de la barra superior:
/// «Canción │ Actual → Próxima en 00:12» o «Canción │ Final → Fin de canción».
public struct MusicalStatusSnapshot: Equatable, Sendable {
    public let songTitle: String?
    public let currentCueID: UUID?
    public let nextCueID: UUID?
    public let currentSection: String?
    public let currentCueIsMissingAudio: Bool
    public let nextSection: String?
    public let nextCueIsMissingAudio: Bool
    public let countdownSeconds: Int?
    public let countdownText: String?
    public let isImminent: Bool
    public let isEndOfSong: Bool
    public let hasCues: Bool
    /// Cuenta regresiva musical en compases o tiempos para mostrar en el tooltip de ayuda.
    public let barCountdownHelp: String?

    public init(
        songTitle: String?,
        currentCueID: UUID?,
        nextCueID: UUID?,
        currentSection: String?,
        currentCueIsMissingAudio: Bool,
        nextSection: String?,
        nextCueIsMissingAudio: Bool,
        countdownSeconds: Int?,
        countdownText: String?,
        isImminent: Bool,
        isEndOfSong: Bool,
        hasCues: Bool,
        barCountdownHelp: String?
    ) {
        self.songTitle = songTitle
        self.currentCueID = currentCueID
        self.nextCueID = nextCueID
        self.currentSection = currentSection
        self.currentCueIsMissingAudio = currentCueIsMissingAudio
        self.nextSection = nextSection
        self.nextCueIsMissingAudio = nextCueIsMissingAudio
        self.countdownSeconds = countdownSeconds
        self.countdownText = countdownText
        self.isImminent = isImminent
        self.isEndOfSong = isEndOfSong
        self.hasCues = hasCues
        self.barCountdownHelp = barCountdownHelp
    }

    public static let empty = MusicalStatusSnapshot(
        songTitle: nil,
        currentCueID: nil,
        nextCueID: nil,
        currentSection: nil,
        currentCueIsMissingAudio: false,
        nextSection: nil,
        nextCueIsMissingAudio: false,
        countdownSeconds: nil,
        countdownText: nil,
        isImminent: false,
        isEndOfSong: false,
        hasCues: false,
        barCountdownHelp: nil
    )

    /// Texto descriptivo para ayuda (tooltip) combinando canción, secciones, cuenta regresiva, compases y avisos.
    public var helpText: String {
        guard let songTitle else { return "Sin canción seleccionada" }
        var parts: [String] = [songTitle]
        if let currentSection, let nextSection {
            parts.append("\(currentSection) → \(nextSection)")
        } else if let currentSection, isEndOfSong {
            parts.append("\(currentSection) → Fin de canción")
        } else if let nextSection {
            parts.append("→ \(nextSection)")
        }
        if let countdownText {
            if let barCountdownHelp, !barCountdownHelp.isEmpty {
                parts.append("\(countdownText) (\(barCountdownHelp))")
            } else {
                parts.append(countdownText)
            }
        }
        if currentCueIsMissingAudio || nextCueIsMissingAudio {
            parts.append("Falta grabar indicación")
        }
        return parts.joined(separator: " • ")
    }
}

/// Cálculo puro y determinista de sección actual, próxima sección y cuenta regresiva `mm:ss`
/// hasta el punto exacto de la siguiente indicación, redondeado hacia arriba.
public enum MusicalStatusCalculator {
    /// Misma tolerancia de 20 ms usada por `AppSessionStore.liveCueDisplayState(at:)` para decidir
    /// cuándo una indicación pasa de próxima a actual.
    public static let transitionToleranceSeconds: TimeInterval = 0.02

    /// Umbral en segundos para enfatizar visualmente la cuenta regresiva sin parpadeo.
    public static let imminentThresholdSeconds: Int = 5

    /// Calcula los segundos redondeados hacia arriba desde `currentFrame` hasta `targetFrame`.
    public static func countdownSeconds(
        fromFrame currentFrame: Int64,
        toTargetFrame targetFrame: Int64,
        sampleRate: Double
    ) -> Int? {
        guard sampleRate.isFinite, sampleRate > 0 else { return nil }
        let deltaFrames = targetFrame - currentFrame
        guard deltaFrames > 0 else { return nil }
        let rawSeconds = Double(deltaFrames) / sampleRate
        guard rawSeconds.isFinite, rawSeconds > 0 else { return nil }
        return max(1, Int(ceil(max(0.0, rawSeconds - 1e-9))))
    }

    /// Formatea los segundos restantes como `en mm:ss` (o `en H:MM:SS` si supera una hora).
    public static func formatCountdown(seconds: Int) -> String {
        "en \(TimeFormatting.mmss(TimeInterval(max(0, seconds))))"
    }

    /// Calcula la clave liviana de actualización sin asignar cadenas ni resolver compases.
    public static func tickKey(
        currentFrame: Int64,
        sampleRate: Double,
        cues: [CueEvent]
    ) -> MusicalStatusTickKey {
        guard !cues.isEmpty, sampleRate.isFinite, sampleRate > 0 else {
            return .empty
        }
        let sorted = cues.sorted { $0.targetFrame < $1.targetFrame }
        let tolerance = Int64(transitionToleranceSeconds * sampleRate)
        let currentCue = sorted.last(where: { $0.targetFrame <= currentFrame + tolerance })
        let nextCue = sorted.first(where: { $0.targetFrame > currentFrame + tolerance })
        let seconds = nextCue.flatMap {
            countdownSeconds(fromFrame: currentFrame, toTargetFrame: $0.targetFrame, sampleRate: sampleRate)
        }
        return MusicalStatusTickKey(
            currentCueID: currentCue?.id,
            nextCueID: nextCue?.id,
            countdownSeconds: seconds,
            hasCues: true
        )
    }

    /// Combina el estado nominal de `AppSessionStore.liveCueDisplayState(at:)` con el cálculo puro
    /// de cuenta regresiva en tiempo real `mm:ss`.
    public static func evaluate(
        songTitle: String?,
        currentFrame: Int64,
        sampleRate: Double,
        cues: [CueEvent],
        liveCueDisplay: LiveCueDisplayState
    ) -> MusicalStatusSnapshot {
        guard let songTitle else { return .empty }
        let key = tickKey(currentFrame: currentFrame, sampleRate: sampleRate, cues: cues)
        guard key.hasCues else {
            return MusicalStatusSnapshot(
                songTitle: songTitle,
                currentCueID: nil,
                nextCueID: nil,
                currentSection: nil,
                currentCueIsMissingAudio: false,
                nextSection: nil,
                nextCueIsMissingAudio: false,
                countdownSeconds: nil,
                countdownText: nil,
                isImminent: false,
                isEndOfSong: false,
                hasCues: false,
                barCountdownHelp: nil
            )
        }

        let isEndOfSong = (key.nextCueID == nil)
        let countdownText = key.countdownSeconds.map(formatCountdown(seconds:))
        let isImminent = key.countdownSeconds.map { $0 >= 1 && $0 <= imminentThresholdSeconds } ?? false

        return MusicalStatusSnapshot(
            songTitle: songTitle,
            currentCueID: key.currentCueID,
            nextCueID: key.nextCueID,
            currentSection: liveCueDisplay.currentCueLabel,
            currentCueIsMissingAudio: liveCueDisplay.currentCueIsMissingAudio,
            nextSection: liveCueDisplay.nextCueLabel,
            nextCueIsMissingAudio: liveCueDisplay.nextCueIsMissingAudio,
            countdownSeconds: key.countdownSeconds,
            countdownText: countdownText,
            isImminent: isImminent,
            isEndOfSong: isEndOfSong,
            hasCues: true,
            barCountdownHelp: liveCueDisplay.countdownText
        )
    }

    /// Sobrecarga puramente funcional útil para pruebas unitarias deterministas sin depender de `AppSessionStore`.
    public static func evaluate(
        songTitle: String?,
        currentFrame: Int64,
        sampleRate: Double,
        cues: [CueEvent],
        labelForCue: (CueEvent) -> String,
        isMissingAudio: (CueEvent) -> Bool = { _ in false },
        barCountdownHelp: String? = nil
    ) -> MusicalStatusSnapshot {
        guard let songTitle else { return .empty }
        guard !cues.isEmpty, sampleRate.isFinite, sampleRate > 0 else {
            return MusicalStatusSnapshot(
                songTitle: songTitle,
                currentCueID: nil,
                nextCueID: nil,
                currentSection: nil,
                currentCueIsMissingAudio: false,
                nextSection: nil,
                nextCueIsMissingAudio: false,
                countdownSeconds: nil,
                countdownText: nil,
                isImminent: false,
                isEndOfSong: false,
                hasCues: false,
                barCountdownHelp: nil
            )
        }

        let sorted = cues.sorted { $0.targetFrame < $1.targetFrame }
        let tolerance = Int64(transitionToleranceSeconds * sampleRate)
        let currentCue = sorted.last(where: { $0.targetFrame <= currentFrame + tolerance })
        let nextCue = sorted.first(where: { $0.targetFrame > currentFrame + tolerance })

        let display = LiveCueDisplayState(
            currentCueLabel: currentCue.map(labelForCue),
            currentCueIsMissingAudio: currentCue.map(isMissingAudio) ?? false,
            nextCueLabel: nextCue.map(labelForCue),
            nextCueIsMissingAudio: nextCue.map(isMissingAudio) ?? false,
            countdownText: barCountdownHelp
        )
        return evaluate(
            songTitle: songTitle,
            currentFrame: currentFrame,
            sampleRate: sampleRate,
            cues: sorted,
            liveCueDisplay: display
        )
    }
}

/// Cuánto cabe en la zona central. Se decide midiendo el texto solo cuando cambia el contenido o el ancho:
/// `ViewThatFits` volvía a medir en cada sondeo y sumaba unos 12 puntos de CPU al reproducir.
enum MusicalStatusDensity: Equatable, Sendable {
    /// Canción, secciones y cuenta.
    case full
    /// Sin el nombre de la canción (sigue visible en el setlist).
    case withoutTitle
    /// Sin el nombre de la canción y con letra más pequeña.
    case small

    static let countdownWidth: CGFloat = 84

    static func choose(for snapshot: MusicalStatusSnapshot, availableWidth: CGFloat) -> MusicalStatusDensity {
        guard availableWidth > 0, snapshot.hasCues else { return .full }
        let flow = flowWidth(snapshot, fontSize: 16)
        let title = textWidth(snapshot.songTitle, size: 16, weight: .bold) + 21
        if title + flow <= availableWidth { return .full }
        return flow <= availableWidth ? .withoutTitle : .small
    }

    private static func flowWidth(_ snapshot: MusicalStatusSnapshot, fontSize: CGFloat) -> CGFloat {
        var width: CGFloat = 8
        if let current = snapshot.currentSection {
            width += textWidth(current, size: fontSize, weight: .semibold) + 8
            if snapshot.currentCueIsMissingAudio { width += 18 }
        }
        if let next = snapshot.nextSection {
            width += 22 + textWidth(next, size: fontSize, weight: .semibold) + 8 + countdownWidth
            if snapshot.nextCueIsMissingAudio { width += 18 }
        } else if snapshot.isEndOfSong {
            width += 22 + textWidth("Fin de canción", size: 14, weight: .semibold)
        }
        return width
    }

    private static func textWidth(_ text: String?, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        guard let text else { return 0 }
        return (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width.rounded(.up)
    }
}

/// Caché de renderizado por instancia para evitar recalcular `liveCueDisplayState(at:)`
/// en los sondeos de 50 ms donde ni el segundo ni la indicación cambiaron.
@MainActor
private final class MusicalStatusRenderCache {
    struct CacheKey: Equatable {
        let songID: UUID?
        let songTitle: String?
        let documentUpdatedAt: Date?
        let cueCount: Int
        let voiceLibrary: CueVoiceLibrary
        let tickKey: MusicalStatusTickKey
        let availableWidth: CGFloat
    }

    var lastKey: CacheKey?
    var lastSnapshot: MusicalStatusSnapshot = .empty
    var lastDensity: MusicalStatusDensity = .full
}

/// Zona central aislada de la barra superior: «Canción │ Actual → Próxima en 00:12».
/// Es la única subvista de la zona central que observa `store.playbackPosition`.
public struct MusicalStatusView: View {
    let store: AppSessionStore

    @State private var cache = MusicalStatusRenderCache()
    @State private var availableWidth: CGFloat = 0

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        let snapshot = currentSnapshot()
        MusicalStatusContentView(snapshot: snapshot, density: cache.lastDensity)
            .equatable()
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width.rounded()
            } action: { width in
                availableWidth = width
            }
    }

    private func currentSnapshot() -> MusicalStatusSnapshot {
        let currentFrame = store.playbackPosition.currentFrame
        let song = store.currentSong
        let doc = store.activeCueDocument
        let cues = doc?.cues ?? []
        let sampleRate = song?.sampleRate ?? LibraryAudioFormat.sampleRate

        let tickKey = MusicalStatusCalculator.tickKey(
            currentFrame: currentFrame,
            sampleRate: sampleRate,
            cues: cues
        )
        let cacheKey = MusicalStatusRenderCache.CacheKey(
            songID: song?.id,
            songTitle: song?.title,
            documentUpdatedAt: doc?.updatedAt,
            cueCount: cues.count,
            voiceLibrary: store.voiceLibrary,
            tickKey: tickKey,
            availableWidth: availableWidth
        )

        if cache.lastKey == cacheKey {
            return cache.lastSnapshot
        }
        let computed = MusicalStatusCalculator.evaluate(
            songTitle: song?.title,
            currentFrame: currentFrame,
            sampleRate: sampleRate,
            cues: cues,
            liveCueDisplay: store.liveCueDisplayState(at: currentFrame)
        )
        cache.lastKey = cacheKey
        cache.lastSnapshot = computed
        cache.lastDensity = MusicalStatusDensity.choose(for: computed, availableWidth: availableWidth)
        return computed
    }
}

/// Vista puramente presentacional y `Equatable`: SwiftUI omite el redibujo cuando el texto visible no cambia.
private struct MusicalStatusContentView: View, Equatable {
    let snapshot: MusicalStatusSnapshot
    let density: MusicalStatusDensity

    private static let countdownFixedWidth = MusicalStatusDensity.countdownWidth

    var body: some View {
        // `MusicalStatusDensity` ya eligió qué cabe. Si no cabe todo, se retira primero el nombre de la canción (sigue visible en el setlist)
        // y después se reduce la letra: la sección actual, la próxima y la cuenta tienen prioridad.
        statusRow(
            showsTitle: density == .full || !snapshot.hasCues,
            fontSize: density == .small ? 14 : 16
        )
        .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .center)
        .help(snapshot.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(snapshot.helpText)
        .accessibilityIdentifier("musical-status-bar")
    }

    private func statusRow(showsTitle: Bool, fontSize: CGFloat) -> some View {
        HStack(spacing: 10) {
            if let songTitle = snapshot.songTitle {
                if showsTitle {
                    Text(songTitle)
                        .font(LiveTypography.dynamicTitle(size: fontSize, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if snapshot.hasCues {
                        Rectangle()
                            .fill(LiveTheme.borderSubtle)
                            .frame(width: 1, height: 18)
                    }
                }
                if snapshot.hasCues {
                    cueFlowSection(fontSize: fontSize)
                }
            } else {
                Text("Sin canción seleccionada")
                    .font(LiveTypography.bodyRegular)
                    .foregroundStyle(LiveTheme.textMuted)
                    .lineLimit(1)
            }
        }
    }

    private func cueFlowSection(fontSize: CGFloat) -> some View {
        HStack(spacing: 8) {
            if let current = snapshot.currentSection {
                HStack(spacing: 4) {
                    if snapshot.currentCueIsMissingAudio {
                        Image(systemName: "mic.slash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentWarning)
                    }
                    Text(current)
                        .font(LiveTypography.dynamicTitle(size: fontSize, weight: .semibold))
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(
                            snapshot.currentCueIsMissingAudio
                                ? LiveTheme.accentWarning
                                : LiveTheme.accentGreen
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .layoutPriority(2)
            }

            if let next = snapshot.nextSection {
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .fixedSize()
                    .layoutPriority(3)

                HStack(spacing: 4) {
                    if snapshot.nextCueIsMissingAudio {
                        Image(systemName: "mic.slash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentWarning)
                    }
                    Text(next)
                        .font(LiveTypography.dynamicTitle(size: fontSize, weight: .semibold))
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(
                            snapshot.nextCueIsMissingAudio
                                ? LiveTheme.accentWarning
                                : LiveTheme.textPrimary
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .layoutPriority(2)

                if let countdownText = snapshot.countdownText {
                    countdownLabel(text: countdownText, isImminent: snapshot.isImminent)
                }
            } else if snapshot.isEndOfSong {
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .fixedSize()
                    .layoutPriority(3)

                Text("Fin de canción")
                    .font(LiveTypography.dynamicTitle(size: 14, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(3)
                    .accessibilityIdentifier("musical-status-end")
            }
        }
    }

    private func countdownLabel(text: String, isImminent: Bool) -> some View {
        Text(text)
            .font(
                LiveTypography.dynamicNumeric(
                    size: isImminent ? 17 : 16,
                    weight: isImminent ? .heavy : .semibold
                )
            )
            .foregroundStyle(LiveTheme.accentNext)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(width: Self.countdownFixedWidth, height: 24, alignment: .center)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isImminent ? LiveTheme.accentNext.opacity(0.16) : Color.clear)
            )
            .animation(.easeInOut(duration: 0.15), value: isImminent)
            .fixedSize()
            .layoutPriority(4)
            .accessibilityIdentifier("musical-status-countdown")
    }
}
