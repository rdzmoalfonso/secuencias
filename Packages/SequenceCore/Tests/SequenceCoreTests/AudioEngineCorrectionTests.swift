import CSequenceAudio
import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas automáticas de la Corrección 1 de Entrega 2 (puntos 1 a 7).
/// Todas se ejecutan exclusivamente sobre salida simulada (sin hardware ni sonido real),
/// con pausas breves entre bloques para no pedir audio más rápido de lo que lee el disco.
final class AudioEngineCorrectionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "AudioEngineCorrectionTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Punto 1: Pista truncada rechazada al cargar + error de lectura durante reproducción

    func testPoint1_TruncatedTrackRejectedOnLoadAndMidPlaybackReadErrorReportedWithoutDesync() throws {
        // Parte A: archivo WAV en biblioteca más corto que trimEndFrame debe rechazarse al cargar
        // con un mensaje claro en español que incluya el nombre de la pista.
        let requiredFrames: Int64 = 48_000
        let shortFrames: Int64 = 12_000
        let clickURL = tempDir.appendingPathComponent("p1a_click.wav")
        let shortBassURL = tempDir.appendingPathComponent("p1a_bass_short.wav")
        try writeStereoConstantWAV48k(to: clickURL, totalFrames: requiredFrames, value: 0.4)
        try writeStereoConstantWAV48k(to: shortBassURL, totalFrames: shortFrames, value: 0.3)

        let clickTrack = Track(
            name: "Click",
            originalFileName: "p1a_click.wav",
            originalFormat: .wav,
            relativeAudioPath: clickURL.lastPathComponent,
            category: .click,
            busID: .click,
            channelCount: 2,
            frameCount: requiredFrames
        )
        let bassTrack = Track(
            name: "Bajo Eléctrico",
            originalFileName: "p1a_bass_short.wav",
            originalFormat: .wav,
            relativeAudioPath: shortBassURL.lastPathComponent,
            category: .bass,
            busID: .bassAndLoops,
            channelCount: 2,
            frameCount: requiredFrames
        )
        let badSong = Song(
            title: "Canción Truncada",
            sourceFolderName: "P1A",
            durationFrames: requiredFrames,
            trimStartFrame: 0,
            trimEndFrame: requiredFrames,
            tracks: [clickTrack, bassTrack]
        )

        let backend = SimulatedAudioOutputBackend(uid: "sim-p1", name: "Sim P1", outputChannelCount: 10)
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 16_384, rampDurationMs: 5.0, diskChunkFrames: 4_096)
        )
        _ = try engine.selectOutputDevice(uid: "sim-p1")

        let urlMapA: [UUID: URL] = [clickTrack.id: clickURL, bassTrack.id: shortBassURL]
        XCTAssertThrowsError(try engine.loadSong(badSong, audioURLResolver: { urlMapA[$0.id]! })) { error in
            guard case SequenceCoreError.trackAudioFileInvalid(let trackName, let detail) = error else {
                XCTFail("Se esperaba trackAudioFileInvalid, se recibió: \(error)")
                return
            }
            XCTAssertEqual(trackName, "Bajo Eléctrico")
            XCTAssertTrue(detail.contains("Bajo Eléctrico"), "El detalle debe nombrar la pista: \(detail)")
            XCTAssertTrue(error.localizedDescription.contains("Bajo Eléctrico"))
        }

        // Parte B: truncado en disco después de cargar -> detectado en el hilo lector con atómicos,
        // visible en diagnostics(), emite evento en español con el nombre de la pista,
        // y las demás pistas continúan sonando alineadas a 0 muestras sin underruns.
        let totalFramesB: Int64 = 64_000
        let alignedImpulseFrame: Int64 = 40_000
        let clickURLB = tempDir.appendingPathComponent("p1b_click.wav")
        let drumsURLB = tempDir.appendingPathComponent("p1b_drums.wav")
        let keysURLB = tempDir.appendingPathComponent("p1b_keys.wav")

        try writeImpulseStereoWAV48k(to: clickURLB, totalFrames: totalFramesB, impulseFrames: [alignedImpulseFrame], amplitude: 0.5)
        try writeStereoConstantWAV48k(to: drumsURLB, totalFrames: totalFramesB, value: 0.35)
        try writeImpulseStereoWAV48k(to: keysURLB, totalFrames: totalFramesB, impulseFrames: [alignedImpulseFrame], amplitude: 0.45)

        let tClick = Track(name: "Click", originalFileName: "p1b_click.wav", originalFormat: .wav, relativeAudioPath: clickURLB.lastPathComponent, category: .click, busID: .click, channelCount: 2, frameCount: totalFramesB)
        let tDrums = Track(name: "Batería", originalFileName: "p1b_drums.wav", originalFormat: .wav, relativeAudioPath: drumsURLB.lastPathComponent, category: .drums, busID: .drumsAndPercussion, channelCount: 2, frameCount: totalFramesB)
        let tKeys = Track(name: "Teclas", originalFileName: "p1b_keys.wav", originalFormat: .wav, relativeAudioPath: keysURLB.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFramesB)
        let songB = Song(title: "Error en Vivo", sourceFolderName: "P1B", durationFrames: totalFramesB, tracks: [tClick, tDrums, tKeys])
        let urlMapB: [UUID: URL] = [tClick.id: clickURLB, tDrums.id: drumsURLB, tKeys.id: keysURLB]

        let recorder = CorrectionEventRecorder()
        engine.onEvent = { recorder.append($0) }

        try engine.loadSong(songB, audioURLResolver: { urlMapB[$0.id]! })

        // Truncar el archivo de Batería después de que la carga y precarga inicial (16 384 muestras) terminaron.
        let truncatedBytes = UInt64(44 + 20_000 * 2 * MemoryLayout<Float>.size)
        let fh = try FileHandle(forUpdating: drumsURLB)
        try fh.truncate(atOffset: truncatedBytes)
        try fh.close()

        try engine.play()
        let out = renderPacedFrames(backend: backend, totalFrames: 48_000, blockSize: 256, pauseEveryBlocks: 4, pauseMicroseconds: 3_000)

        let diag = engine.diagnostics()
        XCTAssertGreaterThanOrEqual(diag.diskReadErrorCount, 1, "Debe contarse el error de lectura en diagnostics()")
        XCTAssertTrue(diag.failedTrackNames.contains("Batería"), "Debe indicar que la pista Batería falló")
        XCTAssertEqual(diag.lastFailedTrackName, "Batería")
        XCTAssertTrue(diag.lastAlertMessageES?.contains("Batería") == true, "Debe incluir alerta en español con el nombre de la pista")
        XCTAssertEqual(diag.underrunCount, 0, "Las demás pistas no deben sufrir underruns")

        let hasDiskReadEvent = recorder.events.contains {
            if case .diskReadError(let trackName, let songID, let msg) = $0 {
                return trackName == "Batería" && songID == songB.id && msg.contains("Batería")
            }
            return false
        }
        XCTAssertTrue(hasDiskReadEvent, "Debe emitirse evento .diskReadError en español indicando la pista que falló")

        // Batería debe quedar en silencio después de sus muestras válidas (muestra 25 000).
        XCTAssertEqual(out[2][25_000], 0.0, accuracy: 1e-6)

        // Las demás pistas (Click en ch 0 y Teclas en ch 6) siguen sonando alineadas a 0 muestras.
        let clickPeakIdx = peakIndex(in: out[0])
        let keysPeakIdx = peakIndex(in: out[6])
        XCTAssertEqual(clickPeakIdx, Int(alignedImpulseFrame), "Click debe conservar su impulso en la muestra exacta")
        XCTAssertEqual(keysPeakIdx, Int(alignedImpulseFrame), "Teclas debe conservar su impulso en la muestra exacta")
        XCTAssertEqual(clickPeakIdx, keysPeakIdx, "Diferencia entre pistas sanas debe ser exactamente 0 muestras")
        XCTAssertEqual(out[0][clickPeakIdx], 0.5, accuracy: 1e-4)
        XCTAssertEqual(out[6][keysPeakIdx], 0.45, accuracy: 1e-4)
    }

    // MARK: - Punto 2: Carga o precarga fallida no deja un estado falso ni activa un deck vacío

    func testPoint2_FailedLoadPreservesGoodSongAndFailedPreloadClearsNextWithoutActivatingEmptyDeck() throws {
        let framesGood: Int64 = 3_000
        let framesNext: Int64 = 4_000
        let goodURL = tempDir.appendingPathComponent("p2_good.wav")
        let nextURL = tempDir.appendingPathComponent("p2_next.wav")
        let missingURL = tempDir.appendingPathComponent("p2_missing.wav")
        try writeStereoConstantWAV48k(to: goodURL, totalFrames: framesGood, value: 0.4)
        try writeStereoConstantWAV48k(to: nextURL, totalFrames: framesNext, value: 0.7)

        let goodTrack = Track(name: "Buena", originalFileName: "p2_good.wav", originalFormat: .wav, relativeAudioPath: goodURL.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesGood)
        let nextTrack = Track(name: "Siguiente", originalFileName: "p2_next.wav", originalFormat: .wav, relativeAudioPath: nextURL.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesNext)
        let badTrack = Track(name: "Rota", originalFileName: "p2_missing.wav", originalFormat: .wav, relativeAudioPath: missingURL.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesNext)

        let goodSong = Song(title: "Canción Buena", sourceFolderName: "Good", durationFrames: framesGood, tracks: [goodTrack])
        let nextSong = Song(title: "Canción Siguiente", sourceFolderName: "Next", durationFrames: framesNext, tracks: [nextTrack])
        let badSong = Song(title: "Canción Rota", sourceFolderName: "Bad", durationFrames: framesNext, tracks: [badTrack])
        let urlMap: [UUID: URL] = [goodTrack.id: goodURL, nextTrack.id: nextURL, badTrack.id: missingURL]

        let backend = SimulatedAudioOutputBackend(uid: "sim-p2", name: "Sim P2", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-p2")

        // A) Cargar buena, luego intentar cargar mala -> la buena sigue intacta y sonando.
        try engine.loadSong(goodSong, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        XCTAssertThrowsError(try engine.loadSong(badSong, audioURLResolver: { urlMap[$0.id]! }))
        XCTAssertEqual(engine.snapshot().activeSongID, goodSong.id, "La canción buena debe seguir disponible")

        try engine.play()
        let outGood = renderPacedFrames(backend: backend, totalFrames: 768, blockSize: 256)
        XCTAssertEqual(outGood[6][500], 0.4, accuracy: 1e-4, "play() debe reproducir realmente la canción buena")
        engine.stop(immediate: true)

        // B) Precargar siguiente buena, luego precargar una mala -> preloadedNextSongID queda en nil
        // y al terminar la canción activa nunca se activa un deck vacío.
        try engine.loadSong(goodSong, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.preloadNextSong(nextSong, audioURLResolver: { urlMap[$0.id]! })
        XCTAssertEqual(engine.snapshot().preloadedNextSongID, nextSong.id)

        XCTAssertThrowsError(try engine.preloadNextSong(badSong, audioURLResolver: { urlMap[$0.id]! }))
        let snapAfterFailedPreload = engine.snapshot()
        XCTAssertNil(snapAfterFailedPreload.preloadedNextSongID, "Una precarga fallida debe dejar la siguiente en nil")
        XCTAssertFalse(snapAfterFailedPreload.isNextSongPreloaded)
        XCTAssertThrowsError(try engine.activatePreloadedNextSong()) { error in
            XCTAssertEqual(error as? SequenceCoreError, .noSongLoaded)
        }

        // Terminar la canción buena: no debe activarse un deck vacío; goodSong sigue siendo la activa.
        try engine.play()
        _ = renderPacedFrames(backend: backend, totalFrames: 3_584, blockSize: 256)
        let snapAfterEnd = engine.snapshot()
        XCTAssertEqual(snapAfterEnd.transportState, .stopped)
        XCTAssertEqual(snapAfterEnd.activeSongID, goodSong.id)
        XCTAssertNil(snapAfterEnd.preloadedNextSongID)

        // Reproducir de nuevo sigue funcionando sobre goodSong (no un deck vacío).
        try engine.play()
        let replayOut = renderPacedFrames(backend: backend, totalFrames: 768, blockSize: 256)
        XCTAssertEqual(replayOut[6][500], 0.4, accuracy: 1e-4)
    }

    // MARK: - Punto 3: Precargar justo después de un avance automático antes de pollEngineTransitions

    func testPoint3_PreloadRightAfterAutoAdvanceBeforePollingDoesNotCutPlayingSong() throws {
        let framesA: Int64 = 3_000
        let framesB: Int64 = 8_000
        let framesC: Int64 = 4_000
        let urlA = tempDir.appendingPathComponent("p3_a.wav")
        let urlB = tempDir.appendingPathComponent("p3_b.wav")
        let urlC = tempDir.appendingPathComponent("p3_c.wav")
        try writeStereoConstantWAV48k(to: urlA, totalFrames: framesA, value: 0.3)
        try writeStereoConstantWAV48k(to: urlB, totalFrames: framesB, value: 0.6)
        try writeStereoConstantWAV48k(to: urlC, totalFrames: framesC, value: 0.8)

        let tA = Track(name: "A", originalFileName: "p3_a.wav", originalFormat: .wav, relativeAudioPath: urlA.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesA)
        let tB = Track(name: "B", originalFileName: "p3_b.wav", originalFormat: .wav, relativeAudioPath: urlB.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesB)
        let tC = Track(name: "C", originalFileName: "p3_c.wav", originalFormat: .wav, relativeAudioPath: urlC.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesC)

        let songA = Song(title: "Canción A", sourceFolderName: "A", durationFrames: framesA, tracks: [tA])
        let songB = Song(title: "Canción B", sourceFolderName: "B", durationFrames: framesB, tracks: [tB])
        let songC = Song(title: "Canción C", sourceFolderName: "C", durationFrames: framesC, tracks: [tC])
        let urlMap: [UUID: URL] = [tA.id: urlA, tB.id: urlB, tC.id: urlC]

        let backend = SimulatedAudioOutputBackend(uid: "sim-p3", name: "Sim P3", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-p3")

        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.play()

        // Avanzar pasado el fin de A (3 000 muestras): el callback pasa automáticamente a B.
        // NO llamamos pollEngineTransitions() ni snapshot() antes de precargar C.
        let outTransition = renderPacedFrames(backend: backend, totalFrames: 3_584, blockSize: 256)
        XCTAssertEqual(outTransition[6][3_500], 0.6, accuracy: 1e-4, "El callback ya debe estar reproduciendo B")

        // Precargar C inmediatamente sin haber llamado pollEngineTransitions().
        try engine.preloadNextSong(songC, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)

        // B debe seguir sonando sin corte ni detención.
        let outDuringB = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)
        for sample in outDuringB[6] {
            XCTAssertEqual(sample, 0.6, accuracy: 1e-4, "B no debe cortarse al precargar C")
        }

        let snap = engine.snapshot()
        XCTAssertEqual(snap.transportState, .playing)
        XCTAssertEqual(snap.activeSongID, songB.id)
        XCTAssertEqual(snap.preloadedNextSongID, songC.id)
        XCTAssertTrue(snap.isNextSongPreloaded)

        // Al terminar B, debe pasar de forma continua a C (0.8).
        let outToC = renderPacedFrames(backend: backend, totalFrames: 7_680, blockSize: 256)
        XCTAssertEqual(outToC[6][7_200], 0.8, accuracy: 1e-4, "B debe continuar sin corte hacia C")
        XCTAssertEqual(engine.snapshot().activeSongID, songC.id)
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)
    }

    // MARK: - Punto 4: Sin chasquido ni reaparición de música al detener o volver al inicio tras fade

    func testPoint4_NoAudioLeakOrClickWhenStoppingOrReturningToStartAfterMusicalFadeOut() throws {
        let totalFrames: Int64 = 48_000
        let clickURL = tempDir.appendingPathComponent("p4_click.wav")
        let musicURL = tempDir.appendingPathComponent("p4_music.wav")
        try writeStereoConstantWAV48k(to: clickURL, totalFrames: totalFrames, value: 0.4)
        try writeStereoConstantWAV48k(to: musicURL, totalFrames: totalFrames, value: 0.5)

        let clickTrack = Track(name: "Click", originalFileName: "p4_click.wav", originalFormat: .wav, relativeAudioPath: clickURL.lastPathComponent, category: .click, busID: .click, channelCount: 2, frameCount: totalFrames)
        let musicTrack = Track(name: "Pad", originalFileName: "p4_music.wav", originalFormat: .wav, relativeAudioPath: musicURL.lastPathComponent, category: .pads, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "Fade Stop Test", sourceFolderName: "P4", durationFrames: totalFrames, tracks: [clickTrack, musicTrack])
        let urlMap: [UUID: URL] = [clickTrack.id: clickURL, musicTrack.id: musicURL]

        let backend = SimulatedAudioOutputBackend(uid: "sim-p4", name: "Sim P4", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-p4")
        try engine.loadSong(song, audioURLResolver: { urlMap[$0.id]! })

        // Caso A: stop(immediate: false) tras fade musical a 0 -> 0.0 absoluto en pistas musicales durante toda la rampa.
        try engine.play()
        _ = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        engine.triggerMusicalFadeOut(durationSeconds: 0.05)
        let afterFadeA = renderPacedFrames(backend: backend, totalFrames: 3_072, blockSize: 256)
        XCTAssertEqual(afterFadeA[6].last ?? 1.0, 0.0, accuracy: 1e-6)
        XCTAssertEqual(afterFadeA[0].last ?? 0.0, 0.4, accuracy: 1e-4)

        engine.stop(immediate: false)
        let stopOut = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)
        let maxMusicDuringStop = stopOut[6].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxMusicDuringStop, 0.0, accuracy: 1e-6, "No debe reaparecer música durante la rampa de stop()")
        XCTAssertEqual(engine.snapshot().transportState, .stopped)
        XCTAssertEqual(engine.snapshot().musicalFadeGain, 1.0, accuracy: 1e-5, "El fade debe restaurarse al llegar a silencio")

        // Caso B: returnToStart(keepPlaying: false) tras fade musical a 0 -> 0.0 absoluto durante la rampa.
        try engine.play()
        let resumedA = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        XCTAssertEqual(resumedA[6][400], 0.5, accuracy: 1e-4)
        engine.triggerMusicalFadeOut(durationSeconds: 0.05)
        _ = renderPacedFrames(backend: backend, totalFrames: 3_072, blockSize: 256)

        engine.returnToStart(keepPlaying: false)
        let rtsStopOut = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)
        let maxMusicDuringRTSStop = rtsStopOut[6].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxMusicDuringRTSStop, 0.0, accuracy: 1e-6, "No debe reaparecer música durante returnToStart(keepPlaying: false)")
        XCTAssertEqual(engine.snapshot().transportState, .stopped)
        XCTAssertEqual(engine.snapshot().musicalFadeGain, 1.0, accuracy: 1e-5)

        // Caso C: returnToStart(keepPlaying: true) tras fade musical a 0 -> 0.0 durante la bajada previa al salto,
        // y luego sube suavemente con música restaurada desde el inicio.
        try engine.play()
        _ = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        engine.triggerMusicalFadeOut(durationSeconds: 0.05)
        _ = renderPacedFrames(backend: backend, totalFrames: 3_072, blockSize: 256)

        engine.returnToStart(keepPlaying: true)
        XCTAssertTrue(engine.waitForActiveSongPrefill(timeoutMs: 2_000))
        let rtsKeepOut = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)

        // Durante las primeras 240 muestras (rampa de bajada antes del salto), la música debe seguir estrictamente en 0.
        let maxPreJumpMusic = rtsKeepOut[6][0..<240].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(maxPreJumpMusic, 0.0, accuracy: 1e-6, "No debe reaparecer música antes del salto en returnToStart(keepPlaying: true)")
        // Después del salto y la rampa de subida (~240+240 muestras), la música debe estar restaurada a 0.5 sin chasquidos.
        XCTAssertEqual(rtsKeepOut[6][700], 0.5, accuracy: 1e-4)
        assertMaxSampleStep(rtsKeepOut[6], maxAllowed: 0.01, context: "returnToStart(keepPlaying: true) música")
        assertMaxSampleStep([0.4] + rtsKeepOut[0], maxAllowed: 0.01, context: "returnToStart(keepPlaying: true) click")
    }

    // MARK: - Punto 5: Sin chasquidos en loadSong, activatePreloadedNextSong, setTrackBus y setBusOutput

    func testPoint5_NoClicksOnSongSwitchTrackBusChangeAndBusOutputChange() throws {
        // Señal de 100 Hz y amplitud 0.5 a 48 kHz (diferencia normal entre muestras ≈ 0.00655).
        let totalFrames: Int64 = 96_000
        let sineAURL = tempDir.appendingPathComponent("p5_sine_a.wav")
        let sineBURL = tempDir.appendingPathComponent("p5_sine_b.wav")
        try writeStereoSineWAV48k(to: sineAURL, totalFrames: totalFrames, frequencyHz: 100.0, amplitude: 0.5)
        try writeStereoSineWAV48k(to: sineBURL, totalFrames: totalFrames, frequencyHz: 100.0, amplitude: 0.5)

        let trackA = Track(name: "Seno A", originalFileName: "p5_sine_a.wav", originalFormat: .wav, relativeAudioPath: sineAURL.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let trackB = Track(name: "Seno B", originalFileName: "p5_sine_b.wav", originalFormat: .wav, relativeAudioPath: sineBURL.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let songA = Song(title: "Seno A", sourceFolderName: "P5A", durationFrames: totalFrames, tracks: [trackA])
        let songB = Song(title: "Seno B", sourceFolderName: "P5B", durationFrames: totalFrames, tracks: [trackB])
        let urlMap: [UUID: URL] = [trackA.id: sineAURL, trackB.id: sineBURL]

        let backend = SimulatedAudioOutputBackend(uid: "sim-p5", name: "Sim P5", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-p5")

        // Límite muy por debajo de un corte seco de 0.5 (señal 100 Hz ≈ 0.0066 + rampa 5 ms ≈ 0.0021 = ~0.0087).
        let maxAllowedStep: Float = 0.015

        // A) Cambio de salida de pista (7-8 -> 5-6) durante la reproducción
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let beforeTrackBus = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        _ = try engine.setTrackOutputs(.stereo(leftChannel: 5, rightChannel: 6), forTrackIDs: [trackA.id])
        let afterTrackBus = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)

        assertMaxSampleStep(beforeTrackBus[6] + afterTrackBus[6], maxAllowed: maxAllowedStep, context: "setTrackOutputs canal antiguo L")
        assertMaxSampleStep(beforeTrackBus[7] + afterTrackBus[7], maxAllowed: maxAllowedStep, context: "setTrackOutputs canal antiguo R")
        assertMaxSampleStep(beforeTrackBus[4] + afterTrackBus[4], maxAllowed: maxAllowedStep, context: "setTrackOutputs canal nuevo L")
        assertMaxSampleStep(beforeTrackBus[5] + afterTrackBus[5], maxAllowed: maxAllowedStep, context: "setTrackOutputs canal nuevo R")
        // Tras la rampa (240 baja + 240 sube = 480 muestras), la salida antigua queda en 0 y la nueva suena completa.
        XCTAssertEqual(afterTrackBus[6][700...900].map { abs($0) }.max() ?? 1.0, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(afterTrackBus[4][600...1_000].map { abs($0) }.max() ?? 0.0, 0.45)

        // B) Segundo cambio de salida en vivo (5-6 -> 9-10)
        let beforeBusOut = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        _ = try engine.setTrackOutputs(.stereo(leftChannel: 9, rightChannel: 10), forTrackIDs: [trackA.id])
        let afterBusOut = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)

        assertMaxSampleStep(beforeBusOut[4] + afterBusOut[4], maxAllowed: maxAllowedStep, context: "setTrackOutputs(2) canal antiguo L")
        assertMaxSampleStep(beforeBusOut[5] + afterBusOut[5], maxAllowed: maxAllowedStep, context: "setTrackOutputs(2) canal antiguo R")
        assertMaxSampleStep(beforeBusOut[8] + afterBusOut[8], maxAllowed: maxAllowedStep, context: "setTrackOutputs(2) canal nuevo L")
        assertMaxSampleStep(beforeBusOut[9] + afterBusOut[9], maxAllowed: maxAllowedStep, context: "setTrackOutputs(2) canal nuevo R")
        XCTAssertEqual(afterBusOut[4][700...900].map { abs($0) }.max() ?? 1.0, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(afterBusOut[8][600...1_000].map { abs($0) }.max() ?? 0.0, 0.45)

        engine.stop(immediate: true)
        _ = try engine.setTrackOutputs(.stereo(leftChannel: 7, rightChannel: 8), forTrackIDs: [trackA.id])

        // C) loadSong mientras suena otra canción (con callback corriendo en paralelo -> baja suave a silencio)
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let loadSwitchSamples = try captureWhileRunningConcurrentCallback(backend: backend, channelIndex: 6) {
            try engine.loadSong(songB, audioURLResolver: { urlMap[$0.id]! })
        }
        assertMaxSampleStep(loadSwitchSamples, maxAllowed: maxAllowedStep, context: "loadSong mientras suena otra canción")
        XCTAssertEqual(engine.snapshot().activeSongID, songB.id)
        XCTAssertEqual(engine.snapshot().transportState, .stopped)

        // D) activatePreloadedNextSong mientras suena otra canción (baja suave a silencio)
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        let activateSwitchSamples = try captureWhileRunningConcurrentCallback(backend: backend, channelIndex: 6) {
            try engine.activatePreloadedNextSong()
        }
        assertMaxSampleStep(activateSwitchSamples, maxAllowed: maxAllowedStep, context: "activatePreloadedNextSong mientras suena otra canción")
        XCTAssertEqual(engine.snapshot().activeSongID, songB.id)
        XCTAssertEqual(engine.snapshot().transportState, .stopped)

        // E) Si el callback NO está corriendo al llamar loadSong mientras estaba en playing,
        // vence el límite de tiempo sin colgarse y carga la nueva canción correctamente.
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()
        _ = renderPacedFrames(backend: backend, totalFrames: 512, blockSize: 256)
        let t0 = Date()
        try engine.loadSong(songB, audioURLResolver: { urlMap[$0.id]! })
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 1.5, "loadSong no debe bloquear indefinidamente si el callback no está corriendo")
        XCTAssertEqual(engine.snapshot().activeSongID, songB.id)
    }

    // MARK: - Punto 6: Reproducir tras el final de la última canción vuelve a trimStartFrame

    func testPoint6_PlayAfterLastSongFinishedRestartsFromTrimStartFrame() throws {
        let totalFrames: Int64 = 24_000
        let trimStart: Int64 = 4_000
        let trimEnd: Int64 = 8_000
        let impulseFrame: Int64 = 4_500 // exactamente 500 muestras después de trimStartFrame
        let url = tempDir.appendingPathComponent("p6_trimmed.wav")
        try writeImpulseStereoWAV48k(to: url, totalFrames: totalFrames, impulseFrames: [impulseFrame], amplitude: 0.6)

        let track = Track(name: "Click", originalFileName: "p6_trimmed.wav", originalFormat: .wav, relativeAudioPath: url.lastPathComponent, category: .click, busID: .click, channelCount: 2, frameCount: totalFrames)
        let song = Song(
            title: "Última Canción",
            sourceFolderName: "P6",
            durationFrames: totalFrames,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            tracks: [track]
        )

        let backend = SimulatedAudioOutputBackend(uid: "sim-p6", name: "Sim P6", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        let recorder = CorrectionEventRecorder()
        engine.onEvent = { recorder.append($0) }

        _ = try engine.selectOutputDevice(uid: "sim-p6")
        try engine.loadSong(song, audioURLResolver: { _ in url }, transitionMode: .waitAtNext)

        // Primera reproducción hasta el final.
        try engine.play()
        let firstRun = renderPacedFrames(backend: backend, totalFrames: 5_120, blockSize: 256)
        XCTAssertEqual(peakIndex(in: firstRun[0]), 500)
        XCTAssertEqual(engine.snapshot().transportState, .stopped)

        let finishedAfterFirst = recorder.events.filter {
            if case .songFinished = $0 { return true }
            return false
        }.count
        XCTAssertEqual(finishedAfterFirst, 1)

        // Pulsar Play de nuevo tras el final: NO debe volver a emitir fin; debe empezar desde trimStartFrame.
        try engine.play()
        let secondRunStart = renderPacedFrames(backend: backend, totalFrames: 1_536, blockSize: 256)
        let snapMidSecond = engine.snapshot()
        XCTAssertEqual(snapMidSecond.transportState, .playing, "play() tras el final debe reproducir en lugar de quedar detenido")

        let finishedMidSecond = recorder.events.filter {
            if case .songFinished = $0 { return true }
            return false
        }.count
        XCTAssertEqual(finishedMidSecond, 1, "play() tras el final no debe volver a emitir songFinished")
        XCTAssertEqual(peakIndex(in: secondRunStart[0]), 500, "Debe empezar exactamente desde trimStartFrame (impulso en +500)")
        XCTAssertEqual(secondRunStart[0][500], 0.6, accuracy: 1e-4)

        // Al completar la segunda reproducción, emite el segundo fin limpiamente.
        _ = renderPacedFrames(backend: backend, totalFrames: 3_584, blockSize: 256)
        XCTAssertEqual(engine.snapshot().transportState, .stopped)
        let finishedAfterSecond = recorder.events.filter {
            if case .songFinished = $0 { return true }
            return false
        }.count
        XCTAssertEqual(finishedAfterSecond, 2)
    }

    // MARK: - Punto 7: Protocolo seq_cst de quiescence y no liberar memoria si vence el plazo

    func testPoint7_QuiescenceTimeoutRefusesToFreeDeckMemoryAndSeqCstConcurrentStress() throws {
        let totalFrames: Int64 = 16_000
        let wavURL = tempDir.appendingPathComponent("p7_track.wav")
        try writeStereoConstantWAV48k(to: wavURL, totalFrames: totalFrames, value: 0.25)

        let cfg = SeqEngineConfig(ring_buffer_frames: 4_096, ramp_frames: 240, disk_chunk_frames: 2_048)
        guard let eng = seq_engine_create(cfg) else {
            XCTFail("No se pudo crear SeqEngine")
            return
        }
        defer { seq_engine_destroy(eng) }

        seq_engine_set_quiescence_timeout_ms(eng, 25)

        let cPath = strdup(wavURL.path)
        let cName = strdup("Pista 7")
        defer {
            free(cPath)
            free(cName)
        }

        var spec = SeqTrackLoadSpec(
            file_path: cPath,
            track_name: cName,
            channel_count: 2,
            route_mode: SEQ_ROUTE_STEREO,
            route_left_channel_zero_based: 6,
            route_right_channel_zero_based: 7,
            target_gain: 1.0,
            is_cue_signal: false
        )
        var failedIdx: Int32 = -1
        var errBuf = [CChar](repeating: 0, count: 256)

        // Cargar deck 0 normalmente.
        let loadRC = withUnsafePointer(to: &spec) { specPtr in
            seq_engine_load_deck(eng, 0, specPtr, 1, 0, totalFrames, SEQ_TRANSITION_WAIT_AT_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count)
        }
        XCTAssertEqual(loadRC, SEQ_ERR_OK.rawValue)
        XCTAssertTrue(seq_engine_wait_for_deck_prefill(eng, 0, 2_000))
        XCTAssertTrue(seq_engine_deck_has_allocated_buffers(eng, 0))

        // Simular un callback RT en curso (epoch impar): ni unload ni load pueden liberar la memoria del deck.
        seq_engine_debug_enter_render_epoch(eng)

        let unloadTimeoutRC = seq_engine_unload_deck(eng, 0)
        XCTAssertEqual(unloadTimeoutRC, SEQ_ERR_QUIESCENCE_TIMEOUT.rawValue, "Debe devolver error si vence el plazo de quiescence")
        XCTAssertTrue(seq_engine_deck_has_allocated_buffers(eng, 0), "No debe liberar la memoria del deck si vence el plazo")

        let reloadTimeoutRC = withUnsafePointer(to: &spec) { specPtr in
            seq_engine_load_deck(eng, 0, specPtr, 1, 0, totalFrames, SEQ_TRANSITION_WAIT_AT_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count)
        }
        XCTAssertEqual(reloadTimeoutRC, SEQ_ERR_QUIESCENCE_TIMEOUT.rawValue, "load_deck también debe devolver error si vence el plazo")
        XCTAssertTrue(seq_engine_deck_has_allocated_buffers(eng, 0), "No debe liberar la memoria previa si vence el plazo")

        // El callback termina (epoch par): ahora sí debe liberar la memoria sin error.
        seq_engine_debug_exit_render_epoch(eng)

        let unloadOK = seq_engine_unload_deck(eng, 0)
        XCTAssertEqual(unloadOK, SEQ_ERR_OK.rawValue)
        XCTAssertFalse(seq_engine_deck_has_allocated_buffers(eng, 0), "Una vez libre el callback, debe liberar la memoria")

        // Prueba de estrés concurrente (hilo de render vs recarga/descarga repetida con seq_cst).
        let stopFlag = AtomicBoolBox(false)
        let renderFinished = DispatchSemaphore(value: 0)
        let engineBox = SendableEngineBox(eng)

        DispatchQueue.global(qos: .userInteractive).async {
            let localEng = engineBox.pointer
            let channels = 10
            let blockFrames = 256
            var flat = Array(repeating: Float(0.0), count: channels * blockFrames)
            while !stopFlag.value {
                flat.withUnsafeMutableBufferPointer { ptr in
                    var views: [SeqChannelBuffer] = []
                    views.reserveCapacity(channels)
                    for ch in 0..<channels {
                        views.append(SeqChannelBuffer(data: ptr.baseAddress!.advanced(by: ch * blockFrames), stride: 1))
                    }
                    views.withUnsafeBufferPointer { vPtr in
                        seq_engine_render(localEng, vPtr.baseAddress, UInt32(channels), UInt32(blockFrames))
                    }
                }
                usleep(200)
            }
            renderFinished.signal()
        }

        for i in 0..<30 {
            let deckIdx: Int32 = Int32(i % 2)
            let rc = withUnsafePointer(to: &spec) { specPtr in
                seq_engine_load_deck(eng, deckIdx, specPtr, 1, 0, totalFrames, SEQ_TRANSITION_WAIT_AT_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count)
            }
            XCTAssertEqual(rc, SEQ_ERR_OK.rawValue)
            seq_engine_play(eng)
            usleep(1_000)
            let urc = seq_engine_unload_deck(eng, deckIdx)
            XCTAssertEqual(urc, SEQ_ERR_OK.rawValue)
        }

        stopFlag.value = true
        renderFinished.wait()
    }

    // MARK: - Corrección 2: Cruce con avance automático en loadSong y en activatePreloadedNextSong

    func testCorrection2_LoadSongDuringAutoAdvanceRetiresOtherActiveDeckAndRestoresContinuousPreload() throws {
        let framesA: Int64 = 2_000
        let framesB: Int64 = 4_000
        let framesC: Int64 = 2_500
        let framesD: Int64 = 4_000

        let urlA = tempDir.appendingPathComponent("c2_load_a.wav")
        let urlB = tempDir.appendingPathComponent("c2_load_b.wav")
        let urlC = tempDir.appendingPathComponent("c2_load_c.wav")
        let urlD = tempDir.appendingPathComponent("c2_load_d.wav")
        try writeStereoConstantWAV48k(to: urlA, totalFrames: framesA, value: 0.25)
        try writeStereoConstantWAV48k(to: urlB, totalFrames: framesB, value: 0.50)
        try writeStereoConstantWAV48k(to: urlC, totalFrames: framesC, value: 0.70)
        try writeStereoConstantWAV48k(to: urlD, totalFrames: framesD, value: 0.90)

        let tA = Track(name: "A", originalFileName: "c2_load_a.wav", originalFormat: .wav, relativeAudioPath: urlA.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesA)
        let tB = Track(name: "B", originalFileName: "c2_load_b.wav", originalFormat: .wav, relativeAudioPath: urlB.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesB)
        let tC = Track(name: "C", originalFileName: "c2_load_c.wav", originalFormat: .wav, relativeAudioPath: urlC.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesC)
        let tD = Track(name: "D", originalFileName: "c2_load_d.wav", originalFormat: .wav, relativeAudioPath: urlD.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesD)

        let songA = Song(title: "Canción A", sourceFolderName: "C2A", durationFrames: framesA, tracks: [tA])
        let songB = Song(title: "Canción B", sourceFolderName: "C2B", durationFrames: framesB, tracks: [tB])
        let songC = Song(title: "Canción C", sourceFolderName: "C2C", durationFrames: framesC, tracks: [tC])
        let songD = Song(title: "Canción D", sourceFolderName: "C2D", durationFrames: framesD, tracks: [tD])
        let urlMap: [UUID: URL] = [tA.id: urlA, tB.id: urlB, tC.id: urlC, tD.id: urlD]

        let backend = SimulatedAudioOutputBackend(uid: "sim-c2-load", name: "Sim C2 Load", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-c2-load")

        // Parte 1: Caso normal (sin cruce): cargar C sobre A (deck 0) debe conservar la precarga válida B (deck 1).
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.loadSong(songC, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)

        let normalSync = engine.debugDeckSyncState()
        XCTAssertEqual(normalSync.swiftActiveDeckIndex, 0)
        XCTAssertEqual(normalSync.cActiveDeckIndex, 0)
        XCTAssertEqual(normalSync.swiftActiveSongID, songC.id)
        XCTAssertEqual(normalSync.swiftPreloadedDeckIndex, 1, "Sin cruce, la precarga válida en deck 1 debe conservarse")
        XCTAssertEqual(normalSync.cPreloadedDeckIndex, 1)
        XCTAssertEqual(normalSync.swiftPreloadedNextSongID, songB.id)
        XCTAssertEqual(normalSync.swiftSongsByDeckIDs, [0: songC.id, 1: songB.id])
        XCTAssertEqual(normalSync.cDeckLoaded, [true, true])
        XCTAssertEqual(normalSync.cDeckHasAllocatedBuffers, [true, true])

        // Parte 2: Reproducir el cruce exacto: suena A en deck 0 con continueToNext y B precargada en deck 1.
        // Durante loadSong(C), dentro de audioURLResolver, el callback avanza automáticamente de A a B.
        try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.play()

        let initialA = renderPacedFrames(backend: backend, totalFrames: 768, blockSize: 256)
        XCTAssertEqual(initialA[6][500], 0.25, accuracy: 1e-4, "Debe estar sonando A antes de loadSong(C)")

        var triggeredAutoAdvanceInResolver = false
        try engine.loadSong(
            songC,
            audioURLResolver: { track in
                if !triggeredAutoAdvanceInResolver {
                    triggeredAutoAdvanceInResolver = true
                    // Avanzar más allá del final de A (2 000 muestras): el callback pasa automáticamente a B (deck 1).
                    let advanceOut = self.renderPacedFrames(backend: backend, totalFrames: 2_048, blockSize: 256)
                    XCTAssertEqual(advanceOut[6][1_800], 0.50, accuracy: 1e-4, "El callback debe haber avanzado a B antes de detener la rampa")
                }
                return urlMap[track.id]!
            },
            transitionMode: .continueToNext
        )

        // Verificar que SOLO el deck cargado (deck 0) quedó activo/cargado y deck 1 fue retirado y liberado,
        // y que todo el estado interno en Swift coincide exactamente con C.
        let afterCrossSync = engine.debugDeckSyncState()
        XCTAssertEqual(afterCrossSync.cActiveDeckIndex, 0)
        XCTAssertEqual(afterCrossSync.cPreloadedDeckIndex, -1)
        XCTAssertEqual(afterCrossSync.cDeckLoaded, [true, false], "Solo el deck 0 puede quedar cargado/activo tras el cruce")
        XCTAssertEqual(afterCrossSync.cDeckHasAllocatedBuffers, [true, false], "El deck 1 retirado debe liberar sus buffers")
        XCTAssertEqual(afterCrossSync.swiftActiveDeckIndex, 0)
        XCTAssertEqual(afterCrossSync.swiftPreloadedDeckIndex, nil)
        XCTAssertEqual(afterCrossSync.swiftActiveSongID, songC.id)
        XCTAssertEqual(afterCrossSync.swiftPreloadedNextSongID, nil)
        XCTAssertEqual(afterCrossSync.swiftSongsByDeckIDs, [0: songC.id])
        XCTAssertEqual(afterCrossSync.swiftObservedDeckReadErrorMask[0], 0)
        XCTAssertEqual(afterCrossSync.swiftObservedDeckReadErrorMask[1], 0)
        XCTAssertEqual(afterCrossSync.swiftObservedSongFinishedCount, afterCrossSync.cSongFinishedCount)
        XCTAssertEqual(afterCrossSync.swiftObservedAutoAdvancedCount, afterCrossSync.cAutoAdvancedCount)

        let snapAfterCross = engine.snapshot()
        XCTAssertEqual(snapAfterCross.activeSongID, songC.id)
        XCTAssertNil(snapAfterCross.preloadedNextSongID)
        XCTAssertFalse(snapAfterCross.isNextSongPreloaded)
        XCTAssertEqual(snapAfterCross.transportState, .stopped)

        // Ahora preloadNextSong(D) debe funcionar correctamente (sin fallar por deck 1 atascado en ACTIVE).
        try engine.preloadNextSong(songD, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        let afterPreloadSync = engine.debugDeckSyncState()
        XCTAssertEqual(afterPreloadSync.cActiveDeckIndex, 0)
        XCTAssertEqual(afterPreloadSync.cPreloadedDeckIndex, 1)
        XCTAssertEqual(afterPreloadSync.swiftPreloadedDeckIndex, 1)
        XCTAssertEqual(afterPreloadSync.swiftPreloadedNextSongID, songD.id)
        XCTAssertEqual(afterPreloadSync.swiftSongsByDeckIDs, [0: songC.id, 1: songD.id])

        // Reproducir C y confirmar paso continuo sin corte hacia D.
        try engine.play()
        let outCAndD = renderPacedFrames(backend: backend, totalFrames: 3_584, blockSize: 256)
        XCTAssertEqual(outCAndD[6][500], 0.70, accuracy: 1e-4, "Debe sonar C en deck 0")
        XCTAssertEqual(outCAndD[6][3_100], 0.90, accuracy: 1e-4, "C debe continuar de forma continua hacia D en deck 1")

        let finalSnap = engine.snapshot()
        XCTAssertEqual(finalSnap.activeSongID, songD.id)
        XCTAssertEqual(finalSnap.transportState, .playing)
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)

        // Parte 3: Protocolo seguro de quiescence al retirar el otro deck activo en C:
        // si hay un callback en curso, NO debe liberar la memoria del otro deck activo.
        let cfg = SeqEngineConfig(ring_buffer_frames: 4_096, ramp_frames: 240, disk_chunk_frames: 2_048)
        guard let rawEng = seq_engine_create(cfg) else {
            XCTFail("No se pudo crear SeqEngine")
            return
        }
        defer { seq_engine_destroy(rawEng) }
        seq_engine_set_quiescence_timeout_ms(rawEng, 25)

        let cPathA = strdup(urlA.path), cNameA = strdup("A")
        let cPathB = strdup(urlB.path), cNameB = strdup("B")
        let cPathC = strdup(urlC.path), cNameC = strdup("C")
        defer {
            free(cPathA); free(cNameA)
            free(cPathB); free(cNameB)
            free(cPathC); free(cNameC)
        }
        var specA = SeqTrackLoadSpec(file_path: cPathA, track_name: cNameA, channel_count: 2, route_mode: SEQ_ROUTE_STEREO, route_left_channel_zero_based: 6, route_right_channel_zero_based: 7, target_gain: 1.0, is_cue_signal: false)
        var specB = SeqTrackLoadSpec(file_path: cPathB, track_name: cNameB, channel_count: 2, route_mode: SEQ_ROUTE_STEREO, route_left_channel_zero_based: 6, route_right_channel_zero_based: 7, target_gain: 1.0, is_cue_signal: false)
        var specC = SeqTrackLoadSpec(file_path: cPathC, track_name: cNameC, channel_count: 2, route_mode: SEQ_ROUTE_STEREO, route_left_channel_zero_based: 6, route_right_channel_zero_based: 7, target_gain: 1.0, is_cue_signal: false)
        var failedIdx: Int32 = -1
        var errBuf = [CChar](repeating: 0, count: 256)

        XCTAssertEqual(withUnsafePointer(to: &specA) { seq_engine_load_deck(rawEng, 0, $0, 1, 0, framesA, SEQ_TRANSITION_CONTINUE_TO_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count) }, SEQ_ERR_OK.rawValue)
        XCTAssertTrue(seq_engine_wait_for_deck_prefill(rawEng, 0, 2_000))
        XCTAssertEqual(withUnsafePointer(to: &specB) { seq_engine_load_deck(rawEng, 1, $0, 1, 0, framesB, SEQ_TRANSITION_WAIT_AT_NEXT, false, 0, &failedIdx, &errBuf, errBuf.count) }, SEQ_ERR_OK.rawValue)
        XCTAssertTrue(seq_engine_wait_for_deck_prefill(rawEng, 1, 2_000))

        // Avanzar deck 0 -> deck 1 vía callback real.
        seq_engine_play(rawEng)
        var flat = Array(repeating: Float(0.0), count: 10 * 256)
        for _ in 0..<10 {
            flat.withUnsafeMutableBufferPointer { ptr in
                let views: [SeqChannelBuffer] = (0..<10).map { SeqChannelBuffer(data: ptr.baseAddress!.advanced(by: $0 * 256), stride: 1) }
                views.withUnsafeBufferPointer { seq_engine_render(rawEng, $0.baseAddress, 10, 256) }
            }
            usleep(1_000)
        }
        XCTAssertEqual(seq_engine_get_snapshot(rawEng).active_deck_index, 1)

        // Simular callback en curso: seq_engine_load_deck(0, activate_immediately: true) debe fallar con timeout
        // y NO liberar los buffers de deck 1 ni de deck 0.
        seq_engine_debug_enter_render_epoch(rawEng)
        let rcTimeout = withUnsafePointer(to: &specC) {
            seq_engine_load_deck(rawEng, 0, $0, 1, 0, framesC, SEQ_TRANSITION_WAIT_AT_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count)
        }
        XCTAssertEqual(rcTimeout, SEQ_ERR_QUIESCENCE_TIMEOUT.rawValue)
        XCTAssertTrue(seq_engine_deck_has_allocated_buffers(rawEng, 1), "Nunca debe liberar memoria del otro deck activo mientras un callback siga en curso")

        seq_engine_debug_exit_render_epoch(rawEng)
        let rcOK = withUnsafePointer(to: &specC) {
            seq_engine_load_deck(rawEng, 0, $0, 1, 0, framesC, SEQ_TRANSITION_WAIT_AT_NEXT, true, 0, &failedIdx, &errBuf, errBuf.count)
        }
        XCTAssertEqual(rcOK, SEQ_ERR_OK.rawValue)
        XCTAssertFalse(seq_engine_is_deck_loaded(rawEng, 1))
        XCTAssertFalse(seq_engine_deck_has_allocated_buffers(rawEng, 1), "Una vez libre el callback, el otro deck activo debe quedar liberado")
    }

    func testCorrection2_ActivatePreloadedNextSongHandlesEndOfSongAndAutoAdvanceCrossings() throws {
        let framesA: Int64 = 2_000
        let totalFramesB: Int64 = 6_000
        let trimStartB: Int64 = 500
        let trimEndB: Int64 = 4_500
        let impulseFrameB: Int64 = trimStartB + 300 // exactamente +300 muestras desde el inicio de B
        let framesC: Int64 = 3_000

        let urlA = tempDir.appendingPathComponent("c2_act_a.wav")
        let urlB = tempDir.appendingPathComponent("c2_act_b.wav")
        let urlC = tempDir.appendingPathComponent("c2_act_c.wav")
        try writeStereoConstantWAV48k(to: urlA, totalFrames: framesA, value: 0.30)
        try writeImpulseStereoWAV48k(to: urlB, totalFrames: totalFramesB, impulseFrames: [impulseFrameB], amplitude: 0.65)
        try writeStereoConstantWAV48k(to: urlC, totalFrames: framesC, value: 0.85)

        let tA = Track(name: "A", originalFileName: "c2_act_a.wav", originalFormat: .wav, relativeAudioPath: urlA.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesA)
        let tB = Track(name: "B", originalFileName: "c2_act_b.wav", originalFormat: .wav, relativeAudioPath: urlB.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFramesB)
        let tC = Track(name: "C", originalFileName: "c2_act_c.wav", originalFormat: .wav, relativeAudioPath: urlC.lastPathComponent, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesC)

        let songA = Song(title: "Canción A", sourceFolderName: "C2ActA", durationFrames: framesA, tracks: [tA])
        let songB = Song(title: "Canción B", sourceFolderName: "C2ActB", durationFrames: totalFramesB, trimStartFrame: trimStartB, trimEndFrame: trimEndB, tracks: [tB])
        let songC = Song(title: "Canción C", sourceFolderName: "C2ActC", durationFrames: framesC, tracks: [tC])
        let urlMap: [UUID: URL] = [tA.id: urlA, tB.id: urlB, tC.id: urlC]

        // Caso A: Fin de canción durante la espera de la rampa en activatePreloadedNextSong() (waitAtNext).
        // Faltan 100 muestras para terminar A (< 240 muestras de rampa de parada), así que A llega al final
        // durante seq_engine_stop_and_wait_for_ramp y pollEngineTransitions() promueve B antes del lock final.
        do {
            let backend = SimulatedAudioOutputBackend(uid: "sim-c2-act-end", name: "Sim C2 End", outputChannelCount: 10)
            let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
            _ = try engine.selectOutputDevice(uid: "sim-c2-act-end")

            try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
            try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
            try engine.play()

            // Avanzar exactamente 1 900 muestras (quedan 100 muestras hasta trimEndFrame = 2 000).
            _ = renderPacedFrames(backend: backend, totalFrames: 1_900, blockSize: 100)
            XCTAssertEqual(engine.snapshot().transportState, .playing)
            XCTAssertEqual(engine.snapshot().activeSongID, songA.id)

            // Lanzar un hilo de render en paralelo durante activatePreloadedNextSong() para que A termine en la rampa.
            let stopRender = AtomicBoolBox(false)
            let renderDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                while !stopRender.value {
                    _ = backend.renderNextBlock(frameCount: 256)
                    usleep(1_000)
                }
                renderDone.signal()
            }

            XCTAssertNoThrow(try engine.activatePreloadedNextSong(), "No debe lanzar noSongLoaded si B pasó a activa durante la espera de la rampa")
            stopRender.value = true
            renderDone.wait()

            let snap = engine.snapshot()
            XCTAssertEqual(snap.activeSongID, songB.id)
            XCTAssertNil(snap.preloadedNextSongID)
            XCTAssertEqual(snap.transportState, .stopped)
            XCTAssertEqual(snap.currentFrame, trimStartB, "B debe quedar detenida exactamente en su trimStartFrame")

            let sync = engine.debugDeckSyncState()
            XCTAssertEqual(sync.cActiveDeckIndex, 1)
            XCTAssertEqual(sync.cPreloadedDeckIndex, -1)
            XCTAssertEqual(sync.cDeckLoaded, [false, true])
            XCTAssertEqual(sync.cDeckHasAllocatedBuffers, [false, true])
            XCTAssertEqual(sync.swiftSongsByDeckIDs, [1: songB.id])
            XCTAssertEqual(sync.swiftObservedSongFinishedCount, sync.cSongFinishedCount)
            XCTAssertEqual(sync.swiftObservedAutoAdvancedCount, sync.cAutoAdvancedCount)

            // Confirmar que B reproduce desde su inicio exacto (impulso en +300) y se puede precargar C.
            try engine.preloadNextSong(songC, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
            try engine.play()
            let outB = renderPacedFrames(backend: backend, totalFrames: 1_024, blockSize: 256)
            XCTAssertEqual(peakIndex(in: outB[6]), 300)
            XCTAssertEqual(outB[6][300], 0.65, accuracy: 1e-4)
        }

        // Caso B: Avance automático (continueToNext) justo entre la comprobación inicial y la parada de la rampa
        // en activatePreloadedNextSong(): B avanza incluso más allá de su inicio y debe quedar activa, detenida y
        // rebobinada exactamente a trimStartFrame, sin lanzar noSongLoaded.
        do {
            let innerBackend = SimulatedAudioOutputBackend(uid: "sim-c2-act-auto", name: "Sim C2 Auto", outputChannelCount: 10)
            let crossingBackend = CrossingAudioOutputBackend(inner: innerBackend)
            let engine = AudioEngine(backend: crossingBackend, sleepController: MockSleepPreventionController())
            _ = try engine.selectOutputDevice(uid: "sim-c2-act-auto")

            try engine.loadSong(songA, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
            try engine.preloadNextSong(songB, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
            try engine.play()

            // Reproducir 1 024 muestras de A (aún no llega a 2 000).
            _ = renderPacedFrames(backend: innerBackend, totalFrames: 1_024, blockSize: 256)
            XCTAssertEqual(engine.snapshot().activeSongID, songA.id)
            XCTAssertEqual(engine.snapshot().preloadedNextSongID, songB.id)

            // Al entrar en activatePreloadedNextSong(), justo después de pollEngineTransitions() e intendedNext,
            // cuando consulta backend.isRunning antes de seq_engine_stop_and_wait_for_ramp:
            // avanzar A hasta su fin, auto-avanzar a B y consumir ~560 muestras de B (pasando el impulso en +300),
            // mientras un hilo breve completa la rampa de bajada.
            let stopRender = AtomicBoolBox(false)
            let renderDone = DispatchSemaphore(value: 0)
            let armed = AtomicBoolBox(true)
            let bgStarted = AtomicBoolBox(false)

            crossingBackend.onIsRunningCheck = {
                guard armed.value else { return }
                armed.value = false
                for i in 0..<6 {
                    _ = innerBackend.renderNextBlock(frameCount: 256)
                    if (i + 1) % 4 == 0 {
                        usleep(1_000)
                    }
                }
                bgStarted.value = true
                DispatchQueue.global(qos: .userInteractive).async {
                    while !stopRender.value {
                        _ = innerBackend.renderNextBlock(frameCount: 256)
                        usleep(1_000)
                    }
                    renderDone.signal()
                }
            }

            XCTAssertNoThrow(try engine.activatePreloadedNextSong(), "No debe lanzar noSongLoaded cuando B ya avanzó automáticamente durante la espera")
            if bgStarted.value {
                stopRender.value = true
                renderDone.wait()
            }

            let snap = engine.snapshot()
            XCTAssertEqual(snap.activeSongID, songB.id, "B debe quedar como canción activa")
            XCTAssertNil(snap.preloadedNextSongID)
            XCTAssertEqual(snap.transportState, .stopped, "B debe quedar detenida")
            XCTAssertEqual(snap.currentFrame, trimStartB, "B debe quedar rebobinada exactamente a su trimStartFrame")

            let sync = engine.debugDeckSyncState()
            XCTAssertEqual(sync.cActiveDeckIndex, 1)
            XCTAssertEqual(sync.cPreloadedDeckIndex, -1)
            XCTAssertEqual(sync.cDeckLoaded, [false, true])
            XCTAssertEqual(sync.cDeckHasAllocatedBuffers, [false, true])
            XCTAssertEqual(sync.swiftActiveDeckIndex, 1)
            XCTAssertEqual(sync.swiftPreloadedDeckIndex, nil)
            XCTAssertEqual(sync.swiftSongsByDeckIDs, [1: songB.id])
            XCTAssertEqual(sync.swiftObservedSongFinishedCount, sync.cSongFinishedCount)
            XCTAssertEqual(sync.swiftObservedAutoAdvancedCount, sync.cAutoAdvancedCount)

            // Confirmar que al pulsar play(), B suena desde trimStartFrame (impulso en +300, no adelantado)
            // y que se puede precargar C en el deck 0 liberado.
            try engine.preloadNextSong(songC, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
            try engine.play()
            let outB = renderPacedFrames(backend: innerBackend, totalFrames: 1_024, blockSize: 256)
            XCTAssertEqual(peakIndex(in: outB[6]), 300, "B debe reproducirse desde trimStartFrame tras rebobinarla")
            XCTAssertEqual(outB[6][300], 0.65, accuracy: 1e-4)
            XCTAssertEqual(engine.diagnostics().underrunCount, 0)
        }
    }

    // MARK: - Helpers

    /// Renderiza `totalFrames` en bloques con pausas breves para no pedir audio más rápido de lo que lee el disco.
    private func renderPacedFrames(
        backend: SimulatedAudioOutputBackend,
        totalFrames: Int,
        blockSize: Int = 256,
        pauseEveryBlocks: Int = 4,
        pauseMicroseconds: useconds_t = 1_000
    ) -> [[Float]] {
        let channelCount = backend.currentDevice?.outputChannelCount ?? 0
        guard channelCount > 0, totalFrames > 0 else { return [] }
        var accumulated = Array(repeating: [Float](), count: channelCount)
        for ch in 0..<channelCount {
            accumulated[ch].reserveCapacity(totalFrames)
        }
        var remaining = totalFrames
        var blocksDone = 0
        while remaining > 0 {
            let n = min(remaining, blockSize)
            let block = backend.renderNextBlock(frameCount: n)
            guard block.count == channelCount else { break }
            for ch in 0..<channelCount {
                accumulated[ch].append(contentsOf: block[ch])
            }
            remaining -= n
            blocksDone += 1
            if blocksDone % pauseEveryBlocks == 0 {
                usleep(pauseMicroseconds)
            }
        }
        return accumulated
    }

    /// Ejecuta un hilo simulando callbacks periódicos mientras `action` se ejecuta en el hilo principal,
    /// devolviendo las muestras capturadas en `channelIndex` antes, durante y después de `action`.
    private func captureWhileRunningConcurrentCallback(
        backend: SimulatedAudioOutputBackend,
        channelIndex: Int,
        action: () throws -> Void
    ) throws -> [Float] {
        let captured = SampleBufferBox()
        let steadyStateReady = DispatchSemaphore(value: 0)
        let stopRender = AtomicBoolBox(false)
        let renderDone = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInteractive).async {
            var blocks = 0
            while !stopRender.value {
                let block = backend.renderNextBlock(frameCount: 256)
                if channelIndex < block.count {
                    captured.append(contentsOf: block[channelIndex])
                }
                blocks += 1
                if blocks == 3 {
                    steadyStateReady.signal()
                }
                usleep(1_000)
            }
            // Renderizar dos bloques finales para capturar el silencio posterior a la rampa.
            for _ in 0..<2 {
                let block = backend.renderNextBlock(frameCount: 256)
                if channelIndex < block.count {
                    captured.append(contentsOf: block[channelIndex])
                }
            }
            renderDone.signal()
        }

        steadyStateReady.wait()
        var thrownError: Error?
        do {
            try action()
        } catch {
            thrownError = error
        }
        stopRender.value = true
        renderDone.wait()

        if let thrownError {
            throw thrownError
        }
        return captured.snapshot()
    }

    private func assertMaxSampleStep(_ samples: [Float], maxAllowed: Float, context: String) {
        guard samples.count > 1 else { return }
        var maxDelta: Float = 0.0
        var worstIndex = 0
        for i in 1..<samples.count {
            let delta = abs(samples[i] - samples[i - 1])
            if delta > maxDelta {
                maxDelta = delta
                worstIndex = i
            }
        }
        XCTAssertLessThanOrEqual(
            maxDelta,
            maxAllowed,
            "Salto brusco de \(maxDelta) en muestra \(worstIndex) (\(context); máximo permitido \(maxAllowed))"
        )
    }

    private func peakIndex(in samples: [Float]) -> Int {
        var bestIdx = -1
        var bestVal: Float = 0.0
        for (i, s) in samples.enumerated() {
            if abs(s) > bestVal {
                bestVal = abs(s)
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func writeStereoConstantWAV48k(to url: URL, totalFrames: Int64, value: Float) throws {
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

    private func writeStereoSineWAV48k(
        to url: URL,
        totalFrames: Int64,
        frequencyHz: Double,
        amplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 8_192
        var buffer = Array(repeating: Float(0.0), count: chunkFrames * 2)
        let twoPiF = 2.0 * Double.pi * frequencyHz
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<n {
                let sample = Float(sin(twoPiF * Double(written + Int64(i)) / LibraryAudioFormat.sampleRate)) * amplitude
                buffer[i * 2] = sample
                buffer[i * 2 + 1] = sample
            }
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeImpulseStereoWAV48k(
        to url: URL,
        totalFrames: Int64,
        impulseFrames: Set<Int64>,
        amplitude: Float
    ) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 8_192
        var buffer = Array(repeating: Float(0.0), count: chunkFrames * 2)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<(n * 2) { buffer[i] = 0.0 }
            for i in 0..<n {
                let absFrame = written + Int64(i)
                if impulseFrames.contains(absFrame) {
                    buffer[i * 2] = amplitude
                    buffer[i * 2 + 1] = amplitude
                }
            }
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }
}

private final class CorrectionEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioEngineEvent] = []

    var events: [AudioEngineEvent] {
        lock.withLock { storage }
    }

    func append(_ event: AudioEngineEvent) {
        lock.withLock { storage.append(event) }
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool

    init(_ initial: Bool) {
        self.storage = initial
    }

    var value: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class SampleBufferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float] = []

    func append(contentsOf samples: [Float]) {
        lock.withLock { storage.append(contentsOf: samples) }
    }

    func snapshot() -> [Float] {
        lock.withLock { storage }
    }
}

private final class SendableEngineBox: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }
}

private final class CrossingAudioOutputBackend: AudioOutputBackend, @unchecked Sendable {
    let inner: SimulatedAudioOutputBackend
    private let lock = NSLock()
    private var hook: (@Sendable () -> Void)?

    init(inner: SimulatedAudioOutputBackend) {
        self.inner = inner
    }

    var onIsRunningCheck: (@Sendable () -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }

    var currentDevice: AudioOutputDeviceInfo? { inner.currentDevice }

    var isRunning: Bool {
        let cb = lock.withLock { hook }
        cb?()
        return inner.isRunning
    }

    var onEvent: (@Sendable (AudioBackendEvent) -> Void)? {
        get { inner.onEvent }
        set { inner.onEvent = newValue }
    }

    func availableDevices() -> [AudioOutputDeviceInfo] { inner.availableDevices() }

    @discardableResult
    func selectDevice(uid: String) throws -> AudioOutputDeviceInfo { try inner.selectDevice(uid: uid) }

    func refreshCurrentDevice() -> AudioOutputDeviceInfo? {
        inner.refreshCurrentDevice()
    }

    @discardableResult
    func setSampleRate(_ targetSampleRate: Double) throws -> AudioOutputDeviceInfo {
        try inner.setSampleRate(targetSampleRate)
    }

    func start(enginePointer: OpaquePointer) throws { try inner.start(enginePointer: enginePointer) }

    func stop() { inner.stop() }
}
