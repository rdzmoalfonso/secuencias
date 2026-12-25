import SequenceCore
import SwiftUI

/// Relojes grandes de tiempo transcurrido/restante y forma de onda interactiva con búsqueda (R5).
/// El tiempo, la etiqueta de fade y el cabezal viven en subvistas aisladas que solo observan
/// `store.playbackPosition`, evitando redibujar la forma de onda y la ventana 20 veces por segundo (Punto 6).
public struct WaveformTimelineView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    @State private var isDragging = false
    @State private var dragNormalizedPosition: Double?

    public init(store: AppSessionStore, metrics: LiveLayoutMetrics = .minimumCompact()) {
        self.store = store
        self.metrics = metrics
    }

    public var body: some View {
        VStack(spacing: metrics.waveformInnerSpacing) {
            // Relojes aislados de tiempo transcurrido y restante + indicador de fade / búsqueda
            IsolatedPlaybackClocksRow(
                positionStore: store.playbackPosition,
                currentSong: store.currentSong,
                isDragging: isDragging,
                dragNormalizedPosition: dragNormalizedPosition,
                clockFontSize: metrics.clockFontSize
            )

            // Forma de onda estática + cabezal aislado
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.canvasBackground)

                    if let song = store.currentSong {
                        StaticWaveformCanvas(
                            song: song,
                            waveform: store.activeWaveform
                        )

                        IsolatedPlayheadOverlay(
                            positionStore: store.playbackPosition,
                            song: song,
                            dragNormalizedPosition: dragNormalizedPosition
                        )
                    } else {
                        Text("Importa una canción o agrégala al setlist para ver su forma de onda")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                            .lineLimit(1)
                    }

                    if store.isLoadingWaveform && store.currentSong != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Generando forma de onda…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(LiveTheme.panelBackground.opacity(0.92)))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard store.currentSong != nil else { return }
                            isDragging = true
                            let norm = max(0.0, min(1.0, Double(value.location.x / width)))
                            dragNormalizedPosition = norm
                        }
                        .onEnded { value in
                            guard store.currentSong != nil else { return }
                            let norm = max(0.0, min(1.0, Double(value.location.x / width)))
                            isDragging = false
                            dragNormalizedPosition = nil
                            Task {
                                await store.seek(toNormalizedProgress: norm)
                            }
                        }
                )
            }
            .frame(height: metrics.waveformHeight)
        }
        .stageCard(padding: metrics.waveformCardPadding)
    }
}

// MARK: - Subvistas aisladas de tiempo y cabezal (Punto 6)

private struct IsolatedPlaybackClocksRow: View {
    let positionStore: PlaybackPositionStore
    let currentSong: Song?
    let isDragging: Bool
    let dragNormalizedPosition: Double?
    let clockFontSize: CGFloat

    var body: some View {
        let elapsedSeconds = displayedElapsedSeconds
        let remainingSeconds = displayedRemainingSeconds
        let isFaded = positionStore.isMusicalFadeActive || positionStore.musicalFadeGain < 0.99

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("TRANSCURRIDO")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textMuted)
                Text(TimeFormatting.mmss(elapsedSeconds))
                    .font(.system(size: clockFontSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isFaded {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.accentFade)
                    Text("FADE (\(Int((positionStore.musicalFadeGain * 100).rounded()))%) • Click y Guía activos")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.accentFade)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(LiveTheme.accentFade.opacity(0.16))
                        .overlay(Capsule().strokeBorder(LiveTheme.accentFade.opacity(0.45), lineWidth: 1))
                )
            } else if let previewSeconds = previewSeekSeconds {
                Text("Saltar a \(TimeFormatting.mmssTenths(previewSeconds))")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LiveTheme.accentCue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(LiveTheme.accentCue.opacity(0.15)))
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
                Text("RESTANTE")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textMuted)
                Text(TimeFormatting.remainingMMSS(remainingSeconds))
                    .font(.system(size: clockFontSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        (positionStore.isActivelyPlaying && remainingSeconds <= 15.0)
                            ? LiveTheme.accentWarning
                            : LiveTheme.textPrimary
                    )
                    .lineLimit(1)
            }
        }
    }

    private var displayedElapsedSeconds: TimeInterval {
        guard let song = currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
        }
        return Double(positionStore.displayedElapsedSecond)
    }

    private var displayedRemainingSeconds: TimeInterval {
        guard let song = currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, song.trimEndFrame - targetFrame)) / song.sampleRate
        }
        return Double(positionStore.displayedRemainingSecond)
    }

    private var previewSeekSeconds: TimeInterval? {
        guard isDragging, let song = currentSong, let dragNorm = dragNormalizedPosition else {
            return nil
        }
        let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
        return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
    }

    private func clampFrameToTrim(song: Song, normalized: Double) -> Int64 {
        let raw = Int64((max(0, min(1, normalized)) * Double(song.durationFrames)).rounded())
        return max(song.trimStartFrame, min(song.trimEndFrame, raw))
    }
}

/// Capa estática de picos de forma de onda y recortes inicio/fin: NO depende de `currentFrame`.
private struct StaticWaveformCanvas: View {
    let song: Song
    let waveform: SongWaveformData?

    var body: some View {
        let duration = max(Int64(1), song.durationFrames)
        let trimStartNorm = Double(song.trimStartFrame) / Double(duration)
        let trimEndNorm = Double(song.trimEndFrame) / Double(duration)
        let musicalPeaks = waveform?.musicalPeaks ?? []
        let cuePeaks = waveform?.cuePeaks ?? []

        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let midY = h * 0.52

            // Línea central sutil
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: midY))
            centerLine.addLine(to: CGPoint(x: w, y: midY))
            context.stroke(centerLine, with: .color(.white.opacity(0.08)), lineWidth: 1)

            // Picos de forma de onda
            let count = max(musicalPeaks.count, cuePeaks.count)
            if count > 0 {
                let step = w / CGFloat(count)
                let barWidth = max(1.2, step * 0.72)

                for i in 0..<count {
                    let normX = (Double(i) + 0.5) / Double(count)
                    let x = CGFloat(normX) * w
                    let inTrim = normX >= trimStartNorm && normX <= trimEndNorm

                    let mPeak = i < musicalPeaks.count ? CGFloat(musicalPeaks[i]) : 0
                    if mPeak > 0.005 {
                        let barH = max(2.0, mPeak * (h * 0.76))
                        let rect = CGRect(x: x - barWidth * 0.5, y: midY - barH * 0.5, width: barWidth, height: barH)
                        let color = inTrim ? Color.white.opacity(0.45) : Color.white.opacity(0.14)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                    }

                    let cPeak = i < cuePeaks.count ? CGFloat(cuePeaks[i]) : 0
                    if cPeak > 0.02 {
                        let cueH = max(1.5, cPeak * min(7.0, h * 0.14))
                        let cueRect = CGRect(x: x - barWidth * 0.4, y: 3, width: barWidth * 0.8, height: cueH)
                        let cueColor = inTrim ? LiveTheme.accentCue.opacity(0.42) : Color.white.opacity(0.08)
                        context.fill(Path(cueRect), with: .color(cueColor))
                    }
                }
            }

            // Sombreado de regiones recortadas fuera de [trimStart, trimEnd]
            if trimStartNorm > 0.001 {
                let leftRect = CGRect(x: 0, y: 0, width: CGFloat(trimStartNorm) * w, height: h)
                context.fill(Path(leftRect), with: .color(.black.opacity(0.48)))
                var trimStartLine = Path()
                trimStartLine.move(to: CGPoint(x: leftRect.maxX, y: 0))
                trimStartLine.addLine(to: CGPoint(x: leftRect.maxX, y: h))
                context.stroke(trimStartLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
            }
            if trimEndNorm < 0.999 {
                let startX = CGFloat(trimEndNorm) * w
                let rightRect = CGRect(x: startX, y: 0, width: w - startX, height: h)
                context.fill(Path(rightRect), with: .color(.black.opacity(0.48)))
                var trimEndLine = Path()
                trimEndLine.move(to: CGPoint(x: startX, y: 0))
                trimEndLine.addLine(to: CGPoint(x: startX, y: h))
                context.stroke(trimEndLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Superposición ligera del cabezal y zona reproducida: solo observa `positionStore`.
private struct IsolatedPlayheadOverlay: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let dragNormalizedPosition: Double?

    var body: some View {
        let duration = max(Int64(1), song.durationFrames)
        let trimStartNorm = Double(song.trimStartFrame) / Double(duration)
        let trimEndNorm = Double(song.trimEndFrame) / Double(duration)
        let playheadNorm: Double = {
            if let dragNorm = dragNormalizedPosition {
                return max(trimStartNorm, min(trimEndNorm, dragNorm))
            }
            return max(0.0, min(1.0, Double(positionStore.currentFrame) / Double(duration)))
        }()
        let tintColor = positionStore.isActivelyPlaying ? LiveTheme.accentPlay : LiveTheme.accentCue

        Canvas { context, size in
            let w = size.width
            let h = size.height
            let headX = max(1, min(w - 1, CGFloat(playheadNorm) * w))
            let startX = CGFloat(trimStartNorm) * w

            if headX > startX {
                let playedRect = CGRect(x: startX, y: 0, width: headX - startX, height: h)
                context.fill(Path(playedRect), with: .color(tintColor.opacity(0.18)))
            }

            var headPath = Path()
            headPath.move(to: CGPoint(x: headX, y: 0))
            headPath.addLine(to: CGPoint(x: headX, y: h))
            context.stroke(headPath, with: .color(.white), lineWidth: 2.5)

            let headCap = CGRect(x: headX - 4, y: 0, width: 8, height: 7)
            context.fill(Path(roundedRect: headCap, cornerRadius: 2), with: .color(.white))
        }
        .allowsHitTesting(false)
    }
}
