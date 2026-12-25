import Foundation
import SecuenciasAppCore
import SequenceCore
import XCTest

/// Pruebas automáticas de la app macOS (`SecuenciasAppCore`) usando exclusivamente salida simulada
/// y audio generado en disco (cero reproducción por salidas reales).
@MainActor
final class SecuenciasAppTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmpPath = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmpPath, isDirectory: true)
            .appendingPathComponent("SecuenciasAppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Generador de archivos WAV de prueba (48 kHz Float32)

    private func writePCM48kWAV(
        to url: URL,
        channels: Int = 2,
        frameCount: Int,
        sampleGenerator: (_ frame: Int, _ channel: Int) -> Float
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytesPerSample = 4
        let blockAlign = UInt16(channels * bytesPerSample)
        let sampleRate: UInt32 = 48_000
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(frameCount * channels * bytesPerSample)
        let riffSize = UInt32(36) + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(3)) // IEEE Float
        appendLE(UInt16(channels))
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(UInt16(32))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for frame in 0..<frameCount {
            for ch in 0..<channels {
                var sample = sampleGenerator(frame, ch)
                withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
            }
        }

        try data.write(to: url, options: .atomic)
    }

    private func makeGeneratedSongFolder(
        named folderName: String,
        durationFrames: Int = 24_000 // 0.5 s a 48 kHz
    ) throws -> URL {
        let folder = tempRoot
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Pista Click (mono)
        try writePCM48kWAV(
            to: folder.appendingPathComponent("Click.wav"),
            channels: 1,
            frameCount: durationFrames
        ) { frame, _ in
            (frame % 6_000) < 120 ? 0.6 : 0.0
        }

        // Pista Piano (estéreo)
        try writePCM48kWAV(
            to: folder.appendingPathComponent("Piano.wav"),
            channels: 2,
            frameCount: durationFrames
        ) { frame, _ in
            let phase = 2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0
            return Float(0.35 * sin(phase))
        }

        return folder
    }

    private func makeStore(
        workspaceSubdir: String = "Workspace",
        devices: [AudioOutputDeviceInfo]? = nil,
        useSimulatedFlag: Bool = true,
        sleepController: MockSleepPreventionController = MockSleepPreventionController()
    ) throws -> (store: AppSessionStore, simulatedBackend: SimulatedAudioOutputBackend, sleep: MockSleepPreventionController) {
        let dataDir = tempRoot.appendingPathComponent(workspaceSubdir, isDirectory: true)
        let config = AppLaunchConfiguration(
            useSimulatedAudio: useSimulatedFlag,
            simulatedChannelCount: 10,
            dataDirectoryURL: dataDir
        )
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: devices ?? config.makeSimulatedDevices())
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: sleepController
        )
        let store = AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false,
            switchConfirmationTimeoutSeconds: 3.0
        )
        return (store, backend, sleepController)
    }

    // MARK: - 1. Argumentos de arranque

    func testLaunchConfigurationParsing() {
        let args = [
            "/Applications/Secuencias.app/Contents/MacOS/Secuencias",
            "--simulated-audio",
            "--simulated-channels", "18",
            "--data-dir", "/tmp/secuencias-test-data",
            "--live-mode",
            "--verify-launch"
        ]
        let parsed = AppLaunchConfiguration.parse(arguments: args)
        XCTAssertTrue(parsed.useSimulatedAudio)
        XCTAssertEqual(parsed.simulatedChannelCount, 18)
        XCTAssertEqual(parsed.dataDirectoryURL.path, "/tmp/secuencias-test-data")
        XCTAssertTrue(parsed.startInLiveMode)
        XCTAssertTrue(parsed.verifyLaunchAndExit)

        let simDevices = parsed.makeSimulatedDevices()
        XCTAssertEqual(simDevices.first?.outputChannelCount, 18)
        XCTAssertTrue(simDevices.contains(where: { $0.outputChannelCount == 2 }))
    }

    // MARK: - 2. Restauración de sesión detenida y sin selección automática de bocinas integradas

    func testSessionRestoresStoppedAndNeverAutoSelectsBuiltInSpeakers() async throws {
        let builtInOnly = AudioOutputDeviceInfo(
            uid: "builtin-mac-speakers",
            name: "Bocinas MacBook Air",
            outputChannelCount: 2,
            isBuiltIn: true
        )
        let (store, _, _) = try makeStore(
            workspaceSubdir: "BuiltInCheck",
            devices: [builtInOnly],
            useSimulatedFlag: false
        )
        defer { store.stopPollingAndShutdown() }

        await store.startSession()

        XCTAssertEqual(store.snapshot.transportState, .stopped)
        XCTAssertNil(store.snapshot.activeDevice, "Nunca debe seleccionar automáticamente las bocinas integradas de la Mac.")
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .deviceUnselected }))
    }

    // MARK: - 3. Generación en streaming y caché en disco de forma de onda

    func testWaveformStreamingGenerationAndDiskCache() async throws {
        let (store, _, _) = try makeStore(workspaceSubdir: "WaveformCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Onda", durationFrames: 24_000)
        let song = try await store.workspace.importer.importSong(from: folder, title: "Prueba Onda")

        let waveform = await store.waveformGenerator.loadOrGenerate(for: song, library: store.workspace.library)
        XCTAssertEqual(waveform.songID, song.id)
        XCTAssertEqual(waveform.durationFrames, song.durationFrames)
        XCTAssertGreaterThan(waveform.musicalPeaks.max() ?? 0, 0.5)
        XCTAssertGreaterThan(waveform.cuePeaks.max() ?? 0, 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.waveformGenerator.cacheFileURL(for: song.id).path))

        // Segunda carga debe leer exactamente desde caché.
        let cached = await store.waveformGenerator.loadOrGenerate(for: song, library: store.workspace.library)
        XCTAssertEqual(cached, waveform)
    }

    // MARK: - 4. Modo en vivo bloquea edición y evita reposo (R3 / R5)

    func testLiveModeLocksEditingAndPreventsSleep() async throws {
        let (store, _, sleep) = try makeStore(workspaceSubdir: "LiveModeCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let createdBefore = await store.createSetlist(name: "Culto Domingo")
        XCTAssertTrue(createdBefore)
        XCTAssertEqual(store.setlists.count, 1)
        XCTAssertFalse(sleep.isPreventingSleep)

        // Activar Modo en vivo
        await store.setLiveMode(true)
        XCTAssertTrue(store.isLiveModeActive)
        XCTAssertTrue(store.isEditingLocked)
        XCTAssertTrue(sleep.isPreventingSleep)
        XCTAssertTrue(store.snapshot.isPreventingSleep)

        // Intentos de edición deben ser bloqueados en Modo en vivo
        let createBlocked = await store.createSetlist(name: "Otro Setlist")
        XCTAssertFalse(createBlocked)
        XCTAssertEqual(store.setlists.count, 1)

        let renameBlocked = await store.renameActiveSetlist(to: "Nuevo Nombre")
        XCTAssertFalse(renameBlocked)
        XCTAssertEqual(store.activeSetlist?.name, "Culto Domingo")

        let duplicateBlocked = await store.duplicateActiveSetlist()
        XCTAssertFalse(duplicateBlocked)
        XCTAssertEqual(store.setlists.count, 1)

        store.requestDeleteActiveSetlist()
        XCTAssertNil(store.pendingSetlistDeletion)

        // Importar una canción para verificar bloqueo de salidas, GAIN y tipo en Modo en vivo (E9)
        await store.setLiveMode(false)
        let lmFolder = try makeGeneratedSongFolder(named: "BloqueoVivo", durationFrames: 24_000)
        await store.importSongFolders([lmFolder], addToActiveSetlist: true)
        await store.setLiveMode(true)

        let firstTrack = try XCTUnwrap(store.activeTracks.first)
        let originalRoute = store.outputAssignment(for: firstTrack)
        await store.setTrackOutput(.mono(channel: 4), for: firstTrack.id)
        XCTAssertEqual(store.outputAssignment(for: firstTrack), originalRoute, "Salida de pista bloqueada en Modo en vivo")

        store.setTrackGainDB(6.0, trackID: firstTrack.id)
        XCTAssertEqual(store.activeTracks.first?.gainDB ?? 99, 0.0, accuracy: 0.001, "GAIN bloqueado en Modo en vivo")

        let originalCategory = firstTrack.category
        await store.updateTrackCategory(songID: try XCTUnwrap(store.currentSong?.id), trackID: firstTrack.id, category: .drums)
        XCTAssertEqual(store.activeTracks.first?.category, originalCategory, "Tipo de instrumento bloqueado en Modo en vivo")

        // En Modo en vivo SÍ siguen activos faders de pista, maestro, M y S (E9)
        store.setTrackVolume(0.5, trackID: firstTrack.id)
        XCTAssertEqual(store.activeTracks.first?.volume ?? -1, 0.5, accuracy: 0.001)
        store.setMasterVolume(0.75)
        XCTAssertEqual(store.masterVolume, 0.75, accuracy: 0.001)
        await store.setTrackMuted(true, trackID: firstTrack.id)
        XCTAssertEqual(store.activeTracks.first?.isMuted, true)
        await store.setTrackSolo(true, trackID: firstTrack.id)
        XCTAssertEqual(store.activeTracks.first?.isSolo, true)

        // Desactivar Modo en vivo desbloquea edición y libera reposo
        await store.setLiveMode(false)
        XCTAssertFalse(store.isLiveModeActive)
        XCTAssertFalse(sleep.isPreventingSleep)

        let renameAllowed = await store.renameActiveSetlist(to: "Culto Noche")
        XCTAssertTrue(renameAllowed)
        XCTAssertEqual(store.activeSetlist?.name, "Culto Noche")
    }

    // MARK: - 5. Segunda pulsación para cambiar de canción mientras suena (R5)

    func testDoublePressRequiredWhilePlayingAndSinglePressWhenStopped() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "DoublePressCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder1 = try makeGeneratedSongFolder(named: "Cancion1", durationFrames: 48_000)
        let folder2 = try makeGeneratedSongFolder(named: "Cancion2", durationFrames: 48_000)
        await store.importSongFolders([folder1, folder2], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Servicio")
        for song in store.songs {
            await store.addSongToActiveSetlist(song.id)
        }

        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)

        // Iniciar reproducción de Canción 1
        await store.togglePlayPause()
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Primera pulsación sobre Canción 2: NO interrumpe Canción 1, arma confirmación.
        await store.requestSelectSetlistItem(items[1].id)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertEqual(store.pendingSongSwitch?.targetItemID, items[1].id)

        // Segunda pulsación sobre Canción 2: confirma y cambia (detenida en inicio).
        await store.requestSelectSetlistItem(items[1].id)
        XCTAssertNil(store.pendingSongSwitch)
        XCTAssertEqual(store.currentSetlistItemID, items[1].id)
        XCTAssertEqual(store.snapshot.transportState, .stopped)

        // Detenida: una sola pulsación cambia de inmediato sin pedir confirmación.
        await store.requestSelectSetlistItem(items[0].id)
        XCTAssertNil(store.pendingSongSwitch)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
    }

    // MARK: - 6. Atajos Espacio (reproducir/pausar) y F (fade de pistas manteniendo Click/Guía)

    func testSpaceAndFShortcutsControlPlaybackAndMusicalFade() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "ShortcutsCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "FadeTest", durationFrames: 240_000) // 5.0 s a 48 kHz
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Fade")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))

        // Espacio -> Reproducir
        await store.togglePlayPause()
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // F -> Fade de pistas musicales (Click en salida 1 sigue sonando; Piano en 7-8 baja a ~0)
        await store.toggleMusicalFade()
        // Renderizar 3.2 segundos (> duración predeterminada de fade de 3 s) dando paso al hilo lector
        var lastTailClick: Float = 0
        var lastTailPiano: Float = 0
        let totalChunks = 38 // 38 * 4096 = 155 648 muestras (~3.24 s)
        for chunk in 0..<totalChunks {
            let block = backend.renderTotalFrames(4_096, blockSize: 512)
            if chunk >= totalChunks - 2 {
                lastTailClick = max(lastTailClick, block[0].map { abs($0) }.max() ?? 0)
                lastTailPiano = max(lastTailPiano, block[6].map { abs($0) }.max() ?? 0)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        await store.refreshEnginePoll()
        XCTAssertLessThan(store.snapshot.musicalFadeGain, 0.05)

        // Verificar en los últimos bloques que el piano (salidas 7-8 -> índices 6,7) bajó a silencio mientras click (índice 0) sigue presente
        XCTAssertGreaterThan(lastTailClick, 0.2, "Click debe seguir activo durante el fade musical.")
        XCTAssertLessThan(lastTailPiano, 0.01, "Pistas musicales deben quedar en silencio tras el fade.")

        // Espacio -> Pausar
        await store.togglePlayPause()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .paused)
    }

    // MARK: - 7. Eventos de hardware: desconexión, reconexión, 44.1 kHz y salidas inexistentes

    func testHardwareEventsDisconnectReconnectSampleRateAndInvalidRouting() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "HardwareEventsCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Eventos", durationFrames: 48_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Eventos")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))

        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 1) Desconexión: detiene y avisa sin cambiar a bocinas de la Mac
        backend.simulateDisconnect()
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .deviceDisconnected }))

        // 2) Reconexión: permanece detenido esperando orden del operador
        backend.simulateReconnect()
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .deviceReconnected }))

        // 3) Cambio externo a 44.1 kHz: detiene y muestra alerta de frecuencia
        backend.simulateExternalSampleRateChange(to: 44_100)
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .sampleRateError }))

        // 4) Reducción de canales (10 -> 2): invalida buses que apuntan a salidas 3..10 y avisa
        backend.simulateExternalSampleRateChange(to: 48_000)
        backend.simulateChannelCountChange(to: 2)
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .routingInvalid }))
        XCTAssertEqual(store.snapshot.routingValidation?.isValid, false)
    }

    // MARK: - 8. Tono de prueba bloqueado en reproducción y funcional detenido (R4)

    func testTestToneBlockedDuringPlaybackAndAllowedWhenStopped() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "TestToneCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Tono", durationFrames: 48_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Tono")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))

        // Detenido: tono de prueba permitido
        await store.startTestTone(channel: 3)
        XCTAssertTrue(store.snapshot.isTestToneActive)
        XCTAssertEqual(store.activeTestToneChannel, 3)

        await store.stopTestTone()
        _ = backend.renderTotalFrames(512, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.snapshot.isTestToneActive)

        // En reproducción: tono de prueba bloqueado
        await store.play()
        _ = backend.renderTotalFrames(512, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.snapshot.canPlayTestTone)

        await store.startTestTone(channel: 3)
        XCTAssertFalse(store.snapshot.isTestToneActive)
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .generalError }))
    }

    // MARK: - 9. Si loadSong falla, la canción anterior sigue cargada sin perder estado

    func testFailedLoadSongKeepsPreviousSongLoaded() async throws {
        let (store, _, _) = try makeStore(workspaceSubdir: "FailedLoadCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder1 = try makeGeneratedSongFolder(named: "Buena", durationFrames: 24_000)
        let folder2 = try makeGeneratedSongFolder(named: "Rota", durationFrames: 24_000)
        await store.importSongFolders([folder1, folder2])
        _ = await store.createSetlist(name: "Prueba Carga")
        let song1 = try XCTUnwrap(store.songs.first(where: { $0.title == "Buena" }))
        let song2 = try XCTUnwrap(store.songs.first(where: { $0.title == "Rota" }))
        await store.addSongToActiveSetlist(song1.id)
        await store.addSongToActiveSetlist(song2.id)

        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.activeSongID, song1.id)

        // Borrar físicamente el archivo convertido de song2 para forzar un fallo de loadSong
        let brokenTrackURL = store.workspace.library.audioURL(for: try XCTUnwrap(song2.tracks.first))
        try FileManager.default.removeItem(at: brokenTrackURL)

        // Re-seleccionar otro setlist o forzar loadSong de song2 (como estaba precargada antes de borrar, recargamos song1 primero para vaciar precarga)
        await store.requestSelectSetlistItem(items[1].id)
        // Si estaba precargada antes de borrar el archivo en disco, intentemos también con una canción 3 nunca precargada
        let folder3 = try makeGeneratedSongFolder(named: "RotaDirecta", durationFrames: 24_000)
        await store.importSongFolders([folder3])
        let song3 = try XCTUnwrap(store.songs.first(where: { $0.title == "RotaDirecta" }))
        let song3File = store.workspace.library.audioURL(for: try XCTUnwrap(song3.tracks.first))
        try FileManager.default.removeItem(at: song3File)
        await store.addSongToActiveSetlist(song3.id)

        let updatedItems = try XCTUnwrap(store.activeSetlist?.items)
        let itemBefore = store.currentSetlistItemID
        let activeBefore = store.snapshot.activeSongID

        await store.requestSelectSetlistItem(updatedItems[2].id)

        XCTAssertEqual(store.currentSetlistItemID, itemBefore, "La canción anterior debe seguir seleccionada si falla la carga.")
        XCTAssertEqual(store.snapshot.activeSongID, activeBefore, "La canción anterior debe seguir cargada en el motor.")
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .loadSongError }))
    }

    // MARK: - 10. Fin de canción (esperar en la siguiente) avanza y precarga la tercera

    func testSongEndWaitAtNextAdvancesAndPreloadsThirdSong() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "SongEndCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let f1 = try makeGeneratedSongFolder(named: "Uno", durationFrames: 4_800) // 0.1 s
        let f2 = try makeGeneratedSongFolder(named: "Dos", durationFrames: 4_800)
        let f3 = try makeGeneratedSongFolder(named: "Tres", durationFrames: 4_800)
        await store.importSongFolders([f1, f2, f3])
        _ = await store.createSetlist(name: "Tres Canciones", defaultTransitionMode: .waitAtNext)

        for title in ["Uno", "Dos", "Tres"] {
            let song = try XCTUnwrap(store.songs.first(where: { $0.title == title }))
            await store.addSongToActiveSetlist(song.id)
        }

        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)

        await store.play()
        // Renderizar más de 0.1 s para que termine la canción 1
        _ = backend.renderTotalFrames(8_192, blockSize: 256)
        await store.refreshEnginePoll()
        try await Task.sleep(for: .milliseconds(120))
        await store.refreshEnginePoll()

        XCTAssertEqual(store.currentSetlistItemID, items[1].id, "Al terminar Canción 1 en waitAtNext debe quedar lista Canción 2.")
        XCTAssertEqual(store.snapshot.transportState, .stopped, "Debe esperar detenida en Canción 2.")
        let song3ID = items[2].songID
        XCTAssertEqual(store.snapshot.preloadedNextSongID, song3ID, "Debe precargar automáticamente Canción 3.")
    }

    // MARK: - 11. Importación por lotes (A6) y borrado de setlist con confirmación (R2)

    func testBatchImportIsolatesCorruptFolderAndSetlistDeleteRequiresConfirmation() async throws {
        let (store, _, _) = try makeStore(workspaceSubdir: "BatchAndDeleteCheck")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let validFolder = try makeGeneratedSongFolder(named: "Valida", durationFrames: 12_000)
        let badFolder = tempRoot.appendingPathComponent("Invalida", isDirectory: true)
        try FileManager.default.createDirectory(at: badFolder, withIntermediateDirectories: true)
        try Data("no es audio".utf8).write(to: badFolder.appendingPathComponent("nota.txt"))

        await store.importSongFolders([validFolder, badFolder])

        XCTAssertEqual(store.songs.count, 1)
        XCTAssertEqual(store.songs.first?.title, "Valida")
        XCTAssertEqual(store.lastBatchImportSummary?.importedSongs.count, 1)
        XCTAssertEqual(store.lastBatchImportSummary?.failures.count, 1)

        // Crear y borrar setlist con confirmación explícita
        _ = await store.createSetlist(name: "Temporal")
        XCTAssertEqual(store.setlists.count, 1)

        store.requestDeleteActiveSetlist()
        let confirmation = try XCTUnwrap(store.pendingSetlistDeletion)
        XCTAssertEqual(confirmation.setlistName, "Temporal")

        await store.confirmDeleteSetlist(confirmation)
        XCTAssertTrue(store.setlists.isEmpty)
        XCTAssertNil(store.pendingSetlistDeletion)
    }

    // MARK: - Corrección 1 de Entrega 3: Pruebas de puntos 1 a 6, 9 y 10

    // MARK: - Punto 1 / E7: Arrastre continuo de fader maestro y de pista (cada 16 ms) sin saturar disco y guardado al cerrar

    func testBusFaderContinuousDragReachesEngineWithoutPerMoveDiskWritesAndPersistsOnClose() async throws {
        let subdir = "FaderDragContinuous"
        let (store, backend, _) = try makeStore(workspaceSubdir: subdir)
        var didShutdown = false
        defer {
            if !didShutdown {
                store.stopPollingAndShutdown()
            }
        }
        await store.startSession()

        // Canción de 2.5 s a 48 kHz para acompañar ~1 s de arrastre a ritmo real (sin pedir audio más rápido que el disco).
        let folder = try makeGeneratedSongFolder(named: "ArrastreFader", durationFrames: 120_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Arrastre")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))
        await store.refreshEnginePoll()

        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.name == "Piano" }))

        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        let routingURL = store.workspace.routing.storageURL
        let libraryURL = store.workspace.library.catalogURL
        func fileInode(_ url: URL) -> UInt64? {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        }

        var lastRoutingInode = fileInode(routingURL)
        var lastLibraryInode = fileInode(libraryURL)
        var routingWritesDuringDrag = 0
        var libraryWritesDuringDrag = 0

        let totalSteps = 60 // ~60 * 16 ms ≈ 0.96 s
        var midDragMasterVol: Float = 1.0
        var midDragTrackVol: Float = 1.0
        var maxTrackedLag: Float = 0.0
        var earlyPianoPeak: Float = 0.0
        var latePianoPeak: Float = 0.0

        for step in 1...totalSteps {
            let targetVol = 1.0 - (0.8 * Float(step) / Float(totalSteps)) // 1.0 -> 0.20
            store.setTrackVolume(targetVol, trackID: pianoTrack.id)
            store.setMasterVolume(targetVol)

            // Avanzar 16 ms de audio real (768 muestras a 48 kHz) y esperar 16 ms reales.
            let rendered = backend.renderTotalFrames(768, blockSize: 256)
            let pianoChPeak = rendered[6].map { abs($0) }.max() ?? 0
            if step == 2 {
                earlyPianoPeak = pianoChPeak
            } else if step == totalSteps - 1 {
                latePianoPeak = pianoChPeak
            }
            try await Task.sleep(for: .milliseconds(16))

            if let curR = fileInode(routingURL), curR != lastRoutingInode {
                routingWritesDuringDrag += 1
                lastRoutingInode = curR
            }
            if let curL = fileInode(libraryURL), curL != lastLibraryInode {
                libraryWritesDuringDrag += 1
                lastLibraryInode = curL
            }

            if step == 30 {
                midDragMasterVol = store.engineController.engine.currentMasterVolume()
                midDragTrackVol = store.engineController.engine.activeTracks().first(where: { $0.id == pianoTrack.id })?.volume ?? 1.0
            }
            if step >= 5 && step % 5 == 0 {
                let engineMaster = store.engineController.engine.currentMasterVolume()
                maxTrackedLag = max(maxTrackedLag, abs(engineMaster - targetVol))
            }
        }

        // Durante el arrastre el motor debe haber seguido ambos faders continuamente.
        XCTAssertLessThan(midDragMasterVol, 0.72)
        XCTAssertGreaterThan(midDragMasterVol, 0.45)
        XCTAssertLessThan(midDragTrackVol, 0.72)
        XCTAssertGreaterThan(midDragTrackVol, 0.45)
        XCTAssertLessThan(maxTrackedLag, 0.10, "El atraso del motor durante el arrastre debe ser mínimo (<= 50 ms).")
        XCTAssertGreaterThan(earlyPianoPeak, 0.20)
        XCTAssertLessThan(latePianoPeak, earlyPianoPeak * 0.25)
        XCTAssertEqual(routingWritesDuringDrag, 0, "No debe escribir routing.json en cada movimiento de 16 ms.")
        XCTAssertEqual(libraryWritesDuringDrag, 0, "No debe escribir library.json en cada movimiento de 16 ms.")

        // Esperar persistencia por debounce aparte tras soltar (0.20).
        try await Task.sleep(for: .milliseconds(320))
        let persistedRouting = try RoutingStore(rootURL: tempRoot.appendingPathComponent(subdir, isDirectory: true))
        let deviceUID = try XCTUnwrap(persistedRouting.selectedDeviceUID())
        XCTAssertEqual(persistedRouting.masterVolume(forDeviceUID: deviceUID), 0.20, accuracy: 0.005)
        let persistedLibrary = try LibraryStore(rootURL: tempRoot.appendingPathComponent(subdir, isDirectory: true))
        let persistedPiano = try XCTUnwrap(persistedLibrary.allSongs().first?.tracks.first(where: { $0.id == pianoTrack.id }))
        XCTAssertEqual(persistedPiano.volume, 0.20, accuracy: 0.005)

        // Nuevo movimiento y cierre inmediato ANTES de que venza el debounce: también debe quedar guardado al cerrar.
        store.setMasterVolume(0.65)
        store.setTrackVolume(0.75, trackID: pianoTrack.id)
        store.stopPollingAndShutdown()
        didShutdown = true

        let reopenedRouting = try RoutingStore(rootURL: tempRoot.appendingPathComponent(subdir, isDirectory: true))
        XCTAssertEqual(reopenedRouting.masterVolume(forDeviceUID: deviceUID), 0.65, accuracy: 0.005)
        let reopenedLibrary = try LibraryStore(rootURL: tempRoot.appendingPathComponent(subdir, isDirectory: true))
        let reopenedPiano = try XCTUnwrap(reopenedLibrary.allSongs().first?.tracks.first(where: { $0.id == pianoTrack.id }))
        XCTAssertEqual(reopenedPiano.volume, 0.75, accuracy: 0.005)
    }

    // MARK: - Punto 2 / E7: El polling periódico no hace saltar el maestro ni los faders/GAIN de pista durante un arrastre

    func testPollingDoesNotRevertBusOrTrackFadersDuringDrag() async throws {
        let (store, _, _) = try makeStore(workspaceSubdir: "NoFaderJump")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "SinSaltos", durationFrames: 48_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Mezcla")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))
        await store.refreshEnginePoll()

        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.name == "Piano" }))

        // Arrastre descendente en fader maestro intercalando encuestas del motor en paralelo.
        var lastMasterUI: Float = 1.0
        var masterRegressions = 0
        for step in 1...25 {
            let nextVol = 1.0 - (0.75 * Float(step) / 25.0)
            let pollTask = Task { await store.refreshEnginePoll() }
            store.setMasterVolume(nextVol)
            await pollTask.value

            let uiVol = store.masterVolume
            if uiVol > lastMasterUI + 0.0005 {
                masterRegressions += 1
            }
            lastMasterUI = uiVol
        }
        XCTAssertEqual(masterRegressions, 0, "El fader maestro no debe retroceder por lecturas viejas del polling.")
        XCTAssertEqual(store.masterVolume, 0.25, accuracy: 0.001)

        // Arrastre descendente en fader de pista (`activeTracks`) intercalando encuestas del motor en paralelo.
        var lastTrackUI: Float = 1.0
        var trackRegressions = 0
        for step in 1...25 {
            let nextVol = 1.0 - (0.75 * Float(step) / 25.0)
            let pollTask = Task { await store.refreshEnginePoll() }
            store.setTrackVolume(nextVol, trackID: pianoTrack.id)
            await pollTask.value

            let uiVol = store.activeTracks.first(where: { $0.id == pianoTrack.id })?.volume ?? 1.0
            if uiVol > lastTrackUI + 0.0005 {
                trackRegressions += 1
            }
            lastTrackUI = uiVol
        }
        XCTAssertEqual(trackRegressions, 0, "El fader de pista no debe retroceder por lecturas viejas del polling.")
        XCTAssertEqual(
            store.activeTracks.first(where: { $0.id == pianoTrack.id })?.volume ?? -1,
            0.25,
            accuracy: 0.001
        )
    }

    // MARK: - Punto 3: Quitar la canción que suena se rechaza; editar otras canciones se permite y actualiza precarga

    func testRemovingCurrentSongBlockedWhilePlayingWhileOtherSetlistEditsAllowed() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "Point3Check")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let f1 = try makeGeneratedSongFolder(named: "Primera", durationFrames: 96_000)
        let f2 = try makeGeneratedSongFolder(named: "Segunda", durationFrames: 48_000)
        let f3 = try makeGeneratedSongFolder(named: "Tercera", durationFrames: 48_000)
        let f4 = try makeGeneratedSongFolder(named: "Cuarta", durationFrames: 48_000)
        await store.importSongFolders([f1, f2, f3])
        _ = await store.createSetlist(name: "Culto")

        let s1 = try XCTUnwrap(store.songs.first(where: { $0.title == "Primera" }))
        let s2 = try XCTUnwrap(store.songs.first(where: { $0.title == "Segunda" }))
        let s3 = try XCTUnwrap(store.songs.first(where: { $0.title == "Tercera" }))
        await store.addSongToActiveSetlist(s1.id)
        await store.addSongToActiveSetlist(s2.id)
        await store.addSongToActiveSetlist(s3.id)

        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(items.count, 3)

        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 1) Intentar quitar el elemento que está sonando debe rechazarse con aviso en español sin cortar audio.
        await store.removeSetlistItem(items[0].id)
        XCTAssertEqual(store.activeSetlist?.items.count, 3)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.activeSongID, s1.id)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertTrue(store.alerts.contains(where: { $0.title.contains("Detén la reproducción antes de") }))

        // 2) Quitar otra canción (items[1] = Segunda) sí está permitido y debe precargar Tercera sin cortar Primera.
        await store.removeSetlistItem(items[1].id)
        XCTAssertEqual(store.activeSetlist?.items.count, 2)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.activeSongID, s1.id)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertEqual(store.nextSong?.id, s3.id)
        XCTAssertEqual(store.snapshot.preloadedNextSongID, s3.id)

        // 3) Importar agregando al setlist mientras suena mantiene la reproducción y actualiza la lista.
        await store.importSongFolders([f4], addToActiveSetlist: true)
        let s4 = try XCTUnwrap(store.songs.first(where: { $0.title == "Cuarta" }))
        XCTAssertEqual(store.activeSetlist?.items.count, 3)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 4) Reordenar (mover Cuarta justo después de Primera) mantiene Primera sonando y precarga Cuarta.
        await store.moveSetlistItem(fromIndex: 2, toIndex: 1)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertEqual(store.nextSong?.id, s4.id)
        XCTAssertEqual(store.snapshot.preloadedNextSongID, s4.id)
    }

    // MARK: - Punto 4: Regla común de protección para setlists, borrado de canción y recortes inicio/final

    func testSetlistEditsSongDeletionAndTrimChangesProtectedDuringPlaybackAndErrorsReportedWhenStopped() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "Point4Check")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let f1 = try makeGeneratedSongFolder(named: "Alabanza1", durationFrames: 96_000)
        let f2 = try makeGeneratedSongFolder(named: "Alabanza2", durationFrames: 48_000)
        await store.importSongFolders([f1, f2])
        _ = await store.createSetlist(name: "Domingo")

        let s1 = try XCTUnwrap(store.songs.first(where: { $0.title == "Alabanza1" }))
        let s2 = try XCTUnwrap(store.songs.first(where: { $0.title == "Alabanza2" }))
        await store.addSongToActiveSetlist(s1.id)
        await store.addSongToActiveSetlist(s2.id)

        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Crear setlist mientras suena -> rechazado, currentSong intacta y música sonando.
        let createdWhilePlaying = await store.createSetlist(name: "Otro")
        XCTAssertFalse(createdWhilePlaying)
        XCTAssertEqual(store.setlists.count, 1)
        XCTAssertEqual(store.currentSong?.id, s1.id)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertTrue(store.alerts.contains(where: { $0.title.contains("Detén la reproducción antes de") }))

        // Duplicar setlist activo mientras suena -> rechazado.
        let duplicatedWhilePlaying = await store.duplicateActiveSetlist()
        XCTAssertFalse(duplicatedWhilePlaying)
        XCTAssertEqual(store.setlists.count, 1)
        XCTAssertEqual(store.currentSong?.id, s1.id)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Borrar setlist activo mientras suena -> rechazado.
        store.requestDeleteActiveSetlist()
        XCTAssertNil(store.pendingSetlistDeletion)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Borrar de la biblioteca la canción que suena -> rechazado.
        store.requestDeleteSong(s1)
        XCTAssertNil(store.pendingSongDeletion)
        await store.confirmDeleteSong(s1)
        XCTAssertNotNil(store.song(for: s1.id))
        XCTAssertEqual(store.currentSong?.id, s1.id)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Cambiar recorte inicio/final de la canción actual mientras suena -> rechazado con aviso.
        let trimBlocked = await store.updateSongMetadata(
            songID: s1.id,
            update: SongMetadataUpdate(trimStartFrame: 4_800, trimEndFrame: 80_000)
        )
        XCTAssertFalse(trimBlocked)
        XCTAssertEqual(store.currentSong?.trimStartFrame, 0)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertTrue(store.alerts.contains(where: { $0.title.contains("Detén la reproducción antes de") }))

        // Cambiar metadato que no corta audio (título) mientras suena -> permitido sin cortar audio.
        let titleAllowed = await store.updateSongMetadata(
            songID: s1.id,
            update: SongMetadataUpdate(title: "Alabanza1 Renovada")
        )
        XCTAssertTrue(titleAllowed)
        XCTAssertEqual(store.currentSong?.title, "Alabanza1 Renovada")
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Detener reproducción y aplicar nuevo inicio/final -> debe aplicarse al motor.
        await store.stop()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)

        let trimApplied = await store.updateSongMetadata(
            songID: s1.id,
            update: SongMetadataUpdate(trimStartFrame: 4_800, trimEndFrame: 72_000)
        )
        XCTAssertTrue(trimApplied)
        XCTAssertEqual(store.snapshot.trimStartFrame, 4_800)
        XCTAssertEqual(store.snapshot.trimEndFrame, 72_000)

        // Si falla la recarga al aplicar un nuevo recorte estando detenida, debe mostrarse error (no ignorarse con try?).
        let brokenTrackURL = store.workspace.library.audioURL(for: try XCTUnwrap(store.currentSong?.tracks.first))
        try FileManager.default.removeItem(at: brokenTrackURL)

        let trimReloadFailed = await store.updateSongMetadata(
            songID: s1.id,
            update: SongMetadataUpdate(trimStartFrame: 9_600, trimEndFrame: 60_000)
        )
        XCTAssertFalse(trimReloadFailed)
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .loadSongError }))
    }

    // MARK: - Punto 5: Con setlist vacío o sin canción actual, Reproducir nunca hace sonar una canción previa

    func testEmptySetlistOrNoCurrentSongNeverPlaysPreviouslyLoadedSong() async throws {
        let (store, backend, _) = try makeStore(workspaceSubdir: "Point5Check")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "Previa", durationFrames: 48_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "ConCancion")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)
        XCTAssertEqual(store.snapshot.activeSongID, song.id)

        // Caso A: Crear un nuevo setlist vacío estando detenido.
        let createdEmpty = await store.createSetlist(name: "Vacio")
        XCTAssertTrue(createdEmpty)
        XCTAssertNil(store.currentSong)
        XCTAssertTrue(store.activeTracks.isEmpty)

        await store.play()
        await store.togglePlayPause()
        let blockA = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)
        let peakA = blockA.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertEqual(peakA, 0.0, accuracy: 0.0001, "No debe sonar ningún audio de la canción anterior.")

        // Caso B: Volver al setlist original y quitar la única canción.
        let originalSetlist = try XCTUnwrap(store.setlists.first(where: { $0.name == "ConCancion" }))
        await store.selectSetlist(id: originalSetlist.id)
        let onlyItem = try XCTUnwrap(store.activeSetlist?.items.first)
        await store.removeSetlistItem(onlyItem.id)
        XCTAssertNil(store.currentSong)

        await store.play()
        await store.togglePlayPause()
        let blockB = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)
        let peakB = blockB.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertEqual(peakB, 0.0, accuracy: 0.0001, "Con setlist vaciado, Reproducir no debe emitir audio previo.")
    }

    // MARK: - Punto 6: Cambio de interfaz bloqueado en reproducción (cualquier modo) y permitido detenido en Modo en vivo

    func testSelectOutputDeviceBlockedWhilePlayingAndAllowedWhenStoppedAfterDisconnectInLiveMode() async throws {
        let dev1 = AudioOutputDeviceInfo(uid: "sim-umc-10", name: "Interfaz Principal 10ch", outputChannelCount: 10)
        let dev2 = AudioOutputDeviceInfo(uid: "sim-backup-2", name: "Interfaz Respaldo 2ch", outputChannelCount: 2)
        let (store, backend, _) = try makeStore(workspaceSubdir: "Point6Check", devices: [dev1, dev2])
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeGeneratedSongFolder(named: "InterfazTest", durationFrames: 96_000)
        await store.importSongFolders([folder])
        _ = await store.createSetlist(name: "Vivo")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first?.id))
        XCTAssertEqual(store.snapshot.activeDevice?.uid, dev1.uid)

        // Activar Modo en vivo e iniciar reproducción
        await store.setLiveMode(true)
        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 1) Clic en otra interfaz con Modo en vivo activo y música sonando -> rechazado sin detener música.
        await store.selectOutputDevice(uid: dev2.uid)
        XCTAssertEqual(store.snapshot.activeDevice?.uid, dev1.uid)
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertTrue(store.alerts.contains(where: { $0.title.contains("Detén la reproducción antes de") }))

        // 2) En Modo edición mientras sigue sonando -> también rechazado sin detener música.
        await store.setLiveMode(false)
        await store.selectOutputDevice(uid: dev2.uid)
        XCTAssertEqual(store.snapshot.activeDevice?.uid, dev1.uid)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 3) Volver a Modo en vivo, simular desconexión (el motor se detiene) y elegir otra interfaz -> debe permitirse.
        await store.setLiveMode(true)
        backend.simulateDisconnect()
        try await Task.sleep(for: .milliseconds(80))
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped)

        await store.selectOutputDevice(uid: dev2.uid)
        XCTAssertEqual(store.snapshot.activeDevice?.uid, dev2.uid, "Tras una desconexión con el motor detenido debe poderse elegir otra interfaz incluso en Modo en vivo.")
    }

    // MARK: - Punto 9: Función comprobable de confirmación al salir o cerrar ventana

    func testExitConfirmationPolicyDecision() {
        let stoppedEdit = ExitConfirmationPolicy.evaluate(transportState: .stopped, isLiveModeActive: false)
        XCTAssertFalse(stoppedEdit.requiresConfirmation)

        let pausedEdit = ExitConfirmationPolicy.evaluate(transportState: .paused, isLiveModeActive: false)
        XCTAssertFalse(pausedEdit.requiresConfirmation)

        let playingEdit = ExitConfirmationPolicy.evaluate(transportState: .playing, isLiveModeActive: false)
        XCTAssertTrue(playingEdit.requiresConfirmation)
        XCTAssertEqual(playingEdit.cancelButtonTitle, "Cancelar")
        XCTAssertTrue(playingEdit.defaultIsCancel)

        let pausingEdit = ExitConfirmationPolicy.evaluate(transportState: .pausing, isLiveModeActive: false)
        XCTAssertTrue(pausingEdit.requiresConfirmation)
        XCTAssertTrue(pausingEdit.defaultIsCancel)

        let stoppingEdit = ExitConfirmationPolicy.evaluate(transportState: .stopping, isLiveModeActive: false)
        XCTAssertTrue(stoppingEdit.requiresConfirmation)
        XCTAssertTrue(stoppingEdit.defaultIsCancel)

        let stoppedLive = ExitConfirmationPolicy.evaluate(transportState: .stopped, isLiveModeActive: true)
        XCTAssertTrue(stoppedLive.requiresConfirmation)
        XCTAssertEqual(stoppedLive.cancelButtonTitle, "Cancelar")
        XCTAssertTrue(stoppedLive.defaultIsCancel)

        let playingLive = ExitConfirmationPolicy.evaluate(transportState: .playing, isLiveModeActive: true)
        XCTAssertTrue(playingLive.requiresConfirmation)
        XCTAssertEqual(playingLive.cancelButtonTitle, "Cancelar")
        XCTAssertTrue(playingLive.defaultIsCancel)

        // Apagado / cierre de sesión del sistema nunca se bloquea.
        let systemShutdown = ExitConfirmationPolicy.evaluate(
            transportState: .playing,
            isLiveModeActive: true,
            isSystemShutdownOrLogout: true
        )
        XCTAssertFalse(systemShutdown.requiresConfirmation)
    }

    // MARK: - Punto 10: Dos pulsaciones seguidas al elegir canción o Reproducir durante una carga mantienen sincronía

    func testRapidSongSwitchesAndPlayDuringLoadKeepScreenAndEngineInSync() async throws {
        let (store, _, _) = try makeStore(workspaceSubdir: "Point10Check")
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let fA = try makeGeneratedSongFolder(named: "CancionA", durationFrames: 48_000)
        let fB = try makeGeneratedSongFolder(named: "CancionB", durationFrames: 48_000)
        let fC = try makeGeneratedSongFolder(named: "CancionC", durationFrames: 48_000)
        await store.importSongFolders([fA, fB, fC])
        _ = await store.createSetlist(name: "Rapido")

        let sA = try XCTUnwrap(store.songs.first(where: { $0.title == "CancionA" }))
        let sB = try XCTUnwrap(store.songs.first(where: { $0.title == "CancionB" }))
        let sC = try XCTUnwrap(store.songs.first(where: { $0.title == "CancionC" }))
        await store.addSongToActiveSetlist(sA.id)
        await store.addSongToActiveSetlist(sB.id)
        await store.addSongToActiveSetlist(sC.id)

        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(store.currentSetlistItemID, items[0].id)
        XCTAssertEqual(store.snapshot.activeSongID, sA.id)

        // Dos pulsaciones muy seguidas (B y luego C) más un Reproducir durante la carga.
        let loadB = Task { await store.requestSelectSetlistItem(items[1].id) }
        await Task.yield()
        let loadC = Task { await store.requestSelectSetlistItem(items[2].id) }
        let playDuringLoad = Task { await store.play() }

        await loadB.value
        await loadC.value
        await playDuringLoad.value
        await store.refreshEnginePoll()

        XCTAssertFalse(store.isBusyLoadingSong)
        XCTAssertEqual(store.currentSetlistItemID, items[2].id, "La última canción elegida debe quedar en pantalla.")
        XCTAssertEqual(store.currentSong?.id, sC.id)
        XCTAssertEqual(store.snapshot.activeSongID, sC.id, "Pantalla y motor deben terminar en la misma canción.")
        XCTAssertEqual(store.snapshot.transportState, .stopped, "Reproducir durante una carga no debe arrancar una canción anterior.")

        // Segundo cambio rápido volviendo atrás (A y enseguida B).
        let loadA = Task { await store.requestSelectSetlistItem(items[0].id) }
        await Task.yield()
        let loadB2 = Task { await store.requestSelectSetlistItem(items[1].id) }
        await loadA.value
        await loadB2.value
        await store.refreshEnginePoll()

        XCTAssertEqual(store.currentSetlistItemID, items[1].id)
        XCTAssertEqual(store.currentSong?.id, sB.id)
        XCTAssertEqual(store.snapshot.activeSongID, sB.id)
        XCTAssertEqual(store.snapshot.preloadedNextSongID, sC.id)
    }

    // MARK: - Entrega 3B Parte 1: Consola por pista, asignación múltiple, tipo sin cambiar salida, plantilla y aviso C3

    func testPerTrackConsoleBatchAssignmentCategoryKeepsRouteTemplateOverlapAndGainPersistence() async throws {
        let subdir = "Entrega3BApp"
        let miniFuse = AudioOutputDeviceInfo(
            uid: "sim-minifuse-6ch",
            name: "MiniFuse 4 Simulada",
            outputChannelCount: 6,
            channelNames: ["Out 1", "Out 2", "Aux L", "Aux R", "Loopback 1", "Loopback 2"]
        )
        let (store, backend, _) = try makeStore(workspaceSubdir: subdir, devices: [miniFuse])
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder1 = try makeGeneratedSongFolder(named: "Cancion3B_1", durationFrames: 24_000)
        let folder2 = try makeGeneratedSongFolder(named: "Cancion3B_2", durationFrames: 24_000)
        await store.importSongFolders([folder1, folder2], addToActiveSetlist: true)
        await store.refreshEnginePoll()

        let song1 = try XCTUnwrap(store.currentSong)
        let clickTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .click }))
        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))

        // 1) Predeterminado 6 salidas (C1): Click -> 1, Piano -> 3–4 (nunca >= 5), sin superposición
        XCTAssertEqual(store.outputAssignment(for: clickTrack), .mono(channel: 1))
        XCTAssertEqual(store.outputAssignment(for: pianoTrack), .stereo(leftChannel: 3, rightChannel: 4))
        XCTAssertNil(store.cueMusicOverlap)

        // 2) Asignación múltiple (A3): asignar Click y Piano juntos a 1–2 -> dispara aviso C3 (también en Modo en vivo!)
        store.toggleTrackSelection(clickTrack.id)
        store.toggleTrackSelection(pianoTrack.id)
        XCTAssertEqual(store.selectedTrackIDs.count, 2)
        await store.setTrackOutputs(.stereo(leftChannel: 1, rightChannel: 2), forTrackIDs: Array(store.selectedTrackIDs))
        XCTAssertEqual(store.outputAssignment(for: clickTrack), .stereo(leftChannel: 1, rightChannel: 2))
        XCTAssertEqual(store.outputAssignment(for: pianoTrack), .stereo(leftChannel: 1, rightChannel: 2))
        XCTAssertNotNil(store.cueMusicOverlap, "Debe detectarse superposición de Click con música (C3)")
        XCTAssertEqual(store.cueMusicOverlap?.sharedChannels, [1, 2])

        // 3) Corregir tipo de instrumento NO cambia una salida ya asignada (A4)
        await store.updateTrackCategory(songID: song1.id, trackID: pianoTrack.id, category: .guitars)
        let updatedPiano = try XCTUnwrap(store.activeTracks.first(where: { $0.id == pianoTrack.id }))
        XCTAssertEqual(updatedPiano.category, .guitars)
        XCTAssertEqual(store.outputAssignment(for: updatedPiano), .stereo(leftChannel: 1, rightChannel: 2), "A4: corregir el tipo no cambia la salida asignada")

        // 4) Usar rutas recomendadas (C3) -> separa Click a 1 y Guitarra a 3–4 y limpia el aviso
        await store.applyRecommendedRoutesForCurrentSong()
        XCTAssertEqual(store.outputAssignment(for: clickTrack), .mono(channel: 1))
        XCTAssertEqual(store.outputAssignment(for: updatedPiano), .stereo(leftChannel: 3, rightChannel: 4))
        XCTAssertNil(store.cueMusicOverlap)

        // 5) Plantilla «Usar estas salidas para canciones nuevas» (A6)
        await store.setTrackOutput(.stereo(leftChannel: 5, rightChannel: 6), for: updatedPiano.id)
        await store.confirmSaveDeviceTemplate(resolvedConflicts: [:])
        let savedTemplate = store.workspace.routing.deviceConfiguration(forDeviceUID: miniFuse.uid)?.templateByCategory
        XCTAssertEqual(savedTemplate?[.guitars], .stereo(leftChannel: 5, rightChannel: 6))

        // 6) GAIN por pista y medidor aislado (`ConsoleMeterStore`)
        store.setTrackGainDB(6.0, trackID: updatedPiano.id)
        store.flushPendingMixerChangesSync()
        let persistedSong = try XCTUnwrap(try LibraryStore(rootURL: tempRoot.appendingPathComponent(subdir, isDirectory: true)).song(id: song1.id))
        let persistedGtr = try XCTUnwrap(persistedSong.tracks.first(where: { $0.id == updatedPiano.id }))
        XCTAssertEqual(persistedGtr.gainDB, 6.0, accuracy: 0.01)

        let meterStore = ConsoleMeterStore()
        meterStore.start(with: store.engineController)
        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertGreaterThan(meterStore.masterLevel, 0.1)
        meterStore.stop()
        XCTAssertFalse(store.engineController.engine.isMeteringEnabled(), "Al detener medidores debe apagarse la bandera en el callback")
    }
}
