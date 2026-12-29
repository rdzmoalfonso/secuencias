import Accelerate
import Foundation

/// Detector de pulso y subdivisiones sobre la pista de click sin suponer tempo constante (B1–B3).
/// - Analiza el audio WAV 48 kHz en streaming sin cargar el archivo completo en RAM.
/// - Soporta cambios de tempo, golpes faltantes y subdivisiones con alternancia de dos tonos (p. ej. 416.67 ms -> 72 BPM o 144 BPM).
/// - Nunca adivina el tiempo «1» del compás: deja `downbeatMarkers` vacío hasta que el usuario lo confirme.
public enum ClickPulseDetector {
    private struct RawHit {
        let frame: Int64
        let peakAmplitude: Float
        let spectralCentroidHz: Double
    }

    private struct GapFilledHit {
        let frame: Int64
        let isDetected: Bool
        let detectedIndex: Int?
    }

    /// Analiza la pista de click de forma síncrona (llamar siempre fuera del hilo principal).
    public static func analyzeClickTrack(
        at wavURL: URL,
        clickTrackID: UUID? = nil,
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        timeSignature: TimeSignature? = nil,
        tempoBPM: Double? = nil
    ) throws -> SongBeatGrid {
        let meta = try CueAudioIO.inspectWAVHeader(at: wavURL)
        guard meta.frameCount > 0 else {
            return SongBeatGrid(
                source: .detectedFromClick,
                clickTrackID: clickTrackID,
                confidence: 0.0
            )
        }
        let audioHash = try? CueAudioIO.sha256Hex(of: wavURL)
        let rawHits = try detectRawHitsStreaming(url: wavURL, meta: meta)

        guard rawHits.count >= 4 else {
            return SongBeatGrid(
                source: .detectedFromClick,
                clickTrackID: clickTrackID,
                detectedOnsetsFrames: rawHits.map(\.frame),
                detectedAccentFlags: Array(repeating: false, count: rawHits.count),
                gapFilledOnsetsFrames: rawHits.map(\.frame),
                subdivisionMode: .everyHitIsBeat,
                subdivisionProposal: nil,
                downbeatMarkers: [],
                snapToBeatEnabled: true,
                beatFrames: rawHits.map(\.frame),
                confidence: 0.0,
                analysisAudioHash: audioHash
            )
        }

        // 1) Rellenar golpes faltantes respetando cambios de tempo locales (B1).
        let gapFilled = fillMissingHits(rawHits: rawHits)
        let gapFilledFrames = gapFilled.map(\.frame)

        // 2) Evaluar confianza local (consistencia entre intervalos consecutivos, permitiendo cambios de tempo).
        let confidence = computeLocalConsistencyConfidence(frames: gapFilledFrames)

        // 3) Detectar alternancia de dos tonos o ritmo rápido para proponer subdivisión (B2).
        let (proposal, accentFlags) = analyzeSubdivisionAndToneAlternation(
            rawHits: rawHits,
            gapFilled: gapFilled,
            sampleRate: sampleRate
        )

        var initialMode = proposal?.recommendedMode ?? .everyHitIsBeat
        if let proposal {
            if let tempoBPM, tempoBPM > 0 {
                // El tempo escrito en la canción decide si cada golpe es un tiempo o media parte.
                let asBeat = abs(log(tempoBPM / proposal.rawHitBPM)), asHalf = abs(log(tempoBPM / proposal.proposedBeatBPM))
                if asBeat < asHalf { initialMode = .everyHitIsBeat }
            } else if !proposal.hasAlternatingTones, let timeSignature,
                      isAccentPeriod(timeSignature.numerator, rawHits: rawHits, gapFilled: gapFilled) {
                // El acento vuelve cada compás exacto de golpes: cada golpe es un tiempo.
                initialMode = .everyHitIsBeat
            }
        }
        let resolvedBeats = extractBeatFrames(from: gapFilledFrames, mode: initialMode)

        return SongBeatGrid(
            source: .detectedFromClick,
            clickTrackID: clickTrackID,
            detectedOnsetsFrames: rawHits.map(\.frame),
            detectedAccentFlags: accentFlags,
            gapFilledOnsetsFrames: gapFilledFrames,
            subdivisionMode: initialMode,
            subdivisionProposal: proposal,
            downbeatMarkers: [], // B2: nunca adivinar el «1» sin confirmación del usuario.
            manualTempoBPM: nil,
            manualFirstBeatFrame: nil,
            snapToBeatEnabled: true,
            beatFrames: resolvedBeats,
            confidence: confidence,
            analysisAudioHash: audioHash
        )
    }

    /// Analiza una pista de click fuera del hilo principal.
    public static func analyzeClickTrackAsync(
        at wavURL: URL,
        clickTrackID: UUID? = nil,
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        timeSignature: TimeSignature? = nil,
        tempoBPM: Double? = nil
    ) async throws -> SongBeatGrid {
        try await Task.detached(priority: .userInitiated) {
            try analyzeClickTrack(
                at: wavURL, clickTrackID: clickTrackID, sampleRate: sampleRate,
                timeSignature: timeSignature, tempoBPM: tempoBPM
            )
        }.value
    }

    /// Reaplica la elección de subdivisión del usuario sin volver a leer el archivo de audio (B2).
    public static func applyingSubdivision(
        _ mode: ClickSubdivisionMode,
        to grid: SongBeatGrid
    ) -> SongBeatGrid {
        var updated = grid
        updated.subdivisionMode = mode
        if updated.source == .detectedFromClick {
            let base = updated.gapFilledOnsetsFrames.isEmpty ? updated.detectedOnsetsFrames : updated.gapFilledOnsetsFrames
            updated.beatFrames = extractBeatFrames(from: base, mode: mode)
        }
        return updated
    }

    /// Construye un mapa de pulso manual a partir de tempo (BPM) y primer pulso (B3).
    public static func makeManualBeatGrid(
        tempoBPM: Double,
        firstBeatFrame: Int64,
        durationFrames: Int64,
        confirmFirstBeatAsDownbeat: Bool = true,
        timeSignature: TimeSignature? = nil,
        snapToBeatEnabled: Bool = true
    ) -> SongBeatGrid {
        let clampedBPM = max(20.0, min(350.0, tempoBPM))
        let clampedFirst = max(0, min(durationFrames, firstBeatFrame))
        let samplesPerBeat = LibraryAudioFormat.sampleRate * 60.0 / clampedBPM

        var beats: [Int64] = []
        // Generar hacia atrás hasta >= 0
        var backStep = -1
        while true {
            let candidate = Int64((Double(clampedFirst) + Double(backStep) * samplesPerBeat).rounded())
            if candidate < 0 { break }
            beats.append(candidate)
            backStep -= 1
        }
        beats.reverse()
        // Generar hacia adelante desde el primer pulso hasta durationFrames
        var fwdStep = 0
        while true {
            let candidate = Int64((Double(clampedFirst) + Double(fwdStep) * samplesPerBeat).rounded())
            if candidate > durationFrames { break }
            beats.append(candidate)
            fwdStep += 1
        }

        let markers: [DownbeatMarker] = confirmFirstBeatAsDownbeat
            ? [DownbeatMarker(frame: clampedFirst, timeSignature: timeSignature)]
            : []

        return SongBeatGrid(
            source: .manual,
            clickTrackID: nil,
            detectedOnsetsFrames: [],
            detectedAccentFlags: [],
            gapFilledOnsetsFrames: [],
            subdivisionMode: .everyHitIsBeat,
            subdivisionProposal: nil,
            downbeatMarkers: markers,
            manualTempoBPM: clampedBPM,
            manualFirstBeatFrame: clampedFirst,
            snapToBeatEnabled: snapToBeatEnabled,
            beatFrames: beats,
            confidence: 1.0,
            analysisAudioHash: nil
        )
    }

    /// Extrae los tiempos desde la lista de golpes rellenada aplicando la subdivisión seleccionada.
    public static func extractBeatFrames(from onsets: [Int64], mode: ClickSubdivisionMode) -> [Int64] {
        guard !onsets.isEmpty else { return [] }
        let divisor = mode.divisor
        let phase = mode.phaseOffset
        if divisor <= 1 {
            return onsets
        }
        var result: [Int64] = []
        result.reserveCapacity(onsets.count / divisor + 1)
        for i in onsets.indices where (i % divisor) == phase {
            result.append(onsets[i])
        }
        return result
    }

    // MARK: - Paso 1: Detección streaming de golpes y características espectrales

    private static func detectRawHitsStreaming(
        url: URL,
        meta: CueAudioIO.WAVMetadata
    ) throws -> [RawHit] {
        guard (meta.audioFormat == 3 && meta.bitsPerSample == 32)
            || (meta.audioFormat == 1 && meta.bitsPerSample == 16) else {
            // Respaldo genérico vía Core Audio si no es WAV directo.
            let samples = try CueAudioIO.readMonoFloat48k(from: url)
            return detectRawHitsFromMonoBuffer(samples, sampleRate: LibraryAudioFormat.sampleRate)
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(meta.dataOffset))

        let channels = max(1, meta.channelCount)
        let isFloat32 = (meta.audioFormat == 3 && meta.bitsPerSample == 32)
        let bytesPerSample = isFloat32 ? 4 : 2
        let bytesPerFrame = channels * bytesPerSample
        let totalFrames = Int(meta.frameCount)
        let hopFrames = 64 // 1.333 ms a 48 kHz
        let hopCount = (totalFrames + hopFrames - 1) / hopFrames

        var hopPeaks = [Float](repeating: 0, count: hopCount)
        let chunkFrames = 16_384
        var frameCursor = 0

        while frameCursor < totalFrames {
            let framesToRead = min(chunkFrames, totalFrames - frameCursor)
            guard let chunk = try handle.read(upToCount: framesToRead * bytesPerFrame), !chunk.isEmpty else {
                break
            }
            let actualFrames = chunk.count / bytesPerFrame
            if actualFrames == 0 { break }

            chunk.withUnsafeBytes { raw in
                if isFloat32 {
                    let floats = raw.bindMemory(to: Float.self)
                    for f in 0..<actualFrames {
                        var mono: Float = 0
                        for ch in 0..<channels {
                            let s = floats[f * channels + ch]
                            if s.isFinite { mono += abs(s) }
                        }
                        mono /= Float(channels)
                        let hopIdx = (frameCursor + f) / hopFrames
                        if hopIdx < hopPeaks.count && mono > hopPeaks[hopIdx] {
                            hopPeaks[hopIdx] = mono
                        }
                    }
                } else {
                    let ints = raw.bindMemory(to: Int16.self)
                    let scale: Float = 1.0 / 32768.0
                    for f in 0..<actualFrames {
                        var mono: Float = 0
                        for ch in 0..<channels {
                            mono += abs(Float(Int16(littleEndian: ints[f * channels + ch])) * scale)
                        }
                        mono /= Float(channels)
                        let hopIdx = (frameCursor + f) / hopFrames
                        if hopIdx < hopPeaks.count && mono > hopPeaks[hopIdx] {
                            hopPeaks[hopIdx] = mono
                        }
                    }
                }
            }
            frameCursor += actualFrames
        }

        let candidateHops = pickOnsetCandidateHops(hopPeaks: hopPeaks, hopFrames: hopFrames, sampleRate: meta.sampleRate)
        guard !candidateHops.isEmpty else { return [] }

        // Paso 2: Refinar cada candidato al flanco de subida exacto y medir su centroide espectral.
        let preFrames = 256
        let postFrames = 1_280
        let windowFrames = preFrames + postFrames
        var snippet = [Float](repeating: 0, count: windowFrames)
        var hits: [RawHit] = []
        hits.reserveCapacity(candidateHops.count)
        let minRefractoryFrames = Int64((0.115 * meta.sampleRate).rounded())

        for hopIdx in candidateHops {
            let approxFrame = hopIdx * hopFrames
            let readStart = max(0, approxFrame - preFrames)
            let readCount = min(windowFrames, totalFrames - readStart)
            guard readCount > 16 else { continue }

            let byteOffset = UInt64(meta.dataOffset) + UInt64(readStart) * UInt64(bytesPerFrame)
            try handle.seek(toOffset: byteOffset)
            guard let data = try handle.read(upToCount: readCount * bytesPerFrame), !data.isEmpty else {
                continue
            }
            let actual = min(readCount, data.count / bytesPerFrame)
            guard actual > 16 else { continue }

            data.withUnsafeBytes { raw in
                if isFloat32 {
                    let floats = raw.bindMemory(to: Float.self)
                    for f in 0..<actual {
                        var sum: Float = 0
                        for ch in 0..<channels {
                            let s = floats[f * channels + ch]
                            if s.isFinite { sum += s }
                        }
                        snippet[f] = sum / Float(channels)
                    }
                } else {
                    let ints = raw.bindMemory(to: Int16.self)
                    let scale: Float = 1.0 / 32768.0
                    for f in 0..<actual {
                        var sum: Float = 0
                        for ch in 0..<channels {
                            sum += Float(Int16(littleEndian: ints[f * channels + ch])) * scale
                        }
                        snippet[f] = sum / Float(channels)
                    }
                }
            }
            if actual < windowFrames {
                for i in actual..<windowFrames { snippet[i] = 0 }
            }

            if let refined = refineHit(
                snippet: snippet,
                validCount: actual,
                snippetStartFrame: Int64(readStart),
                approxLocalOffset: approxFrame - readStart,
                sampleRate: meta.sampleRate
            ) {
                if let last = hits.last, refined.frame - last.frame < minRefractoryFrames {
                    continue
                }
                let scaledFrame: Int64
                if abs(meta.sampleRate - LibraryAudioFormat.sampleRate) <= 1.0 {
                    scaledFrame = refined.frame
                } else {
                    scaledFrame = Int64((Double(refined.frame) * LibraryAudioFormat.sampleRate / meta.sampleRate).rounded())
                }
                hits.append(RawHit(
                    frame: scaledFrame,
                    peakAmplitude: refined.peakAmplitude,
                    spectralCentroidHz: refined.spectralCentroidHz
                ))
            }
        }

        return hits
    }

    private static func detectRawHitsFromMonoBuffer(_ samples: [Float], sampleRate: Double) -> [RawHit] {
        let hopFrames = 64
        let hopCount = (samples.count + hopFrames - 1) / hopFrames
        var hopPeaks = [Float](repeating: 0, count: hopCount)
        for i in samples.indices {
            let v = abs(samples[i])
            let h = i / hopFrames
            if v > hopPeaks[h] { hopPeaks[h] = v }
        }
        let candidateHops = pickOnsetCandidateHops(hopPeaks: hopPeaks, hopFrames: hopFrames, sampleRate: sampleRate)
        let preFrames = 256
        let postFrames = 1_280
        let windowFrames = preFrames + postFrames
        var snippet = [Float](repeating: 0, count: windowFrames)
        var hits: [RawHit] = []
        let minRefractoryFrames = Int64((0.115 * sampleRate).rounded())

        for hopIdx in candidateHops {
            let approxFrame = hopIdx * hopFrames
            let readStart = max(0, approxFrame - preFrames)
            let actual = min(windowFrames, samples.count - readStart)
            guard actual > 16 else { continue }
            for i in 0..<actual { snippet[i] = samples[readStart + i] }
            if actual < windowFrames {
                for i in actual..<windowFrames { snippet[i] = 0 }
            }
            if let refined = refineHit(
                snippet: snippet,
                validCount: actual,
                snippetStartFrame: Int64(readStart),
                approxLocalOffset: approxFrame - readStart,
                sampleRate: sampleRate
            ) {
                if let last = hits.last, refined.frame - last.frame < minRefractoryFrames {
                    continue
                }
                hits.append(refined)
            }
        }
        return hits
    }

    private static func pickOnsetCandidateHops(
        hopPeaks: [Float],
        hopFrames: Int,
        sampleRate: Double
    ) -> [Int] {
        guard !hopPeaks.isEmpty else { return [] }
        let globalMax = hopPeaks.max() ?? 0
        guard globalMax >= 0.01 else { return [] }

        // Calcular piso de ruido usando el percentil 50 (la mayoría del click es silencio entre golpes).
        let sortedPeaks = hopPeaks.sorted()
        let medianPeak = sortedPeaks[sortedPeaks.count / 2]
        let baseThreshold = max(0.012, max(medianPeak * 6.0, globalMax * 0.14))

        // Refractario de 120 ms (hasta ~500 golpes/minuto = corcheas a 250 BPM).
        let refractoryHops = max(1, Int((0.120 * sampleRate / Double(hopFrames)).rounded()))
        let quietPreWindow = max(1, Int((0.025 * sampleRate / Double(hopFrames)).rounded()))

        var candidates: [Int] = []
        var lastAcceptedHop = -refractoryHops - 1

        var i = 0
        while i < hopPeaks.count {
            let v = hopPeaks[i]
            if v >= baseThreshold && (i - lastAcceptedHop) >= refractoryHops {
                // Verificar que sea un ataque nuevo (el bloque anterior estaba por debajo o subiendo claramente).
                let prev = i > 0 ? hopPeaks[i - 1] : 0
                let preMin: Float = {
                    let start = max(0, i - quietPreWindow)
                    var m = v
                    for j in start..<i { m = min(m, hopPeaks[j]) }
                    return m
                }()
                if i == 0 || prev < baseThreshold || v > preMin * 1.8 {
                    candidates.append(i)
                    lastAcceptedHop = i
                    i += refractoryHops
                    continue
                }
            }
            i += 1
        }
        return candidates
    }

    private static func refineHit(
        snippet: [Float],
        validCount: Int,
        snippetStartFrame: Int64,
        approxLocalOffset: Int,
        sampleRate: Double
    ) -> RawHit? {
        let searchStart = max(0, approxLocalOffset - 96)
        let searchEnd = min(validCount, approxLocalOffset + 480)
        guard searchEnd > searchStart else { return nil }

        var localPeak: Float = 0
        var peakIndex = searchStart
        for i in searchStart..<searchEnd {
            let a = abs(snippet[i])
            if a > localPeak {
                localPeak = a
                peakIndex = i
            }
        }
        guard localPeak >= 0.01 else { return nil }

        // Buscar el primer flanco de subida >= 18% del pico dentro de los 256 samples previos al pico.
        let onsetScanStart = max(0, peakIndex - 256)
        let threshold = max(0.008, localPeak * 0.18)
        var onsetLocal = peakIndex
        for i in onsetScanStart...peakIndex {
            if abs(snippet[i]) >= threshold {
                onsetLocal = i
                break
            }
        }

        // Centroide espectral sobre hasta 1024 muestras desde el ataque usando vDSP FFT.
        let centroidHz = spectralCentroidHz(
            samples: snippet,
            startOffset: onsetLocal,
            validCount: validCount,
            sampleRate: sampleRate
        )

        return RawHit(
            frame: snippetStartFrame + Int64(onsetLocal),
            peakAmplitude: localPeak,
            spectralCentroidHz: centroidHz
        )
    }

    private static func spectralCentroidHz(
        samples: [Float],
        startOffset: Int,
        validCount: Int,
        sampleRate: Double
    ) -> Double {
        let fftSize = 1024
        let log2n = vDSP_Length(10)
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return 0
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var windowed = [Float](repeating: 0, count: fftSize)
        let available = min(fftSize, max(0, validCount - startOffset))
        guard available >= 32 else { return 0 }

        // Ventana de Hann para evitar fugas espectrales.
        let denom = Float(max(1, available - 1))
        for i in 0..<available {
            let w = 0.5 * (1.0 - cosf(2.0 * Float.pi * Float(i) / denom))
            windowed[i] = samples[startOffset + i] * w
        }

        let halfN = fftSize / 2
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)

        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBufferPointer { wBuf in
                    wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }

        let binHz = sampleRate / Double(fftSize)
        var weightedSum = 0.0
        var magSum = 0.0
        // Ignorar DC (bin 0) y frecuencias muy bajas (< 90 Hz).
        for bin in 2..<halfN {
            let mag = hypot(Double(realp[bin]), Double(imagp[bin]))
            let freq = Double(bin) * binHz
            weightedSum += freq * mag
            magSum += mag
        }
        guard magSum > 1e-9 else { return 0 }
        return weightedSum / magSum
    }

    // MARK: - Paso 2: Relleno de golpes faltantes con soporte de cambio de tempo (B1)

    private static func fillMissingHits(rawHits: [RawHit]) -> [GapFilledHit] {
        guard rawHits.count >= 2 else {
            return rawHits.enumerated().map { GapFilledHit(frame: $0.element.frame, isDetected: true, detectedIndex: $0.offset) }
        }

        let rawIntervals: [Double] = (0..<(rawHits.count - 1)).map { Double(rawHits[$0 + 1].frame - rawHits[$0].frame) }

        /// Estima el paso local (IOI) alrededor de `idx` ignorando saltos grandes (golpes faltantes).
        func localStepEstimate(around idx: Int, preferSide: Int = 0) -> Double {
            let range: ClosedRange<Int>
            if preferSide < 0 {
                range = max(0, idx - 5)...max(0, idx - 1)
            } else if preferSide > 0 {
                range = min(rawIntervals.count - 1, idx + 1)...min(rawIntervals.count - 1, idx + 5)
            } else {
                range = max(0, idx - 4)...min(rawIntervals.count - 1, idx + 4)
            }
            var window = Array(rawIntervals[range]).filter { $0 > 0 }
            if window.isEmpty { return rawIntervals[idx] }
            window.sort()
            // Tomar los intervalos más cortos (cuartil inferior..mediana) para evitar que varios huecos sesguen la mediana.
            let baseRef = window[window.count / 4]
            let inliers = window.filter { $0 <= baseRef * 1.45 }
            if !inliers.isEmpty {
                return inliers[inliers.count / 2]
            }
            return window[window.count / 2]
        }

        var result: [GapFilledHit] = [
            GapFilledHit(frame: rawHits[0].frame, isDetected: true, detectedIndex: 0)
        ]

        for i in 0..<(rawHits.count - 1) {
            let t0 = rawHits[i].frame
            let t1 = rawHits[i + 1].frame
            let dt = Double(t1 - t0)

            let stepBefore = i > 0 ? localStepEstimate(around: i, preferSide: -1) : localStepEstimate(around: i, preferSide: 1)
            let stepAfter = (i + 1 < rawIntervals.count) ? localStepEstimate(around: i, preferSide: 1) : stepBefore
            let avgStep = 0.5 * (stepBefore + stepAfter)

            if avgStep > 0 && dt > avgStep * 1.55 {
                let k = Int((dt / avgStep).rounded())
                if k >= 2 && k <= 64 {
                    let meanSubStep = dt / Double(k)
                    let minRef = min(stepBefore, stepAfter)
                    let maxRef = max(stepBefore, stepAfter)
                    // Verificar que la subdivisión del hueco sea coherente con los pasos locales vecinos.
                    if meanSubStep >= minRef * 0.72 && meanSubStep <= maxRef * 1.28 {
                        // Interpolación lineal de paso entre `stepBefore` y `stepAfter` para manejar cambios de tempo durante el hueco.
                        var weights: [Double] = []
                        weights.reserveCapacity(k)
                        for s in 0..<k {
                            let frac = k > 1 ? Double(s) / Double(k - 1) : 0.5
                            weights.append(stepBefore + (stepAfter - stepBefore) * frac)
                        }
                        let weightSum = weights.reduce(0, +)
                        var accum = 0.0
                        for s in 0..<(k - 1) {
                            accum += weights[s] / weightSum * dt
                            let interpFrame = t0 + Int64(accum.rounded())
                            result.append(GapFilledHit(frame: interpFrame, isDetected: false, detectedIndex: nil))
                        }
                    }
                }
            }

            result.append(GapFilledHit(frame: t1, isDetected: true, detectedIndex: i + 1))
        }

        return result
    }

    private static func computeLocalConsistencyConfidence(frames: [Int64]) -> Double {
        guard frames.count >= 4 else { return 0.0 }
        let intervals = (0..<(frames.count - 1)).map { Double(frames[$0 + 1] - frames[$0]) }
        var consistentPairs = 0
        var totalPairs = 0
        for i in 1..<intervals.count {
            let a = intervals[i - 1]
            let b = intervals[i]
            guard a > 0, b > 0 else { continue }
            totalPairs += 1
            let ratio = max(a, b) / min(a, b)
            // Tolerar hasta 12% de cambio entre dos pulsos adyacentes (cubre acelerandos y cambios de tempo).
            if ratio <= 1.12 {
                consistentPairs += 1
            }
        }
        guard totalPairs > 0 else { return 0.0 }
        return Double(consistentPairs) / Double(totalPairs)
    }

    // MARK: - Paso 3: Alternancia de dos tonos y propuesta de subdivisión (B2)

    /// Indica si un golpe distinto (por tono o por fuerza) se repite cada `period` golpes.
    private static func isAccentPeriod(_ period: Int, rawHits: [RawHit], gapFilled: [GapFilledHit]) -> Bool {
        guard period >= 2, gapFilled.count >= period * 3 else { return false }
        func isDistinct(_ value: (RawHit) -> Double, minRatio: Double) -> Bool {
            (0..<period).contains { phase in
                var accented: [Double] = [], others: [Double] = []
                for (i, entry) in gapFilled.enumerated() {
                    guard entry.isDetected, let raw = entry.detectedIndex else { continue }
                    if i % period == phase { accented.append(value(rawHits[raw])) } else { others.append(value(rawHits[raw])) }
                }
                guard accented.count >= 3, others.count >= 3 else { return false }
                accented.sort(); others.sort()
                // Se toleran unos pocos golpes raros en los extremos.
                let lowAccent = accented[accented.count / 10], highOther = others[others.count - 1 - others.count / 10]
                return lowAccent > highOther * minRatio
            }
        }
        return isDistinct({ $0.spectralCentroidHz }, minRatio: 1.12) || isDistinct({ Double($0.peakAmplitude) }, minRatio: 1.25)
    }

    private static func analyzeSubdivisionAndToneAlternation(
        rawHits: [RawHit],
        gapFilled: [GapFilledHit],
        sampleRate: Double
    ) -> (ClickSubdivisionProposal?, [Bool]) {
        var accentFlags = Array(repeating: false, count: rawHits.count)
        guard gapFilled.count >= 6 else { return (nil, accentFlags) }

        let intervals = (0..<(gapFilled.count - 1)).map { Double(gapFilled[$0 + 1].frame - gapFilled[$0].frame) }.sorted()
        let medianIOIFrames = intervals[intervals.count / 2]
        guard medianIOIFrames > 0 else { return (nil, accentFlags) }

        let rawIntervalMs = (medianIOIFrames / sampleRate) * 1000.0
        let rawHitBPM = 60_000.0 / rawIntervalMs

        var evenFreqs: [Double] = []
        var oddFreqs: [Double] = []
        var evenAmps: [Double] = []
        var oddAmps: [Double] = []

        for (filledIdx, entry) in gapFilled.enumerated() {
            guard entry.isDetected, let rawIdx = entry.detectedIndex else { continue }
            let hit = rawHits[rawIdx]
            if filledIdx % 2 == 0 {
                evenFreqs.append(hit.spectralCentroidHz)
                evenAmps.append(Double(hit.peakAmplitude))
            } else {
                oddFreqs.append(hit.spectralCentroidHz)
                oddAmps.append(Double(hit.peakAmplitude))
            }
        }

        func meanAndStd(_ values: [Double]) -> (mean: Double, std: Double) {
            guard !values.isEmpty else { return (0, 0) }
            let mean = values.reduce(0, +) / Double(values.count)
            let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
            return (mean, sqrt(variance))
        }

        let evenF = meanAndStd(evenFreqs)
        let oddF = meanAndStd(oddFreqs)
        let evenA = meanAndStd(evenAmps)
        let oddA = meanAndStd(oddAmps)

        let freqRatio = max(evenF.mean, oddF.mean) / max(1.0, min(evenF.mean, oddF.mean))
        let freqSeparation = abs(evenF.mean - oddF.mean)
        let distinctByTone = evenFreqs.count >= 3
            && oddFreqs.count >= 3
            && freqRatio >= 1.12
            && freqSeparation > 1.5 * (evenF.std + oddF.std + 12.0)

        let ampRatio = max(evenA.mean, oddA.mean) / max(1e-4, min(evenA.mean, oddA.mean))
        let ampSeparation = abs(evenA.mean - oddA.mean)
        let distinctByAmp = evenAmps.count >= 3
            && oddAmps.count >= 3
            && ampRatio >= 1.25
            && ampSeparation > 1.5 * (evenA.std + oddA.std + 0.01)

        let hasAlternatingTones = distinctByTone || distinctByAmp
        let accentedIsEven: Bool
        if distinctByTone {
            accentedIsEven = evenF.mean >= oddF.mean
        } else {
            accentedIsEven = evenA.mean >= oddA.mean
        }

        if hasAlternatingTones {
            for (filledIdx, entry) in gapFilled.enumerated() {
                guard entry.isDetected, let rawIdx = entry.detectedIndex else { continue }
                let isEven = (filledIdx % 2 == 0)
                accentFlags[rawIdx] = (isEven == accentedIsEven)
            }
        }

        // Proponer subdivisión cuando alternan dos tonos (caso real: 416.67 ms -> 72 BPM con corcheas vs 144 BPM)
        // o cuando el ritmo crudo de golpes supera 135 BPM.
        if hasAlternatingTones || rawHitBPM >= 135.0 {
            let proposedBPM = rawHitBPM / 2.0
            let proposedMs = rawIntervalMs * 2.0
            let mode: ClickSubdivisionMode = hasAlternatingTones
                ? (accentedIsEven ? .everySecondHitStartingEven : .everySecondHitStartingOdd)
                : .everySecondHitStartingEven

            let rawBPMStr = String(format: "%.1f", rawHitBPM)
            let halfBPMStr = String(format: "%.1f", proposedBPM)
            let rawMsStr = String(format: "%.2f", rawIntervalMs)
            let halfMsStr = String(format: "%.2f", proposedMs)

            let explanation: String
            if hasAlternatingTones {
                explanation = "Se detectaron golpes cada \(rawMsStr) ms que alternan dos tonos (sin acento distinto en el «1»). Opción sugerida: \(halfBPMStr) BPM (pulso cada \(halfMsStr) ms, click en corcheas); también puedes elegir \(rawBPMStr) BPM o invertir qué golpe es el tiempo. Marca un golpe como «1» del compás para confirmar."
            } else {
                explanation = "Se detectaron golpes parejos cada \(rawMsStr) ms (\(rawBPMStr) BPM). Si el click marca corcheas, la canción va a \(halfBPMStr) BPM (pulso cada \(halfMsStr) ms). Elige si cada golpe es tiempo o subdivisión y marca un golpe como «1» del compás."
            }

            let proposal = ClickSubdivisionProposal(
                rawHitBPM: rawHitBPM,
                proposedBeatBPM: proposedBPM,
                rawIntervalMs: rawIntervalMs,
                proposedBeatIntervalMs: proposedMs,
                recommendedMode: mode,
                hasAlternatingTones: hasAlternatingTones,
                accentedIsEven: accentedIsEven,
                explanationES: explanation
            )
            return (proposal, accentFlags)
        }

        return (nil, accentFlags)
    }
}
