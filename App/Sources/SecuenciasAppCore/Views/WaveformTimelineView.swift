import SequenceCore
import SwiftUI

/// Relojes grandes de tiempo transcurrido/restante y forma de onda interactiva con búsqueda (R5).
public struct WaveformTimelineView: View {
    @Bindable var store: AppSessionStore
    @State private var isDragging = false
    @State private var dragNormalizedPosition: Double?

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 10) {
            // Relojes grandes de tiempo transcurrido y restante
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TRANSCURRIDO")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text(TimeFormatting.mmss(displayedElapsedSeconds))
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(LiveTheme.textPrimary)
                }

                Spacer()

                if store.isMusicalFadedOrFading {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(LiveTheme.accentFade)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("FADE DE PISTAS ACTIVO (\(Int((store.snapshot.musicalFadeGain * 100).rounded()))%)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(LiveTheme.accentFade)
                            Text("Click y Guía continúan activos")
                                .font(.system(size: 11))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(LiveTheme.accentFade.opacity(0.16))
                            .overlay(Capsule().strokeBorder(LiveTheme.accentFade.opacity(0.45), lineWidth: 1))
                    )
                } else if let previewSeconds = previewSeekSeconds {
                    Text("Saltar a \(TimeFormatting.mmssTenths(previewSeconds))")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(LiveTheme.accentCue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(LiveTheme.accentCue.opacity(0.15)))
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("RESTANTE")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text(TimeFormatting.remainingMMSS(displayedRemainingSeconds))
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(remainingColor)
                }
            }

            // Forma de onda interactiva
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.canvasBackground)

                    if let song = store.currentSong {
                        waveformCanvas(song: song, size: geometry.size)
                    } else {
                        Text("Importa una canción o agrégala al setlist para ver su forma de onda")
                            .font(.system(size: 13))
                            .foregroundStyle(LiveTheme.textMuted)
                    }

                    if store.isLoadingWaveform && store.currentSong != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Generando forma de onda…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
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
            .frame(height: 92)
        }
        .stageCard(padding: 14)
    }

    // MARK: - Cálculos de tiempo y canvas

    private var displayedElapsedSeconds: TimeInterval {
        guard let song = store.currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
        }
        return store.snapshot.elapsedSeconds
    }

    private var displayedRemainingSeconds: TimeInterval {
        guard let song = store.currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, song.trimEndFrame - targetFrame)) / song.sampleRate
        }
        return store.snapshot.remainingSeconds
    }

    private var previewSeekSeconds: TimeInterval? {
        guard isDragging, let song = store.currentSong, let dragNorm = dragNormalizedPosition else {
            return nil
        }
        let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
        return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
    }

    private var remainingColor: Color {
        if store.snapshot.transportState.isActivelyPlaying && displayedRemainingSeconds <= 15.0 {
            return LiveTheme.accentWarning
        }
        return LiveTheme.textPrimary
    }

    private func clampFrameToTrim(song: Song, normalized: Double) -> Int64 {
        let raw = Int64((max(0, min(1, normalized)) * Double(song.durationFrames)).rounded())
        return max(song.trimStartFrame, min(song.trimEndFrame, raw))
    }

    private func waveformCanvas(song: Song, size: CGSize) -> some View {
        let duration = max(Int64(1), song.durationFrames)
        let trimStartNorm = Double(song.trimStartFrame) / Double(duration)
        let trimEndNorm = Double(song.trimEndFrame) / Double(duration)
        let playheadNorm: Double = {
            if let dragNorm = dragNormalizedPosition {
                return max(trimStartNorm, min(trimEndNorm, dragNorm))
            }
            return max(0.0, min(1.0, Double(store.snapshot.currentFrame) / Double(duration)))
        }()

        let musicalPeaks = store.activeWaveform?.musicalPeaks ?? []
        let cuePeaks = store.activeWaveform?.cuePeaks ?? []
        let isPlaying = store.snapshot.transportState.isActivelyPlaying

        return Canvas { context, canvasSize in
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
                    let isPlayed = normX <= playheadNorm

                    // Señal musical (cuerpo principal)
                    let mPeak = i < musicalPeaks.count ? CGFloat(musicalPeaks[i]) : 0
                    if mPeak > 0.005 {
                        let barH = max(2.0, mPeak * (h * 0.76))
                        let rect = CGRect(x: x - barWidth * 0.5, y: midY - barH * 0.5, width: barWidth, height: barH)
                        let color: Color
                        if !inTrim {
                            color = Color.white.opacity(0.14)
                        } else if isPlayed {
                            color = isPlaying ? LiveTheme.accentPlay : LiveTheme.accentCue
                        } else {
                            color = Color.white.opacity(0.42)
                        }
                        context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                    }

                    // Franja sutil superior de Click / Guía
                    let cPeak = i < cuePeaks.count ? CGFloat(cuePeaks[i]) : 0
                    if cPeak > 0.02 {
                        let cueH = max(1.5, cPeak * 8.0)
                        let cueRect = CGRect(x: x - barWidth * 0.4, y: 4, width: barWidth * 0.8, height: cueH)
                        let cueColor = inTrim
                            ? LiveTheme.accentCue.opacity(isPlayed ? 0.75 : 0.30)
                            : Color.white.opacity(0.08)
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

            // Cabezal de reproducción de alta visibilidad
            let headX = max(1, min(w - 1, CGFloat(playheadNorm) * w))
            var headPath = Path()
            headPath.move(to: CGPoint(x: headX, y: 0))
            headPath.addLine(to: CGPoint(x: headX, y: h))
            context.stroke(headPath, with: .color(.white), lineWidth: 2.5)

            let headCap = CGRect(x: headX - 4, y: 0, width: 8, height: 8)
            context.fill(Path(roundedRect: headCap, cornerRadius: 2), with: .color(.white))
        }
    }
}
