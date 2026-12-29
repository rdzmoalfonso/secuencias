import Darwin
import Foundation

// MARK: - Planificación y avisos de indicaciones (A4, A5, C2, C3, C5)

/// Clip de voz programado en una posición exacta en muestras para mezclarse en la pista de indicaciones.
public struct ScheduledCueClip: Equatable, Sendable, Identifiable {
    public var id: String { "\(cueID.uuidString):\(isCountInNumber ? "n" : "p"):\(anchorFrame)" }
    public let cueID: UUID
    public let label: String
    public let asset: ResolvedVoiceAsset
    /// Muestra objetivo donde debe caer `startFrame + golpe_ms` (diferencia 0, I1).
    public let anchorFrame: Int64
    /// Muestra donde empieza el archivo de voz (`anchorFrame - golpeFrames`).
    public let startFrame: Int64
    /// Muestra final del archivo de voz (`startFrame + asset.durationFrames`).
    public let endFrame: Int64
    public let isCountInNumber: Bool

    public init(
        cueID: UUID,
        label: String,
        asset: ResolvedVoiceAsset,
        anchorFrame: Int64,
        startFrame: Int64,
        endFrame: Int64,
        isCountInNumber: Bool
    ) {
        self.cueID = cueID
        self.label = label
        self.asset = asset
        self.anchorFrame = anchorFrame
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.isCountInNumber = isCountInNumber
    }
}

/// Aviso de validación de indicaciones antes o durante el renderizado (A5, C3, C5).
public enum CueScheduleWarning: Equatable, Sendable, Identifiable {
    case startsBeforeSongBeginning(
        cueID: UUID,
        label: String,
        missingMs: Double,
        suggestedLeadIn: CueLeadIn?,
        messageES: String
    )
    case extendsBeyondSongEnd(
        cueID: UUID,
        label: String,
        messageES: String
    )
    case overlapsWithNext(
        firstCueID: UUID,
        firstLabel: String,
        secondCueID: UUID,
        secondLabel: String,
        overlapMs: Double,
        messageES: String
    )
    case missingCustomRecording(
        cueID: UUID,
        phraseName: String,
        messageES: String
    )
    case missingUniversalFile(
        cueID: UUID,
        universalID: String,
        messageES: String
    )

    public var id: String {
        switch self {
        case .startsBeforeSongBeginning(let cid, let lbl, _, _, _):
            return "before:\(cid.uuidString):\(lbl)"
        case .extendsBeyondSongEnd(let cid, let lbl, _):
            return "after:\(cid.uuidString):\(lbl)"
        case .overlapsWithNext(let a, let la, let b, let lb, _, _):
            return "overlap:\(a.uuidString):\(la):\(b.uuidString):\(lb)"
        case .missingCustomRecording(let cid, let name, _):
            return "missingCustom:\(cid.uuidString):\(name)"
        case .missingUniversalFile(let cid, let uid, _):
            return "missingUniv:\(cid.uuidString):\(uid)"
        }
    }

    public var messageES: String {
        switch self {
        case .startsBeforeSongBeginning(_, _, _, _, let msg),
             .extendsBeyondSongEnd(_, _, let msg),
             .overlapsWithNext(_, _, _, _, _, let msg),
             .missingCustomRecording(_, _, let msg),
             .missingUniversalFile(_, _, let msg):
            return msg
        }
    }

    public var primaryCueID: UUID {
        switch self {
        case .startsBeforeSongBeginning(let cid, _, _, _, _),
             .extendsBeyondSongEnd(let cid, _, _),
             .overlapsWithNext(let cid, _, _, _, _, _),
             .missingCustomRecording(let cid, _, _),
             .missingUniversalFile(let cid, _, _):
            return cid
        }
    }
}

/// Plan completo de mezcla para una canción: clips válidos a renderizar, avisos y firma de vigencia.
public struct CueRenderPlan: Equatable, Sendable {
    public let songID: UUID
    public let durationFrames: Int64
    public let scheduledClips: [ScheduledCueClip]
    public let warnings: [CueScheduleWarning]
    /// Firma determinista para detectar si la pista generada en disco quedó vieja (C2).
    public let renderSignature: String

    public init(
        songID: UUID,
        durationFrames: Int64,
        scheduledClips: [ScheduledCueClip],
        warnings: [CueScheduleWarning],
        renderSignature: String
    ) {
        self.songID = songID
        self.durationFrames = durationFrames
        self.scheduledClips = scheduledClips
        self.warnings = warnings
        self.renderSignature = renderSignature
    }

    public var hasWarnings: Bool { !warnings.isEmpty }
}

/// Planificador que traduce `SongCueDocument` en clips alineados exactamente a `golpe_ms`
/// y detecta encimes reales y anticipaciones que no caben antes de la muestra 0 (A3–A5, C3, C5).
public enum CueSchedulePlanner {
    public static func buildPlan(
        for song: Song,
        document: SongCueDocument,
        cueStore: CueStore,
        universalPack: UniversalCuePack?
    ) -> CueRenderPlan {
        let resolver = BeatTimelineResolver(song: song, beatGrid: document.beatGrid)
        var allCandidates: [ScheduledCueClip] = []
        var warnings: [CueScheduleWarning] = []
        var signatureComponents: [String] = [
            "song:\(song.id.uuidString):dur:\(song.durationFrames):ts:\(song.timeSignature.description)",
            "pack:\(universalPack?.catalog.version ?? 0):\(universalPack?.indexHash ?? "none")",
            "grid:\(document.beatGrid.source.rawValue):\(document.beatGrid.subdivisionMode.divisor):\(document.beatGrid.subdivisionMode.phaseOffset):\(document.beatGrid.beatFrames.count)"
        ]
        if let firstBeat = document.beatGrid.beatFrames.first, let lastBeat = document.beatGrid.beatFrames.last {
            signatureComponents.append("beats:\(firstBeat)-\(lastBeat)")
        }
        if let bpm = document.beatGrid.manualTempoBPM {
            signatureComponents.append(String(format: "mbpm:%.4f", bpm))
        }
        if let first = document.beatGrid.manualFirstBeatFrame {
            signatureComponents.append("mfirst:\(first)")
        }

        let sortedCues = document.cues.sorted { $0.targetFrame < $1.targetFrame }
        for cue in sortedCues {
            let bpb = resolver.beatsPerBar(at: cue.targetFrame)
            let phraseAsset = cueStore.resolveVoiceAsset(for: cue.phrase, universalPack: universalPack)

            // 1) Registrar avisos por grabaciones faltantes («Falta grabar», C3) o archivo universal faltante.
            if let asset = phraseAsset {
                if asset.isMissingRecording {
                    warnings.append(.missingCustomRecording(
                        cueID: cue.id,
                        phraseName: asset.displayName,
                        messageES: "Falta grabar la indicación personalizada «\(asset.displayName)» (se verá en pantalla pero no sonará)."
                    ))
                } else if asset.isMissingUniversalFile {
                    if case .universal(let uid) = cue.phrase {
                        warnings.append(.missingUniversalFile(
                            cueID: cue.id,
                            universalID: uid,
                            messageES: "Falta el archivo universal de «\(asset.displayName)»."
                        ))
                    }
                }
            }

            // 2) Calcular muestra de anclaje de la palabra de indicación (si hay).
            var phraseAnchorFrame: Int64?
            if cue.phrase != .countOnly {
                let anchor = resolver.anchorFrame(forTargetFrame: cue.targetFrame, leadIn: cue.leadIn)
                phraseAnchorFrame = anchor
                if let asset = phraseAsset, !asset.isMissingRecording, !asset.isMissingUniversalFile, asset.durationFrames > 0 {
                    let golpeFrames = golpeSampleOffset(golpeMs: asset.golpeMs)
                    let startFrame = anchor - golpeFrames
                    let endFrame = startFrame + asset.durationFrames
                    let clip = ScheduledCueClip(
                        cueID: cue.id,
                        label: asset.displayName,
                        asset: asset,
                        anchorFrame: anchor,
                        startFrame: startFrame,
                        endFrame: endFrame,
                        isCountInNumber: false
                    )
                    if startFrame < 0 {
                        let missingMs = Double(-startFrame) / LibraryAudioFormat.sampleRate * 1000.0
                        let suggested = suggestShorterLeadIn(
                            for: cue,
                            golpeFrames: golpeFrames,
                            resolver: resolver,
                            beatsPerBar: bpb
                        )
                        let suggestionText = suggested.map { " Puedes reducir la anticipación a «\($0.displayNameES)»." } ?? " Mueve el punto más adelante o reduce la anticipación."
                        warnings.append(.startsBeforeSongBeginning(
                            cueID: cue.id,
                            label: asset.displayName,
                            missingMs: missingMs,
                            suggestedLeadIn: suggested,
                            messageES: "La indicación «\(asset.displayName)» no cabe antes del inicio de la canción (faltan \(Int(missingMs.rounded(.up))) ms antes de la muestra 0).\(suggestionText)"
                        ))
                    } else {
                        if endFrame > song.durationFrames {
                            warnings.append(.extendsBeyondSongEnd(
                                cueID: cue.id,
                                label: asset.displayName,
                                messageES: "La indicación «\(asset.displayName)» termina después del final de la canción."
                            ))
                        }
                        allCandidates.append(clip)
                        signatureComponents.append(
                            "clip:\(cue.id.uuidString):p:\(asset.key):\(asset.contentHash ?? "nil"):\(asset.golpeMs):\(startFrame):\(endFrame)"
                        )
                    }
                } else {
                    signatureComponents.append("clip:\(cue.id.uuidString):missing:\(cue.targetFrame)")
                }
            }

            // 3) Programar conteo de 1 o 2 compases antes de `cue.targetFrame` (A4).
            let countBars = cue.countIn.barCount
            if countBars > 0 {
                let totalCountBeats = countBars * bpb
                // Tolerancia de 15 ms para detectar si la palabra cae en el mismo tiempo que el número «1» («Coro, 2, 3, 4»).
                let sameBeatToleranceFrames: Int64 = Int64(0.015 * LibraryAudioFormat.sampleRate)

                for stepFromEnd in stride(from: totalCountBeats, through: 1, by: -1) {
                    let beatAnchor = resolver.frameByOffsettingBeats(
                        from: cue.targetFrame,
                        deltaBeats: -Double(stepFromEnd)
                    )

                    // Si la palabra principal (p. ej. «Coro») cae en este mismo tiempo, reemplaza al número de ese pulso («Coro, 2, 3, 4»).
                    if let pAnchor = phraseAnchorFrame,
                       abs(beatAnchor - pAnchor) <= sameBeatToleranceFrames {
                        continue
                    }

                    let zeroBasedInCount = totalCountBeats - stepFromEnd
                    let numberInBar = (zeroBasedInCount % bpb) + 1
                    let numberID = UniversalCuePreset.numberID(for: numberInBar)
                    let numberAsset = cueStore.resolveUniversalAsset(id: numberID, universalPack: universalPack)

                    if numberAsset.isMissingUniversalFile || numberAsset.durationFrames <= 0 {
                        warnings.append(.missingUniversalFile(
                            cueID: cue.id,
                            universalID: numberID,
                            messageES: "Falta el audio del número «\(numberInBar)» (\(numberID).wav)."
                        ))
                        continue
                    }

                    let golpeFrames = golpeSampleOffset(golpeMs: numberAsset.golpeMs)
                    let startFrame = beatAnchor - golpeFrames
                    let endFrame = startFrame + numberAsset.durationFrames
                    let clipLabel = "\(numberInBar)"

                    if startFrame < 0 {
                        let missingMs = Double(-startFrame) / LibraryAudioFormat.sampleRate * 1000.0
                        let suggested: CueLeadIn? = (countBars > 1) ? .bars(1.0) : .beats(Double(max(0, stepFromEnd - 1)))
                        warnings.append(.startsBeforeSongBeginning(
                            cueID: cue.id,
                            label: "Conteo «\(clipLabel)»",
                            missingMs: missingMs,
                            suggestedLeadIn: suggested,
                            messageES: "El conteo («\(clipLabel)») no cabe antes del inicio de la canción (faltan \(Int(missingMs.rounded(.up))) ms antes de la muestra 0). Reduce el conteo o la anticipación."
                        ))
                    } else {
                        if endFrame > song.durationFrames {
                            warnings.append(.extendsBeyondSongEnd(
                                cueID: cue.id,
                                label: "Conteo «\(clipLabel)»",
                                messageES: "El conteo «\(clipLabel)» excede el final de la canción."
                            ))
                        }
                        let clip = ScheduledCueClip(
                            cueID: cue.id,
                            label: clipLabel,
                            asset: numberAsset,
                            anchorFrame: beatAnchor,
                            startFrame: startFrame,
                            endFrame: endFrame,
                            isCountInNumber: true
                        )
                        allCandidates.append(clip)
                        signatureComponents.append(
                            "clip:\(cue.id.uuidString):n\(numberInBar):\(numberAsset.key):\(numberAsset.contentHash ?? "nil"):\(numberAsset.golpeMs):\(startFrame):\(endFrame)"
                        )
                    }
                }
            }
        }

        // 4) Ordenar clips válidos por inicio real y detectar cualquier encime contando la duración real de cada voz (A5).
        allCandidates.sort { lhs, rhs in
            if lhs.startFrame != rhs.startFrame { return lhs.startFrame < rhs.startFrame }
            return lhs.anchorFrame < rhs.anchorFrame
        }

        if allCandidates.count >= 2 {
            for i in 0..<(allCandidates.count - 1) {
                let first = allCandidates[i]
                let second = allCandidates[i + 1]
                // Un encime corto es solo la cola de la palabra: no estorba ni amerita aviso.
                let isOwnCount = first.cueID == second.cueID && second.isCountInNumber
                let toleratedMs = isOwnCount ? 150.0 : 60.0
                if Double(first.endFrame - second.startFrame) > toleratedMs * LibraryAudioFormat.sampleRate / 1_000 {
                    let overlapFrames = first.endFrame - second.startFrame
                    let overlapMs = Double(overlapFrames) / LibraryAudioFormat.sampleRate * 1000.0
                    let firstName = first.isCountInNumber ? "Conteo «\(first.label)»" : "«\(first.label)»"
                    let secondName = second.isCountInNumber ? "Conteo «\(second.label)»" : "«\(second.label)»"
                    warnings.append(.overlapsWithNext(
                        firstCueID: first.cueID,
                        firstLabel: first.label,
                        secondCueID: second.cueID,
                        secondLabel: second.label,
                        overlapMs: overlapMs,
                        messageES: "\(firstName) se encima con \(secondName) por \(Int(overlapMs.rounded(.up))) ms."
                    ))
                }
            }
        }

        let signature = CueAudioIO.sha256Hex(of: Data(signatureComponents.joined(separator: "\n").utf8))
        return CueRenderPlan(
            songID: song.id,
            durationFrames: song.durationFrames,
            scheduledClips: allCandidates,
            warnings: warnings,
            renderSignature: signature
        )
    }

    /// Calcula el desplazamiento exacto en muestras de `golpe_ms` a 48 kHz.
    public static func golpeSampleOffset(golpeMs: Double) -> Int64 {
        Int64((golpeMs * LibraryAudioFormat.sampleRate / 1000.0).rounded())
    }

    /// Sugiere la mayor anticipación menor que quepa antes de la muestra 0 (A5).
    private static func suggestShorterLeadIn(
        for cue: CueEvent,
        golpeFrames: Int64,
        resolver: BeatTimelineResolver,
        beatsPerBar: Int
    ) -> CueLeadIn? {
        let candidates: [CueLeadIn]
        switch cue.leadIn {
        case .bars(let b):
            var list: [CueLeadIn] = []
            if b > 1.0 { list.append(.bars(1.0)) }
            for beatCount in stride(from: max(0, beatsPerBar - 1), through: 1, by: -1) {
                list.append(.beats(Double(beatCount)))
            }
            list.append(.bars(0))
            candidates = list
        case .beats(let b):
            var list: [CueLeadIn] = []
            let maxInt = max(0, Int(floor(b - 0.01)))
            for beatCount in stride(from: maxInt, through: 1, by: -1) {
                list.append(.beats(Double(beatCount)))
            }
            list.append(.beats(0))
            candidates = list
        case .seconds(let s):
            let maxFittingSec = max(0.0, Double(cue.targetFrame - golpeFrames) / LibraryAudioFormat.sampleRate)
            if maxFittingSec < s {
                candidates = [.seconds((maxFittingSec * 10.0).rounded(.down) / 10.0), .seconds(0)]
            } else {
                candidates = [.seconds(0)]
            }
        }

        for option in candidates {
            let anchor = resolver.anchorFrame(forTargetFrame: cue.targetFrame, leadIn: option)
            if anchor - golpeFrames >= 0 {
                return option
            }
        }
        return nil
    }
}

// MARK: - Generador atómico de pista de indicaciones PCM Float32 48 kHz (D1, D2, C2, C5)

public struct CueRenderResult: Equatable, Sendable {
    public let plan: CueRenderPlan
    public let trackURL: URL
    public let relativePath: String
    public let renderedFrames: Int64
    public let peakLevel: Float

    public init(
        plan: CueRenderPlan,
        trackURL: URL,
        relativePath: String,
        renderedFrames: Int64,
        peakLevel: Float
    ) {
        self.plan = plan
        self.trackURL = trackURL
        self.relativePath = relativePath
        self.renderedFrames = renderedFrames
        self.peakLevel = peakLevel
    }
}

/// Genera fuera del hilo principal la pista `indicaciones.wav` (mono, PCM Float32 48 kHz)
/// del largo exacto de la canción, con escritura atómica (`temp` + `fsync` + `rename`) (D1, D2).
public enum CueTrackRenderer {
    /// Verifica si la pista de indicaciones de una canción quedó desactualizada (por cambio de audios universales,
    /// versión del índice, grabaciones propias o edición de indicaciones) (C2).
    public static func isTrackStale(
        for song: Song,
        document: SongCueDocument,
        cueStore: CueStore,
        universalPack: UniversalCuePack?
    ) -> Bool {
        guard !document.cues.isEmpty else {
            return false
        }
        guard cueStore.existingRenderedTrackURL(for: song.id) != nil else {
            return true
        }
        let plan = CueSchedulePlanner.buildPlan(
            for: song,
            document: document,
            cueStore: cueStore,
            universalPack: universalPack
        )
        return document.renderedTrackSignature != plan.renderSignature
    }

    /// Genera la pista `indicaciones.wav` de forma síncrona (invocar siempre fuera del hilo principal).
    /// Si ocurre un error durante la escritura, conserva intacta la pista anterior (D2 / I4).
    public static func renderTrack(
        for song: Song,
        document: SongCueDocument,
        cueStore: CueStore,
        universalPack: UniversalCuePack?,
        normalizeVoiceLevels: Bool = true,
        beforeAtomicRenameHook: (() throws -> Void)? = nil
    ) throws -> CueRenderResult {
        let plan = CueSchedulePlanner.buildPlan(
            for: song,
            document: document,
            cueStore: cueStore,
            universalPack: universalPack
        )

        let totalFrames = max(Int64(1), song.durationFrames)
        let relativePath = CueTrackSupport.relativeAudioPath(forSongID: song.id)
        let destinationURL = cueStore.resolveRelativeURL(relativePath)
        let directoryURL = destinationURL.deletingLastPathComponent()

        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        // Cargar y cachear muestras en memoria únicamente para los archivos de voz cortos usados (unos pocos KB cada uno).
        struct LoadedClip {
            let startFrame: Int64
            let endFrame: Int64
            let samples: [Float]
            let gain: Float
        }

        var sampleCache: [URL: (samples: [Float], gain: Float)] = [:]
        var loadedClips: [LoadedClip] = []
        loadedClips.reserveCapacity(plan.scheduledClips.count)

        for scheduled in plan.scheduledClips {
            guard scheduled.startFrame >= 0,
                  scheduled.startFrame < totalFrames,
                  let audioURL = scheduled.asset.audioURL else {
                continue
            }

            let cached: (samples: [Float], gain: Float)
            if let existing = sampleCache[audioURL] {
                cached = existing
            } else {
                let rawSamples = try CueAudioIO.readMonoFloat48k(from: audioURL)
                let gain = normalizeVoiceLevels ? CueAudioIO.normalizationGain(for: rawSamples) : 1.0
                let entry = (rawSamples, gain)
                sampleCache[audioURL] = entry
                cached = entry
            }

            guard !cached.samples.isEmpty else { continue }
            let endFrame = min(totalFrames, scheduled.startFrame + Int64(cached.samples.count))
            loadedClips.append(
                LoadedClip(
                    startFrame: scheduled.startFrame,
                    endFrame: endFrame,
                    samples: cached.samples,
                    gain: cached.gain
                )
            )
        }

        // Escribir por bloques pequeños a archivo temporal en la misma carpeta (sin cargar la canción completa en RAM).
        let tempURL = directoryURL.appendingPathComponent(".atomic-cue-\(UUID().uuidString).tmp")
        var renamed = false
        defer {
            if !renamed {
                try? fm.removeItem(at: tempURL)
            }
        }

        let writer = try PCM48kWAVWriter(url: tempURL, channelCount: 1)
        let chunkFrames = 16_384
        var mixBuffer = [Float](repeating: 0, count: chunkFrames)
        var peakLevel: Float = 0

        var cursor: Int64 = 0
        while cursor < totalFrames {
            let count = Int(min(Int64(chunkFrames), totalFrames - cursor))
            let chunkEnd = cursor + Int64(count)

            for i in 0..<count {
                mixBuffer[i] = 0
            }

            for clip in loadedClips {
                if clip.endFrame <= cursor || clip.startFrame >= chunkEnd {
                    continue
                }
                let overlapStart = max(cursor, clip.startFrame)
                let overlapEnd = min(chunkEnd, clip.endFrame)
                let localStart = Int(overlapStart - cursor)
                let clipOffset = Int(overlapStart - clip.startFrame)
                let copyCount = Int(overlapEnd - overlapStart)
                let gain = clip.gain

                for j in 0..<copyCount {
                    mixBuffer[localStart + j] += clip.samples[clipOffset + j] * gain
                }
            }

            for i in 0..<count {
                let limited = CueAudioIO.softLimit(mixBuffer[i])
                mixBuffer[i] = limited
                let a = abs(limited)
                if a > peakLevel { peakLevel = a }
            }

            try mixBuffer.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(start: buf.baseAddress, count: count)
                try writer.write(samples: slice, frameCount: count)
            }
            cursor = chunkEnd
        }

        try writer.finalize()

        // Hook opcional de prueba (I4) para simular cierre forzado o error justo antes del reemplazo atómico.
        if let beforeAtomicRenameHook {
            try beforeAtomicRenameHook()
        }

        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let msg = String(cString: strerror(errno))
            throw SequenceCoreError.persistenceFailed("No se pudo guardar la pista de indicaciones: \(msg)")
        }
        renamed = true

        let dirFD = open(directoryURL.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            _ = Darwin.close(dirFD)
        }

        try cueStore.markRenderedTrack(
            for: song.id,
            signature: plan.renderSignature,
            relativePath: relativePath
        )

        return CueRenderResult(
            plan: plan,
            trackURL: destinationURL,
            relativePath: relativePath,
            renderedFrames: totalFrames,
            peakLevel: peakLevel
        )
    }

    /// Genera la pista `indicaciones.wav` fuera del hilo principal (D1).
    public static func renderTrackAsync(
        for song: Song,
        document: SongCueDocument,
        cueStore: CueStore,
        universalPack: UniversalCuePack?,
        normalizeVoiceLevels: Bool = true
    ) async throws -> CueRenderResult {
        try await Task.detached(priority: .userInitiated) {
            try renderTrack(
                for: song,
                document: document,
                cueStore: cueStore,
                universalPack: universalPack,
                normalizeVoiceLevels: normalizeVoiceLevels
            )
        }.value
    }
}
