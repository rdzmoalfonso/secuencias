import Foundation
@testable import SequenceCore
import XCTest

final class CueAndPulseTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("CuePulseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers de audio sintético en carpetas temporales (C1)

    /// Escribe un WAV mono PCM 16-bit de 48 kHz (mismo formato que los universales reales).
    private func writePCM16Mono48kWAV(samples: [Float], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sampleRate: UInt32 = 48_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(samples.count * Int(blockAlign))
        let riffSize = UInt32(36) + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM int16
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var intVal = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &intVal) { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
    }

    /// Crea un clip sintético con un marcador nítido (impulso fuerte + tono breve) EXACTAMENTE en `golpeMs`,
    /// precedido opcionalmente por una «s» suave si `golpeMs > 0`.
    private func makeSyntheticVoiceClip(
        durationMs: Double = 360.0,
        golpeMs: Double,
        frequencyHz: Double = 600.0
    ) -> [Float] {
        let totalFrames = max(480, Int((durationMs * 48.0).rounded()))
        let golpeFrame = min(totalFrames - 48, max(0, Int((golpeMs * 48.0).rounded())))
        var samples = [Float](repeating: 0, count: totalFrames)

        // Pequeña «s» inicial de baja amplitud antes de golpe_ms (como en Cinco/Seis/Siete).
        if golpeFrame > 0 {
            for i in 0..<golpeFrame {
                samples[i] = Float(0.03 * sin(2.0 * Double.pi * 4_500.0 * Double(i) / 48_000.0))
            }
        }

        // Impulso exacto en `golpeFrame` seguido de tono decaimiento limpio.
        samples[golpeFrame] = 0.85
        let toneLen = min(totalFrames - golpeFrame, 2_400) // 50 ms
        for j in 1..<toneLen {
            let env = Float(exp(-Double(j) / 1_200.0))
            samples[golpeFrame + j] = 0.50 * env * Float(sin(2.0 * Double.pi * frequencyHz * Double(j) / 48_000.0))
        }
        return samples
    }

    /// Crea un paquete temporal completo de 30 indicaciones sintéticas con su propio `indicaciones.json`.
    private func makeSyntheticUniversalPack(
        named subdir: String = "UniversalPack",
        version: Int = 1,
        durationMsByID: [String: Double] = [:],
        golpeMsOverrides: [String: Double] = [:],
        frequencyOverrides: [String: Double] = [:]
    ) throws -> (directoryURL: URL, pack: UniversalCuePack) {
        let dir = tempRoot.appendingPathComponent(subdir, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let defaultGolpeByID: [String: Double] = [
            "coro": 20, "verso": 110, "puente": 35, "solo": 180,
            "numero-1": 15, "numero-2": 25, "numero-3": 25, "numero-4": 55,
            "numero-5": 155, "numero-6": 180, "numero-7": 180, "numero-8": 15
        ]

        var entries: [UniversalCueEntry] = []
        for (idx, preset) in UniversalCuePreset.all.enumerated() {
            let golpe = golpeMsOverrides[preset.id] ?? defaultGolpeByID[preset.id] ?? 25.0
            let durMs = durationMsByID[preset.id] ?? max(340.0, golpe + 140.0)
            let freq = frequencyOverrides[preset.id] ?? (440.0 + Double(idx) * 20.0)
            let samples = makeSyntheticVoiceClip(durationMs: durMs, golpeMs: golpe, frequencyHz: freq)
            try writePCM16Mono48kWAV(samples: samples, to: dir.appendingPathComponent(preset.fileName))
            entries.append(
                UniversalCueEntry(
                    id: preset.id,
                    golpeMs: golpe,
                    nombre: preset.displayName,
                    texto: preset.displayName,
                    archivo: preset.fileName,
                    tipo: preset.kind
                )
            )
        }

        let catalog = UniversalCueCatalog(version: version, idioma: "es-MX", voz: "Prueba", indicaciones: entries)
        let data = try JSONEncoder().encode(catalog)
        try data.write(to: dir.appendingPathComponent("indicaciones.json"), options: .atomic)

        let pack = try UniversalCuePack.load(from: dir)
        return (dir, pack)
    }

    /// Genera una pista de click mono Float32 48 kHz con pulsos exactos en `hits` (muestra, frecuencia Hz, amplitud).
    private func writeClickWAV(
        durationFrames: Int64,
        hits: [(frame: Int64, freqHz: Double, amplitude: Float)],
        to url: URL
    ) throws {
        var samples = [Float](repeating: 0, count: Int(durationFrames))
        let clickLen = 960 // 20 ms
        for hit in hits {
            let start = Int(hit.frame)
            guard start >= 0 && start < samples.count else { continue }
            let end = min(samples.count, start + clickLen)
            for i in start..<end {
                let local = i - start
                let env = Float(exp(-Double(local) / 280.0))
                let s = hit.amplitude * env * Float(sin(2.0 * Double.pi * hit.freqHz * Double(local) / 48_000.0))
                samples[i] += s
            }
        }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: url)
    }

    /// Crea una canción importada de prueba en `workspace` con click, guía y pistas musicales.
    private func importSyntheticSong(
        workspace: SequenceWorkspace,
        name: String,
        durationFrames: Int64,
        clickHits: [(frame: Int64, freqHz: Double, amplitude: Float)]? = nil,
        includeGuide: Bool = true,
        musicToneAmplitude: Float = 0.35
    ) async throws -> Song {
        let folder = tempRoot.appendingPathComponent("ImportSrc/\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        if let clickHits {
            try writeClickWAV(durationFrames: durationFrames, hits: clickHits, to: folder.appendingPathComponent("01_Click.wav"))
        }
        if includeGuide {
            var guideSamples = [Float](repeating: 0, count: Int(durationFrames))
            for i in 0..<min(guideSamples.count, 48_000) {
                guideSamples[i] = 0.25 * Float(sin(2.0 * Double.pi * 330.0 * Double(i) / 48_000.0))
            }
            try CueAudioIO.writeMonoFloat48kAtomic(samples: guideSamples, to: folder.appendingPathComponent("02_Guia.wav"))
        }

        // Pista musical (Piano) constante para verificar separación de canales y fade.
        var pianoSamples = [Float](repeating: 0, count: Int(durationFrames))
        for i in 0..<pianoSamples.count {
            pianoSamples[i] = musicToneAmplitude * Float(sin(2.0 * Double.pi * 220.0 * Double(i) / 48_000.0))
        }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: pianoSamples, to: folder.appendingPathComponent("03_Piano.wav"))

        return try await workspace.importer.importSong(from: folder)
    }

    /// Localiza la muestra pico exacta dentro de una ventana alrededor de `expectedFrame`.
    private func findPeakSampleIndex(in samples: [Float], near expectedFrame: Int64, windowFrames: Int = 1_200) -> Int64 {
        let lo = max(0, Int(expectedFrame) - windowFrames)
        let hi = min(samples.count - 1, Int(expectedFrame) + windowFrames)
        var bestIdx = lo
        var bestVal: Float = -1
        for i in lo...hi {
            let v = abs(samples[i])
            if v > bestVal {
                bestVal = v
                bestIdx = i
            }
        }
        return Int64(bestIdx)
    }

    // MARK: - C1: Validación del índice real y los 30 archivos en App/Resources/Indicaciones

    func testRealUniversalBundleIndexAndAll30WAVsMatch() throws {
        // Buscar la raíz del repositorio a partir de este archivo fuente.
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // SequenceCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SequenceCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Secuencias
        let indicacionesDir = repoRoot.appendingPathComponent("App/Resources/Indicaciones", isDirectory: true)
        let indexURL = indicacionesDir.appendingPathComponent("indicaciones.json")

        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            throw XCTSkip("No se encontró App/Resources/Indicaciones/indicaciones.json en este entorno.")
        }

        let validation = UniversalCuePack.validateBundle(at: indicacionesDir, requirePCM16Mono48k: true)
        if !validation.missingFiles.isEmpty {
            throw XCTSkip(
                "Prueba omitida: faltan \(validation.missingFiles.count) archivos WAV reales (excluidos de git) en App/Resources/Indicaciones: \(validation.missingFiles.prefix(5).joined(separator: ", "))."
            )
        }

        XCTAssertTrue(
            validation.isValid,
            "El paquete real de indicaciones presentó errores: \(validation.errorMessagesES.joined(separator: " | "))"
        )
        XCTAssertEqual(validation.entryCount, 41, "Deben existir exactamente 41 entradas (33 indicaciones + 8 números)")
        let pack = try UniversalCuePack.load(from: indicacionesDir)
        XCTAssertEqual(pack.catalog.cueEntries.count, 33)
        XCTAssertEqual(pack.catalog.numberEntries.count, 8)
    }

    /// La alineación automática busca la vocal, no la consonante, y recalcula una vez las grabaciones ya guardadas.
    func testVoicesAlignOnTheVowelAndOldRecordingsAreRealignedOnce() throws {
        var voice = [Float](repeating: 0, count: 24_000)
        for i in 1_200..<4_800 { voice[i] = 0.16 * Float(sin(2 * Double.pi * 180 * Double(i) / 48_000)) } // consonante
        for i in 4_800..<16_000 { voice[i] = 0.5 * Float(sin(2 * Double.pi * 700 * Double(i) / 48_000)) } // vocal
        XCTAssertEqual(CueAudioIO.legacyGolpeMs(samples: voice), 25, accuracy: 4)
        XCTAssertEqual(CueAudioIO.detectGolpeMs(samples: voice), 100, accuracy: 6)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Voces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CueStore(rootURL: root)
        let auto = try store.createCustomPhrase(name: "Automática"), manual = try store.createCustomPhrase(name: "A mano")
        try store.saveCustomPhraseAudio(phraseID: auto.id, samples48kMono: voice, golpeMs: CueAudioIO.legacyGolpeMs(samples: voice))
        try store.saveCustomPhraseAudio(phraseID: manual.id, samples48kMono: voice, golpeMs: 60)
        try store.realignRecordingsIfNeeded()
        let library = store.currentVoiceLibrary()
        XCTAssertEqual(try XCTUnwrap(library.customPhrase(id: auto.id)).golpeMs, 100, accuracy: 6)
        XCTAssertEqual(library.customPhrase(id: manual.id)?.golpeMs, 60)
        XCTAssertEqual(library.alignmentVersion, CueVoiceLibrary.currentAlignmentVersion)
    }

    // MARK: - I1: Cada indicación queda con su golpe_ms en la muestra calculada (diferencia 0)

    func testI1_GolpeMsLandsAtExactCalculatedSampleZeroDifference() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_I1", isDirectory: true))
        let (_, pack) = try makeSyntheticUniversalPack(named: "Pack_I1")

        // Canción de 12 segundos a 120 BPM (24 000 muestras/tiempo, 96 000 muestras/compás en 4/4).
        let durationFrames: Int64 = 48_000 * 12
        var song = try await importSyntheticSong(workspace: ws, name: "I1Song", durationFrames: durationFrames, includeGuide: true)
        song = try ws.library.updateSongMetadata(
            songID: song.id,
            update: SongMetadataUpdate(tempoBPM: .some(120.0), timeSignature: TimeSignature(numerator: 6, denominator: 8))
        )

        let manualGrid = ClickPulseDetector.makeManualBeatGrid(
            tempoBPM: 120.0,
            firstBeatFrame: 0,
            durationFrames: durationFrames
        )

        // Compás 6/8 -> 6 tiempos por compás (incluye 5, 6 con golpe_ms = 155 y 180 ms!).
        // Punto objetivo en tiempo 12 (muestra 288 000 = 6.0 s):
        // «Coro» (golpe_ms = 20) en tiempo 6 (144 000), luego «2, 3, 4, 5, 6» en tiempos 7, 8, 9, 10, 11.
        let targetBeat12: Int64 = 12 * 24_000
        let cue = CueEvent(
            targetFrame: targetBeat12,
            phrase: .universal(id: "coro"),
            leadIn: .bars(1.0),
            countIn: .oneBar
        )

        let doc = SongCueDocument(songID: song.id, cues: [cue], beatGrid: manualGrid)
        try ws.cues.saveDocument(doc)

        let render = try CueTrackRenderer.renderTrack(
            for: song,
            document: doc,
            cueStore: ws.cues,
            universalPack: pack,
            normalizeVoiceLevels: false
        )

        XCTAssertEqual(render.renderedFrames, durationFrames)
        XCTAssertEqual(render.plan.scheduledClips.count, 6, "Coro + 2, 3, 4, 5, 6")

        let renderedSamples = try CueAudioIO.readMonoFloat48k(from: render.trackURL)
        XCTAssertEqual(renderedSamples.count, Int(durationFrames))

        // Verificar DIFERENCIA = 0 muestras en cada clip (incluido «5» con 155 ms y «6» con 180 ms).
        let expectedAnchors: [(label: String, anchor: Int64, golpeMs: Double)] = [
            ("Coro", 6 * 24_000, 20.0),
            ("2", 7 * 24_000, 25.0),
            ("3", 8 * 24_000, 25.0),
            ("4", 9 * 24_000, 55.0),
            ("5", 10 * 24_000, 155.0),
            ("6", 11 * 24_000, 180.0)
        ]

        for exp in expectedAnchors {
            let clip = try XCTUnwrap(render.plan.scheduledClips.first(where: { $0.label == exp.label }))
            let expectedGolpeFrames = Int64((exp.golpeMs * 48.0).rounded())
            XCTAssertEqual(clip.anchorFrame, exp.anchor, "Ancla calculada exacta para \(exp.label)")
            XCTAssertEqual(clip.startFrame, exp.anchor - expectedGolpeFrames, "El archivo debe iniciar exactamente golpe_ms antes del pulso")
            let peakIdx = findPeakSampleIndex(in: renderedSamples, near: exp.anchor, windowFrames: 400)
            XCTAssertEqual(
                peakIdx - exp.anchor,
                0,
                "I1 falló para «\(exp.label)» (golpe_ms=\(exp.golpeMs)): diferencia esperada 0 muestras, obtenida \(peakIdx - exp.anchor)"
            )
        }
    }

    // MARK: - I2: Alineación de conteo contra click <= 5 ms (tempo fijo, cambio de tempo, 416.67 ms 2 tonos 72/144 BPM, golpes faltantes)

    func testI2_ClickAlignmentWithin5msAcrossFixedTempoTempoChangeTwoToneSubdivisionAndMissingBeats() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_I2", isDirectory: true))
        let (_, pack) = try makeSyntheticUniversalPack(named: "Pack_I2")
        let maxAllowedErrorMs = 5.0

        func assertCueNumbersAligned(
            scenario: String,
            song: Song,
            grid: SongBeatGrid,
            targetFrame: Int64,
            expectedClickBeatFrames: [Int64]
        ) throws {
            let cue = CueEvent(
                targetFrame: targetFrame,
                phrase: .countOnly,
                leadIn: .bars(1.0),
                countIn: .oneBar
            )
            let doc = SongCueDocument(songID: song.id, cues: [cue], beatGrid: grid)
            try ws.cues.saveDocument(doc)
            let render = try CueTrackRenderer.renderTrack(
                for: song,
                document: doc,
                cueStore: ws.cues,
                universalPack: pack,
                normalizeVoiceLevels: false
            )
            let samples = try CueAudioIO.readMonoFloat48k(from: render.trackURL)
            XCTAssertEqual(render.plan.scheduledClips.count, expectedClickBeatFrames.count, "\(scenario): cantidad de números")

            for (idx, expectedFrame) in expectedClickBeatFrames.enumerated() {
                let peakIdx = findPeakSampleIndex(in: samples, near: expectedFrame, windowFrames: 1_500)
                let errorMs = abs(Double(peakIdx - expectedFrame)) / 48.0
                XCTAssertLessThanOrEqual(
                    errorMs,
                    maxAllowedErrorMs,
                    "\(scenario) número \(idx + 1): error \(String(format: "%.2f", errorMs)) ms supera el límite de 5 ms"
                )
            }
        }

        // Escenario 1: Tempo fijo (120 BPM -> 24 000 muestras/pulso)
        do {
            let duration: Int64 = 48_000 * 10
            var hits: [(Int64, Double, Float)] = []
            for b in 0..<18 {
                hits.append((Int64(b) * 24_000 + 4_800, 1_000.0, 0.8))
            }
            let song = try await importSyntheticSong(workspace: ws, name: "Fixed120", durationFrames: duration, clickHits: hits)
            let clickTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .click }))
            let grid = try ClickPulseDetector.analyzeClickTrack(at: ws.library.audioURL(for: clickTrack), clickTrackID: clickTrack.id)
            XCTAssertTrue(grid.isReliableDetection)
            XCTAssertTrue(grid.downbeatMarkers.isEmpty, "Nunca debe adivinar el «1» automáticamente")

            let targetBeat10 = hits[10].0
            let expected4 = [hits[6].0, hits[7].0, hits[8].0, hits[9].0]
            try assertCueNumbersAligned(scenario: "Tempo fijo 120 BPM", song: song, grid: grid, targetFrame: targetBeat10, expectedClickBeatFrames: expected4)
        }

        // Escenario 2: Cambio de tempo (90 BPM -> 132 BPM a mitad de canción)
        do {
            let duration: Int64 = 48_000 * 14
            var hits: [(Int64, Double, Float)] = []
            var cursor: Int64 = 4_800
            let step90 = Int64((60.0 / 90.0 * 48_000.0).rounded())   // 32 000 muestras
            let step132 = Int64((60.0 / 132.0 * 48_000.0).rounded()) // 21 818 muestras
            for _ in 0..<8 {
                hits.append((cursor, 1_000.0, 0.8))
                cursor += step90
            }
            for _ in 0..<12 {
                hits.append((cursor, 1_000.0, 0.8))
                cursor += step132
            }
            let song = try await importSyntheticSong(workspace: ws, name: "TempoChange", durationFrames: duration, clickHits: hits)
            let clickTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .click }))
            let grid = try ClickPulseDetector.analyzeClickTrack(at: ws.library.audioURL(for: clickTrack), clickTrackID: clickTrack.id)
            XCTAssertTrue(grid.isReliableDetection)

            // Conteo justo cruzando el cambio de tempo (tiempos 6, 7 a 90 BPM y 8, 9 a 132 BPM -> objetivo en 10).
            let targetBeat = hits[10].0
            let expected = [hits[6].0, hits[7].0, hits[8].0, hits[9].0]
            try assertCueNumbersAligned(scenario: "Cambio de tempo 90->132 BPM", song: song, grid: grid, targetFrame: targetBeat, expectedClickBeatFrames: expected)
        }

        // Escenario 3: Caso real de subdivisiones de dos tonos (golpes cada 416.67 ms = 20 000 muestras,
        // alternando dos tonos sin acento en «1»: 72 BPM con corcheas = pulso de 833.33 ms = 40 000 muestras).
        do {
            let duration: Int64 = 48_000 * 16
            let subStep: Int64 = 20_000 // 416.6667 ms exactos a 48 kHz
            var hits: [(Int64, Double, Float)] = []
            for i in 0..<34 {
                let frame = Int64(i) * subStep + 4_800
                // Alternancia de dos tonos: tiempo fuerte 1400 Hz, subdivisión 750 Hz, sin acento de compás.
                let freq = (i % 2 == 0) ? 1_400.0 : 750.0
                hits.append((frame, freq, 0.8))
            }
            let song = try await importSyntheticSong(workspace: ws, name: "TwoTone72BPM", durationFrames: duration, clickHits: hits)
            let clickTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .click }))
            let grid = try ClickPulseDetector.analyzeClickTrack(at: ws.library.audioURL(for: clickTrack), clickTrackID: clickTrack.id)

            let proposal = try XCTUnwrap(grid.subdivisionProposal, "Debe proponer subdivisión al detectar dos tonos alternos")
            XCTAssertTrue(proposal.hasAlternatingTones)
            XCTAssertEqual(proposal.rawIntervalMs, 416.67, accuracy: 1.5)
            XCTAssertEqual(proposal.proposedBeatIntervalMs, 833.33, accuracy: 2.5)
            XCTAssertEqual(proposal.rawHitBPM, 144.0, accuracy: 0.6)
            XCTAssertEqual(proposal.proposedBeatBPM, 72.0, accuracy: 0.3)
            XCTAssertTrue(grid.downbeatMarkers.isEmpty, "B2: no debe adivinar el «1» sin confirmación del usuario")

            // En modo 72 BPM (pulso cada 833.33 ms = golpes pares 0, 2, 4, ...):
            let targetQuarterBeat10 = hits[20].0
            let expectedQuarters = [hits[12].0, hits[14].0, hits[16].0, hits[18].0]
            try assertCueNumbersAligned(scenario: "Dos tonos 72 BPM (833.33 ms)", song: song, grid: grid, targetFrame: targetQuarterBeat10, expectedClickBeatFrames: expectedQuarters)

            // Confirmar también que el usuario puede cambiar a 144 BPM (cada golpe es tiempo):
            let grid144 = ClickPulseDetector.applyingSubdivision(.everyHitIsBeat, to: grid)
            XCTAssertEqual(grid144.beatFrames.count, hits.count)
            let expected144 = [hits[16].0, hits[17].0, hits[18].0, hits[19].0]
            try assertCueNumbersAligned(scenario: "Dos tonos elegido como 144 BPM", song: song, grid: grid144, targetFrame: hits[20].0, expectedClickBeatFrames: expected144)
        }

        // Escenario 4: Golpes faltantes en la pista de click (faltan 2 golpes justo donde cae el conteo).
        do {
            let duration: Int64 = 48_000 * 12
            let step: Int64 = 24_000 // 120 BPM
            var allTrueBeats: [Int64] = []
            var presentHits: [(Int64, Double, Float)] = []
            for b in 0..<20 {
                let frame = Int64(b) * step + 4_800
                allTrueBeats.append(frame)
                // Omitir golpes 8 y 9 en medio del conteo hacia el tiempo 11.
                if b == 8 || b == 9 { continue }
                presentHits.append((frame, 1_000.0, 0.8))
            }
            let song = try await importSyntheticSong(workspace: ws, name: "MissingBeats", durationFrames: duration, clickHits: presentHits)
            let clickTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .click }))
            let grid = try ClickPulseDetector.analyzeClickTrack(at: ws.library.audioURL(for: clickTrack), clickTrackID: clickTrack.id)

            XCTAssertEqual(grid.beatFrames.count, allTrueBeats.count, "Debe rellenar los 2 golpes faltantes")
            let expected = [allTrueBeats[7], allTrueBeats[8], allTrueBeats[9], allTrueBeats[10]]
            try assertCueNumbersAligned(scenario: "Golpes faltantes", song: song, grid: grid, targetFrame: allTrueBeats[11], expectedClickBeatFrames: expected)
        }
    }

    // MARK: - I3: Rutas predeterminadas no mezclan indicaciones con música, hereda Guía, sobrevive al fade, guía original aparte

    func testI3_DefaultRoutesKeepCuesOutOfMusicChannelsInheritGuideSurviveFadeAndMuteIndependently() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_I3", isDirectory: true))
        let (_, pack) = try makeSyntheticUniversalPack(named: "Pack_I3", golpeMsOverrides: ["coro": 10.0])

        let duration: Int64 = 48_000 * 4
        let song = try await importSyntheticSong(workspace: ws, name: "I3Song", durationFrames: duration, includeGuide: true, musicToneAmplitude: 0.4)

        // Colocar «Coro» en 0.5 s (muestra 24 000) sin anticipación para comprobarlo rápido en el render del motor.
        let cue = CueEvent(targetFrame: 24_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        let doc = SongCueDocument(songID: song.id, cues: [cue], beatGrid: .empty)
        try ws.cues.saveDocument(doc)
        _ = try CueTrackRenderer.renderTrack(for: song, document: doc, cueStore: ws.cues, universalPack: pack, normalizeVoiceLevels: false)

        // Verificar herencia D4: si la guía original de esta canción se movió a salida 6, «Indicaciones» hereda salida 6 por defecto.
        let device10 = AudioOutputDeviceInfo(uid: "sim-10", name: "Sim 10", outputChannelCount: 10)
        let backend = SimulatedAudioOutputBackend(devices: [device10])
        let engine = AudioEngine(backend: backend, routingStore: ws.routing, sleepController: MockSleepPreventionController())
        try engine.selectOutputDevice(uid: device10.uid)

        // Primero verificar con rutas predeterminadas (10 salidas: Guía/Indicaciones en 2, Piano en 7-8).
        var playbackSong = ws.playbackSong(for: song)
        XCTAssertEqual(playbackSong.tracks.count, song.tracks.count + 1)
        let defaultRoutes = ws.routing.resolvedRoutes(for: playbackSong, device: device10)
        let cueTrackID = CueTrackSupport.trackID(forSongID: song.id)
        let guideTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .guide }))
        let pianoTrack = try XCTUnwrap(song.tracks.first(where: { $0.category == .piano }))

        XCTAssertEqual(defaultRoutes[cueTrackID], .mono(channel: 2))
        XCTAssertEqual(defaultRoutes[guideTrack.id], .mono(channel: 2))
        XCTAssertEqual(defaultRoutes[pianoTrack.id], .stereo(leftChannel: 7, rightChannel: 8))

        // Cargar y silenciar la guía original y Piano para medir si algo de «Indicaciones» se fuga a salidas de música (3..10).
        try engine.loadSong(playbackSong, library: ws.library)
        engine.setTrackMuted(true, trackID: guideTrack.id)
        engine.setTrackMuted(true, trackID: pianoTrack.id)
        try engine.play()

        let rendered = backend.renderTotalFrames(48_000, blockSize: 512)
        // Canal 2 (índice 1) debe tener la señal de «Indicaciones» aunque la guía original esté silenciada (D4).
        let ch2Peak = rendered[1].map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(ch2Peak, 0.2, "Indicaciones debe sonar en salida 2 incluso con la guía original silenciada")

        // Canales de música (3..10 -> índices 2..9) deben tener CERO absoluto de indicaciones (I3).
        for chIdx in 2..<10 {
            let musicPeak = rendered[chIdx].map { abs($0) }.max() ?? 0
            XCTAssertEqual(musicPeak, 0.0, accuracy: 1e-6, "I3: nada de indicaciones debe salir por canal de música \(chIdx + 1)")
        }

        // Probar fade musical: desmutear Piano, activar fade y comprobar que Piano baja a 0 mientras Indicaciones sigue sonando!
        engine.stop(immediate: true)
        engine.setTrackMuted(false, trackID: pianoTrack.id)
        engine.setTrackMuted(true, trackID: guideTrack.id)
        engine.seek(toFrame: 0, waitForPrefillTimeoutMs: 2_000)
        try engine.play()
        engine.triggerMusicalFadeOut(durationSeconds: 0.05)

        // Avanzar 0.25 s para que termine el fade musical, luego capturar el bloque donde suena «Coro» (0.5 s).
        _ = backend.renderTotalFrames(12_000, blockSize: 512)
        let afterFade = backend.renderTotalFrames(24_000, blockSize: 512)
        let pianoAfterFadePeak = max(afterFade[6].map { abs($0) }.max() ?? 0, afterFade[7].map { abs($0) }.max() ?? 0)
        let cuesAfterFadePeak = afterFade[1].map { abs($0) }.max() ?? 0
        XCTAssertLessThan(pianoAfterFadePeak, 0.005, "Piano debe quedar en silencio tras el fade")
        XCTAssertGreaterThan(cuesAfterFadePeak, 0.2, "Indicaciones cuenta como guía y debe seguir sonando durante el fade")

        // Comprobar herencia de salida de la pista de guía de esa canción si la guía se asignó a salida 5 (D4):
        try ws.routing.setTrackOutputs(.mono(channel: 5), forTrackIDs: [guideTrack.id], in: song, device: device10)
        playbackSong = ws.playbackSong(for: song)
        let inheritedRoute = ws.routing.resolvedRoutes(for: playbackSong, device: device10)[cueTrackID]
        XCTAssertEqual(inheritedRoute, .mono(channel: 5), "Sin salida propia explícita, Indicaciones hereda la salida de Guía de la canción")

        // Y comprobar salida propia independiente (cambiar Indicaciones a salida 4 no mueve la Guía original de 5):
        try ws.routing.setTrackOutputs(.mono(channel: 4), forTrackIDs: [cueTrackID], in: playbackSong, device: device10)
        let updatedRoutes = ws.routing.resolvedRoutes(for: playbackSong, device: device10)
        XCTAssertEqual(updatedRoutes[cueTrackID], .mono(channel: 4))
        XCTAssertEqual(updatedRoutes[guideTrack.id], .mono(channel: 5))
    }

    // MARK: - I4: Cierre forzado en cualquier punto del guardado conserva indicaciones y pista válida

    func testI4_ForcedCrashMidSavePreservesValidCuesAndValidPreviousTrack() async throws {
        let wsDir = tempRoot.appendingPathComponent("WS_I4", isDirectory: true)
        let ws = try SequenceWorkspace(rootURL: wsDir)
        let (_, pack) = try makeSyntheticUniversalPack(named: "Pack_I4")

        let duration: Int64 = 48_000 * 4
        let song = try await importSyntheticSong(workspace: ws, name: "I4Song", durationFrames: duration)

        // 1) Guardado y renderizado inicial sano.
        let cue1 = CueEvent(targetFrame: 48_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        let doc1 = SongCueDocument(songID: song.id, cues: [cue1], beatGrid: .empty)
        try ws.cues.saveDocument(doc1)
        let render1 = try CueTrackRenderer.renderTrack(for: song, document: doc1, cueStore: ws.cues, universalPack: pack)
        let originalTrackHash = try CueAudioIO.sha256Hex(of: render1.trackURL)

        // 2) Simular fallo/cierre forzado justo antes del `rename` atómico durante una regeneración.
        let cue2 = CueEvent(targetFrame: 96_000, phrase: .universal(id: "puente"), leadIn: .bars(0), countIn: .none)
        let doc2 = SongCueDocument(songID: song.id, cues: [cue1, cue2], beatGrid: .empty)
        struct SimulatedCrashError: Error {}

        XCTAssertThrowsError(
            try CueTrackRenderer.renderTrack(
                for: song,
                document: doc2,
                cueStore: ws.cues,
                universalPack: pack,
                beforeAtomicRenameHook: { throw SimulatedCrashError() }
            )
        )

        // La pista anterior en disco debe permanecer 100% íntegra y con el mismo hash!
        let afterCrashHash = try CueAudioIO.sha256Hex(of: render1.trackURL)
        XCTAssertEqual(afterCrashHash, originalTrackHash, "La pista anterior válida debe conservarse intacta tras fallo")

        // Simular además un archivo temporal huérfano en `Cues/` dejado por un kill -9 y reabrir workspace.
        let orphanTmp = ws.cues.cuesRootURL.appendingPathComponent(".atomic-tmp-\(song.id.uuidString).json.orphan.tmp")
        try Data("{corrupt".utf8).write(to: orphanTmp)

        let reopened = try SequenceWorkspace(rootURL: wsDir)
        let restoredDoc = reopened.cues.document(for: song.id)
        XCTAssertEqual(restoredDoc.cues, [cue1], "Las indicaciones guardadas antes del fallo deben recuperarse completas")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanTmp.path), "Los temporales huérfanos deben limpiarse al reabrir")
        let meta = try CueAudioIO.inspectWAVHeader(at: reopened.cues.renderedTrackURL(for: song.id))
        XCTAssertEqual(meta.frameCount, duration, "La pista WAV en disco sigue siendo válida y del largo completo")
    }

    // MARK: - I5: Aviso de indicaciones encimadas (duración real) y anticipación que no cabe antes de muestra 0

    func testI5_OverlapWarningUsesRealVoiceDurationAndBeforeZeroWarningOffersShorterLeadIn() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_I5", isDirectory: true))
        // «entra-bateria» dura 900 ms reales; «coro» dura 500 ms.
        let (_, pack) = try makeSyntheticUniversalPack(
            named: "Pack_I5",
            durationMsByID: ["entra-bateria": 900.0, "coro": 500.0]
        )

        let duration: Int64 = 48_000 * 10
        var song = try await importSyntheticSong(workspace: ws, name: "I5Song", durationFrames: duration)
        song = try ws.library.updateSongMetadata(songID: song.id, update: SongMetadataUpdate(tempoBPM: .some(120.0)))
        let grid = ClickPulseDetector.makeManualBeatGrid(tempoBPM: 120.0, firstBeatFrame: 0, durationFrames: duration)

        // Caso A: Anticipación de 1 compás (2.0 s) sobre un punto en 0.5 s -> no cabe antes de la muestra 0!
        let tooEarlyCue = CueEvent(
            targetFrame: 24_000, // 0.5 s
            phrase: .universal(id: "coro"),
            leadIn: .bars(1.0), // pediría -1.5 s
            countIn: .none
        )

        // Caso B: Dos indicaciones cuyas voces reales (900 ms) se enciman por 400 ms (separadas solo 500 ms).
        let overlapA = CueEvent(
            targetFrame: 192_000, // 4.0 s
            phrase: .universal(id: "entra-bateria"),
            leadIn: .bars(0),
            countIn: .none
        )
        let overlapB = CueEvent(
            targetFrame: 216_000, // 4.5 s (500 ms después de overlapA que dura 900 ms)
            phrase: .universal(id: "coro"),
            leadIn: .bars(0),
            countIn: .none
        )

        let doc = SongCueDocument(songID: song.id, cues: [tooEarlyCue, overlapA, overlapB], beatGrid: grid)
        let plan = CueSchedulePlanner.buildPlan(for: song, document: doc, cueStore: ws.cues, universalPack: pack)

        // Verificar aviso de que no cabe antes de muestra 0 + oferta de menos anticipación + que NO se recorta en silencio.
        let beforeZeroWarning = plan.warnings.first { warning in
            if case .startsBeforeSongBeginning(let cid, _, _, let suggested, _) = warning {
                return cid == tooEarlyCue.id && suggested != nil
            }
            return false
        }
        XCTAssertNotNil(beforeZeroWarning, "Debe avisar que la indicación no cabe antes del inicio y ofrecer menos anticipación")
        XCTAssertFalse(
            plan.scheduledClips.contains(where: { $0.cueID == tooEarlyCue.id }),
            "No debe recortar en silencio una voz que empieza antes de la muestra 0"
        )

        // Verificar aviso de encime contando la duración real de la voz (900 ms vs 500 ms de separación -> ~400 ms de encime).
        let overlapWarning = plan.warnings.first { warning in
            if case .overlapsWithNext(let firstID, _, let secondID, _, let overlapMs, _) = warning {
                return firstID == overlapA.id && secondID == overlapB.id && overlapMs > 300.0
            }
            return false
        }
        XCTAssertNotNil(overlapWarning, "Debe avisar que dos indicaciones se enciman según su duración real")
    }

    // MARK: - I6: Sin internet, reemplazo/restauración de universal, «Falta grabar» y nueva versión de universales

    func testI6_OfflineCustomOverrideRestoreMissingRecordingAndStaleUniversalPackDetection() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_I6", isDirectory: true))
        let (packDir, packV1) = try makeSyntheticUniversalPack(named: "Pack_I6", version: 1, frequencyOverrides: ["coro": 500.0])

        let duration: Int64 = 48_000 * 8
        let song = try await importSyntheticSong(workspace: ws, name: "I6Song", durationFrames: duration)
        let grid = ClickPulseDetector.makeManualBeatGrid(tempoBPM: 120.0, firstBeatFrame: 0, durationFrames: duration)

        // 1) Frase personalizada sin grabar («Falta grabar», C3).
        let unrecordedPhrase = try ws.cues.createCustomPhrase(name: "Sube al cielo")
        XCTAssertFalse(unrecordedPhrase.isRecorded)

        let cueUniversal = CueEvent(targetFrame: 96_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        let cueUnrecorded = CueEvent(targetFrame: 192_000, phrase: .custom(phraseID: unrecordedPhrase.id), leadIn: .bars(0), countIn: .none)

        let doc = SongCueDocument(songID: song.id, cues: [cueUniversal, cueUnrecorded], beatGrid: grid)
        try ws.cues.saveDocument(doc)

        // Renderizar con V1: «Falta grabar» emite aviso y deja silencio en su posición; no falla.
        let renderV1 = try CueTrackRenderer.renderTrack(for: song, document: doc, cueStore: ws.cues, universalPack: packV1, normalizeVoiceLevels: false)
        XCTAssertTrue(renderV1.plan.warnings.contains(where: {
            if case .missingCustomRecording(let cid, let name, _) = $0 {
                return cid == cueUnrecorded.id && name == "Sube al cielo"
            }
            return false
        }))
        XCTAssertEqual(ws.cues.missingCustomPhraseNames(in: song.id), ["Sube al cielo"])

        let samplesV1 = try CueAudioIO.readMonoFloat48k(from: renderV1.trackURL)
        // Zona de «Sube al cielo» sin grabar debe estar en silencio (0.0).
        let silentZonePeak = samplesV1[185_000..<205_000].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(silentZonePeak, 0.0, accuracy: 1e-6)

        // 2) Reemplazar la universal «coro» (y también un número «numero-2») por grabaciones propias sin recolocar la indicación (C4).
        let customCoro = makeSyntheticVoiceClip(durationMs: 320.0, golpeMs: 60.0, frequencyHz: 1_200.0)
        let overrideCoro = try ws.cues.setUniversalVoiceOverride(universalID: "coro", samples48kMono: customCoro, golpeMs: 60.0)
        XCTAssertEqual(overrideCoro.golpeMs, 60.0, accuracy: 0.1)

        let docAfterV1 = ws.cues.document(for: song.id)
        XCTAssertTrue(
            CueTrackRenderer.isTrackStale(for: song, document: docAfterV1, cueStore: ws.cues, universalPack: packV1),
            "Reemplazar un audio universal debe marcar la pista como desactualizada"
        )

        let renderOverride = try CueTrackRenderer.renderTrack(for: song, document: docAfterV1, cueStore: ws.cues, universalPack: packV1, normalizeVoiceLevels: false)
        let overrideClip = try XCTUnwrap(renderOverride.plan.scheduledClips.first(where: { $0.cueID == cueUniversal.id }))
        XCTAssertTrue(overrideClip.asset.isOverride)
        XCTAssertEqual(overrideClip.anchorFrame, 96_000, "No debe moverse el punto musical de la indicación")
        XCTAssertEqual(overrideClip.startFrame, 96_000 - Int64(60.0 * 48.0), "Debe alinear usando el nuevo golpe_ms del reemplazo")

        // Restaurar la voz universal original sin recolocar la indicación (C4).
        try ws.cues.restoreUniversalVoice(universalID: "coro")
        let docRestored = ws.cues.document(for: song.id)
        let renderRestored = try CueTrackRenderer.renderTrack(for: song, document: docRestored, cueStore: ws.cues, universalPack: packV1, normalizeVoiceLevels: false)
        let restoredClip = try XCTUnwrap(renderRestored.plan.scheduledClips.first(where: { $0.cueID == cueUniversal.id }))
        XCTAssertFalse(restoredClip.asset.isOverride)
        XCTAssertEqual(restoredClip.anchorFrame, 96_000)

        // 3) Actualizar el archivo WAV de un audio universal (o subir `version` en `indicaciones.json`) sin tocar código (C2):
        let updatedCoroSamples = makeSyntheticVoiceClip(durationMs: 380.0, golpeMs: 30.0, frequencyHz: 950.0)
        try writePCM16Mono48kWAV(samples: updatedCoroSamples, to: packDir.appendingPathComponent("coro.wav"))
        let packV2 = try UniversalCuePack.load(from: packDir)

        let savedDoc = ws.cues.document(for: song.id)
        XCTAssertTrue(
            CueTrackRenderer.isTrackStale(for: song, document: savedDoc, cueStore: ws.cues, universalPack: packV2),
            "C2: cambiar un WAV universal sin tocar el código debe detectar la pista como vieja"
        )
        // Hasta regenerar, la pista anterior sigue existiendo y sirviendo en disco.
        XCTAssertNotNil(ws.cues.existingRenderedTrackURL(for: song.id))

        // Regenerar con el nuevo pack -> deja de estar vieja.
        _ = try CueTrackRenderer.renderTrack(for: song, document: savedDoc, cueStore: ws.cues, universalPack: packV2, normalizeVoiceLevels: false)
        let refreshedDoc = ws.cues.document(for: song.id)
        XCTAssertFalse(
            CueTrackRenderer.isTrackStale(for: song, document: refreshedDoc, cueStore: ws.cues, universalPack: packV2)
        )
    }

    // MARK: - Precarga de siguiente canción con indicaciones + compatibilidad con canciones viejas sin indicaciones

    func testPreloadedSongUsesCurrentCueTrackAndOldSongsWithoutCuesOpenIdentically() async throws {
        let ws = try SequenceWorkspace(rootURL: tempRoot.appendingPathComponent("WS_Preload", isDirectory: true))
        let (_, pack) = try makeSyntheticUniversalPack(named: "Pack_Preload", golpeMsOverrides: ["coro": 10.0])

        let duration: Int64 = 24_000 // 0.5 s: cabe por completo en el prefill del ring buffer sin pedir más rápido que el disco
        let oldSongWithoutCues = try await importSyntheticSong(workspace: ws, name: "OldSongNoCues", durationFrames: duration, includeGuide: false, musicToneAmplitude: 0.2)
        let nextSongWithCues = try await importSyntheticSong(workspace: ws, name: "NextSongWithCues", durationFrames: duration, includeGuide: false, musicToneAmplitude: 0.0)

        // La canción vieja NO tiene documento ni pista de indicaciones y abre exactamente con sus pistas importadas.
        XCTAssertEqual(ws.playbackSong(for: oldSongWithoutCues).tracks.count, oldSongWithoutCues.tracks.count)
        XCTAssertTrue(ws.cues.document(for: oldSongWithoutCues.id).cues.isEmpty)

        // La segunda canción sí tiene una indicación en 0.15 s (muestra 7 200).
        let cue = CueEvent(targetFrame: 7_200, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        let doc = SongCueDocument(songID: nextSongWithCues.id, cues: [cue], beatGrid: .empty)
        try ws.cues.saveDocument(doc)
        _ = try CueTrackRenderer.renderTrack(for: nextSongWithCues, document: doc, cueStore: ws.cues, universalPack: pack, normalizeVoiceLevels: false)

        let device10 = AudioOutputDeviceInfo(uid: "sim-10", name: "Sim 10", outputChannelCount: 10)
        let backend = SimulatedAudioOutputBackend(devices: [device10])
        let engine = AudioEngine(backend: backend, routingStore: ws.routing, sleepController: MockSleepPreventionController())
        try engine.selectOutputDevice(uid: device10.uid)

        // Cargar canción vieja y precargar canción con indicaciones (con transición continua).
        try engine.loadSong(ws.playbackSong(for: oldSongWithoutCues), library: ws.library, transitionMode: .continueToNext)
        try engine.preloadNextSong(ws.playbackSong(for: nextSongWithCues), library: ws.library, transitionMode: .waitAtNext)
        XCTAssertTrue(engine.waitForActiveSongPrefill(timeoutMs: 2_000))
        XCTAssertTrue(engine.waitForPreloadedNextSongPrefill(timeoutMs: 2_000))

        try engine.play()
        // Renderizar la primera canción completa (24 000 muestras) + 16 000 muestras de la canción precargada.
        _ = backend.renderTotalFrames(Int(duration), blockSize: 512)
        let secondSongAudio = backend.renderTotalFrames(16_000, blockSize: 512)
        engine.pollEngineTransitions()

        XCTAssertEqual(engine.snapshot().activeSongID, nextSongWithCues.id, "Debe haber avanzado automáticamente a la canción precargada")
        // La pista de indicaciones de la canción precargada debe sonar en salida 2 (predeterminada de Guía) y no en música.
        let guideOutPeak = secondSongAudio[1].map { abs($0) }.max() ?? 0
        let musicOutPeak = secondSongAudio[6].map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(guideOutPeak, 0.2, "La canción precargada debe reproducir su pista vigente de indicaciones")
        XCTAssertEqual(musicOutPeak, 0.0, accuracy: 1e-6)
    }
}
