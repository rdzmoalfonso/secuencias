import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas de alineación temporal exacta (A1), rampas anti-chasquido y rangos de recorte (R3).
final class AudioAlignmentTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "AudioAlignmentTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// A1: 16 pistas estéreo con un impulso en la misma muestra salen alineadas,
    /// con diferencia de 0 muestras, al iniciar y después de 20 saltos.
    func testSixteenStereoTracksImpulseAlignedAtStartAndAfter20Seeks_A1() throws {
        let totalFrames: Int64 = 480_000 // 10 segundos a 48 kHz
        let initialImpulseFrame: Int64 = 350

        // 20 destinos de salto variados: adelante, atrás, cruzando límites de buffer circular (32 768 muestras).
        let seekTargets: [Int64] = [
            12_000, 95_000, 4_000, 180_000, 32_700,
            260_000, 65_600, 410_000, 1_000, 330_000,
            145_000, 440_000, 8_500, 215_000, 380_000,
            52_000, 290_000, 120_000, 460_000, 20_000
        ]
        XCTAssertEqual(seekTargets.count, 20)

        let impulseOffsetAfterSeek: Int64 = 400
        var impulseFrames = Set<Int64>([initialImpulseFrame])
        for target in seekTargets {
            impulseFrames.insert(target + impulseOffsetAfterSeek)
        }

        // Distribuir las 16 pistas estéreo a lo largo de los 6 buses del ruteo estándar de 10 salidas.
        let busAssignments: [BusID] = [
            .click,                 // Track 0  -> ch 1 (mono)
            .guide,                 // Track 1  -> ch 2 (mono)
            .drumsAndPercussion,    // Track 2  -> ch 3-4
            .drumsAndPercussion,    // Track 3  -> ch 3-4
            .drumsAndPercussion,    // Track 4  -> ch 3-4
            .bassAndLoops,          // Track 5  -> ch 5-6
            .bassAndLoops,          // Track 6  -> ch 5-6
            .bassAndLoops,          // Track 7  -> ch 5-6
            .keysPadsAndGuitars,    // Track 8  -> ch 7-8
            .keysPadsAndGuitars,    // Track 9  -> ch 7-8
            .keysPadsAndGuitars,    // Track 10 -> ch 7-8
            .keysPadsAndGuitars,    // Track 11 -> ch 7-8
            .vocalsEffectsAndOther, // Track 12 -> ch 9-10
            .vocalsEffectsAndOther, // Track 13 -> ch 9-10
            .vocalsEffectsAndOther, // Track 14 -> ch 9-10
            .vocalsEffectsAndOther  // Track 15 -> ch 9-10
        ]
        XCTAssertEqual(busAssignments.count, 16)

        // Cada pista tiene una amplitud conocida en L y R (distinta para confirmar que todas suman en la misma muestra).
        let trackAmplitude: Float = 0.05
        var tracks: [Track] = []
        var trackURLs: [UUID: URL] = [:]

        for idx in 0..<16 {
            let trackID = UUID()
            let fileURL = tempDir.appendingPathComponent("track_\(idx).wav")
            try writeImpulseStereoWAV48k(
                to: fileURL,
                totalFrames: totalFrames,
                impulseFrames: impulseFrames,
                leftAmplitude: trackAmplitude,
                rightAmplitude: trackAmplitude * 0.8
            )
            let bus = busAssignments[idx]
            let category: TrackCategory
            switch bus {
            case .click: category = .click
            case .guide: category = .guide
            case .drumsAndPercussion: category = .drums
            case .bassAndLoops: category = .bass
            case .keysPadsAndGuitars: category = .keys
            case .vocalsEffectsAndOther: category = .vocals
            }
            let track = Track(
                id: trackID,
                name: "Pista \(idx + 1)",
                originalFileName: "track_\(idx).wav",
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: category,
                busID: bus,
                channelCount: 2,
                sampleRate: LibraryAudioFormat.sampleRate,
                frameCount: totalFrames
            )
            tracks.append(track)
            trackURLs[trackID] = fileURL
        }

        let song = Song(
            title: "Prueba Impulsos A1",
            sourceFolderName: "A1",
            durationFrames: totalFrames,
            tracks: tracks
        )

        // Suma esperada exacta en cada uno de los 10 canales de salida cuando todas las 16 pistas coinciden en 0 muestras.
        let expectedChannelSums: [Float] = [
            // ch 0 (click mono): 1 pista -> (L+R)*0.5 = (0.05 + 0.04)*0.5 = 0.045
            1.0 * (trackAmplitude + trackAmplitude * 0.8) * 0.5,
            // ch 1 (guía mono): 1 pista -> 0.045
            1.0 * (trackAmplitude + trackAmplitude * 0.8) * 0.5,
            // ch 2-3 (batería estéreo): 3 pistas
            3.0 * trackAmplitude,
            3.0 * trackAmplitude * 0.8,
            // ch 4-5 (bajo estéreo): 3 pistas
            3.0 * trackAmplitude,
            3.0 * trackAmplitude * 0.8,
            // ch 6-7 (teclas/guitarras estéreo): 4 pistas
            4.0 * trackAmplitude,
            4.0 * trackAmplitude * 0.8,
            // ch 8-9 (voces/efectos estéreo): 4 pistas
            4.0 * trackAmplitude,
            4.0 * trackAmplitude * 0.8
        ]

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-a1-10ch",
            name: "Interfaz Simulada A1",
            outputChannelCount: 10
        )
        let config = AudioEngineConfiguration(
            ringBufferFrames: 32_768,
            rampDurationMs: 5.0,
            diskChunkFrames: 8_192
        )
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: config
        )

        _ = try engine.selectOutputDevice(uid: "sim-a1-10ch")
        try engine.loadSong(song, audioURLResolver: { trackURLs[$0.id]! })
        try engine.play()

        // 1) Verificación al iniciar (antes de cualquier salto).
        let initialBlock = backend.renderTotalFrames(1_024, blockSize: 256)
        assertAllChannelsHaveAlignedImpulse(
            output: initialBlock,
            expectedChannelSums: expectedChannelSums,
            context: "inicio de reproducción"
        )
        assertAllTracksShareSameTimelineFrame(engine, expectedCount: 16, context: "inicio de reproducción")

        // 2) Verificación después de 20 saltos consecutivos (mezclando saltos en reproducción y en pausa).
        for (seekIndex, targetFrame) in seekTargets.enumerated() {
            let pauseBeforeSeek = (seekIndex % 5 == 4)
            if pauseBeforeSeek {
                engine.pause()
                _ = backend.renderTotalFrames(512, blockSize: 256)
            }

            let prefilled = engine.seek(toFrame: targetFrame, waitForPrefillTimeoutMs: 2_000)
            XCTAssertTrue(prefilled, "El buffer circular debe precargarse tras el salto #\(seekIndex + 1)")

            if pauseBeforeSeek {
                try engine.play()
            }

            // Renderizar suficiente audio para atravesar la rampa de salida del punto anterior (~240 muestras),
            // el salto atómico y la rampa de entrada (~240 muestras) + el impulso a +400 muestras del destino.
            let captured = backend.renderTotalFrames(1_536, blockSize: 256)
            assertAllChannelsHaveAlignedImpulse(
                output: captured,
                expectedChannelSums: expectedChannelSums,
                context: "salto #\(seekIndex + 1) hacia muestra \(targetFrame)"
            )
            assertAllTracksShareSameTimelineFrame(
                engine,
                expectedCount: 16,
                context: "salto #\(seekIndex + 1)"
            )
        }

        let diag = engine.diagnostics()
        XCTAssertEqual(diag.underrunCount, 0, "No debe ocurrir ningún underrun durante la prueba A1")
        XCTAssertGreaterThan(diag.totalCallbacks, 0)
    }

    /// Verifica que las rampas cortas anti-chasquido suavizan inicio, pausa, salto y mute sin saltos bruscos.
    func testAntiClickRampsPreventDiscontinuitiesOnPlayPauseSeekAndMute() throws {
        let totalFrames: Int64 = 96_000
        let fileURL = tempDir.appendingPathComponent("dc_constant.wav")
        try writeConstantStereoWAV48k(to: fileURL, totalFrames: totalFrames, value: 0.5)

        let track = Track(
            name: "Pad Constante",
            originalFileName: "dc_constant.wav",
            originalFormat: .wav,
            relativeAudioPath: fileURL.lastPathComponent,
            category: .pads,
            busID: .keysPadsAndGuitars,
            channelCount: 2,
            frameCount: totalFrames
        )
        let song = Song(title: "Prueba Rampas", sourceFolderName: "Rampas", durationFrames: totalFrames, tracks: [track])

        let backend = SimulatedAudioOutputBackend(uid: "sim-ramps", name: "Sim Rampas", outputChannelCount: 10)
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 16_384, rampDurationMs: 5.0)
        )

        _ = try engine.selectOutputDevice(uid: "sim-ramps")
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        try engine.play()

        // Rampa de inicio (canal 7 = índice 6)
        let startOut = backend.renderTotalFrames(512, blockSize: 256)[6]
        XCTAssertLessThan(abs(startOut[0]), 0.01, "El inicio debe arrancar suavemente cerca de 0")
        XCTAssertEqual(startOut[300], 0.5, accuracy: 1e-4, "Tras 5 ms debe alcanzar nivel completo")
        assertMaxStep(startOut, maxAllowedStep: 0.01, context: "rampa de inicio")

        // Rampa de mute de pista
        engine.setTrackMuted(true, trackID: track.id)
        let muteOut = backend.renderTotalFrames(512, blockSize: 256)[6]
        assertMaxStep([startOut.last!] + muteOut, maxAllowedStep: 0.01, context: "rampa de mute")
        XCTAssertEqual(muteOut.last ?? 1.0, 0.0, accuracy: 1e-5, "Debe quedar silenciada tras la rampa")

        // Rampa de unmute de pista
        engine.setTrackMuted(false, trackID: track.id)
        let unmuteOut = backend.renderTotalFrames(512, blockSize: 256)[6]
        assertMaxStep([muteOut.last!] + unmuteOut, maxAllowedStep: 0.01, context: "rampa de unmute")
        XCTAssertEqual(unmuteOut.last ?? 0.0, 0.5, accuracy: 1e-4)

        // Rampa de salto (seek mientras suena)
        _ = engine.seek(toFrame: 30_000, waitForPrefillTimeoutMs: 2_000)
        let seekOut = backend.renderTotalFrames(1_024, blockSize: 256)[6]
        assertMaxStep([unmuteOut.last!] + seekOut, maxAllowedStep: 0.01, context: "rampa de salto")
        XCTAssertEqual(seekOut.last ?? 0.0, 0.5, accuracy: 1e-4)

        // Rampa de pausa
        engine.pause()
        let pauseOut = backend.renderTotalFrames(512, blockSize: 256)[6]
        assertMaxStep([seekOut.last!] + pauseOut, maxAllowedStep: 0.01, context: "rampa de pausa")
        XCTAssertEqual(pauseOut.last ?? 1.0, 0.0, accuracy: 1e-5)
        XCTAssertEqual(engine.snapshot().transportState, .paused)
    }

    /// Verifica que el motor respete exactamente `trimStartFrame` y `trimEndFrame`.
    func testTrimStartAndTrimEndAreRespectedExactly() throws {
        let totalFrames: Int64 = 48_000
        let trimStart: Int64 = 10_000
        let trimEnd: Int64 = 14_000
        let fileURL = tempDir.appendingPathComponent("trimmed.wav")

        // Impulsos fuera y dentro del rango recortado.
        let impulses: Set<Int64> = [2_000, 11_000, 20_000]
        try writeImpulseStereoWAV48k(
            to: fileURL,
            totalFrames: totalFrames,
            impulseFrames: impulses,
            leftAmplitude: 0.6,
            rightAmplitude: 0.6
        )

        let track = Track(
            name: "Click",
            originalFileName: "trimmed.wav",
            originalFormat: .wav,
            relativeAudioPath: fileURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 2,
            frameCount: totalFrames
        )
        let song = Song(
            title: "Canción Recortada",
            sourceFolderName: "Trim",
            durationFrames: totalFrames,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            tracks: [track]
        )

        let backend = SimulatedAudioOutputBackend(uid: "sim-trim", name: "Sim Trim", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-trim")
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        XCTAssertEqual(engine.snapshot().currentFrame, trimStart)

        try engine.play()
        let output = backend.renderTotalFrames(6_000, blockSize: 256)[0]

        // El único impulso debe aparecer exactamente en la muestra (11_000 - 10_000) = 1_000.
        var nonZeroIndices: [Int] = []
        for (idx, sample) in output.enumerated() where abs(sample) > 1e-4 {
            nonZeroIndices.append(idx)
        }
        XCTAssertEqual(nonZeroIndices, [1_000], "Solo debe sonar el impulso dentro de [trimStartFrame, trimEndFrame)")
        XCTAssertEqual(engine.snapshot().transportState, .stopped, "Al alcanzar trimEndFrame debe detenerse automáticamente")
    }

    // MARK: - Helpers

    private func assertAllChannelsHaveAlignedImpulse(
        output: [[Float]],
        expectedChannelSums: [Float],
        context: String
    ) {
        XCTAssertEqual(output.count, expectedChannelSums.count, "Conteo de canales inesperado en \(context)")

        var detectedIndices: [Int] = []
        for ch in 0..<output.count {
            let samples = output[ch]
            var peakIndex = -1
            var peakValue: Float = 0.0
            for (idx, sample) in samples.enumerated() {
                if abs(sample) > peakValue {
                    peakValue = abs(sample)
                    peakIndex = idx
                }
            }

            XCTAssertGreaterThanOrEqual(peakIndex, 1, "No se detectó impulso en canal \(ch + 1) en \(context)")
            XCTAssertLessThan(peakIndex + 1, samples.count, "Impulso demasiado cerca del final del bloque en \(context)")
            XCTAssertEqual(
                peakValue,
                expectedChannelSums[ch],
                accuracy: 1e-4,
                "La amplitud del impulso en canal \(ch + 1) debe igualar la suma exacta de todas las pistas del bus (\(context))"
            )
            XCTAssertEqual(
                samples[peakIndex - 1],
                0.0,
                accuracy: 1e-6,
                "Muestra anterior al impulso debe ser 0 en canal \(ch + 1) (\(context)); si no es 0 hay desfase"
            )
            XCTAssertEqual(
                samples[peakIndex + 1],
                0.0,
                accuracy: 1e-6,
                "Muestra posterior al impulso debe ser 0 en canal \(ch + 1) (\(context)); si no es 0 hay desfase"
            )
            detectedIndices.append(peakIndex)
        }

        let minIndex = detectedIndices.min() ?? -1
        let maxIndex = detectedIndices.max() ?? -1
        XCTAssertEqual(
            maxIndex - minIndex,
            0,
            "Diferencia entre canales debe ser estrictamente 0 muestras en \(context); índices=\(detectedIndices)"
        )
    }

    private func assertAllTracksShareSameTimelineFrame(
        _ engine: AudioEngine,
        expectedCount: Int,
        context: String
    ) {
        let frames = engine.activeTrackTimelineFrames()
        XCTAssertEqual(frames.count, expectedCount, "Conteo de pistas en \(context)")
        let uniqueFrames = Set(frames)
        XCTAssertEqual(
            uniqueFrames.count,
            1,
            "Todas las \(expectedCount) pistas deben estar exactamente en la misma muestra en \(context): \(frames)"
        )
    }

    private func assertMaxStep(_ samples: [Float], maxAllowedStep: Float, context: String) {
        guard samples.count > 1 else { return }
        var maxDelta: Float = 0.0
        for i in 1..<samples.count {
            let delta = abs(samples[i] - samples[i - 1])
            if delta > maxDelta {
                maxDelta = delta
            }
        }
        XCTAssertLessThanOrEqual(
            maxDelta,
            maxAllowedStep,
            "Salto brusco detectado (\(maxDelta)) en \(context)"
        )
    }

    private func writeImpulseStereoWAV48k(
        to url: URL,
        totalFrames: Int64,
        impulseFrames: Set<Int64>,
        leftAmplitude: Float,
        rightAmplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 16_384
        var buffer = Array(repeating: Float(0.0), count: chunkFrames * 2)
        var written: Int64 = 0

        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<(n * 2) {
                buffer[i] = 0.0
            }
            for frame in 0..<n {
                let absFrame = written + Int64(frame)
                if impulseFrames.contains(absFrame) {
                    buffer[frame * 2] = leftAmplitude
                    buffer[frame * 2 + 1] = rightAmplitude
                }
            }
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeConstantStereoWAV48k(
        to url: URL,
        totalFrames: Int64,
        value: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 8_192
        let buffer = Array(repeating: value, count: chunkFrames * 2)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }
}
