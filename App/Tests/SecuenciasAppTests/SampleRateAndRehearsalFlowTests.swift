import Foundation
import SequenceCore
import XCTest
@testable import SecuenciasAppCore

/// Pruebas de integración en AppSessionStore para frecuencia de salida (Entrega 3B Parte 3: B.1, B.4, B.5, B.6).
/// Corren exclusivamente con salida simulada y carpeta de datos temporal.
@MainActor
final class SampleRateAndRehearsalFlowTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        let rootTemp: URL
        if let envTmp = ProcessInfo.processInfo.environment["TMPDIR"], !envTmp.isEmpty {
            rootTemp = URL(fileURLWithPath: envTmp, isDirectory: true)
        } else {
            rootTemp = FileManager.default.temporaryDirectory
        }
        tempDir = rootTemp.appendingPathComponent("SampleRateAppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - B.1: Dispositivo que admite 48 kHz pero está en 44.1 kHz

    func testSwitchableDeviceAt44100DoesNotAutoSwitchAndPlayOffersSwitchOptionWithoutConfusingError() async throws {
        let switchable = AudioOutputDeviceInfo(
            uid: "sim-switchable-umc",
            name: "Interfaz USB 44.1/48",
            outputChannelCount: 10,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100, 48_000],
            isBuiltIn: false,
            isBluetooth: false
        )
        let (store, backend) = try makeStore(subdir: "SwitchableFlow", devices: [switchable])
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Alabanza", durationFrames: 48_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Domingo")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))
        try await Task.sleep(for: .milliseconds(50))
        await store.refreshEnginePoll()

        // 1) Al seleccionar, NO debe cambiar la frecuencia de 44.1 kHz sin acción del usuario.
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 44_100)
        XCTAssertTrue(store.snapshot.canSwitchDeviceTo48kHz)
        XCTAssertEqual(store.snapshot.outputSampleRateMode, .awaitingSwitchTo48kHz(currentSampleRate: 44_100))

        // 2) Pulsar Reproducir NO cambia la frecuencia ni muestra un error genérico confuso:
        // ofrece la opción «Cambiar a 48 kHz» e indica que afecta a otras apps.
        let playResult = await store.startPlayback()
        if case .rejected(let msg) = playResult {
            XCTAssertTrue(msg.contains("Cambiar a 48 kHz"), "Debe ofrecer el botón «Cambiar a 48 kHz»: \(msg)")
            XCTAssertTrue(msg.contains("otras apps"), "Debe indicar que afecta a otras apps: \(msg)")
        } else {
            XCTFail("Se esperaba rechazo solicitando cambiar a 48 kHz, se obtuvo: \(playResult)")
        }
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 44_100, "Reproducir no debe cambiar la frecuencia sin permiso")
        XCTAssertFalse(store.alerts.contains(where: { $0.kind == .generalError }), "No debe mostrar un error genérico confuso")
        let srAlert = try XCTUnwrap(store.alerts.first(where: { $0.kind == .sampleRateError }))
        XCTAssertTrue(srAlert.message.contains("Cambiar a 48 kHz"))
        XCTAssertTrue(srAlert.message.contains("otras apps"))

        // 3) Al pulsar explícitamente «Cambiar a 48 kHz», cambia a 48 kHz, limpia alertas y permite reproducir sin convertidor.
        await store.switchActiveDeviceSampleRateTo48kHz()
        XCTAssertEqual(backend.currentDevice?.nominalSampleRate, 48_000)
        XCTAssertEqual(store.snapshot.outputSampleRateMode, .native48kHz)
        XCTAssertFalse(store.diagnostics.isSampleRateConverting)
        XCTAssertFalse(store.alerts.contains(where: { $0.kind == .sampleRateError }))

        let startedResult = await store.startPlayback()
        XCTAssertEqual(startedResult, .started)
        _ = backend.renderTotalFrames(512, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)
    }

    // MARK: - B.2, B.4, B.5: Parlante Bluetooth solo 44.1 kHz, aviso ensayo+retraso, cambio en reproducción y nunca bocinas

    func testBluetoothOnly44100ConvertsForRehearsalWithDelayWarningAndStopsOnMidPlaybackRateChange() async throws {
        let btSpeaker = AudioOutputDeviceInfo(
            uid: "sim-bt-speaker",
            name: "Parlante JBL Bluetooth",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100],
            isBuiltIn: false,
            isBluetooth: true
        )
        let macSpeakers = AudioOutputDeviceInfo(
            uid: "sim-mac-builtin",
            name: "Bocinas de MacBook Air",
            outputChannelCount: 2,
            nominalSampleRate: 48_000,
            supportedSampleRates: [44_100, 48_000],
            isBuiltIn: true,
            isBluetooth: false
        )
        let (store, backend) = try makeStore(subdir: "BluetoothFlow", devices: [btSpeaker, macSpeakers])
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Ensayo BT", durationFrames: 96_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Ensayo")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))
        try await Task.sleep(for: .milliseconds(50))
        await store.refreshEnginePoll()

        // Debe seleccionar el parlante Bluetooth (no las bocinas integradas), activar conversión y avisar ensayo + retraso.
        XCTAssertEqual(store.snapshot.activeDevice?.uid, btSpeaker.uid)
        XCTAssertEqual(store.snapshot.outputSampleRateMode, .convertingForRehearsal(outputSampleRate: 44_100))
        XCTAssertTrue(store.snapshot.isConvertingSampleRate)
        XCTAssertTrue(store.diagnostics.isSampleRateConverting)

        let convAlert = try XCTUnwrap(store.alerts.first(where: { $0.kind == .sampleRateConversion }))
        XCTAssertTrue(convAlert.title.lowercased().contains("ensayo") || convAlert.message.lowercased().contains("ensayo"))
        XCTAssertTrue(convAlert.title.lowercased().contains("retraso") || convAlert.message.lowercased().contains("retraso"))
        XCTAssertTrue(convAlert.title.contains("Bluetooth") || convAlert.message.contains("Bluetooth"))

        // Reproducir funciona en 44.1 kHz y la posición/duración siguen en muestras de 48 kHz.
        let playRes = await store.startPlayback()
        XCTAssertEqual(playRes, .started)
        _ = backend.renderTotalFrames(4_410, blockSize: 441) // 0.1 s a 44.1 kHz = ~4 800 muestras a 48 kHz
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertEqual(store.snapshot.trimEndFrame, 96_000, "La duración y recortes siguen en muestras de 48 kHz")
        XCTAssertGreaterThan(store.snapshot.currentFrame, 4_000)
        XCTAssertLessThan(store.snapshot.currentFrame, 5_600)
        XCTAssertEqual(store.diagnostics.underrunCount, 0)

        // B.5: Si la frecuencia cambia mientras suena, se detiene con aviso y nunca pasa a bocinas integradas.
        backend.simulateExternalSampleRateChange(to: 32_000)
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "Si cambia la frecuencia mientras suena debe detenerse")
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .sampleRateError }))
        XCTAssertNotEqual(store.snapshot.activeDevice?.uid, macSpeakers.uid, "Nunca debe elegir las bocinas de la Mac")

        // Desconectar tampoco elige nunca las bocinas integradas de la Mac.
        backend.simulateDisconnect(deviceUID: btSpeaker.uid)
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertNil(store.snapshot.activeDevice)
        XCTAssertNotEqual(store.snapshot.activeDevice?.uid, macSpeakers.uid)
    }

    // MARK: - B.6: CueVoiceRecorder.playPreview no cambia la frecuencia del dispositivo y sigue funcionando

    func testCueVoiceRecorderPlayPreviewWorksOn44100DeviceWithoutChangingRate() async throws {
        let btSpeaker = AudioOutputDeviceInfo(
            uid: "sim-preview-44k",
            name: "Parlante BT 44.1",
            outputChannelCount: 2,
            nominalSampleRate: 44_100,
            supportedSampleRates: [44_100],
            isBuiltIn: false,
            isBluetooth: true
        )
        let recorder = CueVoiceRecorder()
        let finished = expectation(description: "playPreview termina limpiamente en modo simulado")
        let samples = [Float](repeating: 0.2, count: 4_800)

        try recorder.playPreview(
            samples48kMono: samples,
            device: btSpeaker,
            assignment: .mono(channel: 1),
            isSimulatedAudio: true,
            onFinished: {
                finished.fulfill()
            }
        )

        await fulfillment(of: [finished], timeout: 2.0)
        XCTAssertEqual(btSpeaker.nominalSampleRate, 44_100)
    }

    // MARK: - Helpers

    private func makeStore(
        subdir: String,
        devices: [AudioOutputDeviceInfo]
    ) throws -> (AppSessionStore, SimulatedAudioOutputBackend) {
        let dataDir = tempDir.appendingPathComponent(subdir, isDirectory: true)
        let config = AppLaunchConfiguration(useSimulatedAudio: true, simulatedChannelCount: 10, dataDirectoryURL: dataDir)
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: devices)
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        let store = AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false
        )
        return (store, backend)
    }

    private func makeGeneratedSongFolder(named name: String, durationFrames: Int64) throws -> URL {
        let folder = tempDir.appendingPathComponent("Import_\(name)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let specs: [(file: String, freq: Double, amp: Float)] = [
            ("Click.wav", 1_000.0, 0.3),
            ("Guia.wav", 660.0, 0.25),
            ("Piano.wav", 440.0, 0.35)
        ]
        for spec in specs {
            let url = folder.appendingPathComponent(spec.file)
            let count = Int(durationFrames)
            var samples = [Float](repeating: 0.0, count: count)
            for i in 0..<count {
                samples[i] = Float(sin(2.0 * Double.pi * spec.freq * Double(i) / 48_000.0)) * spec.amp
            }
            try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: url)
        }
        return folder
    }
}
