import CSequenceAudio
import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas exhaustivas de la Entrega 3B, Parte 3 (Frecuencia de salida y convertidor único en C).
/// Todas corren con audio sintético generado y salida simulada (sin hardware real ni sonido),
/// respetando pausas breves para no pedir audio más rápido de lo que lee el disco.
final class SampleRateConversionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "SampleRateConversionTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. A1 repetida a 44.1 kHz: 16 pistas estéreo alineadas tras 20 saltos

    func testA1_SixteenStereoTracksAlignedAt44100HzAfter20Seeks() throws {
        let totalFrames: Int64 = 480_000 // 10 segundos a 48 kHz
        let initialImpulseFrame: Int64 = 480 // 10 ms después del inicio (tras la rampa de 5 ms = 240 muestras)

        let seekTargets: [Int64] = [
            12_000, 95_000, 4_000, 180_000, 32_700,
            260_000, 65_600, 410_000, 1_000, 330_000,
            145_000, 440_000, 8_500, 215_000, 380_000,
            52_000, 290_000, 120_000, 460_000, 20_000
        ]
        XCTAssertEqual(seekTargets.count, 20)

        let impulseOffsetAfterSeek: Int64 = 500
        var impulseFrames = Set<Int64>([initialImpulseFrame])
        for target in seekTargets {
            impulseFrames.insert(target + impulseOffsetAfterSeek)
        }

        let categories: [TrackCategory] = [
            .click,                 // ch 1 (mono)
            .guide,                 // ch 2 (mono)
            .drums, .drums, .drums, // ch 3-4
            .bass, .bass, .bass,    // ch 5-6
            .keys, .keys, .keys, .keys,       // ch 7-8
            .vocals, .vocals, .vocals, .vocals // ch 9-10
        ]
        XCTAssertEqual(categories.count, 16)

        let trackAmp: Float = 0.05
        var tracks: [Track] = []
        var trackURLs: [UUID: URL] = [:]

        for idx in 0..<16 {
            let trackID = UUID()
            let fileURL = tempDir.appendingPathComponent("a1_44k_track_\(idx).wav")
            try writeImpulseStereoWAV48k(
                to: fileURL,
                totalFrames: totalFrames,
                impulseFrames: impulseFrames,
                leftAmplitude: trackAmp,
                rightAmplitude: trackAmp * 0.8
            )
            let cat = categories[idx]
            let track = Track(
                id: trackID,
                name: "Pista \(idx + 1)",
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: cat,
                busID: cat.defaultBusID,
                channelCount: 2,
                sampleRate: LibraryAudioFormat.sampleRate,
                frameCount: totalFrames
            )
            tracks.append(track)
            trackURLs[trackID] = fileURL
        }

        let song = Song(
            title: "A1 44.1 kHz",
            sourceFolderName: "A1_44k",
            durationFrames: totalFrames,
            tracks: tracks
        )

        // Salida simulada de 10 canales que declara SOLO 44.1 kHz.
        let backend = SimulatedAudioOutputBackend(
            uid: "sim-a1-44k-10ch",
            name: "Interfaz Solo 44.1 kHz (10 sal.)",
            outputChannelCount: 10,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100]
        )
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 65_536, rampDurationMs: 5.0, diskChunkFrames: 16_384)
        )

        _ = try engine.selectOutputDevice(uid: "sim-a1-44k-10ch")
        XCTAssertEqual(engine.snapshot().outputSampleRateMode, .convertingForRehearsal(outputSampleRate: 44_100))
        XCTAssertTrue(engine.isSampleRateConverterActive())

        try engine.loadSong(song, audioURLResolver: { trackURLs[$0.id]! })
        try engine.play()

        // 1) Alineación al iniciar
        let initialOut = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)
        assertAllChannelsPeakAtSameSample(output: initialOut, expectedChannelCount: 10, context: "inicio a 44.1 kHz")
        assertAllTracksShareSameTimelineFrame(engine, expectedCount: 16, context: "inicio a 44.1 kHz")

        // 2) Alineación tras 20 saltos (mezclando saltos en reproducción y en pausa)
        for (seekIdx, targetFrame) in seekTargets.enumerated() {
            let pauseBefore = (seekIdx % 5 == 4)
            if pauseBefore {
                engine.pause()
                _ = renderPaced(backend: backend, totalFrames: 512, blockSize: 256)
            }

            XCTAssertTrue(engine.seek(toFrame: targetFrame, waitForPrefillTimeoutMs: 2_000))

            if pauseBefore {
                try engine.play()
            }

            let captured = renderPaced(backend: backend, totalFrames: 1_536, blockSize: 256)
            assertAllChannelsPeakAtSameSample(
                output: captured,
                expectedChannelCount: 10,
                context: "salto #\(seekIdx + 1) a muestra \(targetFrame) (44.1 kHz)"
            )
            assertAllTracksShareSameTimelineFrame(engine, expectedCount: 16, context: "salto #\(seekIdx + 1) (44.1 kHz)")
        }

        let diag = engine.diagnostics()
        XCTAssertEqual(diag.underrunCount, 0, "Cero underruns en A1 a 44.1 kHz")
        XCTAssertTrue(diag.isSampleRateConverting)
    }

    // MARK: - 2. A2 repetida a 44.1 kHz: ninguna fuga entre canales

    func testA2_ZeroCrossChannelLeakageAt44100Hz() throws {
        let totalFrames: Int64 = 24_000
        let specs: [(category: TrackCategory, leftVal: Float, rightVal: Float, expectedChannels: [Int])] = [
            (.click, 0.40, 0.40, [0]),
            (.guide, 0.35, 0.35, [1]),
            (.drums, 0.30, 0.20, [2, 3]),
            (.bass, 0.28, 0.18, [4, 5]),
            (.keys, 0.26, 0.16, [6, 7]),
            (.vocals, 0.24, 0.14, [8, 9])
        ]

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-a2-44k",
            name: "Interfaz Solo 44.1 kHz (10 sal.)",
            outputChannelCount: 10,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100]
        )
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-a2-44k")
        XCTAssertTrue(engine.isSampleRateConverterActive())

        for (idx, spec) in specs.enumerated() {
            let fileURL = tempDir.appendingPathComponent("a2_44k_\(idx).wav")
            try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, leftValue: spec.leftVal, rightValue: spec.rightVal)
            let track = Track(
                name: spec.category.displayNameES,
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: spec.category,
                busID: spec.category.defaultBusID,
                channelCount: 2,
                frameCount: totalFrames
            )
            let song = Song(title: "A2 \(spec.category.displayNameES)", sourceFolderName: "A2", durationFrames: totalFrames, tracks: [track])

            try engine.loadSong(song, audioURLResolver: { _ in fileURL })
            try engine.play()

            let out = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)
            XCTAssertEqual(out.count, 10)
            for ch in 0..<10 {
                if spec.expectedChannels.contains(ch) {
                    let expected: Float
                    if spec.expectedChannels.count == 1 {
                        expected = (spec.leftVal + spec.rightVal) * 0.5
                    } else if ch == spec.expectedChannels[0] {
                        expected = spec.leftVal
                    } else {
                        expected = spec.rightVal
                    }
                    XCTAssertEqual(out[ch][600], expected, accuracy: 1e-3, "Canal \(ch + 1) debe recibir su señal a 44.1 kHz")
                } else {
                    let peak = out[ch].map { abs($0) }.max() ?? 0.0
                    XCTAssertEqual(peak, 0.0, accuracy: 1e-7, "Cero fuga en canal \(ch + 1) a 44.1 kHz (pico=\(peak))")
                }
            }
            engine.stop(immediate: true)
        }
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)
    }

    // MARK: - 3. Tono de 1 kHz sigue en 1 kHz; tono sobre 22.05 kHz atenuado >= 80 dB

    func testOneKHzTonePreservedAndAbove22050HzAttenuatedAtLeast80dB() throws {
        let totalFrames: Int64 = 96_000 // 2 segundos a 48 kHz
        let sine1kURL = tempDir.appendingPathComponent("sine_1khz.wav")
        try writeMonoSineWAV48k(to: sine1kURL, totalFrames: totalFrames, frequencyHz: 1_000.0, amplitude: 0.8)

        let track1k = Track(
            name: "1 kHz",
            originalFileName: sine1kURL.lastPathComponent,
            originalFormat: .wav,
            relativeAudioPath: sine1kURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 1,
            frameCount: totalFrames
        )
        let song1k = Song(title: "1 kHz", sourceFolderName: "1k", durationFrames: totalFrames, tracks: [track1k])

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-bt-44k",
            name: "Parlante Bluetooth 44.1 kHz",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100],
            isBluetooth: true
        )
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-bt-44k")
        try engine.loadSong(song1k, audioURLResolver: { _ in sine1kURL })
        try engine.play()

        // Capturar 1.2 segundos a 44.1 kHz (52 920 muestras)
        let out1k = renderPaced(backend: backend, totalFrames: 52_920, blockSize: 512)[0]
        // Analizar ventana estable de 32 768 muestras tras la rampa inicial (desde muestra 4 096)
        let steady1k = Array(out1k[4_096..<(4_096 + 32_768)])
        let measuredFreq = estimateDominantFrequencyHz(samples: steady1k, sampleRate: 44_100.0, searchMinHz: 950, searchMaxHz: 1_050)
        let measuredRMS = rms(steady1k)
        let expectedRMS = 0.8 / sqrt(2.0)

        XCTAssertEqual(measuredFreq, 1_000.0, accuracy: 0.5, "El tono de 1 kHz debe seguir en 1 kHz (medido: \(measuredFreq) Hz)")
        XCTAssertEqual(measuredRMS, expectedRMS, accuracy: 0.005, "La amplitud a 1 kHz debe mantenerse intacta")

        // Anti-aliasing: tonos por encima de 22.05 kHz deben atenuarse al menos 80 dB
        for aliasFreq in [22_150.0, 22_500.0, 23_000.0] {
            engine.stop(immediate: true)
            let highURL = tempDir.appendingPathComponent("sine_\(Int(aliasFreq)).wav")
            try writeMonoSineWAV48k(to: highURL, totalFrames: totalFrames, frequencyHz: aliasFreq, amplitude: 0.8)
            let tHigh = Track(
                name: "High \(Int(aliasFreq))",
                originalFileName: highURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: highURL.lastPathComponent,
                category: .click,
                busID: .click,
                channelCount: 1,
                frameCount: totalFrames
            )
            let songHigh = Song(title: "High", sourceFolderName: "High", durationFrames: totalFrames, tracks: [tHigh])
            try engine.loadSong(songHigh, audioURLResolver: { _ in highURL })
            try engine.play()

            let outHigh = renderPaced(backend: backend, totalFrames: 16_384, blockSize: 512)[0]
            let steadyHigh = Array(outHigh[2_048..<14_336])
            let residualRMS = rms(steadyHigh)
            let attenuationDB = residualRMS > 1e-12 ? (20.0 * log10(expectedRMS / residualRMS)) : 200.0
            print("ANTI_ALIASING | freq=\(Int(aliasFreq)) Hz | attenuation=\(String(format: "%.1f", attenuationDB)) dB")
            XCTAssertGreaterThanOrEqual(
                attenuationDB,
                80.0,
                "Tono de \(Int(aliasFreq)) Hz (> 22.05 kHz) debe atenuarse >= 80 dB (medido: \(attenuationDB) dB)"
            )
        }
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)
    }

    // MARK: - 4. Duración exacta y cero deriva en 10 minutos simulados a 44.1 kHz

    func testExactDurationAndZeroDriftOverTenSimulatedMinutesAt44100Hz() throws {
        // 10 minutos exactos a 48 kHz = 28 800 000 muestras -> a 44.1 kHz = 26 460 000 muestras
        let totalFrames48k: Int64 = 600 * 48_000
        let firstImpulse48k: Int64 = 48_000              // t = 1.000 s -> 44 100 a 44.1 kHz
        let lastImpulse48k: Int64 = 599 * 48_000         // t = 599.000 s -> 26 415 900 a 44.1 kHz
        let wavURL = tempDir.appendingPathComponent("ten_minutes_48k.wav")
        try writeImpulseMonoWAV48k(
            to: wavURL,
            totalFrames: totalFrames48k,
            impulseFrames: [firstImpulse48k, lastImpulse48k],
            amplitude: 0.9
        )

        let track = Track(
            name: "Click 10m",
            originalFileName: wavURL.lastPathComponent,
            originalFormat: .wav,
            relativeAudioPath: wavURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 1,
            frameCount: totalFrames48k
        )
        let song = Song(title: "10 Minutos", sourceFolderName: "10m", durationFrames: totalFrames48k, tracks: [track])

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-10m-44k",
            name: "Bluetooth 44.1 kHz",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100],
            isBluetooth: true
        )
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 131_072, rampDurationMs: 5.0, diskChunkFrames: 32_768)
        )

        _ = try engine.selectOutputDevice(uid: "sim-10m-44k")
        try engine.loadSong(song, audioURLResolver: { _ in wavURL })
        try engine.play()

        let expectedTotalOutFrames: Int64 = 600 * 44_100 // 26 460 000
        let blockSize = 4_096
        var totalRenderedOut: Int64 = 0
        var firstPeakPos: Int64 = -1
        var firstPeakVal: Float = 0.0
        var lastPeakPos: Int64 = -1
        var lastPeakVal: Float = 0.0
        var stoppedAtOutFrame: Int64 = -1
        var framesSinceSleep = 0

        // Renderizar con pausas breves cada 40 960 muestras para no pedir más rápido de lo que lee el disco.
        while totalRenderedOut < expectedTotalOutFrames + 8_192 {
            let block = backend.renderNextBlock(frameCount: blockSize)[0]
            for i in 0..<block.count {
                let globalIdx = totalRenderedOut + Int64(i)
                let a = abs(block[i])
                if globalIdx >= 40_000 && globalIdx <= 48_000 {
                    if a > firstPeakVal {
                        firstPeakVal = a
                        firstPeakPos = globalIdx
                    }
                } else if globalIdx >= 26_410_000 && globalIdx <= 26_422_000 {
                    if a > lastPeakVal {
                        lastPeakVal = a
                        lastPeakPos = globalIdx
                    }
                }
            }
            totalRenderedOut += Int64(block.count)
            framesSinceSleep += block.count

            if stoppedAtOutFrame < 0 && engine.snapshot().transportState == .stopped {
                stoppedAtOutFrame = totalRenderedOut
                break
            }

            if framesSinceSleep >= 40_960 {
                framesSinceSleep = 0
                usleep(9_000)
            }
        }

        XCTAssertGreaterThan(firstPeakVal, 0.5, "Debe detectarse el impulso en t=1 s")
        XCTAssertGreaterThan(lastPeakVal, 0.5, "Debe detectarse el impulso en t=599 s")
        XCTAssertEqual(firstPeakPos, 44_100, accuracy: 1, "Impulso inicial a t=1.000 s en muestra 44 100")
        XCTAssertEqual(lastPeakPos, 26_415_900, accuracy: 1, "Impulso final a t=599.000 s en muestra 26 415 900 (sin deriva)")
        let deltaSamples = lastPeakPos - firstPeakPos
        let expectedDelta: Int64 = 598 * 44_100 // 26 371 800
        XCTAssertEqual(deltaSamples, expectedDelta, accuracy: 1, "Cero deriva entre t=1 s y t=599 s")

        // La detención al fin de canción debe coincidir con 10 minutos exactos (tolerancia de 1 bloque de 4096)
        XCTAssertGreaterThan(stoppedAtOutFrame, 0)
        XCTAssertEqual(stoppedAtOutFrame, expectedTotalOutFrames, accuracy: Int64(blockSize + 128))

        let snap = engine.snapshot()
        XCTAssertEqual(snap.currentFrame, totalFrames48k, "Posición y fin de canción siguen en muestras de 48 kHz")
        XCTAssertEqual(engine.diagnostics().underrunCount, 0, "Cero underruns en 10 minutos simulados")
    }

    // MARK: - 5. Bloques de 1, 64, 441, 512 y 4096 producen audio idéntico

    func testBlockSizes_1_64_441_512_4096_ProduceIdenticalOutputAt44100Hz() throws {
        let totalFrames: Int64 = 48_000
        let sineURL = tempDir.appendingPathComponent("blocks_1k.wav")
        try writeMonoSineWAV48k(to: sineURL, totalFrames: totalFrames, frequencyHz: 1_000.0, amplitude: 0.6)

        let track = Track(
            name: "Seno",
            originalFileName: sineURL.lastPathComponent,
            originalFormat: .wav,
            relativeAudioPath: sineURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 1,
            frameCount: totalFrames
        )
        let song = Song(title: "Bloques", sourceFolderName: "Blocks", durationFrames: totalFrames, tracks: [track])

        let blockSizes = [1, 64, 441, 512, 4_096]
        let framesToCapture = 8_192
        var outputsByBlockSize: [Int: [Float]] = [:]

        for blockSize in blockSizes {
            let backend = SimulatedAudioOutputBackend(
                uid: "sim-blk-\(blockSize)",
                name: "Sim 44.1 kHz",
                outputChannelCount: 2,
                nominalSampleRate: 44_100,
                supportedSampleRates: [44_100]
            )
            let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
            _ = try engine.selectOutputDevice(uid: "sim-blk-\(blockSize)")
            try engine.loadSong(song, audioURLResolver: { _ in sineURL })
            try engine.play()

            let captured = renderPaced(backend: backend, totalFrames: framesToCapture, blockSize: blockSize)[0]
            XCTAssertEqual(captured.count, framesToCapture)
            XCTAssertEqual(engine.diagnostics().underrunCount, 0, "Cero underruns con bloque \(blockSize)")
            outputsByBlockSize[blockSize] = captured
        }

        let reference = try XCTUnwrap(outputsByBlockSize[512])
        for blockSize in blockSizes {
            let candidate = try XCTUnwrap(outputsByBlockSize[blockSize])
            var maxDiff: Float = 0.0
            for i in 0..<framesToCapture {
                let d = abs(candidate[i] - reference[i])
                if d > maxDiff { maxDiff = d }
            }
            XCTAssertLessThan(maxDiff, 1e-6, "El bloque de tamaño \(blockSize) debe producir la misma señal que 512 (maxDiff=\(maxDiff))")
        }
    }

    // MARK: - 6. Saltos y cambio de canción sin restos del audio anterior

    func testSeeksAndSongChangesLeaveZeroResidualAudioAt44100Hz() throws {
        let totalFrames: Int64 = 48_000
        // Canción A: primera mitad 0.8 constante, segunda mitad silencio absoluto (0.0)
        let splitURL = tempDir.appendingPathComponent("split_loud_silent.wav")
        try writeSplitMonoWAV48k(to: splitURL, totalFrames: totalFrames, loudUntilFrame: 24_000, loudValue: 0.8)
        let trackA = Track(name: "A", originalFileName: splitURL.lastPathComponent, originalFormat: .wav, relativeAudioPath: splitURL.lastPathComponent, category: .click, busID: .click, channelCount: 1, frameCount: totalFrames)
        let songA = Song(title: "Song A", sourceFolderName: "A", durationFrames: totalFrames, tracks: [trackA])

        // Canción B: silencio absoluto (0.0) en toda su duración
        let silentURL = tempDir.appendingPathComponent("all_silent.wav")
        try writeSplitMonoWAV48k(to: silentURL, totalFrames: totalFrames, loudUntilFrame: 0, loudValue: 0.0)
        let trackB = Track(name: "B", originalFileName: silentURL.lastPathComponent, originalFormat: .wav, relativeAudioPath: silentURL.lastPathComponent, category: .click, busID: .click, channelCount: 1, frameCount: totalFrames)
        let songB = Song(title: "Song B", sourceFolderName: "B", durationFrames: totalFrames, tracks: [trackB])

        let urlMap: [UUID: URL] = [trackA.id: splitURL, trackB.id: silentURL]

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-res-44k",
            name: "Sim Residual 44.1 kHz",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100]
        )
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-res-44k")

        // Caso 1: Salto en reproducción hacia silencio -> tras completar la rampa de bajada (<= 240 muestras @ 48k) + drenado (128), cero restos.
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let loudOut = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)[0]
        XCTAssertGreaterThan(loudOut[600], 0.75)

        XCTAssertTrue(engine.seek(toFrame: 30_000, waitForPrefillTimeoutMs: 2_000))
        let afterSeekOut = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)[0]
        // Después de ~368 muestras @ 48k (~340 muestras @ 44.1k), debe ser silencio estricto 0.0
        let maxResidualAfterLiveSeek = afterSeekOut[400..<1_024].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxResidualAfterLiveSeek, 0.0, accuracy: 1e-7, "No deben quedar restos tras un salto en reproducción")

        // Caso 2: Salto en pausa hacia silencio -> silencio estricto desde la muestra 0 al reanudar.
        XCTAssertTrue(engine.seek(toFrame: 0, waitForPrefillTimeoutMs: 2_000))
        _ = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)
        engine.pause()
        _ = renderPaced(backend: backend, totalFrames: 512, blockSize: 256)
        XCTAssertTrue(engine.seek(toFrame: 30_000, waitForPrefillTimeoutMs: 2_000))
        try engine.play()
        let afterPausedSeekOut = renderPaced(backend: backend, totalFrames: 512, blockSize: 256)[0]
        let maxResidualAfterPausedSeek = afterPausedSeekOut.map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxResidualAfterPausedSeek, 0.0, accuracy: 1e-7, "Cero restos desde muestra 0 tras salto en pausa")

        // Caso 3: Cambio de canción (loadSong) desde canción fuerte a canción silenciosa -> cero restos desde muestra 0.
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let loudBeforeSwitch = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)[0]
        XCTAssertGreaterThan(loudBeforeSwitch[600], 0.75)

        engine.stop(immediate: true)
        try engine.loadSong(songB, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let songBOut = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)[0]
        let maxResidualAfterSongChange = songBOut.map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxResidualAfterSongChange, 0.0, accuracy: 1e-7, "Cero restos de Canción A al cambiar a Canción B")

        // Caso 4: Cambio mediante activatePreloadedNextSong -> cero restos desde muestra 0.
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        _ = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)
        engine.stop(immediate: true)
        try engine.activatePreloadedNextSong()
        try engine.play()
        let promotedOut = renderPaced(backend: backend, totalFrames: 1_024, blockSize: 256)[0]
        XCTAssertEqual(promotedOut.map { abs($0) }.max() ?? 1.0, 0.0, accuracy: 1e-7, "Cero restos tras activatePreloadedNextSong")
    }

    // MARK: - 7. A 48 kHz no actúa el convertidor y el audio no cambia (bit a bit)

    func test48kHzBypassesConverterAndLeavesAudioUnchangedBitForBit() throws {
        let totalFrames: Int64 = 16_384
        // Señal de 23 kHz (si pasara por el convertidor anti-aliasing caería > 95 dB; a 48 kHz debe pasar intacta bit a bit)
        let wavURL = tempDir.appendingPathComponent("bypass_23khz.wav")
        var expectedSamples = [Float](repeating: 0, count: Int(totalFrames))
        let writer = try PCM48kWAVWriter(url: wavURL, channelCount: 1)
        for i in 0..<Int(totalFrames) {
            let s = Float(sin(2.0 * Double.pi * 23_000.0 * Double(i) / 48_000.0)) * 0.75
            expectedSamples[i] = s
        }
        try expectedSamples.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: Int(totalFrames)) }
        try writer.finalize()

        let track = Track(
            name: "23kHz",
            originalFileName: wavURL.lastPathComponent,
            originalFormat: .wav,
            relativeAudioPath: wavURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 1,
            frameCount: totalFrames
        )
        let song = Song(title: "Bypass 48k", sourceFolderName: "Bypass", durationFrames: totalFrames, tracks: [track])

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-48k-bypass",
            name: "Interfaz 48 kHz",
            outputChannelCount: 2,
            nominalSampleRate: 48_000,
            supportedSampleRates: [48_000]
        )
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-48k-bypass")
        XCTAssertEqual(engine.snapshot().outputSampleRateMode, .native48kHz)
        XCTAssertFalse(engine.isSampleRateConverterActive(), "A 48 kHz el convertidor no debe actuar")
        XCTAssertFalse(engine.diagnostics().isSampleRateConverting)

        try engine.loadSong(song, audioURLResolver: { _ in wavURL })
        try engine.play()

        let out = renderPaced(backend: backend, totalFrames: 4_096, blockSize: 256)[0]
        // Tras la rampa de 240 muestras (desde muestra 512), cada muestra debe ser bit a bit idéntica a la fuente
        for i in 512..<4_096 {
            XCTAssertEqual(out[i], expectedSamples[i], accuracy: 0.0, "A 48 kHz el audio no debe alterarse en muestra \(i)")
        }
    }

    // MARK: - 8. Pista generada «Indicaciones» (48 kHz) alineada con Click a 44.1 kHz (B.6)

    func testCueTrackIndicacionesAlignedWithClickThrough44100Converter() async throws {
        let workspace = try SequenceWorkspace(rootURL: tempDir.appendingPathComponent("CueAlignWS"))
        let totalFrames: Int64 = 96_000
        let targetBeatFrame: Int64 = 48_000 // exactamente t = 1.000 s a 48 kHz

        // Crear pista Click con impulso exacto en targetBeatFrame
        let clickURL = tempDir.appendingPathComponent("click_cue.wav")
        try writeImpulseMonoWAV48k(to: clickURL, totalFrames: totalFrames, impulseFrames: [targetBeatFrame], amplitude: 0.7)
        let songFolder = tempDir.appendingPathComponent("SongFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)
        let clickInFolder = songFolder.appendingPathComponent("Click.wav")
        try FileManager.default.copyItem(at: clickURL, to: clickInFolder)

        let importedSong = try await workspace.importer.importSong(from: songFolder)

        // Crear una voz personalizada con impulso exacto en golpe_ms = 5.0 ms (muestra 240, fuera de cualquier rampa de borde)
        let customVoice = try workspace.cues.createCustomPhrase(name: "Coro Test")
        var voiceSamples = [Float](repeating: 0.0, count: 960)
        voiceSamples[240] = 0.7
        _ = try workspace.cues.saveCustomPhraseAudio(
            phraseID: customVoice.id,
            samples48kMono: voiceSamples,
            golpeMs: 5.0
        )

        var cueDoc = workspace.cues.document(for: importedSong.id)
        cueDoc.cues = [
            CueEvent(
                targetFrame: targetBeatFrame,
                phrase: .custom(phraseID: customVoice.id),
                leadIn: .seconds(0.0),
                countIn: .none
            )
        ]
        try workspace.cues.saveDocument(cueDoc)

        _ = try CueTrackRenderer.renderTrack(
            for: importedSong,
            document: cueDoc,
            cueStore: workspace.cues,
            universalPack: nil,
            normalizeVoiceLevels: false
        )

        let playbackSong = workspace.playbackSong(for: importedSong)
        XCTAssertTrue(playbackSong.tracks.contains(where: { CueTrackSupport.isCueTrack($0, songID: importedSong.id) }))

        // Dispositivo de 4 salidas solo 44.1 kHz -> Click en salida 1 (índice 0), Indicaciones hereda Guía en salida 2 (índice 1)
        let backend = SimulatedAudioOutputBackend(
            uid: "sim-cue-44k",
            name: "Sim Cue 44.1 kHz",
            outputChannelCount: 4,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100]
        )
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        _ = try engine.selectOutputDevice(uid: "sim-cue-44k")
        XCTAssertTrue(engine.isSampleRateConverterActive())

        try engine.loadSong(playbackSong, library: workspace.library)
        try engine.play()

        let out = renderPaced(backend: backend, totalFrames: 50_000, blockSize: 512)
        let clickPeakIdx = peakIndex(in: out[0])
        let cuePeakIdx = peakIndex(in: out[1])

        XCTAssertEqual(clickPeakIdx, 44_100, accuracy: 1, "Click debe sonar en la muestra 44 100 (t=1.000 s)")
        XCTAssertEqual(cuePeakIdx, clickPeakIdx, "«Indicaciones» y Click deben mantenerse alineados muestra a muestra a 44.1 kHz")
        XCTAssertGreaterThan(abs(out[1][cuePeakIdx]), 0.4)
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)
    }

    // MARK: - 9. Tiempo del callback con 16 pistas, medidores y conversión activos (cero underruns)

    func testCallbackTiming16TracksMetersAndConversionAt44100HzZeroUnderruns() throws {
        let totalFrames: Int64 = 240_000 // 5 segundos a 48 kHz
        let categories: [TrackCategory] = [
            .click, .guide,
            .drums, .drums, .drums,
            .bass, .bass, .bass,
            .keys, .keys, .keys, .keys,
            .vocals, .vocals, .vocals, .vocals
        ]

        var tracks: [Track] = []
        var urlMap: [UUID: URL] = [:]
        for idx in 0..<16 {
            let url = tempDir.appendingPathComponent("perf_track_\(idx).wav")
            try writeStereoSineWAV48k(
                to: url,
                totalFrames: totalFrames,
                frequencyHz: 220.0 + Double(idx) * 55.0,
                amplitude: 0.05
            )
            let cat = categories[idx]
            let track = Track(
                name: "Pista \(idx + 1)",
                originalFileName: url.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: url.lastPathComponent,
                category: cat,
                busID: cat.defaultBusID,
                channelCount: 2,
                frameCount: totalFrames
            )
            tracks.append(track)
            urlMap[track.id] = url
        }

        let song = Song(title: "Perf 16p 44.1k", sourceFolderName: "Perf", durationFrames: totalFrames, tracks: tracks)

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-perf-44k",
            name: "Perf 10ch Solo 44.1 kHz",
            outputChannelCount: 10,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100]
        )
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 65_536, rampDurationMs: 5.0, diskChunkFrames: 16_384)
        )
        _ = try engine.selectOutputDevice(uid: "sim-perf-44k")
        engine.setMeteringEnabled(true)
        try engine.loadSong(song, audioURLResolver: { urlMap[$0.id]! })
        engine.resetDiagnostics()
        try engine.play()

        let blockSize = 512
        let blockBudgetUs = (Double(blockSize) / 44_100.0) * 1_000_000.0 // 11 609.98 us
        let numCallbacks = 200
        var durationsUs: [Double] = []
        durationsUs.reserveCapacity(numCallbacks)

        for i in 0..<numCallbacks {
            _ = backend.renderNextBlock(frameCount: blockSize)
            let diag = engine.diagnostics()
            durationsUs.append(diag.lastCallbackDurationMicroseconds)
            if i % 8 == 7 {
                _ = engine.consumeMeters()
                usleep(3_000) // ritmo realista para el hilo lector de disco
            }
        }

        let finalDiag = engine.diagnostics()
        let avgUs = durationsUs.reduce(0.0, +) / Double(max(1, durationsUs.count))
        let sorted = durationsUs.sorted()
        let p95Us = sorted[Int(Double(sorted.count - 1) * 0.95)]
        let maxUs = finalDiag.maxCallbackDurationMicroseconds

        print(String(
            format: "CALLBACK_PERF_44_1KHZ_16TRACKS_METERS | blocks=%d x %d | avg=%.1f us | p95=%.1f us | max=%.1f us | budget=%.1f us | underruns=%llu",
            numCallbacks, blockSize, avgUs, p95Us, maxUs, blockBudgetUs, finalDiag.underrunCount
        ))

        XCTAssertEqual(finalDiag.underrunCount, 0, "Debe haber cero underruns con 16 pistas, medidores y conversión a 44.1 kHz")
        XCTAssertTrue(finalDiag.isSampleRateConverting)
        XCTAssertLessThan(avgUs, blockBudgetUs * 0.5, "El promedio del callback debe quedar muy por debajo del presupuesto de tiempo real")
    }

    // MARK: - Helpers

    private func renderPaced(
        backend: SimulatedAudioOutputBackend,
        totalFrames: Int,
        blockSize: Int
    ) -> [[Float]] {
        let chCount = backend.currentDevice?.outputChannelCount ?? 0
        guard chCount > 0, totalFrames > 0 else { return [] }
        var acc = Array(repeating: [Float](), count: chCount)
        for ch in 0..<chCount { acc[ch].reserveCapacity(totalFrames) }

        var remaining = totalFrames
        var sincePause = 0
        while remaining > 0 {
            let n = min(remaining, max(1, blockSize))
            let block = backend.renderNextBlock(frameCount: n)
            for ch in 0..<chCount { acc[ch].append(contentsOf: block[ch]) }
            remaining -= n
            sincePause += n
            if sincePause >= 8_192 {
                sincePause = 0
                usleep(2_000)
            }
        }
        return acc
    }

    private func assertAllChannelsPeakAtSameSample(
        output: [[Float]],
        expectedChannelCount: Int,
        context: String
    ) {
        XCTAssertEqual(output.count, expectedChannelCount, "Conteo de canales en \(context)")
        var peaks: [Int] = []
        for ch in 0..<output.count {
            let idx = peakIndex(in: output[ch])
            XCTAssertGreaterThan(idx, 0, "Debe detectarse impulso en canal \(ch + 1) en \(context)")
            XCTAssertGreaterThan(abs(output[ch][idx]), 0.01, "Pico significativo en canal \(ch + 1) en \(context)")
            peaks.append(idx)
        }
        let minIdx = peaks.min() ?? -1
        let maxIdx = peaks.max() ?? -1
        XCTAssertEqual(maxIdx - minIdx, 0, "Todos los canales deben coincidir exactamente en la misma muestra en \(context): \(peaks)")
    }

    private func assertAllTracksShareSameTimelineFrame(_ engine: AudioEngine, expectedCount: Int, context: String) {
        let frames = engine.activeTrackTimelineFrames()
        XCTAssertEqual(frames.count, expectedCount, "Conteo de pistas en \(context)")
        XCTAssertEqual(Set(frames).count, 1, "Todas las \(expectedCount) pistas deben compartir exactamente la misma muestra 48 kHz en \(context)")
    }

    private func peakIndex(in samples: [Float]) -> Int {
        var bestIdx = -1
        var bestVal: Float = 0.0
        for (i, s) in samples.enumerated() {
            let a = abs(s)
            if a > bestVal {
                bestVal = a
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq = 0.0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return sqrt(sumSq / Double(samples.count))
    }

    /// Estima la frecuencia dominante mediante evaluación DFT fina con ventana de Hann.
    private func estimateDominantFrequencyHz(
        samples: [Float],
        sampleRate: Double,
        searchMinHz: Double,
        searchMaxHz: Double
    ) -> Double {
        let n = samples.count
        guard n > 16 else { return 0.0 }
        var windowed = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            let w = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / Double(n - 1)))
            windowed[i] = Double(samples[i]) * w
        }

        func magnitudeAt(_ freq: Double) -> Double {
            let omega = 2.0 * Double.pi * freq / sampleRate
            let coeff = 2.0 * cos(omega)
            var s0 = 0.0
            var s1 = 0.0
            var s2 = 0.0
            for x in windowed {
                s0 = x + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            return s1 * s1 + s2 * s2 - coeff * s1 * s2
        }

        var bestFreq = searchMinHz
        var bestMag = -1.0
        var f = searchMinHz
        while f <= searchMaxHz {
            let mag = magnitudeAt(f)
            if mag > bestMag {
                bestMag = mag
                bestFreq = f
            }
            f += 1.0
        }

        // Refinamiento fino a 0.05 Hz alrededor del pico
        var refinedFreq = bestFreq
        var refinedMag = bestMag
        var rf = max(searchMinHz, bestFreq - 1.0)
        while rf <= min(searchMaxHz, bestFreq + 1.0) {
            let mag = magnitudeAt(rf)
            if mag > refinedMag {
                refinedMag = mag
                refinedFreq = rf
            }
            rf += 0.05
        }
        return refinedFreq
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
        var buffer = [Float](repeating: 0.0, count: chunkFrames * 2)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<(n * 2) { buffer[i] = 0.0 }
            for frame in 0..<n {
                if impulseFrames.contains(written + Int64(frame)) {
                    buffer[frame * 2] = leftAmplitude
                    buffer[frame * 2 + 1] = rightAmplitude
                }
            }
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeImpulseMonoWAV48k(
        to url: URL,
        totalFrames: Int64,
        impulseFrames: Set<Int64>,
        amplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 1)
        let chunkFrames = 65_536
        var buffer = [Float](repeating: 0.0, count: chunkFrames)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            var touched = false
            for frame in 0..<n {
                if impulseFrames.contains(written + Int64(frame)) {
                    buffer[frame] = amplitude
                    touched = true
                }
            }
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            if touched {
                for frame in 0..<n {
                    if impulseFrames.contains(written + Int64(frame)) {
                        buffer[frame] = 0.0
                    }
                }
            }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeStereoConstantWAV48k(
        to url: URL,
        totalFrames: Int64,
        leftValue: Float,
        rightValue: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 8_192
        var buffer = [Float](repeating: 0.0, count: chunkFrames * 2)
        for i in 0..<chunkFrames {
            buffer[i * 2] = leftValue
            buffer[i * 2 + 1] = rightValue
        }
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeMonoSineWAV48k(
        to url: URL,
        totalFrames: Int64,
        frequencyHz: Double,
        amplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 1)
        let chunkFrames = 16_384
        var buffer = [Float](repeating: 0.0, count: chunkFrames)
        let twoPiF = 2.0 * Double.pi * frequencyHz
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<n {
                let sampleIdx = Double(written + Int64(i))
                buffer[i] = Float(sin(twoPiF * sampleIdx / 48_000.0)) * amplitude
            }
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeStereoSineWAV48k(
        to url: URL,
        totalFrames: Int64,
        frequencyHz: Double,
        amplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 16_384
        var buffer = [Float](repeating: 0.0, count: chunkFrames * 2)
        let twoPiF = 2.0 * Double.pi * frequencyHz
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<n {
                let s = Float(sin(twoPiF * Double(written + Int64(i)) / 48_000.0)) * amplitude
                buffer[i * 2] = s
                buffer[i * 2 + 1] = s
            }
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeSplitMonoWAV48k(
        to url: URL,
        totalFrames: Int64,
        loudUntilFrame: Int64,
        loudValue: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 1)
        let chunkFrames = 8_192
        var buffer = [Float](repeating: 0.0, count: chunkFrames)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<n {
                let pos = written + Int64(i)
                buffer[i] = (pos < loudUntilFrame) ? loudValue : 0.0
            }
            try buffer.withUnsafeBufferPointer { try writer.write(samples: $0, frameCount: n) }
            written += Int64(n)
        }
        try writer.finalize()
    }
}
