import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas de comportamiento operativo del motor (R3):
/// - Fade musical preservando click y guía
/// - Precarga de la canción siguiente (`waitAtNext` y `continueToNext`)
/// - Desconexión/reconexión sin pasar a bocinas de la Mac ni reanudar automáticamente
/// - Validación estricta de 48 kHz
/// - Prevención de reposo en modo en vivo y panel de diagnóstico
final class AudioEngineBehaviorTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "AudioEngineBehaviorTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// R3: Fade de salida de pistas musicales mientras click y guía continúan sin interrupción.
    func testMusicalFadeOutSilencesTracksWhileClickAndGuideContinue() throws {
        let totalFrames: Int64 = 48_000
        let clickURL = tempDir.appendingPathComponent("click.wav")
        let guideURL = tempDir.appendingPathComponent("guide.wav")
        let drumsURL = tempDir.appendingPathComponent("drums.wav")
        let keysURL = tempDir.appendingPathComponent("keys.wav")

        try writeStereoConstantWAV48k(to: clickURL, totalFrames: totalFrames, value: 0.4)
        try writeStereoConstantWAV48k(to: guideURL, totalFrames: totalFrames, value: 0.35)
        try writeStereoConstantWAV48k(to: drumsURL, totalFrames: totalFrames, value: 0.3)
        try writeStereoConstantWAV48k(to: keysURL, totalFrames: totalFrames, value: 0.25)

        let tracks = [
            Track(name: "Click", originalFileName: "click.wav", originalFormat: .wav, relativeAudioPath: "click.wav", category: .click, busID: .click, channelCount: 2, frameCount: totalFrames),
            Track(name: "Guía", originalFileName: "guide.wav", originalFormat: .wav, relativeAudioPath: "guide.wav", category: .guide, busID: .guide, channelCount: 2, frameCount: totalFrames),
            Track(name: "Batería", originalFileName: "drums.wav", originalFormat: .wav, relativeAudioPath: "drums.wav", category: .drums, busID: .drumsAndPercussion, channelCount: 2, frameCount: totalFrames),
            Track(name: "Teclas", originalFileName: "keys.wav", originalFormat: .wav, relativeAudioPath: "keys.wav", category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        ]
        let urls = [clickURL, guideURL, drumsURL, keysURL]
        let urlMap = Dictionary(uniqueKeysWithValues: zip(tracks.map(\.id), urls))
        let song = Song(title: "Fade Test", sourceFolderName: "Fade", durationFrames: totalFrames, tracks: tracks)

        let backend = SimulatedAudioOutputBackend(uid: "sim-fade", name: "Sim Fade", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-fade")
        try engine.loadSong(song, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()

        // Confirmar nivel completo en todos los buses tras rampa inicial.
        let beforeFade = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(beforeFade[0][400], 0.4, accuracy: 1e-4)  // Click (ch 1)
        XCTAssertEqual(beforeFade[1][400], 0.35, accuracy: 1e-4) // Guía (ch 2)
        XCTAssertEqual(beforeFade[2][400], 0.3, accuracy: 1e-4)  // Batería L (ch 3)
        XCTAssertEqual(beforeFade[6][400], 0.25, accuracy: 1e-4) // Teclas L (ch 7)

        // Disparar fade musical de 0.1 s (4 800 muestras).
        engine.triggerMusicalFadeOut(durationSeconds: 0.1)
        let duringAndAfterFade = backend.renderTotalFrames(6_000, blockSize: 256)

        // A mitad del fade (~2 400 muestras), las pistas deben estar atenuadas pero click y guía intactos.
        XCTAssertEqual(duringAndAfterFade[0][2_400], 0.4, accuracy: 1e-4)
        XCTAssertEqual(duringAndAfterFade[1][2_400], 0.35, accuracy: 1e-4)
        XCTAssertLessThan(duringAndAfterFade[2][2_400], 0.2)
        XCTAssertGreaterThan(duringAndAfterFade[2][2_400], 0.08)

        // Al terminar el fade (muestra 5 500), las pistas están en 0.0 mientras click y guía siguen completos.
        XCTAssertEqual(duringAndAfterFade[0][5_500], 0.4, accuracy: 1e-4)
        XCTAssertEqual(duringAndAfterFade[1][5_500], 0.35, accuracy: 1e-4)
        XCTAssertEqual(duringAndAfterFade[2][5_500], 0.0, accuracy: 1e-5)
        XCTAssertEqual(duringAndAfterFade[6][5_500], 0.0, accuracy: 1e-5)
        XCTAssertTrue(engine.snapshot().isMusicalFadeActive)

        // Restaurar pistas musicales suavemente.
        engine.restoreMusicalFade(durationSeconds: 0.02)
        let restored = backend.renderTotalFrames(2_000, blockSize: 256)
        XCTAssertEqual(restored[2][1_500], 0.3, accuracy: 1e-4)
        XCTAssertEqual(restored[6][1_500], 0.25, accuracy: 1e-4)
    }

    /// R3 + R2: Precarga el inicio de la canción siguiente; soporta `waitAtNext` (detener y dejar lista) y `continueToNext` (sin corte).
    func testNextSongPreloadingWaitAtNextAndContinueToNext() throws {
        let framesSong1: Int64 = 3_000
        let framesSong2: Int64 = 4_000
        let url1 = tempDir.appendingPathComponent("song1.wav")
        let url2 = tempDir.appendingPathComponent("song2.wav")
        try writeStereoConstantWAV48k(to: url1, totalFrames: framesSong1, value: 0.3)
        try writeStereoConstantWAV48k(to: url2, totalFrames: framesSong2, value: 0.7)

        let t1 = Track(name: "Pista 1", originalFileName: "song1.wav", originalFormat: .wav, relativeAudioPath: "song1.wav", category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesSong1)
        let t2 = Track(name: "Pista 2", originalFileName: "song2.wav", originalFormat: .wav, relativeAudioPath: "song2.wav", category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: framesSong2)
        let song1 = Song(title: "Canción 1", sourceFolderName: "S1", durationFrames: framesSong1, tracks: [t1])
        let song2 = Song(title: "Canción 2", sourceFolderName: "S2", durationFrames: framesSong2, tracks: [t2])
        let urlMap: [UUID: URL] = [t1.id: url1, t2.id: url2]

        let backend = SimulatedAudioOutputBackend(uid: "sim-preload", name: "Sim Preload", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-preload")

        // Caso A: `waitAtNext` (predeterminado) -> termina canción 1, se detiene y deja canción 2 lista y detenida.
        try engine.loadSong(song1, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.preloadNextSong(song2, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        XCTAssertTrue(engine.snapshot().isNextSongPreloaded)

        try engine.play()
        _ = backend.renderTotalFrames(3_584, blockSize: 256)
        let snapAfterWait = engine.snapshot()
        XCTAssertEqual(snapAfterWait.transportState, .stopped, "Con waitAtNext debe detenerse al terminar la canción 1")
        XCTAssertEqual(snapAfterWait.activeSongID, song2.id, "Debe quedar preparada la canción 2 precargada")
        XCTAssertEqual(snapAfterWait.currentFrame, song2.trimStartFrame)

        // Al pulsar Play, suena inmediatamente la canción 2 (valor 0.7) sin recargar de disco.
        try engine.play()
        let song2Out = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(song2Out[6][512], 0.7, accuracy: 1e-4)

        // Caso B: `continueToNext` -> pasa automáticamente de canción 1 a canción 2 en el mismo callback.
        engine.stop(immediate: true)
        try engine.loadSong(song1, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.preloadNextSong(song2, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.play()

        let continuousOut = backend.renderTotalFrames(4_608, blockSize: 256)
        // Dentro de canción 1 (muestra 1 000): 0.3
        XCTAssertEqual(continuousOut[6][1_000], 0.3, accuracy: 1e-4)
        // Dentro de canción 2 (después de muestra 3 000 + rampa de 240 -> muestra 3 600): 0.7
        XCTAssertEqual(continuousOut[6][3_600], 0.7, accuracy: 1e-4)

        let snapAfterContinue = engine.snapshot()
        XCTAssertEqual(snapAfterContinue.activeSongID, song2.id)
        XCTAssertEqual(snapAfterContinue.transportState, .playing)
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)
    }

    /// R3: Al desconectar la interfaz, detener y avisar; nunca cambiar a las bocinas de la Mac;
    /// al reconectar, no reanudar sin orden explícita del operador.
    func testDeviceDisconnectStopsNeverFallsBackToBuiltInAndReconnectWaitsForOperator() throws {
        let totalFrames: Int64 = 48_000
        let fileURL = tempDir.appendingPathComponent("live.wav")
        try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, value: 0.4)
        let track = Track(name: "Keys", originalFileName: "live.wav", originalFormat: .wav, relativeAudioPath: "live.wav", category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "En Vivo", sourceFolderName: "Live", durationFrames: totalFrames, tracks: [track])

        let usbInterface = AudioOutputDeviceInfo(
            uid: "usb-umc1820",
            name: "Behringer UMC1820",
            outputChannelCount: 10,
            isBuiltIn: false
        )
        let macSpeakers = AudioOutputDeviceInfo(
            uid: "apple-builtin-speakers",
            name: "Bocinas de MacBook Air",
            outputChannelCount: 2,
            isBuiltIn: true
        )

        let backend = SimulatedAudioOutputBackend(devices: [usbInterface, macSpeakers])
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())

        let recorder = EventRecorder()
        engine.onEvent = { event in
            recorder.append(event)
        }

        _ = try engine.selectOutputDevice(uid: usbInterface.uid)
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        try engine.play()
        _ = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(engine.snapshot().transportState, .playing)

        // Simular desconexión física del cable USB.
        backend.simulateDisconnect(deviceUID: usbInterface.uid)

        let snapDisconnected = engine.snapshot()
        XCTAssertEqual(snapDisconnected.transportState, .stopped, "Debe detenerse inmediatamente al desconectar")
        XCTAssertNil(snapDisconnected.activeDevice, "Nunca debe pasar sola a las bocinas de la Mac")
        XCTAssertNotEqual(snapDisconnected.activeDevice?.uid, macSpeakers.uid)
        if case .disconnected(let uid, _, let wasPlaying) = snapDisconnected.deviceConnectionState {
            XCTAssertEqual(uid, usbInterface.uid)
            XCTAssertTrue(wasPlaying)
        } else {
            XCTFail("Se esperaba estado .disconnected")
        }

        XCTAssertTrue(recorder.events.contains {
            if case .deviceDisconnected(let uid, _, let wasPlaying, let msg) = $0 {
                return uid == usbInterface.uid && wasPlaying && msg.contains("bocinas de la Mac")
            }
            return false
        })

        // Intentar reproducir desconectado debe fallar con error claro.
        XCTAssertThrowsError(try engine.play()) { error in
            XCTAssertEqual(error as? SequenceCoreError, .audioDeviceDisconnected(deviceName: usbInterface.name))
        }

        // Reconectar la interfaz: NO debe reanudar reproducción sola.
        backend.simulateReconnect()
        let snapReconnected = engine.snapshot()
        XCTAssertEqual(snapReconnected.transportState, .stopped, "Al reconectar no puede reanudar sin orden del operador")
        XCTAssertFalse(backend.isRunning, "El backend no debe arrancar audio solo al reconectar")
        if case .reconnectedAwaitingOperator(let dev) = snapReconnected.deviceConnectionState {
            XCTAssertEqual(dev.uid, usbInterface.uid)
        } else {
            XCTFail("Se esperaba estado .reconnectedAwaitingOperator")
        }

        XCTAssertTrue(recorder.events.contains {
            if case .deviceReconnectedAwaitingOperator(let dev, _) = $0 {
                return dev.uid == usbInterface.uid
            }
            return false
        })

        // Solo cuando el operador pulsa Reproducir vuelve a sonar.
        try engine.play()
        let resumedOut = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(engine.snapshot().transportState, .playing)
        XCTAssertEqual(resumedOut[6][400], 0.4, accuracy: 1e-4)
    }

    /// B.1/B.2/B.5: Nunca cambia la frecuencia sin permiso si el dispositivo admite 48 kHz;
    /// ofrece cambiar explícitamente a 48 kHz; detiene con aviso si cambia durante reproducción;
    /// y convierte en C al final de la mezcla si el dispositivo solo soporta 44.1 kHz.
    func testSampleRateEnforcementRequests48kHzAndBlocksUnsupportedDevices() throws {
        let totalFrames: Int64 = 12_000
        let fileURL = tempDir.appendingPathComponent("sr.wav")
        try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, value: 0.3)
        let track = Track(name: "Piano", originalFileName: "sr.wav", originalFormat: .wav, relativeAudioPath: "sr.wav", category: .piano, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "SampleRate", sourceFolderName: "SR", durationFrames: totalFrames, tracks: [track])

        let switchableDevice = AudioOutputDeviceInfo(
            uid: "dev-switchable",
            name: "Interfaz 44.1/48",
            outputChannelCount: 10,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100, 48_000]
        )
        let locked44kDevice = AudioOutputDeviceInfo(
            uid: "dev-locked-44k",
            name: "Interfaz Solo 44.1",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100],
            isBluetooth: true
        )

        let backend = SimulatedAudioOutputBackend(devices: [switchableDevice, locked44kDevice])
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        let recorder = EventRecorder()
        engine.onEvent = { recorder.append($0) }

        // 1) Interfaz a 44.1 kHz capaz de cambiar a 48 kHz: NO cambia sola; play() exige acción explícita.
        _ = try engine.selectOutputDevice(uid: switchableDevice.uid)
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 44_100, "No debe cambiar la frecuencia al seleccionar")
        XCTAssertEqual(engine.snapshot().outputSampleRateMode, .awaitingSwitchTo48kHz(currentSampleRate: 44_100))

        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        XCTAssertThrowsError(try engine.play()) { error in
            XCTAssertEqual(
                error as? SequenceCoreError,
                .sampleRateSwitchRequired(deviceName: switchableDevice.name, currentSampleRate: 44_100, targetSampleRate: 48_000)
            )
        }
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 44_100, "play() no debe cambiar la frecuencia sin permiso")
        XCTAssertEqual(engine.snapshot().transportState, .stopped)

        // Tras la acción explícita «Cambiar a 48 kHz», cambia a 48 kHz y reproduce sin convertidor.
        let switched = try engine.switchDeviceSampleRateTo48kHz()
        XCTAssertEqual(switched.nominalSampleRate, 48_000)
        XCTAssertFalse(engine.isSampleRateConverterActive())
        try engine.play()
        _ = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(engine.snapshot().transportState, .playing)

        // Si un proceso externo cambia la frecuencia durante la reproducción -> se detiene y avisa.
        backend.simulateExternalSampleRateChange(to: 44_100)
        XCTAssertEqual(engine.snapshot().transportState, .stopped)
        XCTAssertTrue(recorder.events.contains {
            if case .sampleRateError(_, let actual, _) = $0 {
                return abs(actual - 44_100) < 1.0
            }
            return false
        })

        // 2) Interfaz bloqueada en 44.1 kHz (no admite 48 kHz) -> convierte en vivo en C para ensayo sin tocar su frecuencia.
        _ = try engine.selectOutputDevice(uid: locked44kDevice.uid)
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 44_100)
        XCTAssertEqual(engine.snapshot().outputSampleRateMode, .convertingForRehearsal(outputSampleRate: 44_100))
        XCTAssertTrue(engine.isSampleRateConverterActive())
        try engine.play()
        let out44 = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(engine.snapshot().transportState, .playing)
        XCTAssertGreaterThan(out44[1][600], 0.25, "Debe reproducir audio convertido a 44.1 kHz por la salida de música")
    }

    /// R3: Impedir que la Mac duerma mientras haya un setlist en modo en vivo.
    func testSleepPreventionActiveOnlyInLiveMode() {
        let mockSleep = MockSleepPreventionController()
        let backend = SimulatedAudioOutputBackend(outputChannelCount: 10)
        var engine: AudioEngine? = AudioEngine(backend: backend, sleepController: mockSleep)

        XCTAssertFalse(mockSleep.isPreventingSleep)
        XCTAssertFalse(engine!.snapshot().isLiveModeActive)

        engine!.setLiveMode(true)
        XCTAssertTrue(mockSleep.isPreventingSleep)
        XCTAssertTrue(engine!.snapshot().isLiveModeActive)
        XCTAssertTrue(engine!.snapshot().isPreventingSleep)

        engine!.setLiveMode(false)
        XCTAssertFalse(mockSleep.isPreventingSleep)
        XCTAssertFalse(engine!.snapshot().isLiveModeActive)

        // Verificar liberación automática en `deinit` si se cierra en modo en vivo.
        engine!.setLiveMode(true)
        XCTAssertTrue(mockSleep.isPreventingSleep)
        engine = nil
        XCTAssertFalse(mockSleep.isPreventingSleep)
    }

    /// R3: Diagnóstico de underruns y métricas de callbacks.
    func testDiagnosticsTracksCallbacksAndReset() throws {
        let totalFrames: Int64 = 12_000
        let fileURL = tempDir.appendingPathComponent("diag.wav")
        try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, value: 0.2)
        let track = Track(name: "Pad", originalFileName: "diag.wav", originalFormat: .wav, relativeAudioPath: "diag.wav", category: .pads, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "Diag", sourceFolderName: "Diag", durationFrames: totalFrames, tracks: [track])

        let backend = SimulatedAudioOutputBackend(uid: "sim-diag", name: "Sim Diag", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-diag")
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        try engine.play()

        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        let diag = engine.diagnostics()
        XCTAssertEqual(diag.underrunCount, 0)
        XCTAssertEqual(diag.underrunFrames, 0)
        XCTAssertEqual(diag.totalCallbacks, 8)
        XCTAssertEqual(diag.totalFramesRendered, 2_048)
        XCTAssertEqual(diag.outputChannelCount, 10)
        XCTAssertEqual(diag.sampleRate, 48_000)

        engine.resetDiagnostics()
        let afterReset = engine.diagnostics()
        XCTAssertEqual(afterReset.totalCallbacks, 0)
        XCTAssertEqual(afterReset.totalFramesRendered, 0)
    }

    // MARK: - Helpers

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
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioEngineEvent] = []

    var events: [AudioEngineEvent] {
        lock.withLock { storage }
    }

    func append(_ event: AudioEngineEvent) {
        lock.withLock { storage.append(event) }
    }
}
