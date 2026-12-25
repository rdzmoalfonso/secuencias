import Foundation
import Network
@testable import SequenceCore
import XCTest

/// Pruebas unitarias y de red local (loopback) para el servidor de control remoto (R6 / A8).
final class RemoteControlTests: XCTestCase {
    // MARK: - Doble de prueba del puente de control remoto

    private final class MockRemoteBridge: RemoteControlBridge, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var executedActions: [(sessionID: UUID, action: RemoteCommandAction)] = []
        private(set) var clearedSessions: [UUID] = []
        private(set) var clearedAllCount = 0
        var artificialDelayNanoseconds: UInt64 = 0
        var preExecutionHook: (@Sendable () async -> Void)?
        var nextOutcomeProvider: (@Sendable (RemoteCommandAction, UUID) -> RemoteCommandExecutionOutcome)?
        var snapshotProvider: (@Sendable (UUID) -> RemoteStateSnapshot)?

        func remoteStateSnapshot(forSession sessionID: UUID) async -> RemoteStateSnapshot {
            let provider = lock.withLock { snapshotProvider }
            if let provider {
                return provider(sessionID)
            }
            return RemoteStateSnapshot(
                transportState: .stopped,
                isPlaying: false,
                activeSetlistName: "Culto Domingo <script>alert(1)</script>",
                currentSongTitle: "Gracia Sublime",
                elapsedSeconds: 12.5,
                remainingSeconds: 180.0,
                durationSeconds: 192.5,
                deviceName: "Interfaz Simulada",
                deviceConnected: true
            )
        }

        func executeRemoteCommand(
            _ action: RemoteCommandAction,
            sessionID: UUID
        ) async -> RemoteCommandExecutionOutcome {
            await executeRemoteCommand(action, sessionID: sessionID, isSessionStillValid: { true })
        }

        func executeRemoteCommand(
            _ action: RemoteCommandAction,
            sessionID: UUID,
            isSessionStillValid: @escaping @Sendable () -> Bool
        ) async -> RemoteCommandExecutionOutcome {
            let (delay, hook) = lock.withLock { (artificialDelayNanoseconds, preExecutionHook) }
            if let hook {
                await hook()
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard isSessionStillValid() else {
                return .unauthorized(messageES: "Sesión revocada antes de ejecutar.")
            }
            let provider = lock.withLock { () -> (@Sendable (RemoteCommandAction, UUID) -> RemoteCommandExecutionOutcome)? in
                executedActions.append((sessionID: sessionID, action: action))
                return nextOutcomeProvider
            }
            if let provider {
                return provider(action, sessionID)
            }
            return .executed(messageES: "Orden ejecutada.")
        }

        func clearPendingConfirmation(forSession sessionID: UUID) async {
            lock.withLock { clearedSessions.append(sessionID) }
        }

        func clearAllPendingConfirmations() async {
            lock.withLock { clearedAllCount += 1 }
        }

        func recordedActions() -> [(sessionID: UUID, action: RemoteCommandAction)] {
            lock.withLock { executedActions }
        }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
            self.current = initial
        }

        func now() -> Date {
            lock.withLock { current }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    // MARK: - Helpers JSON / HTTP

    private func makeJSONRequest(
        method: String,
        path: String,
        host: String = "127.0.0.1:8080",
        origin: String? = "http://127.0.0.1:8080",
        token: String? = nil,
        extraHeaders: [String: String] = [:],
        bodyObject: [String: Any]? = nil
    ) throws -> RemoteHTTPRequest {
        var headers: [String: String] = ["host": host]
        if let origin {
            headers["origin"] = origin
        }
        if let token {
            headers["authorization"] = "Bearer \(token)"
        }
        for (k, v) in extraHeaders {
            headers[k.lowercased()] = v
        }
        let bodyData: Data
        if let bodyObject {
            headers["content-type"] = "application/json"
            bodyData = try JSONSerialization.data(withJSONObject: bodyObject)
        } else {
            bodyData = Data()
        }
        return RemoteHTTPRequest(
            method: method,
            rawTarget: path,
            headers: headers,
            body: bodyData,
            remoteAddress: "127.0.0.1"
        )
    }

    private func pairClient(
        router: RemoteControlRouter,
        code: String,
        deviceName: String = "iPad Dirección",
        host: String = "127.0.0.1:8080"
    ) async throws -> (sessionID: UUID, token: String) {
        let req = try makeJSONRequest(
            method: "POST",
            path: "/api/pair",
            host: host,
            origin: "http://\(host)",
            bodyObject: ["code": code, "deviceName": deviceName]
        )
        let resp = await router.handle(req)
        XCTAssertEqual(resp.statusCode, 200)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: resp.body) as? [String: Any])
        let token = try XCTUnwrap(dict["token"] as? String)
        let sessionIDString = try XCTUnwrap(dict["sessionId"] as? String)
        let sessionID = try XCTUnwrap(UUID(uuidString: sessionIDString))
        return (sessionID, token)
    }

    // MARK: - 1. A8: Cliente sin vincular no puede leer estado ni ejecutar órdenes

    func testUnpairedClientCannotReadStateOrExecuteCommands_A8() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        _ = router.regeneratePairingCode()

        // Sin token: GET /api/state rechazado con 401 y sin filtrar datos.
        let stateNoToken = try makeJSONRequest(method: "GET", path: "/api/state")
        let stateResp = await router.handle(stateNoToken)
        XCTAssertEqual(stateResp.statusCode, 401)
        let stateText = String(decoding: stateResp.body, as: UTF8.self)
        XCTAssertFalse(stateText.contains("Gracia Sublime"), "No debe filtrar títulos de canciones a clientes no vinculados.")

        // Con token falso: todas las órdenes rechazadas con 401 y 0 ejecuciones en el puente.
        let bogusToken = String(repeating: "a", count: 64)
        let dummySongID = UUID().uuidString
        let dummyTrackID = UUID().uuidString
        let forbiddenCommands: [[String: Any]] = [
            ["commandId": "cmd-1", "action": "play"],
            ["commandId": "cmd-2", "action": "pause"],
            ["commandId": "cmd-3", "action": "returnToStart"],
            ["commandId": "cmd-4", "action": "setMusicalFade", "active": true],
            ["commandId": "cmd-5", "action": "selectSong", "itemId": UUID().uuidString],
            ["commandId": "cmd-6", "action": "setTrackVolume", "songId": dummySongID, "trackId": dummyTrackID, "volume": 0.5],
            ["commandId": "cmd-7", "action": "setTrackMuted", "songId": dummySongID, "trackId": dummyTrackID, "muted": true],
            ["commandId": "cmd-8", "action": "setMasterVolume", "songId": dummySongID, "volume": 0.8]
        ]

        for payload in forbiddenCommands {
            let noAuthReq = try makeJSONRequest(method: "POST", path: "/api/command", bodyObject: payload)
            let noAuthResp = await router.handle(noAuthReq)
            XCTAssertEqual(noAuthResp.statusCode, 401)

            let badAuthReq = try makeJSONRequest(method: "POST", path: "/api/command", token: bogusToken, bodyObject: payload)
            let badAuthResp = await router.handle(badAuthReq)
            XCTAssertEqual(badAuthResp.statusCode, 401)
        }

        XCTAssertTrue(bridge.recordedActions().isEmpty, "A8: Ninguna orden sin sesión vinculada puede ejecutarse.")
    }

    // MARK: - 2. Código vencido, demasiados intentos, regeneración y no exposición en logs

    func testPairingCodeExpirationLockoutRegenerationAndRedaction() async throws {
        let clock = MutableClock()
        let bridge = MockRemoteBridge()
        let config = RemoteServerConfiguration(
            port: 8080,
            bindLoopbackOnly: true,
            pairingCodeTTLSeconds: 60,
            maxFailedPairingAttempts: 3
        )
        let router = RemoteControlRouter(
            configuration: config,
            bridge: bridge,
            listeningPort: 8080,
            clock: { clock.now() }
        )

        let code1 = router.regeneratePairingCode()
        XCTAssertEqual(code1.code.count, 6)
        XCTAssertTrue(code1.code.allSatisfy(\.isNumber))
        // Verificar que la descripción no expone el código.
        XCTAssertFalse(code1.description.contains(code1.code))
        XCTAssertFalse(code1.debugDescription.contains(code1.code))

        // 1) Código vencido es rechazado aunque coincida exactamente.
        clock.advance(by: 61)
        let expiredReq = try makeJSONRequest(
            method: "POST",
            path: "/api/pair",
            bodyObject: ["code": code1.code, "deviceName": "iPhone"]
        )
        let expiredResp = await router.handle(expiredReq)
        XCTAssertEqual(expiredResp.statusCode, 401)
        XCTAssertTrue(router.pairedDevices().isEmpty)

        // 2) Regenerar código y agotar intentos fallidos -> bloqueo (429).
        let code2 = router.regeneratePairingCode()
        let wrongCode = code2.code == "000000" ? "111111" : "000000"

        for attempt in 1...3 {
            let badReq = try makeJSONRequest(
                method: "POST",
                path: "/api/pair",
                bodyObject: ["code": wrongCode, "deviceName": "Intruso"]
            )
            let resp = await router.handle(badReq)
            if attempt < 3 {
                XCTAssertEqual(resp.statusCode, 401)
            } else {
                XCTAssertEqual(resp.statusCode, 429)
            }
            let bodyStr = String(decoding: resp.body, as: UTF8.self)
            XCTAssertFalse(bodyStr.contains(code2.code), "Nunca debe revelarse el código en respuestas de error.")
        }

        // Incluso el código correcto queda rechazado mientras siga bloqueado.
        let blockedRightReq = try makeJSONRequest(
            method: "POST",
            path: "/api/pair",
            bodyObject: ["code": code2.code, "deviceName": "iPad"]
        )
        let blockedRightResp = await router.handle(blockedRightReq)
        XCTAssertEqual(blockedRightResp.statusCode, 429)

        // 3) Regenerar desbloquea y permite vincular con token largo aleatorio (64 hex = 256 bits).
        let code3 = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code3.code, deviceName: "iPad Coro")
        XCTAssertGreaterThanOrEqual(paired.token.count, 64)
        XCTAssertEqual(router.pairedDevices().count, 1)
        XCTAssertEqual(router.pairedDevices().first?.deviceName, "iPad Coro")
    }

    // MARK: - 3. Token revocado deja de funcionar al instante

    func testRevokedTokenImmediatelyRejected() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        // Antes de revocar: funciona.
        let okState = await router.handle(try makeJSONRequest(method: "GET", path: "/api/state", token: paired.token))
        XCTAssertEqual(okState.statusCode, 200)

        // Revocar sesión desde la Mac.
        await router.revokeSession(id: paired.sessionID)
        XCTAssertTrue(router.pairedDevices().isEmpty)

        // Tras revocar: tanto estado como órdenes devuelven 401 y no ejecutan nada.
        let stateAfter = await router.handle(try makeJSONRequest(method: "GET", path: "/api/state", token: paired.token))
        XCTAssertEqual(stateAfter.statusCode, 401)

        let cmdAfter = await router.handle(try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "after-revoke-1", "action": "play"]
        ))
        XCTAssertEqual(cmdAfter.statusCode, 401)
        XCTAssertTrue(bridge.recordedActions().isEmpty)
    }

    // MARK: - 4. Idempotencia: orden repetida (secuencial y concurrente) se ejecuta una sola vez

    func testDuplicateCommandIdExecutesOnlyOnceSequentiallyAndConcurrently() async throws {
        let bridge = MockRemoteBridge()
        bridge.artificialDelayNanoseconds = 60_000_000 // 60 ms para probar concurrencia en vuelo

        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        // Dos peticiones simultáneas con el mismo commandId.
        let reqA = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "unique-cmd-100", "action": "play"]
        )
        let reqB = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "unique-cmd-100", "action": "play"]
        )

        async let respA = router.handle(reqA)
        async let respB = router.handle(reqB)
        let (rA, rB) = await (respA, respB)
        XCTAssertEqual(rA.statusCode, 200)
        XCTAssertEqual(rB.statusCode, 200)
        XCTAssertEqual(bridge.recordedActions().count, 1, "Dos envíos concurrentes del mismo commandId solo deben ejecutarse una vez.")

        // Reintento posterior (como tras perder y recuperar Wi-Fi) con el mismo commandId.
        let reqRetry = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "unique-cmd-100", "action": "play"]
        )
        let rRetry = await router.handle(reqRetry)
        XCTAssertEqual(rRetry.statusCode, 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RemoteCommandResponse.self, from: rRetry.body)
        XCTAssertTrue(decoded.deduplicated)
        XCTAssertEqual(bridge.recordedActions().count, 1, "Un reintento con el mismo commandId nunca debe re-ejecutar la acción.")
    }

    // MARK: - 5. Acciones prohibidas (edición, interfaz, modo en vivo, alternar) son rechazadas

    func testForbiddenEditingAndToggleActionsAreRejected() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        let forbiddenActions = [
            "togglePlayPause",
            "toggleMusicalFade",
            "deleteSetlist",
            "createSetlist",
            "importSong",
            "setBusOutput",
            "selectOutputDevice",
            "setLiveMode"
        ]

        for (idx, action) in forbiddenActions.enumerated() {
            let req = try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: paired.token,
                bodyObject: ["commandId": "forbid-\(idx)", "action": action]
            )
            let resp = await router.handle(req)
            XCTAssertEqual(resp.statusCode, 403, "La acción «\(action)» debe rechazarse desde el remoto.")
        }

        // Fade sin estado explícito (active) también se rechaza.
        let fadeMissingActive = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "fade-no-state", "action": "setMusicalFade"]
        )
        let fadeResp = await router.handle(fadeMissingActive)
        XCTAssertEqual(fadeResp.statusCode, 400)

        XCTAssertTrue(bridge.recordedActions().isEmpty)
    }

    // MARK: - 6. Validación estricta de Host y Origin contra DNS rebinding y sitios externos

    func testHostOriginAndCrossSiteValidationBlocksDNSRebindingAndCSRF() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        // Sin cabecera Host -> 400
        let missingHost = RemoteHTTPRequest(method: "GET", rawTarget: "/", headers: [:])
        let missingHostResp = await router.handle(missingHost)
        XCTAssertEqual(missingHostResp.statusCode, 400)

        // Host externo (DNS rebinding) -> 403
        let evilHost = try makeJSONRequest(method: "GET", path: "/", host: "evil.attacker.example:8080", origin: nil)
        let evilHostResp = await router.handle(evilHost)
        XCTAssertEqual(evilHostResp.statusCode, 403)

        // Puerto incorrecto en Host -> 403
        let wrongPort = try makeJSONRequest(method: "GET", path: "/", host: "127.0.0.1:9999", origin: nil)
        let wrongPortResp = await router.handle(wrongPort)
        XCTAssertEqual(wrongPortResp.statusCode, 403)

        // Origin externo en POST /api/command -> 403 y no ejecuta orden
        let evilOrigin = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            host: "127.0.0.1:8080",
            origin: "http://evil.attacker.example",
            token: paired.token,
            bodyObject: ["commandId": "csrf-1", "action": "play"]
        )
        let evilOriginResp = await router.handle(evilOrigin)
        XCTAssertEqual(evilOriginResp.statusCode, 403)

        // Origin: null -> 403
        let nullOrigin = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            host: "127.0.0.1:8080",
            origin: "null",
            token: paired.token,
            bodyObject: ["commandId": "csrf-2", "action": "play"]
        )
        let nullOriginResp = await router.handle(nullOrigin)
        XCTAssertEqual(nullOriginResp.statusCode, 403)

        // Sec-Fetch-Site: cross-site -> 403
        let crossSite = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            host: "127.0.0.1:8080",
            origin: "http://127.0.0.1:8080",
            token: paired.token,
            extraHeaders: ["sec-fetch-site": "cross-site"],
            bodyObject: ["commandId": "csrf-3", "action": "play"]
        )
        let crossSiteResp = await router.handle(crossSite)
        XCTAssertEqual(crossSiteResp.statusCode, 403)

        XCTAssertTrue(bridge.recordedActions().isEmpty)
    }

    // MARK: - 7. Peticiones HTTP mal formadas y límites de tamaño

    func testHTTPParserRejectsMalformedAndOversizedRequests() {
        // Cabeceras demasiado grandes -> 431
        let hugeHeader = Data(("GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nX-Pad: " + String(repeating: "A", count: 9_000) + "\r\n\r\n").utf8)
        let headerResult = RemoteHTTPParser.parse(buffer: hugeHeader, maxHeaderBytes: 4_096, maxBodyBytes: 4_096)
        if case .error(let status, _, _, _) = headerResult {
            XCTAssertEqual(status, 431)
        } else {
            XCTFail("Esperado error 431, recibido: \(headerResult)")
        }

        // Cuerpo demasiado grande -> 413
        let hugeBodyReq = Data("POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: 999999\r\n\r\n".utf8)
        let bodyResult = RemoteHTTPParser.parse(buffer: hugeBodyReq, maxHeaderBytes: 4_096, maxBodyBytes: 1_024)
        if case .error(let status, _, _, _) = bodyResult {
            XCTAssertEqual(status, 413)
        } else {
            XCTFail("Esperado error 413, recibido: \(bodyResult)")
        }

        // Transfer-Encoding (anti-smuggling) -> 501
        let teReq = Data("POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        let teResult = RemoteHTTPParser.parse(buffer: teReq, maxHeaderBytes: 4_096, maxBodyBytes: 4_096)
        if case .error(let status, _, _, _) = teResult {
            XCTAssertEqual(status, 501)
        } else {
            XCTFail("Esperado error 501, recibido: \(teResult)")
        }

        // Línea de petición corrupta -> 400
        let corruptReq = Data("BASURA SIN SENTIDO\r\n\r\n".utf8)
        let corruptResult = RemoteHTTPParser.parse(buffer: corruptReq, maxHeaderBytes: 4_096, maxBodyBytes: 4_096)
        if case .error(let status, _, _, _) = corruptResult {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Esperado error 400, recibido: \(corruptResult)")
        }

        // Host duplicado -> 400
        let dupHost = Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nHost: evil.com\r\n\r\n".utf8)
        let dupResult = RemoteHTTPParser.parse(buffer: dupHost, maxHeaderBytes: 4_096, maxBodyBytes: 4_096)
        if case .error(let status, _, _, _) = dupResult {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Esperado error 400, recibido: \(dupResult)")
        }
    }

    // MARK: - 8. Página web sin internet, en español y protegida contra XSS

    func testWebClientHTMLHasNoExternalResourcesAndEscapesSafely() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )

        let resp = await router.handle(try makeJSONRequest(method: "GET", path: "/", origin: nil))
        XCTAssertEqual(resp.statusCode, 200)
        let html = String(decoding: resp.body, as: UTF8.self)

        XCTAssertFalse(html.contains("http://"), "La página no debe cargar recursos externos por HTTP.")
        XCTAssertFalse(html.contains("https://"), "La página no debe cargar recursos externos por HTTPS.")
        XCTAssertFalse(html.contains("innerHTML"), "La página nunca debe usar innerHTML con títulos ni datos dinámicos.")
        XCTAssertTrue(html.contains("Control remoto"))
        XCTAssertTrue(html.contains("Conexión perdida con la Mac"))
        XCTAssertTrue(html.contains("REPRODUCIR"))
        XCTAssertTrue(html.contains("PAUSAR"))
        XCTAssertTrue(html.contains("FADE SALIDA"))

        XCTAssertEqual(
            RemoteWebClientHTML.escapeHTML("<script>\"'&</script>"),
            "&lt;script&gt;&quot;&#39;&amp;&lt;/script&gt;"
        )
    }

    // MARK: - 9. Servidor TCP real en loopback (Network.framework): flujo completo, desconexión y mal formado

    func testLoopbackNetworkServerEndToEndAndClientDisconnect() async throws {
        let bridge = MockRemoteBridge()
        let config = RemoteServerConfiguration(
            port: 0,
            bindLoopbackOnly: true,
            connectionTimeoutSeconds: 1.5
        )
        let server = LocalRemoteServer(configuration: config, bridge: bridge)

        // Apagado de forma predeterminada antes de llamar start().
        XCTAssertFalse(server.statusSnapshot().isRunning)

        let startedStatus: RemoteServerStatusSnapshot
        do {
            startedStatus = try await server.start()
        } catch {
            // Si el aislamiento de red del entorno prohíbe abrir sockets loopback, notificar explícitamente.
            throw XCTSkip("El aislamiento impidió abrir un puerto loopback TCP: \(error.localizedDescription)")
        }
        defer { server.stopSync() }

        XCTAssertTrue(startedStatus.isRunning)
        let port = try XCTUnwrap(startedStatus.port)
        XCTAssertGreaterThan(port, 0)
        let pairingCode = try XCTUnwrap(startedStatus.pairingCode?.code)

        // 1) GET / devuelve HTML 200
        let rootRaw: String
        do {
            rootRaw = try await sendRawTCP(
                port: port,
                payload: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
            )
        } catch let nwError as NWError {
            if case .posix(let code) = nwError, code == .EPERM || code == .EACCES {
                throw XCTSkip("El aislamiento sin red del entorno bloqueó conexiones TCP en loopback (\(nwError)); fuera del aislamiento esta prueba verifica NWListener/NWConnection completo.")
            }
            throw nwError
        }
        XCTAssertTrue(rootRaw.hasPrefix("HTTP/1.1 200 OK\r\n"))

        // 2) A8 en socket real: POST /api/command sin token -> 401 y 0 ejecuciones
        let unauthBody = #"{"commandId":"tcp-a8","action":"play"}"#
        let unauthRaw = try await sendRawTCP(
            port: port,
            payload: "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(unauthBody.utf8.count)\r\n\r\n\(unauthBody)"
        )
        XCTAssertTrue(unauthRaw.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        XCTAssertTrue(bridge.recordedActions().isEmpty)

        // 3) Petición mal formada en TCP -> 400
        let malformedRaw = try await sendRawTCP(port: port, payload: "NO_ES_HTTP\r\n\r\n")
        XCTAssertTrue(malformedRaw.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        // 4) Cliente que envía petición incompleta y corta la conexión bruscamente -> servidor sigue sano.
        try await sendIncompleteAndAbortTCP(port: port, partialPayload: "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 500\r\n\r\n{\"parcial\":")

        // 5) Vincular cliente real por TCP y ejecutar orden explícita + duplicada
        let pairBody = #"{"code":"\#(pairingCode)","deviceName":"iPhone Escenario"}"#
        let pairRaw = try await sendRawTCP(
            port: port,
            payload: "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.utf8.count)\r\n\r\n\(pairBody)"
        )
        XCTAssertTrue(pairRaw.hasPrefix("HTTP/1.1 200 OK\r\n"))
        let pairJSONData = try XCTUnwrap(extractHTTPBody(from: pairRaw))
        let pairDict = try XCTUnwrap(JSONSerialization.jsonObject(with: pairJSONData) as? [String: Any])
        let token = try XCTUnwrap(pairDict["token"] as? String)

        let playBody = #"{"commandId":"tcp-play-1","action":"play"}"#
        let playReq = "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(playBody.utf8.count)\r\n\r\n\(playBody)"
        let playRaw1 = try await sendRawTCP(port: port, payload: playReq)
        let playRaw2 = try await sendRawTCP(port: port, payload: playReq)
        XCTAssertTrue(playRaw1.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(playRaw2.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertEqual(bridge.recordedActions().count, 1)

        // 6) Apagar servidor cierra puerto y revoca sesiones
        await server.stop()
        let stoppedStatus = server.statusSnapshot()
        XCTAssertFalse(stoppedStatus.isRunning)
        XCTAssertTrue(stoppedStatus.pairedDevices.isEmpty)
        XCTAssertNil(stoppedStatus.pairingCode)
    }

    // MARK: - 10. Protocolo HTTP sobre bytes crudos sin sockets (fragmentación, desconexión y cabeceras de seguridad)

    func testWireProtocolFramingFragmentedArrivalDisconnectAndSecurityHeaders() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let pairingCode = router.regeneratePairingCode()

        // 1) Simular llegada fragmentada de POST /api/pair en bloques de 7 bytes
        let pairBody = #"{"code":"\#(pairingCode.code)","deviceName":"iPad Fragmentado"}"#
        let rawPair = Data(
            ("POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://127.0.0.1:8080\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.utf8.count)\r\n\r\n\(pairBody)").utf8
        )

        var buffer = Data()
        var parsedPair: RemoteHTTPRequest?
        var offset = 0
        while offset < rawPair.count {
            let end = min(rawPair.count, offset + 7)
            buffer.append(rawPair[offset..<end])
            offset = end
            let step = RemoteHTTPParser.parse(buffer: buffer, maxHeaderBytes: 8_192, maxBodyBytes: 16_384, remoteAddress: "127.0.0.1")
            if offset < rawPair.count {
                XCTAssertEqual(step, .incomplete)
            } else if case .complete(let req) = step {
                parsedPair = req
            } else {
                XCTFail("Se esperaba petición completa al llegar el último fragmento: \(step)")
            }
        }

        let pairReq = try XCTUnwrap(parsedPair)
        let pairResp = await router.handle(pairReq)
        XCTAssertEqual(pairResp.statusCode, 200)
        let pairWire = String(decoding: pairResp.serialized(), as: UTF8.self)
        XCTAssertTrue(pairWire.contains("Connection: close\r\n"))
        XCTAssertTrue(pairWire.contains("Cache-Control: no-store"))
        XCTAssertTrue(pairWire.contains("X-Content-Type-Options: nosniff\r\n"))
        XCTAssertTrue(pairWire.contains("X-Frame-Options: DENY\r\n"))
        XCTAssertTrue(pairWire.contains("Referrer-Policy: no-referrer\r\n"))

        // 2) Simular cliente que se desconecta a mitad del cuerpo -> sigue .incomplete y 0 comandos ejecutados
        let truncatedCommand = Data("POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: 200\r\n\r\n{\"commandId\":\"trunc".utf8)
        let truncResult = RemoteHTTPParser.parse(buffer: truncatedCommand, maxHeaderBytes: 8_192, maxBodyBytes: 16_384)
        XCTAssertEqual(truncResult, .incomplete)
        XCTAssertTrue(bridge.recordedActions().isEmpty)

        // 3) Cabecera CSP en la página HTML raíz
        let rootResp = await router.handle(RemoteHTTPRequest(method: "GET", rawTarget: "/", headers: ["host": "127.0.0.1:8080"]))
        let rootWire = String(decoding: rootResp.serialized(), as: UTF8.self)
        XCTAssertTrue(rootWire.contains("Content-Security-Policy:"))
        XCTAssertTrue(rootWire.contains("frame-ancestors 'none'"))
    }

    // MARK: - Helpers TCP crudos sobre loopback (`NWConnection`)

    private final class TCPReadState<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var buffer = Data()
        let connection: NWConnection

        init(connection: NWConnection, continuation: CheckedContinuation<T, Error>) {
            self.connection = connection
            self.continuation = continuation
        }

        func append(_ data: Data) {
            lock.withLock { buffer.append(data) }
        }

        func currentData() -> Data {
            lock.withLock { buffer }
        }

        func finish(_ result: Result<T, Error>) {
            let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
                let existing = continuation
                continuation = nil
                return existing
            }
            if let cont {
                connection.cancel()
                cont.resume(with: result)
            }
        }
    }

    private func sendRawTCP(port: UInt16, payload: String) async throws -> String {
        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        )
        let connection = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "com.secuencias.test.tcp-client")

        return try await withCheckedThrowingContinuation { continuation in
            let state = TCPReadState<String>(connection: connection, continuation: continuation)

            @Sendable func readLoop() {
                state.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        state.append(data)
                    }
                    if isComplete || error != nil {
                        let out = state.currentData()
                        if !out.isEmpty {
                            state.finish(.success(String(decoding: out, as: UTF8.self)))
                        } else if let error {
                            state.finish(.failure(error))
                        } else {
                            state.finish(.success(""))
                        }
                    } else {
                        readLoop()
                    }
                }
            }

            queue.asyncAfter(deadline: .now() + 3.0) {
                state.finish(.failure(NSError(domain: "RemoteControlTests", code: -1, userInfo: [NSLocalizedDescriptionKey: "Tiempo de espera agotado en cliente TCP."])))
            }

            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    state.connection.send(content: Data(payload.utf8), completion: .contentProcessed { sendErr in
                        if let sendErr {
                            state.finish(.failure(sendErr))
                        } else {
                            readLoop()
                        }
                    })
                case .waiting(let err):
                    state.finish(.failure(err))
                case .failed(let err):
                    state.finish(.failure(err))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func sendIncompleteAndAbortTCP(port: UInt16, partialPayload: String) async throws {
        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        )
        let connection = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "com.secuencias.test.tcp-abort")

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = TCPReadState<Void>(connection: connection, continuation: continuation)
            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    state.connection.send(content: Data(partialPayload.utf8), completion: .contentProcessed { _ in
                        // Cortar inmediatamente sin completar el cuerpo.
                        state.finish(.success(()))
                    })
                case .waiting(let err):
                    state.finish(.failure(err))
                case .failed(let err):
                    state.finish(.failure(err))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func extractHTTPBody(from rawResponse: String) -> Data? {
        guard let range = rawResponse.range(of: "\r\n\r\n") else { return nil }
        return Data(rawResponse[range.upperBound...].utf8)
    }

    // MARK: - 11. Punto 1: Puertos fuera de rango en Host y Origin y slices de buffer sin crash

    func testOutOfRangePortsInHostAndOriginAndSlicedHTTPBufferDoNotCrash() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        // Puertos fuera de rango o inválidos en Origin (con y sin sesión) -> 403, nunca trap.
        let badOrigins = [
            "http://127.0.0.1:99999",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:99999999999999999999999",
            "http://[::1]:99999",
            "http://127.0.0.1:-1",
            "http://127.0.0.1:8080/extra",
            "http://user:pass@127.0.0.1:8080"
        ]
        for badOrigin in badOrigins {
            let unpairedReq = try makeJSONRequest(
                method: "GET",
                path: "/",
                host: "127.0.0.1:8080",
                origin: badOrigin
            )
            let unpairedResp = await router.handle(unpairedReq)
            XCTAssertEqual(unpairedResp.statusCode, 403, "Origin inválido \(badOrigin) debe devolver 403.")

            let pairedReq = try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                host: "127.0.0.1:8080",
                origin: badOrigin,
                token: paired.token,
                bodyObject: ["commandId": "bad-origin-\(badOrigin)", "action": "play"]
            )
            let pairedResp = await router.handle(pairedReq)
            XCTAssertEqual(pairedResp.statusCode, 403, "Origin inválido \(badOrigin) debe bloquear comandos con 403.")
        }

        // Puertos fuera de rango o inválidos en Host -> 400, nunca trap.
        let badHosts = [
            "127.0.0.1:99999",
            "127.0.0.1:0",
            "127.0.0.1:65536",
            "127.0.0.1:99999999999999999999999",
            "[::1]:99999",
            "127.0.0.1:-1",
            "127.0.0.1:8080?x=1",
            "127.0.0.1:8080#frag"
        ]
        for badHost in badHosts {
            let req = try makeJSONRequest(
                method: "GET",
                path: "/",
                host: badHost,
                origin: nil
            )
            let resp = await router.handle(req)
            XCTAssertEqual(resp.statusCode, 400, "Host con puerto inválido \(badHost) debe devolver 400.")
        }

        // Slice de Data con startIndex distinto de 0 en RemoteHTTPParser no debe fallar ni crashear.
        let body = #"{"commandId":"slice-1","action":"play"}"#
        let raw = Data(("XXXXXPOST /api/command HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)").utf8)
        let sliced = raw[5...]
        XCTAssertEqual(sliced.startIndex, 5)
        let parsed = RemoteHTTPParser.parse(buffer: sliced, maxHeaderBytes: 4_096, maxBodyBytes: 4_096)
        if case .complete(let req) = parsed {
            XCTAssertEqual(req.method, "POST")
            XCTAssertEqual(req.path, "/api/command")
            XCTAssertEqual(String(decoding: req.body, as: UTF8.self), body)
        } else {
            XCTFail("Se esperaba petición completa sobre slice de Data, recibido: \(parsed)")
        }

        XCTAssertTrue(bridge.recordedActions().isEmpty)
    }

    // MARK: - 12. Punto 3: Límite por IP, expulsión de conexión incompleta más antigua y plazo corto solo para recepción

    func testConnectionAdmissionLimitsPerAddressAndEvictsOldestIncomplete() {
        var table = RemoteConnectionAdmissionTable(maxConcurrentConnections: 16, maxConnectionsPerRemoteAddress: 4)

        // 1) Abrir 16 conexiones incompletas desde la misma IP: conserva como máximo 4 y expulsa la más antigua.
        var sameIPIDs: [UUID] = []
        for idx in 0..<16 {
            let id = UUID()
            sameIPIDs.append(id)
            let decision = table.admit(id: id, remoteAddress: "192.168.1.50")
            if idx < 4 {
                XCTAssertEqual(decision, .accepted(evictedIDs: []))
            } else {
                XCTAssertEqual(decision, .accepted(evictedIDs: [sameIPIDs[idx - 4]]))
            }
        }
        XCTAssertEqual(table.count, 4)

        // 2) Llenar el cupo global (16) con distintas IPs: la 17.ª expulsa la incompleta más antigua global.
        table.removeAll()
        var globalIDs: [UUID] = []
        for idx in 0..<16 {
            let id = UUID()
            globalIDs.append(id)
            let decision = table.admit(id: id, remoteAddress: "10.0.0.\(idx + 1)")
            XCTAssertEqual(decision, .accepted(evictedIDs: []))
        }
        XCTAssertEqual(table.count, 16)

        // Marcar la primera como ya procesando petición completa -> debe expulsar la segunda (la incompleta más antigua).
        table.markHandlingRequest(id: globalIDs[0])
        let newcomerID = UUID()
        let globalDecision = table.admit(id: newcomerID, remoteAddress: "10.0.0.99")
        XCTAssertEqual(globalDecision, .accepted(evictedIDs: [globalIDs[1]]))
        XCTAssertTrue(table.contains(globalIDs[0]), "Una conexión que ya está atendiendo petición completa no debe expulsarse.")
        XCTAssertFalse(table.contains(globalIDs[1]))
        XCTAssertTrue(table.contains(newcomerID))
        XCTAssertEqual(table.count, 16)

        // 3) Si TODAS las conexiones están atendiendo peticiones completas, entonces sí se rechaza la nueva.
        for id in globalIDs where table.contains(id) {
            table.markHandlingRequest(id: id)
        }
        table.markHandlingRequest(id: newcomerID)
        XCTAssertEqual(table.admit(id: UUID(), remoteAddress: "10.0.0.100"), .rejected)
    }

    func testLoopbackIdleConnectionsDoNotStarveClientsAndSlowEngineResponseCompletes() async throws {
        let bridge = MockRemoteBridge()
        let config = RemoteServerConfiguration(
            port: 0,
            bindLoopbackOnly: true,
            maxConcurrentConnections: 16,
            maxConnectionsPerRemoteAddress: 4,
            requestReceiveTimeoutSeconds: 0.35,
            connectionTimeoutSeconds: 3.0
        )
        let server = LocalRemoteServer(configuration: config, bridge: bridge)

        let startedStatus: RemoteServerStatusSnapshot
        do {
            startedStatus = try await server.start()
        } catch {
            throw XCTSkip("El aislamiento impidió abrir un puerto loopback TCP: \(error.localizedDescription)")
        }
        defer { server.stopSync() }

        let port = try XCTUnwrap(startedStatus.port)
        let pairingCode = try XCTUnwrap(startedStatus.pairingCode?.code)

        // Verificar que loopback esté permitido antes de lanzar la prueba de carga inactiva.
        do {
            let probe = try await sendRawTCP(port: port, payload: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            XCTAssertTrue(probe.hasPrefix("HTTP/1.1 200 OK\r\n"))
        } catch let nwError as NWError {
            if case .posix(let code) = nwError, code == .EPERM || code == .EACCES {
                throw XCTSkip("El aislamiento sin red bloqueó conexiones TCP en loopback (\(nwError)).")
            }
            throw nwError
        }

        // Abrir 16 conexiones inactivas que no envían nada.
        let idleQueue = DispatchQueue(label: "com.secuencias.test.idle-flood")
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)))
        var idleConnections: [NWConnection] = []
        for _ in 0..<16 {
            let conn = NWConnection(to: endpoint, using: .tcp)
            conn.start(queue: idleQueue)
            idleConnections.append(conn)
        }
        defer {
            for conn in idleConnections { conn.cancel() }
        }
        try? await Task.sleep(for: .milliseconds(80))

        // Una petición real entra y responde de inmediato (sin quedar bloqueada 5 s).
        let start = Date()
        let quickResp = try await sendRawTCP(port: port, payload: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(quickResp.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertLessThan(elapsed, 1.0, "Las conexiones inactivas no deben bloquear al cliente legítimo.")

        // Esperar más que requestReceiveTimeoutSeconds (0.35 s): las conexiones inactivas deben cerrarse solas.
        try? await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(server.statusSnapshot().activeConnectionCount, 0, "Las conexiones incompletas deben cerrarse tras el plazo corto.")

        // Vincular cliente y comprobar que una respuesta lenta del motor (0.6 s > 0.35 s de recepción) NO se corta por el plazo corto.
        let pairBody = #"{"code":"\#(pairingCode)","deviceName":"iPad Lento"}"#
        let pairRaw = try await sendRawTCP(
            port: port,
            payload: "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.utf8.count)\r\n\r\n\(pairBody)"
        )
        let pairDict = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(extractHTTPBody(from: pairRaw))) as? [String: Any])
        let token = try XCTUnwrap(pairDict["token"] as? String)

        bridge.artificialDelayNanoseconds = 600_000_000 // 0.6 s > 0.35 s (receive timeout), < 3.0 s (response timeout)
        let cmdBody = #"{"commandId":"slow-engine-1","action":"play"}"#
        let cmdRaw = try await sendRawTCP(
            port: port,
            payload: "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(cmdBody.utf8.count)\r\n\r\n\(cmdBody)"
        )
        XCTAssertTrue(cmdRaw.hasPrefix("HTTP/1.1 200 OK\r\n"), "El plazo corto de recepción no debe cortar la respuesta del motor.")
        XCTAssertEqual(bridge.recordedActions().count, 1)
    }

    // MARK: - 13. Punto 6, 7, 8 y 11: cancelSongSwitch, cliente web con timeouts/reintento/cola de buses y sin «Orden explícita»

    func testCancelSongSwitchCommandAndWebClientHardening() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        // Sin sesión: 401
        let unauthCancel = await router.handle(try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            bodyObject: ["commandId": "cancel-unauth", "action": "cancelSongSwitch"]
        ))
        XCTAssertEqual(unauthCancel.statusCode, 401)

        // Con sesión: ejecuta .cancelSongSwitch y deduplica al reintentar con el mismo commandId.
        let cancelReq = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: ["commandId": "cancel-1", "action": "cancelSongSwitch"]
        )
        let cancelResp1 = await router.handle(cancelReq)
        let cancelResp2 = await router.handle(cancelReq)
        XCTAssertEqual(cancelResp1.statusCode, 200)
        XCTAssertEqual(cancelResp2.statusCode, 200)
        XCTAssertEqual(bridge.recordedActions().count, 1)
        XCTAssertEqual(bridge.recordedActions().first?.action, .cancelSongSwitch)

        // Verificar HTML actualizado (puntos 4, 5, 6, 7, 8, 11 y F1–F5) sin recursos externos ni innerHTML.
        let html = RemoteWebClientHTML.document
        XCTAssertFalse(html.contains("Orden explícita"), "Punto 11: los botones no deben mostrar «Orden explícita».")
        XCTAssertFalse(html.contains("setBusVolume"), "F2: setBusVolume debe eliminarse del cliente web.")
        XCTAssertFalse(html.contains("busVolumeSection"), "F1: la sección de buses debe reemplazarse por pistas.")
        XCTAssertTrue(html.contains("AbortController"), "Punto 4: las peticiones deben usar AbortController.")
        XCTAssertTrue(html.contains("OFFLINE_THRESHOLD_MS = 3000"), "Punto 4: marcar Sin conexión a los 3 s.")
        XCTAssertTrue(html.contains("is-offline"), "Punto 4: atenuar controles sin conexión.")
        XCTAssertTrue(html.contains("renderSetlistInPlace"), "Punto 5: actualizar setlist sin destruir filas.")
        XCTAssertTrue(html.contains("stateSequence"), "Punto 5: ignorar respuestas de estado viejas.")
        XCTAssertTrue(html.contains("cancelSongSwitch"), "Punto 6: cancelar confirmación en servidor.")
        XCTAssertTrue(html.contains("attempt <= 2"), "Punto 7: reintentar una vez con el mismo commandId.")
        XCTAssertTrue(html.contains("drainFaderVolumeQueue"), "F4: enviar cambios de volumen uno por uno por pista/maestro.")
        XCTAssertTrue(html.contains("drainTrackMuteQueue"), "F2/F4: enviar cambios explícitos de silencio uno por uno.")
        XCTAssertTrue(html.contains("touch-action: pan-x pan-y"), "C: .mixer-tracks-scroll y M deben permitir desplazamiento vertical y horizontal.")
        XCTAssertTrue(html.contains("touch-action: pan-x;"), "C/F1: .fader-rail conserva touch-action: pan-x.")
        XCTAssertTrue(html.contains("touch-action: none"), "F1: mover fader maestro sin desplazar la página.")
        XCTAssertTrue(html.contains("_cancelPendingFaderGesture"), "F1: cancelar gesto pendiente de fader al desplazar la fila.")
        XCTAssertTrue(html.contains("_cancelPendingMuteGesture"), "C: un deslizamiento que empieza en M no debe silenciar.")
        XCTAssertTrue(html.contains("attachSwipeSafeMute"), "C: protección contra deslizamiento accidental en el botón M.")
        XCTAssertTrue(html.contains("window.addEventListener(\"scroll\", cancelPendingMixerRowGestures"), "C: cancelar gestos pendientes al desplazar la página verticalmente.")
        XCTAssertTrue(html.contains("e.preventDefault()"), "F1: impedir desplazamiento vertical de página al arrastrar fader.")
        XCTAssertTrue(html.contains("setTrackVolume"))
        XCTAssertTrue(html.contains("setTrackMuted"))
        XCTAssertTrue(html.contains("setMasterVolume"))
        XCTAssertTrue(html.contains("MAESTRO"))
    }

    // MARK: - 14. Punto 9: revokeAllSessions y apagado impiden ejecutar órdenes ya en curso

    func testRevokeAllSessionsRevokeOneAndShutdownPreventInFlightCommandExecution() async throws {
        // Caso A: revokeAllSessions mientras una orden está en curso antes de ejecutarse
        do {
            let bridge = MockRemoteBridge()
            let router = RemoteControlRouter(
                configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
                bridge: bridge,
                listeningPort: 8080
            )
            let code = router.regeneratePairingCode()
            let phone = try await pairClient(router: router, code: code.code)

            bridge.preExecutionHook = {
                await router.revokeAllSessions(invalidatePairingCode: false)
            }

            let resp = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                bodyObject: ["commandId": "inflight-revoke-all", "action": "play"]
            ))
            XCTAssertEqual(resp.statusCode, 401, "Una orden en curso cuya sesión se revocó debe devolver 401.")
            XCTAssertTrue(bridge.recordedActions().isEmpty, "La orden no debe ejecutarse tras revokeAllSessions.")
        }

        // Caso B: invalidateAllSync (apagado del servidor) mientras una orden está en curso
        do {
            let bridge = MockRemoteBridge()
            let router = RemoteControlRouter(
                configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
                bridge: bridge,
                listeningPort: 8080
            )
            let code = router.regeneratePairingCode()
            let phone = try await pairClient(router: router, code: code.code)

            bridge.preExecutionHook = {
                router.invalidateAllSync()
            }

            let resp = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: phone.token,
                bodyObject: ["commandId": "inflight-shutdown", "action": "play"]
            ))
            XCTAssertEqual(resp.statusCode, 401, "Una orden en curso durante el apagado debe devolver 401.")
            XCTAssertTrue(bridge.recordedActions().isEmpty, "La orden no debe ejecutarse al apagar.")
        }

        // Caso C: revocar solo sesión A bloquea la orden en curso de A pero permite a B
        do {
            let bridge = MockRemoteBridge()
            let router = RemoteControlRouter(
                configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
                bridge: bridge,
                listeningPort: 8080
            )
            let code = router.regeneratePairingCode()
            let phoneA = try await pairClient(router: router, code: code.code, deviceName: "A")
            let phoneB = try await pairClient(router: router, code: code.code, deviceName: "B")

            bridge.preExecutionHook = {
                await router.revokeSession(id: phoneA.sessionID)
            }

            let respA = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: phoneA.token,
                bodyObject: ["commandId": "inflight-revoke-a", "action": "play"]
            ))
            XCTAssertEqual(respA.statusCode, 401)
            XCTAssertTrue(bridge.recordedActions().isEmpty)

            bridge.preExecutionHook = nil
            let respB = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: phoneB.token,
                bodyObject: ["commandId": "ok-b", "action": "play"]
            ))
            XCTAssertEqual(respB.statusCode, 200)
            XCTAssertEqual(bridge.recordedActions().count, 1)
        }
    }

    // MARK: - 15. Punto 10: Límite de equipos vinculados y límite de órdenes en curso por sesión

    func testMaxPairedDevicesAndMaxInFlightCommandsPerSessionLimits() async throws {
        // 1) Límite de equipos vinculados (8 por defecto)
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(
                port: 8080,
                bindLoopbackOnly: true,
                maxPairedDevices: 8,
                maxInFlightCommandsPerSession: 2
            ),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()

        var pairedList: [(sessionID: UUID, token: String)] = []
        for idx in 1...8 {
            let p = try await pairClient(router: router, code: code.code, deviceName: "Equipo \(idx)")
            pairedList.append(p)
        }
        XCTAssertEqual(router.pairedDevices().count, 8)

        // El 9.º equipo se rechaza con 429 aunque el código sea correcto.
        let ninthReq = try makeJSONRequest(
            method: "POST",
            path: "/api/pair",
            bodyObject: ["code": code.code, "deviceName": "Equipo 9"]
        )
        let ninthResp = await router.handle(ninthReq)
        XCTAssertEqual(ninthResp.statusCode, 429)
        XCTAssertEqual(router.pairedDevices().count, 8)

        // Desvincular uno libera cupo para vincular otro.
        await router.revokeSession(id: pairedList[0].sessionID)
        XCTAssertEqual(router.pairedDevices().count, 7)
        let replacement = try await pairClient(router: router, code: code.code, deviceName: "Equipo Reemplazo")
        XCTAssertEqual(router.pairedDevices().count, 8)

        // 2) Límite de órdenes en curso por sesión (2)
        let phoneA = pairedList[1]
        let phoneB = replacement
        bridge.artificialDelayNanoseconds = 180_000_000 // 180 ms

        let reqA1 = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneA.token, bodyObject: ["commandId": "q-1", "action": "play"])
        let reqA2 = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneA.token, bodyObject: ["commandId": "q-2", "action": "pause"])
        let reqA3 = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneA.token, bodyObject: ["commandId": "q-3", "action": "returnToStart"])
        let reqADup = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneA.token, bodyObject: ["commandId": "q-1", "action": "play"])
        let reqB1 = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneB.token, bodyObject: ["commandId": "b-1", "action": "play"])

        async let rA1 = router.handle(reqA1)
        async let rA2 = router.handle(reqA2)
        // Breve espera para asegurar que q-1 y q-2 estén ya registradas en inFlightCommands.
        try? await Task.sleep(for: .milliseconds(30))

        async let rA3 = router.handle(reqA3)
        async let rADup = router.handle(reqADup)
        async let rB1 = router.handle(reqB1)

        let (res1, res2, res3, resDup, resB) = await (rA1, rA2, rA3, rADup, rB1)
        XCTAssertEqual(res1.statusCode, 200)
        XCTAssertEqual(res2.statusCode, 200)
        XCTAssertEqual(res3.statusCode, 429, "La 3.ª orden distinta simultánea de la misma sesión debe devolverse con 429.")
        XCTAssertEqual(resDup.statusCode, 200, "Un reintento con el mismo commandId en vuelo debe unirse en vez de contar como nueva orden.")
        XCTAssertEqual(resB.statusCode, 200, "Otra sesión distinta conserva su propio cupo de órdenes en curso.")

        // Al terminar las órdenes anteriores, la sesión A puede volver a enviar órdenes normalmente.
        bridge.artificialDelayNanoseconds = 0
        let reqAAfter = try makeJSONRequest(method: "POST", path: "/api/command", token: phoneA.token, bodyObject: ["commandId": "q-after", "action": "returnToStart"])
        let resAfter = await router.handle(reqAAfter)
        XCTAssertEqual(resAfter.statusCode, 200)
    }

    // MARK: - 16. Entrega 3B Parte 2 (F2/F3/F5): Validación estricta de setTrackVolume, setTrackMuted, setMasterVolume y tamaño compacto

    func testPerTrackAndMasterCommandValidationAndForbiddenActions() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code, deviceName: "iPad Mezcla")

        let songID = UUID()
        let trackID = UUID()

        // 1) Acciones prohibidas (F2/F3): setBusVolume quitada + gain/solo/salida/tipo/setlist/biblioteca/interfaz/liveMode
        let prohibited = [
            "setBusVolume",
            "setTrackGainDB",
            "setTrackGain",
            "setTrackSolo",
            "setTrackOutput",
            "setTrackCategory",
            "toggleTrackMuted",
            "toggleMute",
            "setLiveMode",
            "selectOutputDevice",
            "deleteSetlist",
            "importSong"
        ]
        for (i, act) in prohibited.enumerated() {
            let resp = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: paired.token,
                bodyObject: ["commandId": "prohib-\(i)", "action": act]
            ))
            XCTAssertEqual(resp.statusCode, 403, "La acción «\(act)» debe rechazarse con 403.")
        }

        // 2) IDs inválidos o faltantes -> 400
        let badIDPayloads: [[String: Any]] = [
            ["commandId": "bad-id-1", "action": "setTrackVolume", "trackId": trackID.uuidString, "volume": 0.5],
            ["commandId": "bad-id-2", "action": "setTrackVolume", "songId": "no-es-uuid", "trackId": trackID.uuidString, "volume": 0.5],
            ["commandId": "bad-id-3", "action": "setTrackVolume", "songId": songID.uuidString, "volume": 0.5],
            ["commandId": "bad-id-4", "action": "setTrackVolume", "songId": songID.uuidString, "trackId": "mal", "volume": 0.5],
            ["commandId": "bad-id-5", "action": "setTrackMuted", "trackId": trackID.uuidString, "muted": true],
            ["commandId": "bad-id-6", "action": "setTrackMuted", "songId": songID.uuidString, "trackId": "mal", "muted": true],
            ["commandId": "bad-id-7", "action": "setTrackMuted", "songId": songID.uuidString, "trackId": trackID.uuidString], // falta muted explícito
            ["commandId": "bad-id-8", "action": "setMasterVolume", "volume": 0.5],
            ["commandId": "bad-id-9", "action": "setMasterVolume", "songId": "mal", "volume": 0.5]
        ]
        for payload in badIDPayloads {
            let resp = await router.handle(try makeJSONRequest(
                method: "POST",
                path: "/api/command",
                token: paired.token,
                bodyObject: payload
            ))
            XCTAssertEqual(resp.statusCode, 400, "Payload inválido debe devolver 400: \(payload)")
        }

        // 3) Volúmenes fuera de rango o no finitos -> 400
        let rawBadVolumeBodies = [
            #"{"commandId":"vol-1","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":-0.01}"#,
            #"{"commandId":"vol-2","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":2.05}"#,
            #"{"commandId":"vol-3","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":1e40}"#,
            #"{"commandId":"vol-4","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":1e309}"#,
            #"{"commandId":"vol-5","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":NaN}"#,
            #"{"commandId":"vol-6","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":Infinity}"#,
            #"{"commandId":"vol-7","action":"setTrackVolume","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","volume":"0.5"}"#,
            #"{"commandId":"vol-8","action":"setMasterVolume","songId":"\#(songID.uuidString)","volume":-0.5}"#,
            #"{"commandId":"vol-9","action":"setMasterVolume","songId":"\#(songID.uuidString)","volume":2.5}"#,
            #"{"commandId":"vol-10","action":"setMasterVolume","songId":"\#(songID.uuidString)","volume":1e309}"#,
            #"{"commandId":"vol-11","action":"setMasterVolume","songId":"\#(songID.uuidString)","volume":-Infinity}"#,
            #"{"commandId":"mute-1","action":"setTrackMuted","songId":"\#(songID.uuidString)","trackId":"\#(trackID.uuidString)","muted":"true"}"#
        ]
        for rawJSON in rawBadVolumeBodies {
            let req = RemoteHTTPRequest(
                method: "POST",
                rawTarget: "/api/command",
                headers: [
                    "host": "127.0.0.1:8080",
                    "origin": "http://127.0.0.1:8080",
                    "authorization": "Bearer \(paired.token)",
                    "content-type": "application/json"
                ],
                body: Data(rawJSON.utf8),
                remoteAddress: "127.0.0.1"
            )
            let resp = await router.handle(req)
            XCTAssertEqual(resp.statusCode, 400, "Valor fuera de rango o no finito debe devolver 400: \(rawJSON)")
        }
        XCTAssertTrue(bridge.recordedActions().isEmpty, "Ninguna orden inválida debe llegar al puente.")

        // 4) Órdenes válidas (incluyendo límites 0.0 y +6 dB) y deduplicación por commandId
        let validTrackVol = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: [
                "commandId": "ok-tv-1",
                "action": "setTrackVolume",
                "songId": songID.uuidString,
                "trackId": trackID.uuidString,
                "volume": Double(MixerGainBounds.maximum)
            ]
        )
        let tvResp1 = await router.handle(validTrackVol)
        let tvResp2 = await router.handle(validTrackVol)
        XCTAssertEqual(tvResp1.statusCode, 200)
        XCTAssertEqual(tvResp2.statusCode, 200)

        let validMute = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: [
                "commandId": "ok-tm-1",
                "action": "setTrackMuted",
                "songId": songID.uuidString,
                "trackId": trackID.uuidString,
                "muted": true
            ]
        )
        let tmResp1 = await router.handle(validMute)
        let tmResp2 = await router.handle(validMute)
        XCTAssertEqual(tmResp1.statusCode, 200)
        XCTAssertEqual(tmResp2.statusCode, 200)

        let validMaster = try makeJSONRequest(
            method: "POST",
            path: "/api/command",
            token: paired.token,
            bodyObject: [
                "commandId": "ok-mv-1",
                "action": "setMasterVolume",
                "songId": songID.uuidString,
                "volume": 0.0
            ]
        )
        let mvResp1 = await router.handle(validMaster)
        let mvResp2 = await router.handle(validMaster)
        XCTAssertEqual(mvResp1.statusCode, 200)
        XCTAssertEqual(mvResp2.statusCode, 200)

        let recorded = bridge.recordedActions().map(\.action)
        XCTAssertEqual(recorded.count, 3, "Las órdenes repetidas con el mismo commandId solo deben ejecutarse una vez.")
        XCTAssertEqual(recorded[0], .setTrackVolume(songID: songID, trackID: trackID, volume: MixerGainBounds.maximum))
        XCTAssertEqual(recorded[1], .setTrackMuted(songID: songID, trackID: trackID, muted: true))
        XCTAssertEqual(recorded[2], .setMasterVolume(songID: songID, volume: 0.0))
    }

    func testRemoteStateSnapshotStaysCompactWith16And64Tracks() async throws {
        let bridge = MockRemoteBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let paired = try await pairClient(router: router, code: code.code)

        let tracks16: [RemoteTrackState] = {
            let categories = TrackCategory.allCases
            return (0..<16).map { idx in
                RemoteTrackState(
                    id: UUID(),
                    name: idx == 1 ? CueTrackSupport.displayName : "Pista \(idx + 1)",
                    category: idx == 1 ? .guide : categories[idx % categories.count],
                    volume: 0.85,
                    isMuted: idx % 7 == 0,
                    isCueTrack: idx == 1
                )
            }
        }()
        let tracks64: [RemoteTrackState] = {
            let categories = TrackCategory.allCases
            return (0..<64).map { idx in
                RemoteTrackState(
                    id: UUID(),
                    name: idx == 1 ? CueTrackSupport.displayName : "Pista \(idx + 1)",
                    category: idx == 1 ? .guide : categories[idx % categories.count],
                    volume: 0.85,
                    isMuted: idx % 7 == 0,
                    isCueTrack: idx == 1
                )
            }
        }()

        let songID = UUID()
        let setlist = (0..<8).map { i in
            RemoteSetlistItemSummary(
                id: UUID(),
                songID: i == 0 ? songID : UUID(),
                title: "Canción del Culto \(i + 1)",
                tempoBPM: 72,
                timeSignature: "4/4",
                musicalKey: "G",
                durationSeconds: 260,
                isCurrent: i == 0,
                isNext: i == 1
            )
        }

        bridge.snapshotProvider = { _ in
            RemoteStateSnapshot(
                stateSequence: 10,
                transportState: .playing,
                isPlaying: true,
                activeSetlistName: "Domingo",
                currentItemID: setlist[0].id,
                currentSongID: songID,
                currentSongTitle: "Canción del Culto 1",
                masterVolume: 0.95,
                setlistItems: setlist,
                tracks: tracks16
            )
        }
        let resp16 = await router.handle(try makeJSONRequest(method: "GET", path: "/api/state", token: paired.token))
        XCTAssertEqual(resp16.statusCode, 200)
        XCTAssertLessThan(resp16.body.count, 6_144, "El estado con 16 pistas debe seguir siendo pequeño (< 6 KB), actual: \(resp16.body.count) bytes.")

        bridge.snapshotProvider = { _ in
            RemoteStateSnapshot(
                stateSequence: 11,
                transportState: .playing,
                isPlaying: true,
                activeSetlistName: "Domingo",
                currentItemID: setlist[0].id,
                currentSongID: songID,
                currentSongTitle: "Canción del Culto 1",
                masterVolume: 0.95,
                setlistItems: setlist,
                tracks: tracks64
            )
        }
        let resp64 = await router.handle(try makeJSONRequest(method: "GET", path: "/api/state", token: paired.token))
        XCTAssertEqual(resp64.statusCode, 200)
        XCTAssertLessThan(resp64.body.count, 16_384, "El estado con 64 pistas debe seguir siendo pequeño (< 16 KB), actual: \(resp64.body.count) bytes.")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded64 = try decoder.decode(RemoteStateSnapshot.self, from: resp64.body)
        XCTAssertEqual(decoded64.tracks.count, 64)
        XCTAssertEqual(decoded64.currentSongID, songID)
        XCTAssertEqual(decoded64.masterVolume, 0.95, accuracy: 1e-5)
    }
}
