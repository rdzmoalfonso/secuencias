import Darwin
import Foundation
import Network
import SecuenciasAppCore
import SequenceCore
import XCTest

/// Pruebas de integración del control remoto (R6 / A7 / A8) conectadas a `AppSessionStore`
/// con `SimulatedAudioOutputBackend` y audio generado (sin emitir sonido por hardware).
@MainActor
final class RemoteControlIntegrationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmpPath = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmpPath, isDirectory: true)
            .appendingPathComponent("RemoteIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers de audio generado y sesión simulada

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
        appendLE(UInt16(3))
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

    private func makeSongFolder(named name: String, durationFrames: Int = 144_000) throws -> URL {
        let folder = tempRoot
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try writePCM48kWAV(
            to: folder.appendingPathComponent("Click.wav"),
            channels: 1,
            frameCount: durationFrames
        ) { frame, _ in
            (frame % 240) < 120 ? 0.5 : -0.5
        }

        try writePCM48kWAV(
            to: folder.appendingPathComponent("Bass.wav"),
            channels: 2,
            frameCount: durationFrames
        ) { frame, _ in
            Float(0.4 * sin(2.0 * Double.pi * 110.0 * Double(frame) / 48_000.0))
        }

        return folder
    }

    private func makeStoreWithTwoSongs(subdir: String) async throws -> (
        store: AppSessionStore,
        backend: SimulatedAudioOutputBackend,
        item1ID: UUID,
        item2ID: UUID
    ) {
        let dataDir = tempRoot.appendingPathComponent(subdir, isDirectory: true)
        let config = AppLaunchConfiguration(
            useSimulatedAudio: true,
            simulatedChannelCount: 10,
            dataDirectoryURL: dataDir
        )
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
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
            enableSimulatedRealtimeClock: false,
            switchConfirmationTimeoutSeconds: 5.0
        )

        await store.startSession()
        let folder1 = try makeSongFolder(named: "Cancion Uno")
        let folder2 = try makeSongFolder(named: "Cancion Dos")
        await store.importSongFolders([folder1, folder2], addToActiveSetlist: true)
        let items = try XCTUnwrap(store.activeSetlist?.items)
        XCTAssertEqual(items.count, 2)
        return (store, backend, items[0].id, items[1].id)
    }

    private func request(
        method: String,
        path: String,
        port: UInt16 = 8080,
        token: String? = nil,
        body: [String: Any]? = nil
    ) throws -> RemoteHTTPRequest {
        var headers: [String: String] = [
            "host": "127.0.0.1:\(port)",
            "origin": "http://127.0.0.1:\(port)"
        ]
        if let token {
            headers["authorization"] = "Bearer \(token)"
        }
        let bodyData: Data
        if let body {
            headers["content-type"] = "application/json"
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } else {
            bodyData = Data()
        }
        return RemoteHTTPRequest(method: method, rawTarget: path, headers: headers, body: bodyData, remoteAddress: "127.0.0.1")
    }

    private func pair(router: RemoteControlRouter, code: String, name: String, port: UInt16 = 8080) async throws -> (sessionID: UUID, token: String) {
        let resp = await router.handle(try request(
            method: "POST",
            path: "/api/pair",
            port: port,
            body: ["code": code, "deviceName": name]
        ))
        XCTAssertEqual(resp.statusCode, 200)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: resp.body) as? [String: Any])
        let token = try XCTUnwrap(obj["token"] as? String)
        let sessionID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(obj["sessionId"] as? String)))
        return (sessionID, token)
    }

    private func decodeCommandResponse(_ data: Data) throws -> RemoteCommandResponse {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RemoteCommandResponse.self, from: data)
    }

    // MARK: - 1. Apagado por defecto, A8 en AppSessionStore, acciones explícitas y volumen de buses

    func testOffByDefault_A8_ExplicitTransportFadeAndBusVolumeThroughAppSessionStore() async throws {
        let (store, backend, _, _) = try await makeStoreWithTwoSongs(subdir: "ExplicitControls")
        defer { store.stopPollingAndShutdown() }

        // Apagado de forma predeterminada.
        XCTAssertFalse(store.remoteStatus.isRunning)
        XCTAssertTrue(store.remoteStatus.pairedDevices.isEmpty)

        let router = store.makeDetachedRemoteRouter()
        let pairingCode = router.regeneratePairingCode()

        // A8: Sin vincular no puede iniciar reproducción ni modificar buses.
        let unauthPlay = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            body: ["commandId": "a8-play", "action": "play"]
        ))
        XCTAssertEqual(unauthPlay.statusCode, 401)
        XCTAssertEqual(store.snapshot.transportState, .stopped)

        // Vincular equipo
        let phone = try await pair(router: router, code: pairingCode.code, name: "iPad Culto")

        // 1) Play explícito dos veces con distintos commandId: nunca alterna a pausa.
        let play1 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "play-1", "action": "play"]
        ))).body)
        XCTAssertEqual(play1.status, "ok")
        // Renderizar un bloque (sin reloj simulado) y consultar el motor antes de verificar .playing.
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        let play2 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "play-2", "action": "play"]
        ))).body)
        XCTAssertEqual(play2.status, "ok")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing, "Reproducir remoto debe ser explícito y jamás alternar a pausa.")

        // 2) Fade explícito: bajar (true) dos veces mantiene el fade; restaurar (false) restaura.
        let fadeOn1 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "fade-on-1", "action": "setMusicalFade", "active": true]
        ))).body)
        XCTAssertEqual(fadeOn1.status, "ok")
        XCTAssertTrue(store.isMusicalFadedOrFading)

        let fadeOn2 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "fade-on-2", "action": "setMusicalFade", "active": true]
        ))).body)
        XCTAssertEqual(fadeOn2.status, "ok")
        XCTAssertTrue(store.isMusicalFadedOrFading, "Repetir fade active=true nunca debe restaurar las pistas.")

        let fadeOff = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "fade-off-1", "action": "setMusicalFade", "active": false]
        ))).body)
        XCTAssertEqual(fadeOff.status, "ok")
        // Renderizar rampa de restauración (~80 ms = 3840 muestras).
        for _ in 0..<8 {
            _ = backend.renderNextBlock(frameCount: 512)
        }
        await store.refreshEnginePoll()
        XCTAssertFalse(store.isMusicalFadedOrFading)

        // 3) F2: setBusVolume fue eliminada (403 Forbidden) y las nuevas órdenes por pista/maestro pasan por AppSessionStore.
        let busHTTPResp = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "bus-vol-1", "action": "setBusVolume", "busId": BusID.bassAndLoops.rawValue, "volume": 0.42]
        ))
        XCTAssertEqual(busHTTPResp.statusCode, 403, "F2: setBusVolume debe estar eliminada y responder 403 Forbidden.")

        let currentSong = try XCTUnwrap(store.currentSong)
        let bassTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .bass }))
        let trackVolResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: [
                "commandId": "track-vol-1",
                "action": "setTrackVolume",
                "songId": currentSong.id.uuidString,
                "trackId": bassTrack.id.uuidString,
                "volume": 0.42
            ]
        ))).body)
        XCTAssertEqual(trackVolResp.status, "ok")
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == bassTrack.id })?.volume ?? -1, 0.42, accuracy: 1e-4)

        let masterVolResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: [
                "commandId": "master-vol-1",
                "action": "setMasterVolume",
                "songId": currentSong.id.uuidString,
                "volume": 0.78
            ]
        ))).body)
        XCTAssertEqual(masterVolResp.status, "ok")
        XCTAssertEqual(store.masterVolume, 0.78, accuracy: 1e-4)

        // 4) Pausa explícita dos veces nunca reanuda la reproducción.
        let pause1 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "pause-1", "action": "pause"]
        ))).body)
        XCTAssertEqual(pause1.status, "ok")
        for _ in 0..<2 { _ = backend.renderNextBlock(frameCount: 512) }
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .paused)

        let pause2 = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "pause-2", "action": "pause"]
        ))).body)
        XCTAssertEqual(pause2.status, "ok")
        XCTAssertEqual(store.snapshot.transportState, .paused, "Pausar remoto debe ser explícito y jamás reanudar.")

        // 5) Volver al inicio
        let retResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "return-1", "action": "returnToStart"]
        ))).body)
        XCTAssertEqual(retResp.status, "ok")
        XCTAssertEqual(store.snapshot.currentFrame, 0)
    }

    // MARK: - 2. Dos teléfonos NO pueden confirmarse el cambio de canción entre sí

    func testTwoPhonesCannotConfirmEachOthersSongSwitchWhilePlaying() async throws {
        let (store, backend, item1ID, item2ID) = try await makeStoreWithTwoSongs(subdir: "TwoPhonesConfirm")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()

        let phoneA = try await pair(router: router, code: code.code, name: "Teléfono A")
        let phoneB = try await pair(router: router, code: code.code, name: "Teléfono B")

        // Iniciar reproducción en Canción 1
        await store.play()
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.currentSetlistItemID, item1ID)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Teléfono A pide cambiar a Canción 2 -> requiere confirmación, NO cambia todavía.
        let aFirst = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-sel-1", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertEqual(aFirst.status, "confirmation_required")
        let tokenA = try XCTUnwrap(aFirst.pendingSongSwitch?.confirmationToken)
        XCTAssertEqual(store.currentSetlistItemID, item1ID)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Teléfono B pide la MISMA Canción 2 -> NO debe confirmar la solicitud de A; B recibe su propia confirmación.
        let bFirst = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "b-sel-1", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertEqual(bFirst.status, "confirmation_required")
        let tokenB = try XCTUnwrap(bFirst.pendingSongSwitch?.confirmationToken)
        XCTAssertNotEqual(tokenA, tokenB)
        XCTAssertEqual(store.currentSetlistItemID, item1ID, "Dos teléfonos nunca deben confirmarse el cambio de canción entre sí.")
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Teléfono B intenta usar el token de confirmación de Teléfono A -> sigue pidiendo confirmación propia.
        let bStealToken = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "b-steal-1", "action": "selectSong", "itemId": item2ID.uuidString, "confirmationToken": tokenA]
        ))).body)
        XCTAssertEqual(bStealToken.status, "confirmation_required")
        XCTAssertEqual(store.currentSetlistItemID, item1ID)
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Reintento duplicado del primer toque de A (mismo commandId) -> deduplicado, sigue en Canción 1.
        let aRetryFirst = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-sel-1", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertTrue(aRetryFirst.deduplicated)
        XCTAssertEqual(aRetryFirst.status, "confirmation_required")
        XCTAssertEqual(store.currentSetlistItemID, item1ID)

        // Teléfono A confirma con su propio token -> cambia limpiamente a Canción 2.
        let aConfirm = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-sel-confirm", "action": "selectSong", "itemId": item2ID.uuidString, "confirmationToken": tokenA]
        ))).body)
        XCTAssertEqual(aConfirm.status, "ok")
        XCTAssertEqual(store.currentSetlistItemID, item2ID)

        // Cuando está detenida, un solo toque vuelve a Canción 1 sin pedir confirmación.
        let bSingleWhenStopped = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "b-sel-stopped", "action": "selectSong", "itemId": item1ID.uuidString]
        ))).body)
        XCTAssertEqual(bSingleWhenStopped.status, "ok")
        XCTAssertEqual(store.currentSetlistItemID, item1ID)
    }

    // MARK: - 3. A7 y desconexión de cliente / apagado remoto durante reproducción sin afectar el audio

    func testClientDisconnectAndRemoteShutdownDoNotAffectAudioPlayback_A7() async throws {
        let (store, backend, _, _) = try await makeStoreWithTwoSongs(subdir: "A7Resilience")
        defer { store.stopPollingAndShutdown() }

        // Iniciar reproducción con salida simulada
        await store.play()
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Encender servidor remoto en loopback real si el aislamiento permite abrir el puerto
        let loopbackConfig = RemoteServerConfiguration(port: 0, bindLoopbackOnly: true, connectionTimeoutSeconds: 1.5)
        let started = await store.startRemoteControl(configuration: loopbackConfig)

        if started, let port = store.remoteStatus.port {
            // Simular conexión TCP entrante que corta a mitad de camino mientras el audio suena.
            let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)))
            let conn = NWConnection(to: endpoint, using: .tcp)
            conn.start(queue: DispatchQueue(label: "com.secuencias.test.a7-drop"))
            try? await Task.sleep(for: .milliseconds(30))
            conn.cancel()
        }

        // Renderizar audio a ritmo realista (sin pedir más rápido de lo que lee el disco)
        // mientras apagamos el servidor remoto por completo (simula pérdida de red / apagado de remoto).
        var totalPeak: Float = 0
        for block in 0..<8 {
            if block == 4 {
                await store.stopRemoteControl()
                XCTAssertFalse(store.remoteStatus.isRunning)
            }
            let channels = backend.renderNextBlock(frameCount: 512)
            for ch in channels {
                for sample in ch {
                    totalPeak = max(totalPeak, abs(sample))
                }
            }
            // 512 muestras a 48 kHz ≈ 10.6 ms -> esperar ~12 ms para no pedir más rápido que el disco.
            try? await Task.sleep(for: .milliseconds(12))
        }

        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing, "A7: La reproducción debe continuar sin cortes al desconectarse el cliente o apagar la red remota.")
        XCTAssertEqual(store.diagnostics.underrunCount, 0, "A7: Cero underruns durante desconexión de cliente y apagado remoto.")
        XCTAssertGreaterThan(totalPeak, 0.1, "Debe haber señal de audio continua durante la prueba.")
    }

    // MARK: - 4. Punto 2: Play remoto acepta antes del primer bloque, pide confirmación de cambio y devuelve error real

    func testRemotePlayAcceptsBeforeFirstBlockProtectsSongSwitchAndReturnsRealError() async throws {
        let (store, backend, item1ID, item2ID) = try await makeStoreWithTwoSongs(subdir: "PlayBeforeFirstBlock")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()
        let phone = try await pair(router: router, code: code.code, name: "iPad Director")

        // 1) Play remoto debe responder "ok" aunque todavía no se haya renderizado el primer bloque de audio.
        let playResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "play-early-1", "action": "play"]
        ))).body)
        XCTAssertEqual(playResp.status, "ok", "Reproducir remoto debe responder ok cuando el motor acepta la orden.")
        XCTAssertTrue(store.isPlaybackActiveOrStarting)

        // 2) Entre la orden play y el primer bloque, elegir otra canción también debe pedir confirmación.
        let switchBeforeBlock = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "switch-before-block", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertEqual(switchBeforeBlock.status, "confirmation_required", "Entre play y el primer bloque debe exigirse confirmación.")
        XCTAssertEqual(store.currentSetlistItemID, item1ID)

        // Ahora renderizar un bloque y comprobar que realmente comenzó la reproducción.
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // 3) Si play falla (interfaz desconectada), debe devolver el error real y NO un aviso viejo sin relación.
        backend.simulateDisconnect()
        await store.refreshEnginePoll()
        // Provocar una alerta más reciente sin relación (intentar editar en Modo en vivo).
        await store.setLiveMode(true)
        _ = await store.renameActiveSetlist(to: "Nombre Bloqueado")
        XCTAssertEqual(store.alerts.last?.kind, .generalError)
        let unrelatedAlertMsg = try XCTUnwrap(store.alerts.last?.message)
        XCTAssertTrue(unrelatedAlertMsg.contains("Modo en vivo"))

        let failedPlay = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "play-fail-disconnected", "action": "play"]
        ))).body)
        XCTAssertEqual(failedPlay.status, "rejected")
        XCTAssertNotEqual(failedPlay.message, unrelatedAlertMsg, "No debe devolver un aviso viejo sin relación.")
        XCTAssertFalse(failedPlay.message.contains("Modo en vivo"))
    }

    // MARK: - 5. Punto 6: Cancelar cambio de canción limpia el servidor solo para esa sesión y no reaparece

    func testCancelSongSwitchClearsServerConfirmationForOwnSessionOnly() async throws {
        let (store, backend, item1ID, item2ID) = try await makeStoreWithTwoSongs(subdir: "CancelSongSwitch")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()
        let phoneA = try await pair(router: router, code: code.code, name: "Teléfono A")
        let phoneB = try await pair(router: router, code: code.code, name: "Teléfono B")

        await store.play()
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Ambos teléfonos arman confirmación propia.
        let aFirst = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-req", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertEqual(aFirst.status, "confirmation_required")
        let tokenA = try XCTUnwrap(aFirst.pendingSongSwitch?.confirmationToken)

        let bFirst = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "b-req", "action": "selectSong", "itemId": item2ID.uuidString]
        ))).body)
        XCTAssertEqual(bFirst.status, "confirmation_required")

        // Teléfono A cancela explícitamente su confirmación.
        let aCancel = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-cancel", "action": "cancelSongSwitch"]
        ))).body)
        XCTAssertEqual(aCancel.status, "ok")
        XCTAssertNil(aCancel.pendingSongSwitch)
        XCTAssertNil(aCancel.state?.pendingSongSwitch)

        // La siguiente consulta /api/state de A ya NO devuelve el aviso.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let aStateResp = await router.handle(try request(method: "GET", path: "/api/state", token: phoneA.token))
        let aState = try decoder.decode(RemoteStateSnapshot.self, from: aStateResp.body)
        XCTAssertNil(aState.pendingSongSwitch, "Tras cancelar, el servidor no debe volver a enviar el aviso a A.")

        // Teléfono B conserva intacta su propia confirmación.
        let bStateResp = await router.handle(try request(method: "GET", path: "/api/state", token: phoneB.token))
        let bState = try decoder.decode(RemoteStateSnapshot.self, from: bStateResp.body)
        XCTAssertEqual(bState.pendingSongSwitch?.itemID, item2ID, "Cancelar en A no debe borrar la confirmación de B.")

        // Intentar usar el token viejo de A tras cancelar vuelve a pedir confirmación y no cambia de canción.
        let aUseOldToken = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "a-old-token", "action": "selectSong", "itemId": item2ID.uuidString, "confirmationToken": tokenA]
        ))).body)
        XCTAssertEqual(aUseOldToken.status, "confirmation_required")
        XCTAssertEqual(store.currentSetlistItemID, item1ID)
    }

    // MARK: - 6. F2/F4 + stateSequence monótona: setBusVolume eliminada y órdenes secuenciales de pista/maestro aplican el último valor sin saltos

    func testSequentialBusVolumeCommandsApplyFinalValueWithoutSnapBack() async throws {
        let (store, _, _, _) = try await makeStoreWithTwoSongs(subdir: "SequentialBusVol")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()
        let phone = try await pair(router: router, code: code.code, name: "iPad Mezcla")

        // setBusVolume ya no existe: responde 403 Forbidden.
        let busResp = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "bus-seq-0", "action": "setBusVolume", "busId": BusID.keysPadsAndGuitars.rawValue, "volume": 0.25]
        ))
        XCTAssertEqual(busResp.statusCode, 403)

        let song = try XCTUnwrap(store.currentSong)
        let bass = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .bass }))

        // Órdenes secuenciales rápidas de pista y maestro entregan stateSequence estrictamente monótona y aplican el último valor.
        let trackVolumes: [Float] = [0.25, 0.50, 1.15, 0.62]
        var lastSequence: UInt64 = 0
        for (idx, vol) in trackVolumes.enumerated() {
            let resp = try decodeCommandResponse((await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                body: [
                    "commandId": "seq-tv-\(idx)",
                    "action": "setTrackVolume",
                    "songId": song.id.uuidString,
                    "trackId": bass.id.uuidString,
                    "volume": Double(vol)
                ]
            ))).body)
            XCTAssertEqual(resp.status, "ok")
            let state = try XCTUnwrap(resp.state)
            XCTAssertGreaterThan(state.stateSequence, lastSequence, "stateSequence debe crecer de forma monótona.")
            let stateBass = try XCTUnwrap(state.tracks.first(where: { $0.id == bass.id }))
            XCTAssertEqual(stateBass.volume, vol, accuracy: 1e-4)
            lastSequence = state.stateSequence
        }
        await store.refreshEnginePoll()
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == bass.id })?.volume ?? -1, 0.62, accuracy: 1e-4)
    }

    // MARK: - 7. Punto F7: Revocar sesiones o apagar impide de forma determinista ejecutar una orden que ya esperaba el actor principal

    private func waitOnMainActorUntilBridgeQueued(router: RemoteControlRouter, timeoutMs: Int = 2_000) -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if router.activeBridgeCommandCount > 0 {
                // Dar un margen breve sin ceder el actor principal para que el Task alcance el encolamiento en MainActor.
                usleep(5_000)
                return true
            }
            usleep(1_000)
        }
        return false
    }

    func testRevokeAllAndShutdownPreventQueuedMainActorCommandFromExecuting() async throws {
        let (store, backend, _, _) = try await makeStoreWithTwoSongs(subdir: "RevokeInFlightMainActor")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()

        // Caso A: revokeAllSessions justo cuando la orden ya autenticada espera el actor principal.
        let phoneA = try await pair(router: router, code: code.code, name: "iPhone A")
        let playReqA = try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "race-revoke-play", "action": "play"]
        )
        let pendingA = Task.detached {
            await router.handle(playReqA)
        }
        XCTAssertTrue(
            waitOnMainActorUntilBridgeQueued(router: router),
            "La orden autenticada debe quedar esperando el actor principal antes de revocar."
        )
        // revokeAllSessions revoca las sesiones de forma síncrona antes de ceder el actor principal.
        await router.revokeAllSessions(invalidatePairingCode: false)
        let respA = await pendingA.value

        XCTAssertEqual(respA.statusCode, 401, "Si la sesión se revocó antes de ejecutar en MainActor, debe responder 401.")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "La reproducción nunca debe iniciar tras revokeAllSessions.")
        XCTAssertFalse(store.isPlaybackActiveOrStarting)

        // Caso B: revocar una sesión individual (revokeSession) justo cuando espera el actor principal.
        let phoneSingle = try await pair(router: router, code: code.code, name: "iPhone Individual")
        let playReqSingle = try request(
            method: "POST",
            path: "/api/command",
            token: phoneSingle.token,
            body: ["commandId": "race-revoke-single-play", "action": "play"]
        )
        let pendingSingle = Task.detached {
            await router.handle(playReqSingle)
        }
        XCTAssertTrue(
            waitOnMainActorUntilBridgeQueued(router: router),
            "La orden autenticada debe quedar esperando el actor principal antes de revokeSession."
        )
        await router.revokeSession(id: phoneSingle.sessionID)
        let respSingle = await pendingSingle.value

        XCTAssertEqual(respSingle.statusCode, 401, "Si se revocó la sesión antes de ejecutar en MainActor, debe responder 401.")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "La reproducción nunca debe iniciar tras revokeSession.")
        XCTAssertFalse(store.isPlaybackActiveOrStarting)

        // Caso C: apagado (invalidateAllSync) justo cuando la orden ya autenticada espera el actor principal.
        let phoneB = try await pair(router: router, code: code.code, name: "iPhone B")
        let playReqB = try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "race-shutdown-play", "action": "play"]
        )
        let pendingB = Task.detached {
            await router.handle(playReqB)
        }
        XCTAssertTrue(
            waitOnMainActorUntilBridgeQueued(router: router),
            "La orden autenticada debe quedar esperando el actor principal antes de apagar."
        )
        router.invalidateAllSync()
        let respB = await pendingB.value

        XCTAssertEqual(respB.statusCode, 401, "Si se apagó el servidor antes de ejecutar en MainActor, debe responder 401.")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "La reproducción nunca debe iniciar tras apagar.")
        XCTAssertFalse(store.isPlaybackActiveOrStarting)
    }

    // MARK: - 8. F1–F5: Órdenes por pista/maestro, validaciones, cambio de canción, dos teléfonos, Modo en vivo y arrastre rápido sin cortes

    func testPerTrackVolumeMuteMaster_ValidationSongSwitchTwoPhonesLiveModeAndRapidDrag() async throws {
        let (store, backend, item1ID, item2ID) = try await makeStoreWithTwoSongs(subdir: "PerTrackFullIntegration")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()

        let song1 = try XCTUnwrap(store.currentSong)
        let song1Bass = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .bass }))
        let song2 = try XCTUnwrap(store.songs.first(where: { $0.id != song1.id }))
        let song2Bass = try XCTUnwrap(song2.tracks.first(where: { $0.category == .bass }))

        // 1) Sin vincular (A8): las 3 órdenes nuevas responden 401 y no cambian nada.
        for (i, payload) in [
            ["commandId": "unp-1", "action": "setTrackVolume", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "volume": 0.2],
            ["commandId": "unp-2", "action": "setTrackMuted", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "muted": true],
            ["commandId": "unp-3", "action": "setMasterVolume", "songId": song1.id.uuidString, "volume": 0.3]
        ].enumerated() {
            let resp = await router.handle(try request(method: "POST", path: "/api/command", body: payload))
            XCTAssertEqual(resp.statusCode, 401, "A8: orden \(i) sin vincular debe devolver 401.")
        }
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song1Bass.id })?.volume ?? -1, 1.0, accuracy: 1e-4)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song1Bass.id })?.isMuted, false)
        XCTAssertEqual(store.masterVolume, 1.0, accuracy: 1e-4)

        let phoneA = try await pair(router: router, code: code.code, name: "iPhone A")
        let phoneB = try await pair(router: router, code: code.code, name: "iPad B")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 2) Valores fuera de rango / no finitos -> 400 sin tocar nada.
        let badPayloads = [
            #"{"commandId":"rng-1","action":"setTrackVolume","songId":"\#(song1.id.uuidString)","trackId":"\#(song1Bass.id.uuidString)","volume":-0.2}"#,
            #"{"commandId":"rng-2","action":"setTrackVolume","songId":"\#(song1.id.uuidString)","trackId":"\#(song1Bass.id.uuidString)","volume":2.5}"#,
            #"{"commandId":"rng-3","action":"setTrackVolume","songId":"\#(song1.id.uuidString)","trackId":"\#(song1Bass.id.uuidString)","volume":NaN}"#,
            #"{"commandId":"rng-4","action":"setMasterVolume","songId":"\#(song1.id.uuidString)","volume":Infinity}"#
        ]
        for raw in badPayloads {
            let req = RemoteHTTPRequest(
                method: "POST",
                rawTarget: "/api/command",
                headers: [
                    "host": "127.0.0.1:8080",
                    "origin": "http://127.0.0.1:8080",
                    "authorization": "Bearer \(phoneA.token)",
                    "content-type": "application/json"
                ],
                body: Data(raw.utf8),
                remoteAddress: "127.0.0.1"
            )
            let resp = await router.handle(req)
            XCTAssertEqual(resp.statusCode, 400)
        }

        // 3) Pista perteneciente a otra canción (songId correcto pero trackId de song2) -> rechazada.
        let wrongTrackResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: [
                "commandId": "wrong-track-1",
                "action": "setTrackVolume",
                "songId": song1.id.uuidString,
                "trackId": song2Bass.id.uuidString,
                "volume": 0.4
            ]
        ))).body)
        XCTAssertEqual(wrongTrackResp.status, "rejected")

        let wrongTrackMuteResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: [
                "commandId": "wrong-track-2",
                "action": "setTrackMuted",
                "songId": song1.id.uuidString,
                "trackId": song2Bass.id.uuidString,
                "muted": true
            ]
        ))).body)
        XCTAssertEqual(wrongTrackMuteResp.status, "rejected")

        // 4) Sincronización Mac -> Teléfono: mover fader y silencio en Mac aparece al instante en /api/state.
        store.setTrackVolume(0.65, trackID: song1Bass.id)
        await store.setTrackMuted(true, trackID: song1Bass.id)
        store.setMasterVolume(0.88)

        let stateFromMac = try decoder.decode(
            RemoteStateSnapshot.self,
            from: (await router.handle(try request(method: "GET", path: "/api/state", token: phoneA.token))).body
        )
        XCTAssertEqual(stateFromMac.currentSongID, song1.id)
        XCTAssertEqual(stateFromMac.masterVolume, 0.88, accuracy: 1e-4)
        let bassSnap = try XCTUnwrap(stateFromMac.tracks.first(where: { $0.id == song1Bass.id }))
        XCTAssertEqual(bassSnap.volume, 0.65, accuracy: 1e-4)
        XCTAssertTrue(bassSnap.isMuted)

        // 5) setTrackMuted es explícito (nunca alterna) + deduplicación por commandId.
        let muteTrueAgain = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: [
                "commandId": "mute-explicit-1",
                "action": "setTrackMuted",
                "songId": song1.id.uuidString,
                "trackId": song1Bass.id.uuidString,
                "muted": true
            ]
        ))).body)
        XCTAssertEqual(muteTrueAgain.status, "ok")
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song1Bass.id })?.isMuted, true, "Repetir muted=true nunca debe alternar a falso.")

        let muteFalseReq = try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: [
                "commandId": "mute-explicit-2",
                "action": "setTrackMuted",
                "songId": song1.id.uuidString,
                "trackId": song1Bass.id.uuidString,
                "muted": false
            ]
        )
        let muteFalse1 = try decodeCommandResponse((await router.handle(muteFalseReq)).body)
        let muteFalse2 = try decodeCommandResponse((await router.handle(muteFalseReq)).body)
        XCTAssertEqual(muteFalse1.status, "ok")
        XCTAssertFalse(muteFalse1.deduplicated)
        XCTAssertTrue(muteFalse2.deduplicated)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song1Bass.id })?.isMuted, false)

        // 6) Dos teléfonos moviendo el mismo fader y maestro: gana el último valor y todos lo muestran.
        _ = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "two-tv-a", "action": "setTrackVolume", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "volume": 0.35]
        ))
        _ = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "two-tv-b", "action": "setTrackVolume", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "volume": 1.42]
        ))
        _ = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "two-mv-a", "action": "setMasterVolume", "songId": song1.id.uuidString, "volume": 0.55]
        ))
        _ = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneB.token,
            body: ["commandId": "two-mv-b", "action": "setMasterVolume", "songId": song1.id.uuidString, "volume": 1.18]
        ))

        let stateA = try decoder.decode(RemoteStateSnapshot.self, from: (await router.handle(try request(method: "GET", path: "/api/state", token: phoneA.token))).body)
        let stateB = try decoder.decode(RemoteStateSnapshot.self, from: (await router.handle(try request(method: "GET", path: "/api/state", token: phoneB.token))).body)
        XCTAssertEqual(stateA.tracks.first(where: { $0.id == song1Bass.id })?.volume ?? -1, 1.42, accuracy: 1e-4)
        XCTAssertEqual(stateB.tracks.first(where: { $0.id == song1Bass.id })?.volume ?? -1, 1.42, accuracy: 1e-4)
        XCTAssertEqual(stateA.masterVolume, 1.18, accuracy: 1e-4)
        XCTAssertEqual(stateB.masterVolume, 1.18, accuracy: 1e-4)
        XCTAssertEqual(store.masterVolume, 1.18, accuracy: 1e-4)

        // 7) Modo en vivo + arrastre rápido mientras reproduce: faders y M funcionan sin cortar el audio (0 underruns),
        //    mientras acciones prohibidas (gain/solo/salida/tipo/setLiveMode) siguen rechazadas con 403.
        await store.setLiveMode(true)
        await store.play()
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        for (idx, forbidden) in ["setTrackGainDB", "setTrackSolo", "setTrackOutput", "setTrackCategory", "setLiveMode", "setBusVolume"].enumerated() {
            let r = await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phoneA.token,
                body: ["commandId": "live-forbid-\(idx)", "action": forbidden]
            ))
            XCTAssertEqual(r.statusCode, 403)
        }

        let dragSteps: [Float] = [1.50, 1.25, 1.00, 0.80, 0.60, 0.45, 0.30, 0.72, 1.10, 0.54]
        var renderedPeak: Float = 0
        for (idx, vol) in dragSteps.enumerated() {
            let r = try decodeCommandResponse((await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phoneA.token,
                body: [
                    "commandId": "drag-\(idx)",
                    "action": "setTrackVolume",
                    "songId": song1.id.uuidString,
                    "trackId": song1Bass.id.uuidString,
                    "volume": Double(vol)
                ]
            ))).body)
            XCTAssertEqual(r.status, "ok")

            let block = backend.renderNextBlock(frameCount: 512)
            for ch in block {
                for s in ch { renderedPeak = max(renderedPeak, abs(s)) }
            }
            // 512 muestras a 48 kHz ≈ 10.67 ms -> ritmo realista sin pedir más rápido que el disco.
            try? await Task.sleep(for: .milliseconds(12))
        }
        // Silenciar y volver a activar en Modo en vivo sin cortar reproducción.
        let liveMuteOn = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "live-mute-1", "action": "setTrackMuted", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "muted": true]
        ))).body)
        XCTAssertEqual(liveMuteOn.status, "ok")
        let liveMuteOff = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "live-mute-2", "action": "setTrackMuted", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "muted": false]
        ))).body)
        XCTAssertEqual(liveMuteOff.status, "ok")

        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing, "Ninguna orden remota de mezcla debe cortar el audio.")
        XCTAssertEqual(store.diagnostics.underrunCount, 0, "Arrastre rápido remoto debe mantener 0 underruns.")
        XCTAssertGreaterThan(renderedPeak, 0.1)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song1Bass.id })?.volume ?? -1, 0.54, accuracy: 1e-4)

        // 8) Orden tardía tras cambiar de canción: detener, cambiar a Canción 2 y mandar órdenes viejas con song1.id.
        await store.stop()
        for _ in 0..<2 { _ = backend.renderNextBlock(frameCount: 512) }
        await store.refreshEnginePoll()
        await store.requestSelectSetlistItem(item2ID)
        XCTAssertEqual(store.currentSetlistItemID, item2ID)
        XCTAssertEqual(store.currentSong?.id, song2.id)
        let song2InitialBassVol = try XCTUnwrap(store.activeTracks.first(where: { $0.id == song2Bass.id })?.volume)
        let masterBeforeLate = store.masterVolume

        let lateTrackVol = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "late-tv", "action": "setTrackVolume", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "volume": 0.1]
        ))).body)
        XCTAssertEqual(lateTrackVol.status, "rejected")

        let lateTrackMute = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "late-tm", "action": "setTrackMuted", "songId": song1.id.uuidString, "trackId": song1Bass.id.uuidString, "muted": true]
        ))).body)
        XCTAssertEqual(lateTrackMute.status, "rejected")

        let lateMaster = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phoneA.token,
            body: ["commandId": "late-mv", "action": "setMasterVolume", "songId": song1.id.uuidString, "volume": 0.15]
        ))).body)
        XCTAssertEqual(lateMaster.status, "rejected")

        // Ni song2 ni el maestro cambiaron tras las órdenes tardías.
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song2Bass.id })?.volume ?? -1, song2InitialBassVol, accuracy: 1e-4)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == song2Bass.id })?.isMuted, false)
        XCTAssertEqual(store.masterVolume, masterBeforeLate, accuracy: 1e-4)
        _ = item1ID
    }

    // MARK: - 9. F6: Canal «Indicaciones» junto a la guía, guardado en CueStore (no library.json) y archivo en solo lectura

    private func makeSyntheticUniversalPackDir() throws -> URL {
        let packDir = tempRoot.appendingPathComponent("SyntheticPack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)

        var entries: [UniversalCueEntry] = []
        for def in UniversalCuePreset.all {
            let wavURL = packDir.appendingPathComponent(def.fileName)
            let samples = (0..<4_800).map { i -> Float in
                Float(0.35 * sin(2.0 * Double.pi * 660.0 * Double(i) / 48_000.0))
            }
            try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: wavURL)
            entries.append(UniversalCueEntry(
                id: def.id,
                golpeMs: 10,
                nombre: def.displayName,
                texto: def.displayName,
                archivo: def.fileName,
                tipo: def.kind
            ))
        }
        let catalog = UniversalCueCatalog(version: 1, idioma: "es", voz: "Test", indicaciones: entries)
        let data = try JSONEncoder().encode(catalog)
        try data.write(to: packDir.appendingPathComponent("indicaciones.json"), options: .atomic)
        return packDir
    }

    func testCueTrackIndicacionesShownNextToGuidePersistsInCueStoreAndRejectsReadOnly() async throws {
        let packDir = try makeSyntheticUniversalPackDir()
        let dataDir = tempRoot.appendingPathComponent("CueRemoteStore", isDirectory: true)
        let songFolder = tempRoot.appendingPathComponent("CueSongSrc", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        // Crear canción con Click, Guide, Drums y Bass para verificar la posición exacta junto a la guía.
        try writePCM48kWAV(to: songFolder.appendingPathComponent("01_Click.wav"), channels: 1, frameCount: 96_000) { f, _ in
            (f % 240) < 120 ? 0.4 : -0.4
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("02_Guide.wav"), channels: 1, frameCount: 96_000) { f, _ in
            Float(0.2 * sin(2.0 * Double.pi * 520.0 * Double(f) / 48_000.0))
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("03_Drums.wav"), channels: 2, frameCount: 96_000) { f, _ in
            Float(0.3 * sin(2.0 * Double.pi * 90.0 * Double(f) / 48_000.0))
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("04_Bass.wav"), channels: 2, frameCount: 96_000) { f, _ in
            Float(0.3 * sin(2.0 * Double.pi * 110.0 * Double(f) / 48_000.0))
        }

        let config = AppLaunchConfiguration(useSimulatedAudio: true, simulatedChannelCount: 10, dataDirectoryURL: dataDir)
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let engine = AudioEngine(backend: backend, routingStore: workspace.routing, sleepController: MockSleepPreventionController())
        let store = AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
        await store.startSession()
        await store.importSongFolders([songFolder], addToActiveSetlist: true)
        let song = try XCTUnwrap(store.currentSong)

        // Agregar una indicación y esperar a que se genere indicaciones.wav y se recargue la canción.
        _ = await store.addCue(atFrame: 48_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.refreshEnginePoll()

        let cueTrackID = CueTrackSupport.trackID(forSongID: song.id)
        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()
        let phone = try await pair(router: router, code: code.code, name: "iPad Guía")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1) «Indicaciones» aparece en /api/state como un canal más, justo al lado de Guía.
        let state = try decoder.decode(
            RemoteStateSnapshot.self,
            from: (await router.handle(try request(method: "GET", path: "/api/state", token: phone.token))).body
        )
        let guideIdx = try XCTUnwrap(state.tracks.firstIndex(where: { $0.category == .guide && !$0.isCueTrack }))
        let cueIdx = try XCTUnwrap(state.tracks.firstIndex(where: { $0.id == cueTrackID }))
        XCTAssertEqual(cueIdx, guideIdx + 1, "F6: «Indicaciones» debe mostrarse inmediatamente junto a la guía.")
        XCTAssertEqual(state.tracks[cueIdx].name, CueTrackSupport.displayName)
        XCTAssertTrue(state.tracks[cueIdx].isCueTrack)

        // 2) Cambiar volumen y silencio de «Indicaciones» desde el remoto -> persiste en CueStore, NO en library.json.
        let libraryBefore = try Data(contentsOf: dataDir.appendingPathComponent("library.json"))

        let cueVolResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "cue-vol-1", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": cueTrackID.uuidString, "volume": 0.45]
        ))).body)
        XCTAssertEqual(cueVolResp.status, "ok")

        let cueMuteResp = try decodeCommandResponse((await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "cue-mute-1", "action": "setTrackMuted", "songId": song.id.uuidString, "trackId": cueTrackID.uuidString, "muted": true]
        ))).body)
        XCTAssertEqual(cueMuteResp.status, "ok")

        store.flushPendingMixerChangesSync()
        let libraryAfter = try Data(contentsOf: dataDir.appendingPathComponent("library.json"))
        XCTAssertEqual(libraryBefore, libraryAfter, "F6: Volumen y silencio de Indicaciones NO deben escribirse en library.json.")

        let persistedCueDoc = try CueStore(rootURL: dataDir).document(for: song.id)
        XCTAssertEqual(persistedCueDoc.mixState.volume, 0.45, accuracy: 1e-4)
        XCTAssertTrue(persistedCueDoc.mixState.isMuted)

        store.stopPollingAndShutdown()

        // 3) Archivo de indicaciones en solo lectura (schemaVersion futura): responde con error claro sin tocar nada.
        let cueDocURL = workspace.cues.songCueDocumentURL(for: song.id)
        let futureJSON = Data("""
        {
          "schemaVersion": 99,
          "songID": "\(song.id.uuidString)",
          "cues": [],
          "futureField": "intacto"
        }
        """.utf8)
        try futureJSON.write(to: cueDocURL, options: .atomic)

        let reopenedWorkspace = try SequenceWorkspace(rootURL: dataDir)
        let reopenedBackend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let reopenedEngine = AudioEngine(backend: reopenedBackend, routingStore: reopenedWorkspace.routing, sleepController: MockSleepPreventionController())
        let reopenedStore = AppSessionStore(
            launchConfiguration: config,
            workspace: reopenedWorkspace,
            engine: reopenedEngine,
            simulatedBackend: reopenedBackend,
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
        defer { reopenedStore.stopPollingAndShutdown() }
        await reopenedStore.startSession()
        await reopenedStore.refreshEnginePoll()

        let reopenedRouter = reopenedStore.makeDetachedRemoteRouter()
        let reopenedCode = reopenedRouter.regeneratePairingCode()
        let reopenedPhone = try await pair(router: reopenedRouter, code: reopenedCode.code, name: "iPad Lectura")

        let initialCueTrack = try XCTUnwrap(reopenedStore.activeTracks.first(where: { $0.id == cueTrackID }))
        let initialVol = initialCueTrack.volume
        let initialMuted = initialCueTrack.isMuted

        let roVolResp = try decodeCommandResponse((await reopenedRouter.handle(try request(
            method: "POST",
            path: "/api/command",
            token: reopenedPhone.token,
            body: ["commandId": "ro-cue-vol", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": cueTrackID.uuidString, "volume": 0.2]
        ))).body)
        XCTAssertEqual(roVolResp.status, "rejected", "F6: Con indicaciones en solo lectura debe rechazarse el volumen.")
        XCTAssertTrue(roVolResp.message.lowercased().contains("solo lectura"), "Debe devolver un error claro en español: \(roVolResp.message)")

        let roMuteResp = try decodeCommandResponse((await reopenedRouter.handle(try request(
            method: "POST",
            path: "/api/command",
            token: reopenedPhone.token,
            body: ["commandId": "ro-cue-mute", "action": "setTrackMuted", "songId": song.id.uuidString, "trackId": cueTrackID.uuidString, "muted": !initialMuted]
        ))).body)
        XCTAssertEqual(roMuteResp.status, "rejected", "F6: Con indicaciones en solo lectura debe rechazarse el silencio.")
        XCTAssertTrue(roMuteResp.message.lowercased().contains("solo lectura"))

        // Verificar que no se tocó ni memoria ni el archivo en disco.
        let unchangedTrack = try XCTUnwrap(reopenedStore.activeTracks.first(where: { $0.id == cueTrackID }))
        XCTAssertEqual(unchangedTrack.volume, initialVol, accuracy: 1e-6)
        XCTAssertEqual(unchangedTrack.isMuted, initialMuted)
        XCTAssertEqual(try Data(contentsOf: cueDocURL), futureJSON, "F6: El archivo de indicaciones en solo lectura no debe modificarse.")

        // Verificar que una pista normal de la misma canción sí se puede ajustar normalmente.
        let drumsTrack = try XCTUnwrap(reopenedStore.activeTracks.first(where: { $0.category == .drums }))
        let drumsResp = try decodeCommandResponse((await reopenedRouter.handle(try request(
            method: "POST",
            path: "/api/command",
            token: reopenedPhone.token,
            body: ["commandId": "ro-drums-ok", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": drumsTrack.id.uuidString, "volume": 0.7]
        ))).body)
        XCTAssertEqual(drumsResp.status, "ok")
        XCTAssertEqual(reopenedStore.activeTracks.first(where: { $0.id == drumsTrack.id })?.volume ?? -1, 0.7, accuracy: 1e-4)

        // 4) También verificar archivo de indicaciones en solo lectura por permisos POSIX (0444).
        let validDoc = SongCueDocument(
            songID: song.id,
            cues: [CueEvent(targetFrame: 48_000, phrase: .universal(id: "coro"))],
            mixState: CueTrackMixState(volume: 0.60, isMuted: false)
        )
        try FileManager.default.removeItem(at: cueDocURL)
        _ = try CueStore(rootURL: dataDir).saveDocument(validDoc)
        let validBytes = try Data(contentsOf: cueDocURL)
        XCTAssertEqual(Darwin.chmod(cueDocURL.path, 0o444), 0)
        defer { _ = Darwin.chmod(cueDocURL.path, 0o644) }

        let posixWorkspace = try SequenceWorkspace(rootURL: dataDir)
        let posixBackend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let posixEngine = AudioEngine(backend: posixBackend, routingStore: posixWorkspace.routing, sleepController: MockSleepPreventionController())
        let posixStore = AppSessionStore(
            launchConfiguration: config,
            workspace: posixWorkspace,
            engine: posixEngine,
            simulatedBackend: posixBackend,
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
        defer { posixStore.stopPollingAndShutdown() }
        await posixStore.startSession()
        await posixStore.refreshEnginePoll()

        let posixRouter = posixStore.makeDetachedRemoteRouter()
        let posixCode = posixRouter.regeneratePairingCode()
        let posixPhone = try await pair(router: posixRouter, code: posixCode.code, name: "iPad POSIX")

        let posixVolResp = try decodeCommandResponse((await posixRouter.handle(try request(
            method: "POST",
            path: "/api/command",
            token: posixPhone.token,
            body: ["commandId": "posix-cue-vol", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": cueTrackID.uuidString, "volume": 0.25]
        ))).body)
        XCTAssertEqual(posixVolResp.status, "rejected")
        XCTAssertTrue(posixVolResp.message.lowercased().contains("solo lectura"))
        XCTAssertEqual(posixStore.activeTracks.first(where: { $0.id == cueTrackID })?.volume ?? -1, 0.60, accuracy: 1e-4)
        XCTAssertEqual(try Data(contentsOf: cueDocURL), validBytes)
    }

    // MARK: - 10. A7 y A8 repetidas con consola por pista durante reproducción simulada

    func testA7AndA8RepeatedWithPerTrackRemoteControls() async throws {
        let (store, backend, _, _) = try await makeStoreWithTwoSongs(subdir: "A7A8Repeated")
        defer { store.stopPollingAndShutdown() }

        let song = try XCTUnwrap(store.currentSong)
        let bass = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .bass }))

        await store.play()
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)

        // Repetir 3 ciclos de encendido/vinculación/A8/ajuste/revocación/apagado (A7) mientras suena la música.
        for round in 1...3 {
            let router = store.makeDetachedRemoteRouter()
            let code = router.regeneratePairingCode()

            // A8: sin vincular rechazado
            let unauth = await router.handle(try request(
                method: "POST",
                path: "/api/command",
                body: ["commandId": "r\(round)-unauth", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": bass.id.uuidString, "volume": 0.2]
            ))
            XCTAssertEqual(unauth.statusCode, 401)

            // Vincular y mover volumen
            let phone = try await pair(router: router, code: code.code, name: "Tel \(round)")
            let vol = Float(0.4 + 0.2 * Double(round))
            let okResp = try decodeCommandResponse((await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                body: ["commandId": "r\(round)-vol", "action": "setTrackVolume", "songId": song.id.uuidString, "trackId": bass.id.uuidString, "volume": Double(vol)]
            ))).body)
            XCTAssertEqual(okResp.status, "ok")

            // Revocar y verificar A8 tras revocación
            await router.revokeAllSessions(invalidatePairingCode: true)
            let afterRevoke = await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                body: ["commandId": "r\(round)-after", "action": "setMasterVolume", "songId": song.id.uuidString, "volume": 0.1]
            ))
            XCTAssertEqual(afterRevoke.statusCode, 401)

            // Renderizar audio a ritmo realista (A7: cero cortes y cero underruns)
            for _ in 0..<3 {
                _ = backend.renderNextBlock(frameCount: 512)
                try? await Task.sleep(for: .milliseconds(12))
            }
        }

        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .playing)
        XCTAssertEqual(store.diagnostics.underrunCount, 0)
    }
}
