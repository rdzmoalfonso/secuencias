import Foundation

/// Posición musical resuelta en compás y tiempo respecto a los marcadores «1» confirmados.
public struct MusicalBarBeatPosition: Equatable, Sendable {
    /// Número de compás (1-based respecto al primer marcador «1» confirmado; puede ser <= 0 antes del primer «1»).
    public let bar: Int
    /// Tiempo dentro del compás (1-based: 1...beatsPerBar).
    public let beat: Int
    /// Cantidad de tiempos por compás vigente en este punto.
    public let beatsPerBar: Int
    /// Índice de tiempo absoluto dentro del arreglo `beatFrames` (si existe).
    public let beatIndex: Int?
}

/// Resuelve cálculos de tiempo musical (ajuste al pulso, anticipación en compases/tiempos/segundos,
/// compases restantes en vivo y cambios de compás por marcadores «1») (A3, A4, B1–B3, E).
public struct BeatTimelineResolver: Sendable {
    public let beatGrid: SongBeatGrid
    public let defaultTimeSignature: TimeSignature
    public let fallbackTempoBPM: Double?
    public let durationFrames: Int64
    public let sampleRate: Double

    public init(
        beatGrid: SongBeatGrid,
        defaultTimeSignature: TimeSignature,
        fallbackTempoBPM: Double?,
        durationFrames: Int64,
        sampleRate: Double = LibraryAudioFormat.sampleRate
    ) {
        self.beatGrid = beatGrid
        self.defaultTimeSignature = defaultTimeSignature
        self.fallbackTempoBPM = fallbackTempoBPM
        self.durationFrames = durationFrames
        self.sampleRate = sampleRate
    }

    public init(song: Song, beatGrid: SongBeatGrid) {
        self.init(
            beatGrid: beatGrid,
            defaultTimeSignature: song.timeSignature,
            fallbackTempoBPM: song.tempoBPM,
            durationFrames: song.durationFrames,
            sampleRate: song.sampleRate
        )
    }

    /// Tiempos efectivos ordenados en muestras a 48 kHz.
    public var effectiveBeatFrames: [Int64] {
        switch beatGrid.source {
        case .disabled:
            return []
        case .detectedFromClick:
            return beatGrid.beatFrames
        case .manual:
            if !beatGrid.beatFrames.isEmpty {
                return beatGrid.beatFrames
            }
            if let bpm = beatGrid.manualTempoBPM, let first = beatGrid.manualFirstBeatFrame {
                return ClickPulseDetector.makeManualBeatGrid(
                    tempoBPM: bpm,
                    firstBeatFrame: first,
                    durationFrames: durationFrames
                ).beatFrames
            }
            return []
        }
    }

    /// Ajusta `frame` al pulso más cercano si el ajuste al pulso está activado (B3).
    public func snapIfEnabled(_ frame: Int64) -> Int64 {
        let clamped = max(0, min(durationFrames, frame))
        guard beatGrid.snapToBeatEnabled else { return clamped }
        let beats = effectiveBeatFrames
        // Fuera del tramo con click no hay pulso real: respetar el punto elegido en vez de regresarlo al último golpe.
        if beats.count >= 2 {
            let firstHalf = (beats[1] - beats[0]) / 2
            let lastHalf = (beats[beats.count - 1] - beats[beats.count - 2]) / 2
            if clamped < beats[0] - firstHalf || clamped > beats[beats.count - 1] + lastHalf {
                return clamped
            }
        }
        return nearestBeatFrame(to: clamped) ?? clamped
    }

    /// Devuelve el pulso más cercano a `frame`, o `nil` si no hay pulsos disponibles.
    public func nearestBeatFrame(to frame: Int64) -> Int64? {
        let beats = effectiveBeatFrames
        guard !beats.isEmpty else { return nil }
        let idx = nearestBeatIndex(to: frame, in: beats)
        return beats[idx]
    }

    /// Devuelve los tiempos por compás vigentes en `frame` (respetando cambios de compás en marcadores «1», B2).
    public func beatsPerBar(at frame: Int64) -> Int {
        var activeTS = defaultTimeSignature
        for marker in beatGrid.downbeatMarkers where marker.frame <= frame {
            if let ts = marker.timeSignature, ts.isValid {
                activeTS = ts
            }
        }
        return max(1, activeTS.numerator)
    }

    /// Calcula el compás activo vigente en `frame`.
    public func timeSignature(at frame: Int64) -> TimeSignature {
        var activeTS = defaultTimeSignature
        for marker in beatGrid.downbeatMarkers where marker.frame <= frame {
            if let ts = marker.timeSignature, ts.isValid {
                activeTS = ts
            }
        }
        return activeTS
    }

    /// Convierte un desplazamiento en tiempos (`deltaBeats`, positivo o negativo) desde `originFrame`
    /// a una muestra exacta. Si `originFrame` cae sobre el tiempo `k` y `deltaBeats` es entero `-m`,
    /// devuelve exactamente `effectiveBeatFrames[k - m]` (diferencia 0 incluso con cambios de tempo).
    public func frameByOffsettingBeats(from originFrame: Int64, deltaBeats: Double) -> Int64 {
        let beats = effectiveBeatFrames
        if beats.count >= 2 {
            let originPos = fractionalBeatIndex(for: originFrame, in: beats)
            let targetPos = originPos + deltaBeats
            return frame(forFractionalBeatIndex: targetPos, in: beats)
        }

        let bpm = beatGrid.manualTempoBPM ?? fallbackTempoBPM ?? 120.0
        let samplesPerBeat = (60.0 / max(20.0, bpm)) * sampleRate
        return originFrame + Int64((deltaBeats * samplesPerBeat).rounded())
    }

    /// Calcula la muestra de anclaje de una indicación aplicando `leadIn` antes de `targetFrame`.
    public func anchorFrame(forTargetFrame targetFrame: Int64, leadIn: CueLeadIn) -> Int64 {
        switch leadIn {
        case .bars(let bars):
            let bpb = Double(beatsPerBar(at: targetFrame))
            return frameByOffsettingBeats(from: targetFrame, deltaBeats: -(bars * bpb))
        case .beats(let beats):
            return frameByOffsettingBeats(from: targetFrame, deltaBeats: -beats)
        case .seconds(let seconds):
            return targetFrame - Int64((seconds * sampleRate).rounded())
        }
    }

    /// Calcula el número de tiempos (fraccionario) que faltan desde `currentFrame` hasta `targetFrame`.
    public func beatsRemaining(from currentFrame: Int64, to targetFrame: Int64) -> Double? {
        let beats = effectiveBeatFrames
        if beats.count >= 2 {
            let curPos = fractionalBeatIndex(for: currentFrame, in: beats)
            let tgtPos = fractionalBeatIndex(for: targetFrame, in: beats)
            return tgtPos - curPos
        }
        if let bpm = beatGrid.manualTempoBPM ?? fallbackTempoBPM, bpm > 0 {
            let seconds = Double(targetFrame - currentFrame) / sampleRate
            return seconds * bpm / 60.0
        }
        return nil
    }

    /// Devuelve la posición en compás y tiempo solo si el usuario confirmó al menos un «1» del compás (B2).
    public func barBeatPosition(for frame: Int64) -> MusicalBarBeatPosition? {
        guard !beatGrid.downbeatMarkers.isEmpty else { return nil }
        let beats = effectiveBeatFrames
        guard beats.count >= 2 else { return nil }

        let sortedMarkers = beatGrid.downbeatMarkers.sorted { $0.frame < $1.frame }
        let targetBeatIdx = nearestBeatIndex(to: frame, in: beats)

        var currentBar = 1
        var currentTS = sortedMarkers[0].timeSignature ?? defaultTimeSignature
        var segmentStartBeatIdx = nearestBeatIndex(to: sortedMarkers[0].frame, in: beats)

        if targetBeatIdx < segmentStartBeatIdx {
            let bpb = max(1, currentTS.numerator)
            let diff = targetBeatIdx - segmentStartBeatIdx // negativo
            let barsBefore = Int(floor(Double(diff) / Double(bpb)))
            let beatInBar = ((diff % bpb) + bpb) % bpb + 1
            return MusicalBarBeatPosition(
                bar: 1 + barsBefore,
                beat: beatInBar,
                beatsPerBar: bpb,
                beatIndex: targetBeatIdx
            )
        }

        for mIdx in 1..<sortedMarkers.count {
            let nextMarkerBeatIdx = nearestBeatIndex(to: sortedMarkers[mIdx].frame, in: beats)
            if targetBeatIdx < nextMarkerBeatIdx {
                break
            }
            let bpb = max(1, currentTS.numerator)
            let segmentBeats = max(0, nextMarkerBeatIdx - segmentStartBeatIdx)
            let completedBars = max(1, Int((Double(segmentBeats) / Double(bpb)).rounded(.up)))
            currentBar += completedBars
            segmentStartBeatIdx = nextMarkerBeatIdx
            if let nextTS = sortedMarkers[mIdx].timeSignature, nextTS.isValid {
                currentTS = nextTS
            }
        }

        let bpb = max(1, currentTS.numerator)
        let beatsIntoSegment = targetBeatIdx - segmentStartBeatIdx
        let bar = currentBar + (beatsIntoSegment / bpb)
        let beat = (beatsIntoSegment % bpb) + 1
        return MusicalBarBeatPosition(
            bar: bar,
            beat: beat,
            beatsPerBar: bpb,
            beatIndex: targetBeatIdx
        )
    }

    /// Calcula el BPM local instantáneo alrededor de `frame` (útil para mostrar en pantalla con cambios de tempo).
    public func localBPM(at frame: Int64) -> Double? {
        let beats = effectiveBeatFrames
        if beats.count >= 2 {
            let idx = nearestBeatIndex(to: frame, in: beats)
            let dt: Int64
            if idx + 1 < beats.count {
                dt = beats[idx + 1] - beats[idx]
            } else {
                dt = beats[idx] - beats[idx - 1]
            }
            guard dt > 0 else { return nil }
            return 60.0 * sampleRate / Double(dt)
        }
        return beatGrid.manualTempoBPM ?? fallbackTempoBPM
    }

    // MARK: - Internos de índice de tiempo

    private func nearestBeatIndex(to frame: Int64, in beats: [Int64]) -> Int {
        var lo = 0
        var hi = beats.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if beats[mid] < frame {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo > 0 && abs(beats[lo - 1] - frame) <= abs(beats[lo] - frame) {
            return lo - 1
        }
        return lo
    }

    private func fractionalBeatIndex(for frame: Int64, in beats: [Int64]) -> Double {
        if frame <= beats[0] {
            let firstStep = Double(max(1, beats[1] - beats[0]))
            return Double(frame - beats[0]) / firstStep
        }
        if frame >= beats[beats.count - 1] {
            let lastStep = Double(max(1, beats[beats.count - 1] - beats[beats.count - 2]))
            return Double(beats.count - 1) + Double(frame - beats[beats.count - 1]) / lastStep
        }

        // Búsqueda binaria del intervalo [beats[lo], beats[lo + 1]]
        var lo = 0
        var hi = beats.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if beats[mid] <= frame {
                lo = mid
            } else {
                hi = mid
            }
        }
        if beats[lo] == frame { return Double(lo) }
        if beats[hi] == frame { return Double(hi) }
        let span = Double(max(1, beats[hi] - beats[lo]))
        return Double(lo) + Double(frame - beats[lo]) / span
    }

    private func frame(forFractionalBeatIndex pos: Double, in beats: [Int64]) -> Int64 {
        if pos <= 0.0 {
            let firstStep = Double(max(1, beats[1] - beats[0]))
            return beats[0] + Int64((pos * firstStep).rounded())
        }
        let maxIdx = Double(beats.count - 1)
        if pos >= maxIdx {
            let lastStep = Double(max(1, beats[beats.count - 1] - beats[beats.count - 2]))
            return beats[beats.count - 1] + Int64(((pos - maxIdx) * lastStep).rounded())
        }
        let rounded = pos.rounded()
        if abs(pos - rounded) < 1e-6 {
            return beats[Int(rounded)]
        }
        let lo = Int(floor(pos))
        let hi = min(beats.count - 1, lo + 1)
        let frac = pos - Double(lo)
        let span = Double(beats[hi] - beats[lo])
        return beats[lo] + Int64((frac * span).rounded())
    }
}
