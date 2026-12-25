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

        // 3) Transición Entrega 3B (E11): setBusVolume responde claramente que ya no está disponible (410 Gone)
        //    y no finge funcionar ni altera el sonido.
        let busHTTPResp = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "bus-vol-1", "action": "setBusVolume", "busId": BusID.bassAndLoops.rawValue, "volume": 0.42]
        ))
        XCTAssertEqual(busHTTPResp.statusCode, 410, "E11: setBusVolume debe responder que ya no está disponible.")
        let busErrText = String(decoding: busHTTPResp.body, as: UTF8.self)
        XCTAssertTrue(busErrText.contains("ya no está disponible"), "Debe explicar claramente en español que ya no está disponible.")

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

    // MARK: - 6. Transición E11 + stateSequence monótona: setBusVolume responde no disponible y el estado mantiene secuencia monótona

    func testSequentialBusVolumeCommandsApplyFinalValueWithoutSnapBack() async throws {
        let (store, _, _, _) = try await makeStoreWithTwoSongs(subdir: "SequentialBusVol")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()
        let phone = try await pair(router: router, code: code.code, name: "iPad Mezcla")

        // setBusVolume ya no finge funcionar: responde 410 Gone en cada petición.
        let busResp = await router.handle(try request(
            method: "POST",
            path: "/api/command",
            token: phone.token,
            body: ["commandId": "bus-seq-0", "action": "setBusVolume", "busId": BusID.keysPadsAndGuitars.rawValue, "volume": 0.25]
        ))
        XCTAssertEqual(busResp.statusCode, 410)

        // Las órdenes válidas siguen entregando stateSequence estrictamente monótona y lista de buses vacía en transición.
        let actions: [[String: Any]] = [
            ["commandId": "seq-1", "action": "setMusicalFade", "active": true],
            ["commandId": "seq-2", "action": "setMusicalFade", "active": false],
            ["commandId": "seq-3", "action": "returnToStart"]
        ]
        var lastSequence: UInt64 = 0
        for payload in actions {
            let resp = try decodeCommandResponse((await router.handle(try request(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                body: payload
            ))).body)
            XCTAssertEqual(resp.status, "ok")
            let state = try XCTUnwrap(resp.state)
            XCTAssertGreaterThan(state.stateSequence, lastSequence, "stateSequence debe crecer de forma monótona.")
            XCTAssertTrue(state.buses.isEmpty, "E11: los buses no deben exponerse durante la transición.")
            lastSequence = state.stateSequence
        }
    }

    // MARK: - 7. Punto 9: Revocar sesiones o apagar impide ejecutar una orden que ya esperaba el actor principal

    func testRevokeAllAndShutdownPreventQueuedMainActorCommandFromExecuting() async throws {
        let (store, backend, _, _) = try await makeStoreWithTwoSongs(subdir: "RevokeInFlightMainActor")
        defer { store.stopPollingAndShutdown() }

        let router = store.makeDetachedRemoteRouter()
        let code = router.regeneratePairingCode()

        // Caso A: revokeAllSessions justo antes de que la orden ya autenticada entre al actor principal.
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
        // Mantener ocupado el actor principal brevemente para que la orden pase authenticateSession y espere MainActor.
        usleep(40_000)
        await router.revokeAllSessions(invalidatePairingCode: false)
        let respA = await pendingA.value

        XCTAssertEqual(respA.statusCode, 401, "Si la sesión se revocó antes de ejecutar en MainActor, debe responder 401.")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "La reproducción nunca debe iniciar tras revokeAllSessions.")
        XCTAssertFalse(store.isPlaybackActiveOrStarting)

        // Caso B: apagado (invalidateAllSync) justo antes de que la orden ya autenticada entre al actor principal.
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
        usleep(40_000)
        router.invalidateAllSync()
        let respB = await pendingB.value

        XCTAssertEqual(respB.statusCode, 401, "Si se apagó el servidor antes de ejecutar en MainActor, debe responder 401.")
        _ = backend.renderNextBlock(frameCount: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.transportState, .stopped, "La reproducción nunca debe iniciar tras apagar.")
        XCTAssertFalse(store.isPlaybackActiveOrStarting)
    }
}
