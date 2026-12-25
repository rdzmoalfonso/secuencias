import Foundation

/// Enrutador HTTP, autenticación, seguridad e idempotencia del control remoto (R6 / A8).
/// Funciona de forma determinista y sin red para pruebas unitarias, y es invocado por `LocalRemoteServer`.
public final class RemoteControlRouter: @unchecked Sendable {
    private struct SessionRecord {
        let id: UUID
        let token: String
        let deviceName: String
        let pairedAt: Date
        var lastSeenAt: Date
        let remoteAddress: String?

        var publicDevice: RemotePairedDevice {
            RemotePairedDevice(
                id: id,
                deviceName: deviceName,
                pairedAt: pairedAt,
                lastSeenAt: lastSeenAt,
                remoteAddress: remoteAddress
            )
        }
    }

    private struct CommandCacheKey: Hashable {
        let sessionID: UUID
        let commandID: String
    }

    private struct CachedCommandEntry {
        let response: RemoteCommandResponse
        let storedAt: Date
    }

    private enum CommandTaskResult: Sendable {
        case completed(RemoteCommandResponse)
        case unauthorized
    }

    private let lock = NSLock()
    public let configuration: RemoteServerConfiguration
    private weak var bridge: (any RemoteControlBridge)?
    private let clock: @Sendable () -> Date

    private var listeningPort: UInt16?
    private var allowedHosts: Set<String>
    private var pairingCode: RemotePairingCode?
    private var sessions: [SessionRecord] = []
    private var completedCommands: [CommandCacheKey: CachedCommandEntry] = [:]
    private var inFlightCommands: [CommandCacheKey: Task<CommandTaskResult, Never>] = [:]
    private var activeBridgeCommandCounter: Int = 0
    private var onStateDidChangeHandler: (@Sendable () -> Void)?

    public init(
        configuration: RemoteServerConfiguration = RemoteServerConfiguration(),
        bridge: (any RemoteControlBridge)?,
        listeningPort: UInt16? = nil,
        allowedHosts: Set<String>? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.bridge = bridge
        self.listeningPort = listeningPort
        self.clock = clock
        self.allowedHosts = Self.buildAllowedHosts(
            configuration: configuration,
            explicitAllowedHosts: allowedHosts
        )
    }

    public var onStateDidChange: (@Sendable () -> Void)? {
        get { lock.withLock { onStateDidChangeHandler } }
        set { lock.withLock { onStateDidChangeHandler = newValue } }
    }

    // MARK: - Gestión del ciclo de vida, códigos y sesiones

    /// Actualiza el puerto de escucha real y refresca hosts permitidos.
    public func configureNetworkContext(port: UInt16?, discoveredAddresses: RemoteNetworkAddresses.DiscoveredAddresses? = nil) {
        lock.withLock {
            self.listeningPort = port
            var hosts = Set<String>(["localhost", "127.0.0.1", "::1"])
            hosts.formUnion(configuration.additionalAllowedHosts)
            if !configuration.bindLoopbackOnly {
                let discovered = discoveredAddresses ?? RemoteNetworkAddresses.discover()
                for ip in discovered.lanIPv4 {
                    hosts.insert(ip.lowercased())
                }
                if let localHost = discovered.localHostname, !localHost.isEmpty {
                    hosts.insert(localHost.lowercased())
                    if !localHost.hasSuffix(".local") {
                        hosts.insert("\(localHost.lowercased()).local")
                    }
                }
            }
            self.allowedHosts = hosts
        }
    }

    /// Genera un nuevo código criptográfico de vinculación con vencimiento e intentos en cero.
    @discardableResult
    public func regeneratePairingCode() -> RemotePairingCode {
        let now = clock()
        let fresh = RemotePairingCode(
            code: RemoteCrypto.generatePairingCode(digits: 6),
            createdAt: now,
            expiresAt: now.addingTimeInterval(configuration.pairingCodeTTLSeconds),
            failedAttempts: 0,
            maxAttempts: configuration.maxFailedPairingAttempts
        )
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            self.pairingCode = fresh
            return self.onStateDidChangeHandler
        }
        callback?()
        return fresh
    }

    /// Devuelve el código actual de vinculación (si existe).
    public func currentPairingCode() -> RemotePairingCode? {
        lock.withLock { pairingCode }
    }

    /// Lista los equipos actualmente vinculados (sin tokens secretos).
    public func pairedDevices() -> [RemotePairedDevice] {
        lock.withLock {
            sessions.map(\.publicDevice).sorted { $0.pairedAt < $1.pairedAt }
        }
    }

    /// Indica de forma segura para hilos si una sesión sigue activa y no ha sido revocada.
    public func isSessionActive(_ sessionID: UUID) -> Bool {
        lock.withLock {
            sessions.contains(where: { $0.id == sessionID })
        }
    }

    /// Número de órdenes actualmente despachadas hacia el puente (`RemoteControlBridge`).
    public var activeBridgeCommandCount: Int {
        lock.withLock { activeBridgeCommandCounter }
    }

    /// Revoca una sesión vinculada específica de forma síncrona sin ceder el actor del llamador.
    @discardableResult
    public func revokeSessionSync(id: UUID) -> Bool {
        let (removed, tasksToCancel, callback) = lock.withLock { () -> (Bool, [Task<CommandTaskResult, Never>], (@Sendable () -> Void)?) in
            let before = sessions.count
            sessions.removeAll { $0.id == id }
            completedCommands = completedCommands.filter { $0.key.sessionID != id }
            var cancelled: [Task<CommandTaskResult, Never>] = []
            for (key, task) in inFlightCommands where key.sessionID == id {
                cancelled.append(task)
            }
            inFlightCommands = inFlightCommands.filter { $0.key.sessionID != id }
            return (sessions.count != before, cancelled, onStateDidChangeHandler)
        }
        for task in tasksToCancel {
            task.cancel()
        }
        if removed {
            callback?()
        }
        return removed
    }

    /// Revoca una sesión vinculada específica desde la Mac.
    /// Hereda el aislamiento del llamador para invalidar la sesión de forma síncrona antes de ceder el actor.
    public func revokeSession(
        id: UUID,
        isolation: isolated (any Actor)? = #isolation
    ) async {
        let removed = revokeSessionSync(id: id)
        if removed {
            await bridge?.clearPendingConfirmation(forSession: id)
        }
    }

    /// Revoca todas las sesiones activas de forma síncrona sin ceder el actor del llamador.
    public func revokeAllSessionsSync(invalidatePairingCode: Bool = false) {
        let (tasksToCancel, callback) = lock.withLock { () -> ([Task<CommandTaskResult, Never>], (@Sendable () -> Void)?) in
            sessions.removeAll()
            completedCommands.removeAll()
            let cancelled = Array(inFlightCommands.values)
            inFlightCommands.removeAll()
            if invalidatePairingCode {
                pairingCode = nil
            }
            return (cancelled, onStateDidChangeHandler)
        }
        for task in tasksToCancel {
            task.cancel()
        }
        callback?()
    }

    /// Revoca todas las sesiones activas y opcionalmente invalida el código de vinculación.
    /// Hereda el aislamiento del llamador para revocar las sesiones de forma síncrona antes de ceder el actor.
    public func revokeAllSessions(
        invalidatePairingCode: Bool = false,
        isolation: isolated (any Actor)? = #isolation
    ) async {
        revokeAllSessionsSync(invalidatePairingCode: invalidatePairingCode)
        await bridge?.clearAllPendingConfirmations()
    }

    /// Limpieza síncrona para apagado inmediato del servidor o cierre de la app.
    public func invalidateAllSync() {
        let (tasksToCancel, callback) = lock.withLock { () -> ([Task<CommandTaskResult, Never>], (@Sendable () -> Void)?) in
            sessions.removeAll()
            completedCommands.removeAll()
            let cancelled = Array(inFlightCommands.values)
            inFlightCommands.removeAll()
            pairingCode = nil
            listeningPort = nil
            return (cancelled, onStateDidChangeHandler)
        }
        for task in tasksToCancel {
            task.cancel()
        }
        callback?()
    }

    // MARK: - Enrutamiento de peticiones HTTP

    /// Procesa una petición HTTP completa aplicando validación de `Host`/`Origin`, autenticación e idempotencia.
    public func handle(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        // 1. Validar Host, Origin y Sec-Fetch-Site contra DNS rebinding y peticiones desde otros sitios.
        if let securityError = validateHostAndOrigin(request) {
            return securityError
        }

        // 2. Despacho por ruta y método.
        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            return RemoteHTTPResponse.html(RemoteWebClientHTML.document)

        case ("POST", "/api/pair"):
            return handlePairRequest(request)

        case ("GET", "/api/state"):
            return await handleStateRequest(request)

        case ("POST", "/api/command"):
            return await handleCommandRequest(request)

        case ("POST", "/api/unpair"):
            return await handleUnpairRequest(request)

        case (_, "/"), (_, "/index.html"), (_, "/api/pair"), (_, "/api/state"), (_, "/api/command"), (_, "/api/unpair"):
            return .error(
                statusCode: 405,
                reasonPhrase: "Method Not Allowed",
                code: "method_not_allowed",
                messageES: "Método HTTP no permitido para esta ruta."
            )

        default:
            return .error(
                statusCode: 404,
                reasonPhrase: "Not Found",
                code: "not_found",
                messageES: "Recurso no encontrado."
            )
        }
    }

    // MARK: - Seguridad Host / Origin

    private func validateHostAndOrigin(_ request: RemoteHTTPRequest) -> RemoteHTTPResponse? {
        guard let rawHost = request.header("host")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "missing_host",
                messageES: "Falta la cabecera Host obligatoria."
            )
        }

        guard let parsedHost = parseHostHeader(rawHost) else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "invalid_host",
                messageES: "Cabecera Host no válida."
            )
        }

        let (currentAllowedHosts, currentPort) = lock.withLock { (allowedHosts, listeningPort) }

        guard currentAllowedHosts.contains(parsedHost.hostname) else {
            return .error(
                statusCode: 403,
                reasonPhrase: "Forbidden",
                code: "forbidden_host",
                messageES: "Acceso rechazado: el host solicitado no pertenece a esta Mac."
            )
        }

        if let expectedPort = currentPort, expectedPort > 0 {
            if let specifiedPort = parsedHost.port {
                if specifiedPort != expectedPort {
                    return .error(
                        statusCode: 403,
                        reasonPhrase: "Forbidden",
                        code: "forbidden_port",
                        messageES: "Acceso rechazado: el puerto de la cabecera Host no coincide."
                    )
                }
            } else if expectedPort != 80 {
                return .error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "forbidden_port",
                    messageES: "Acceso rechazado: falta el puerto del servidor en la cabecera Host."
                )
            }
        }

        // Bloquear explícitamente peticiones cross-site reportadas por el navegador.
        if let fetchSite = request.header("sec-fetch-site")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !fetchSite.isEmpty,
           fetchSite != "same-origin" && fetchSite != "none" {
            return .error(
                statusCode: 403,
                reasonPhrase: "Forbidden",
                code: "cross_site_forbidden",
                messageES: "Se rechazó una petición de origen externo."
            )
        }

        // Validar cabecera Origin siempre que esté presente (en particular en todas las peticiones POST de navegador).
        if let rawOrigin = request.header("origin")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOrigin.isEmpty {
            guard let parsedOrigin = parseOriginHeader(rawOrigin) else {
                return .error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "forbidden_origin",
                    messageES: "Se rechazó una petición con origen no autorizado."
                )
            }

            let originPort = parsedOrigin.port ?? 80
            let hostPort = parsedHost.port ?? 80

            guard parsedOrigin.hostname == parsedHost.hostname && originPort == hostPort else {
                return .error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "forbidden_origin",
                    messageES: "El origen de la petición no coincide con el servidor local."
                )
            }
        }

        return nil
    }

    private func parseOriginHeader(_ rawOrigin: String) -> (hostname: String, port: UInt16?)? {
        guard rawOrigin.lowercased() != "null" else {
            return nil
        }
        let schemePrefix = "http://"
        guard rawOrigin.count > schemePrefix.count,
              rawOrigin.prefix(schemePrefix.count).lowercased() == schemePrefix else {
            return nil
        }
        let authority = String(rawOrigin.dropFirst(schemePrefix.count))
        guard let parsedAuthority = parseHostHeader(authority) else {
            return nil
        }
        guard let originURL = URL(string: rawOrigin),
              let scheme = originURL.scheme?.lowercased(),
              scheme == "http",
              originURL.host != nil,
              originURL.user == nil,
              originURL.password == nil,
              originURL.path.isEmpty,
              originURL.query == nil,
              originURL.fragment == nil else {
            return nil
        }
        if let rawPort = originURL.port {
            guard let safePort = UInt16(exactly: rawPort), safePort > 0, safePort == parsedAuthority.port else {
                return nil
            }
        }
        return parsedAuthority
    }

    private func parseHostHeader(_ raw: String) -> (hostname: String, port: UInt16?)? {
        guard !raw.isEmpty,
              !raw.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "?" || $0 == "#" || $0 == "\\" }) else {
            return nil
        }

        if raw.hasPrefix("[") {
            guard let closeIdx = raw.firstIndex(of: "]") else { return nil }
            let hostStart = raw.index(after: raw.startIndex)
            guard hostStart < closeIdx else { return nil }
            let host = String(raw[hostStart..<closeIdx]).lowercased()
            guard !host.isEmpty else { return nil }
            let remainder = raw[raw.index(after: closeIdx)...]
            if remainder.isEmpty {
                return (host, nil)
            }
            guard remainder.hasPrefix(":"), let port = UInt16(remainder.dropFirst()), port > 0 else {
                return nil
            }
            return (host, port)
        }

        let colonParts = raw.split(separator: ":", omittingEmptySubsequences: false)
        if colonParts.count == 1 {
            let host = String(colonParts[0]).lowercased()
            return host.isEmpty ? nil : (host, nil)
        } else if colonParts.count == 2 {
            let host = String(colonParts[0]).lowercased()
            guard !host.isEmpty, let port = UInt16(colonParts[1]), port > 0 else {
                return nil
            }
            return (host, port)
        }
        return nil
    }

    private static func buildAllowedHosts(
        configuration: RemoteServerConfiguration,
        explicitAllowedHosts: Set<String>?
    ) -> Set<String> {
        var hosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
        hosts.formUnion(configuration.additionalAllowedHosts)
        if let explicitAllowedHosts {
            for host in explicitAllowedHosts {
                hosts.insert(host.lowercased())
            }
        } else if !configuration.bindLoopbackOnly {
            let discovered = RemoteNetworkAddresses.discover()
            for ip in discovered.lanIPv4 {
                hosts.insert(ip.lowercased())
            }
            if let localHost = discovered.localHostname, !localHost.isEmpty {
                hosts.insert(localHost.lowercased())
                if !localHost.hasSuffix(".local") {
                    hosts.insert("\(localHost.lowercased()).local")
                }
            }
        }
        return hosts
    }

    // MARK: - Vinculación (/api/pair)

    private func handlePairRequest(_ request: RemoteHTTPRequest) -> RemoteHTTPResponse {
        struct PairRequestBody: Decodable {
            let code: String
            let deviceName: String?
        }
        struct PairResponseBody: Encodable {
            let sessionId: UUID
            let token: String
            let deviceName: String
        }

        guard let payload = try? JSONDecoder().decode(PairRequestBody.self, from: request.body) else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "invalid_json",
                messageES: "Formato de solicitud de vinculación no válido."
            )
        }

        let submittedCode = payload.code.filter { !$0.isWhitespace }
        guard !submittedCode.isEmpty, submittedCode.count <= 16 else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "invalid_code_format",
                messageES: "Ingresa el código de vinculación mostrado en la Mac."
            )
        }

        let sanitizedName = sanitizeDeviceName(payload.deviceName)
        let now = clock()

        enum PairOutcome {
            case success(SessionRecord, (@Sendable () -> Void)?)
            case noActiveCode
            case expired
            case lockedOut
            case maxDevicesReached(limit: Int)
            case wrongCode(remainingAttempts: Int, lockedNow: Bool, (@Sendable () -> Void)?)
        }

        let outcome: PairOutcome = lock.withLock {
            guard let currentCode = pairingCode else {
                return .noActiveCode
            }
            if currentCode.isLockedOut {
                return .lockedOut
            }
            if currentCode.isExpired(at: now) {
                return .expired
            }

            if RemoteCrypto.constantTimeEquals(currentCode.code, submittedCode) {
                if sessions.count >= configuration.maxPairedDevices {
                    return .maxDevicesReached(limit: configuration.maxPairedDevices)
                }
                // Reiniciar intentos fallidos al acertar y crear una sesión con token criptográfico largo.
                pairingCode = RemotePairingCode(
                    code: currentCode.code,
                    createdAt: currentCode.createdAt,
                    expiresAt: currentCode.expiresAt,
                    failedAttempts: 0,
                    maxAttempts: currentCode.maxAttempts
                )
                let session = SessionRecord(
                    id: UUID(),
                    token: RemoteCrypto.generateSessionToken(byteCount: 32),
                    deviceName: sanitizedName,
                    pairedAt: now,
                    lastSeenAt: now,
                    remoteAddress: request.remoteAddress
                )
                sessions.append(session)
                return .success(session, onStateDidChangeHandler)
            } else {
                let updatedAttempts = currentCode.failedAttempts + 1
                let updatedCode = RemotePairingCode(
                    code: currentCode.code,
                    createdAt: currentCode.createdAt,
                    expiresAt: currentCode.expiresAt,
                    failedAttempts: updatedAttempts,
                    maxAttempts: currentCode.maxAttempts
                )
                pairingCode = updatedCode
                return .wrongCode(
                    remainingAttempts: updatedCode.remainingAttempts,
                    lockedNow: updatedCode.isLockedOut,
                    onStateDidChangeHandler
                )
            }
        }

        switch outcome {
        case .success(let session, let callback):
            callback?()
            return .json(
                statusCode: 200,
                reasonPhrase: "OK",
                payload: PairResponseBody(
                    sessionId: session.id,
                    token: session.token,
                    deviceName: session.deviceName
                )
            )
        case .noActiveCode:
            return .error(
                statusCode: 403,
                reasonPhrase: "Forbidden",
                code: "pairing_unavailable",
                messageES: "No hay un código de vinculación activo en la Mac."
            )
        case .expired:
            return .error(
                statusCode: 401,
                reasonPhrase: "Unauthorized",
                code: "pairing_code_expired",
                messageES: "El código de vinculación venció. Genera un nuevo código en la Mac."
            )
        case .lockedOut:
            return .error(
                statusCode: 429,
                reasonPhrase: "Too Many Requests",
                code: "pairing_locked_out",
                messageES: "Demasiados intentos fallidos. Genera un código nuevo en la Mac."
            )
        case .maxDevicesReached(let limit):
            return .error(
                statusCode: 429,
                reasonPhrase: "Too Many Requests",
                code: "max_paired_devices_reached",
                messageES: "Se alcanzó el límite máximo de \(limit) equipos vinculados. Desvincula alguno en la Mac."
            )
        case .wrongCode(let remaining, let lockedNow, let callback):
            callback?()
            if lockedNow {
                return .error(
                    statusCode: 429,
                    reasonPhrase: "Too Many Requests",
                    code: "pairing_locked_out",
                    messageES: "Demasiados intentos fallidos. El código fue bloqueado; genera uno nuevo en la Mac."
                )
            }
            return .error(
                statusCode: 401,
                reasonPhrase: "Unauthorized",
                code: "invalid_pairing_code",
                messageES: "Código incorrecto. Intentos restantes: \(remaining)."
            )
        }
    }

    // MARK: - Autenticación de sesión (A8)

    private func authenticateSession(from request: RemoteHTTPRequest) -> UUID? {
        guard let authHeader = request.header("authorization") else {
            return nil
        }
        let prefix = "Bearer "
        guard authHeader.hasPrefix(prefix) else {
            return nil
        }
        let token = String(authHeader.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return nil
        }

        let now = clock()
        return lock.withLock {
            var matchedIndex: Int?
            for index in sessions.indices {
                if RemoteCrypto.constantTimeEquals(sessions[index].token, token) {
                    matchedIndex = index
                }
            }
            guard let idx = matchedIndex else {
                return nil
            }
            sessions[idx].lastSeenAt = now
            return sessions[idx].id
        }
    }

    private func unauthorizedResponse() -> RemoteHTTPResponse {
        .error(
            statusCode: 401,
            reasonPhrase: "Unauthorized",
            code: "unauthorized",
            messageES: "Sesión no vinculada o revocada. Vincula este equipo con el código de la Mac."
        )
    }

    // MARK: - Estado (/api/state)

    private func handleStateRequest(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let sessionID = authenticateSession(from: request) else {
            return unauthorizedResponse()
        }
        guard let bridge else {
            return .error(
                statusCode: 503,
                reasonPhrase: "Service Unavailable",
                code: "bridge_unavailable",
                messageES: "La sesión principal de Secuencias no está disponible."
            )
        }
        let state = await bridge.remoteStateSnapshot(forSession: sessionID)
        guard isSessionActive(sessionID) else {
            return unauthorizedResponse()
        }
        return .json(statusCode: 200, reasonPhrase: "OK", payload: state)
    }

    // MARK: - Desvincular (/api/unpair)

    private func handleUnpairRequest(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard let sessionID = authenticateSession(from: request) else {
            return unauthorizedResponse()
        }
        await revokeSession(id: sessionID)
        struct UnpairOK: Encodable { let ok: Bool }
        return .json(statusCode: 200, reasonPhrase: "OK", payload: UnpairOK(ok: true))
    }

    // MARK: - Órdenes con idempotencia (/api/command)

    private func handleCommandRequest(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        // A8: Ningún cliente sin sesión vinculada puede ejecutar órdenes.
        guard let sessionID = authenticateSession(from: request) else {
            return unauthorizedResponse()
        }
        guard let bridge else {
            return .error(
                statusCode: 503,
                reasonPhrase: "Service Unavailable",
                code: "bridge_unavailable",
                messageES: "La sesión principal de Secuencias no está disponible."
            )
        }

        let parsed: (commandID: String, action: RemoteCommandAction)
        switch parseCommandBody(request.body) {
        case .success(let value):
            parsed = value
        case .failure(let errorResponse):
            return errorResponse
        }

        let cacheKey = CommandCacheKey(sessionID: sessionID, commandID: parsed.commandID)
        let now = clock()

        enum DispatchPlan {
            case cached(RemoteCommandResponse)
            case joinInFlight(Task<CommandTaskResult, Never>)
            case executeNew(Task<CommandTaskResult, Never>)
            case tooManyInFlight
            case unauthorized
        }

        let plan: DispatchPlan = lock.withLock {
            guard sessions.contains(where: { $0.id == sessionID }) else {
                return .unauthorized
            }
            pruneExpiredCommandCacheLocked(now: now)

            if let cached = completedCommands[cacheKey] {
                return .cached(cached.response)
            }
            if let existingTask = inFlightCommands[cacheKey] {
                return .joinInFlight(existingTask)
            }

            let sessionInFlightCount = inFlightCommands.keys.reduce(0) { count, key in
                count + (key.sessionID == sessionID ? 1 : 0)
            }
            if sessionInFlightCount >= configuration.maxInFlightCommandsPerSession {
                return .tooManyInFlight
            }

            let commandID = parsed.commandID
            let action = parsed.action
            let task = Task<CommandTaskResult, Never> { [weak self] in
                defer {
                    self?.lock.withLock {
                        _ = self?.inFlightCommands.removeValue(forKey: cacheKey)
                    }
                }

                guard !Task.isCancelled, let self, self.isSessionActive(sessionID) else {
                    return .unauthorized
                }

                self.lock.withLock { self.activeBridgeCommandCounter += 1 }
                defer {
                    self.lock.withLock { self.activeBridgeCommandCounter = max(0, self.activeBridgeCommandCounter - 1) }
                }

                let outcome = await bridge.executeRemoteCommand(
                    action,
                    sessionID: sessionID,
                    isSessionStillValid: { [weak self] in
                        guard let self else { return false }
                        return self.isSessionActive(sessionID)
                    }
                )

                if case .unauthorized = outcome {
                    return .unauthorized
                }
                guard !Task.isCancelled, self.isSessionActive(sessionID) else {
                    return .unauthorized
                }

                let freshState = await bridge.remoteStateSnapshot(forSession: sessionID)
                guard !Task.isCancelled, self.isSessionActive(sessionID) else {
                    return .unauthorized
                }

                let response: RemoteCommandResponse
                switch outcome {
                case .executed(let messageES):
                    response = RemoteCommandResponse(
                        commandID: commandID,
                        status: "ok",
                        deduplicated: false,
                        message: messageES,
                        pendingSongSwitch: freshState.pendingSongSwitch,
                        state: freshState
                    )
                case .confirmationRequired(let pending, let messageES):
                    response = RemoteCommandResponse(
                        commandID: commandID,
                        status: "confirmation_required",
                        deduplicated: false,
                        message: messageES,
                        pendingSongSwitch: pending,
                        state: freshState
                    )
                case .rejected(let messageES):
                    response = RemoteCommandResponse(
                        commandID: commandID,
                        status: "rejected",
                        deduplicated: false,
                        message: messageES,
                        pendingSongSwitch: freshState.pendingSongSwitch,
                        state: freshState
                    )
                case .unauthorized:
                    return .unauthorized
                }

                let completionTime = self.clock()
                let stillActive = self.lock.withLock { () -> Bool in
                    guard self.sessions.contains(where: { $0.id == sessionID }) else {
                        return false
                    }
                    self.completedCommands[cacheKey] = CachedCommandEntry(
                        response: response,
                        storedAt: completionTime
                    )
                    self.enforceCommandCacheLimitLocked()
                    return true
                }
                return stillActive ? .completed(response) : .unauthorized
            }
            inFlightCommands[cacheKey] = task
            return .executeNew(task)
        }

        switch plan {
        case .unauthorized:
            return unauthorizedResponse()

        case .tooManyInFlight:
            return .error(
                statusCode: 429,
                reasonPhrase: "Too Many Requests",
                code: "too_many_in_flight_commands",
                messageES: "Hay demasiadas órdenes en curso para este equipo. Espera un momento e intenta de nuevo."
            )

        case .cached(let cached):
            let freshState = await bridge.remoteStateSnapshot(forSession: sessionID)
            guard isSessionActive(sessionID) else {
                return unauthorizedResponse()
            }
            let dedupResponse = RemoteCommandResponse(
                commandID: cached.commandID,
                status: cached.status,
                deduplicated: true,
                message: cached.message,
                pendingSongSwitch: cached.pendingSongSwitch,
                state: freshState
            )
            return .json(statusCode: 200, reasonPhrase: "OK", payload: dedupResponse)

        case .joinInFlight(let task):
            switch await task.value {
            case .unauthorized:
                return unauthorizedResponse()
            case .completed(let result):
                guard isSessionActive(sessionID) else {
                    return unauthorizedResponse()
                }
                let dedupResponse = RemoteCommandResponse(
                    commandID: result.commandID,
                    status: result.status,
                    deduplicated: true,
                    message: result.message,
                    pendingSongSwitch: result.pendingSongSwitch,
                    state: result.state
                )
                return .json(statusCode: 200, reasonPhrase: "OK", payload: dedupResponse)
            }

        case .executeNew(let task):
            switch await task.value {
            case .unauthorized:
                return unauthorizedResponse()
            case .completed(let result):
                guard isSessionActive(sessionID) else {
                    return unauthorizedResponse()
                }
                return .json(statusCode: 200, reasonPhrase: "OK", payload: result)
            }
        }
    }

    private enum CommandParseResult {
        case success((commandID: String, action: RemoteCommandAction))
        case failure(RemoteHTTPResponse)
    }

    private func parseCommandBody(_ data: Data) -> CommandParseResult {
        struct RawCommandBody: Decodable {
            let commandId: String?
            let action: String?
            let active: Bool?
            let itemId: String?
            let confirmationToken: String?
            let songId: String?
            let trackId: String?
            let volume: Double?
            let muted: Bool?
        }

        guard let raw = try? JSONDecoder().decode(RawCommandBody.self, from: data) else {
            return .failure(.error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "invalid_json",
                messageES: "Cuerpo JSON de orden no válido."
            ))
        }

        guard let rawCommandID = raw.commandId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommandID.isEmpty,
              rawCommandID.count <= 128 else {
            return .failure(.error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "missing_command_id",
                messageES: "Cada orden requiere un identificador único (commandId)."
            ))
        }

        guard let actionName = raw.action?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actionName.isEmpty else {
            return .failure(.error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "missing_action",
                messageES: "Falta la acción a ejecutar."
            ))
        }

        let maxAllowedVolume = Double(MixerGainBounds.maximum) + 1e-4

        switch actionName {
        case "play":
            return .success((rawCommandID, .play))

        case "pause":
            return .success((rawCommandID, .pause))

        case "returnToStart":
            return .success((rawCommandID, .returnToStart))

        case "setMusicalFade":
            guard let active = raw.active else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "missing_fade_state",
                    messageES: "La orden de fade debe indicar explícitamente el estado deseado (active: true o false)."
                ))
            }
            return .success((rawCommandID, .setMusicalFade(active: active)))

        case "selectSong":
            guard let itemIdText = raw.itemId, let itemUUID = UUID(uuidString: itemIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_item_id",
                    messageES: "Identificador de canción del setlist no válido."
                ))
            }
            let token = raw.confirmationToken?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .success((rawCommandID, .selectSong(itemID: itemUUID, confirmationToken: token?.isEmpty == true ? nil : token)))

        case "cancelSongSwitch":
            return .success((rawCommandID, .cancelSongSwitch))

        case "setTrackVolume":
            guard let songIdText = raw.songId, let songUUID = UUID(uuidString: songIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_song_id",
                    messageES: "Identificador de canción (songId) no válido."
                ))
            }
            guard let trackIdText = raw.trackId, let trackUUID = UUID(uuidString: trackIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_track_id",
                    messageES: "Identificador de pista (trackId) no válido."
                ))
            }
            guard let rawVolume = raw.volume,
                  rawVolume.isFinite,
                  rawVolume >= Double(MixerGainBounds.minimum),
                  rawVolume <= maxAllowedVolume else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_volume",
                    messageES: "El volumen de pista debe ser un número finito entre 0 (-∞ dB) y +6 dB."
                ))
            }
            let clampedVolume = MixerGainBounds.clamp(Float(rawVolume))
            return .success((rawCommandID, .setTrackVolume(songID: songUUID, trackID: trackUUID, volume: clampedVolume)))

        case "setTrackMuted":
            guard let songIdText = raw.songId, let songUUID = UUID(uuidString: songIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_song_id",
                    messageES: "Identificador de canción (songId) no válido."
                ))
            }
            guard let trackIdText = raw.trackId, let trackUUID = UUID(uuidString: trackIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_track_id",
                    messageES: "Identificador de pista (trackId) no válido."
                ))
            }
            guard let muted = raw.muted else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "missing_muted_state",
                    messageES: "La orden de silencio debe indicar explícitamente el estado deseado (muted: true o false)."
                ))
            }
            return .success((rawCommandID, .setTrackMuted(songID: songUUID, trackID: trackUUID, muted: muted)))

        case "setMasterVolume":
            guard let songIdText = raw.songId, let songUUID = UUID(uuidString: songIdText) else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_song_id",
                    messageES: "Identificador de canción (songId) no válido."
                ))
            }
            guard let rawVolume = raw.volume,
                  rawVolume.isFinite,
                  rawVolume >= Double(MixerGainBounds.minimum),
                  rawVolume <= maxAllowedVolume else {
                return .failure(.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_volume",
                    messageES: "El volumen maestro debe ser un número finito entre 0 (-∞ dB) y +6 dB."
                ))
            }
            let clampedVolume = MixerGainBounds.clamp(Float(rawVolume))
            return .success((rawCommandID, .setMasterVolume(songID: songUUID, volume: clampedVolume)))

        default:
            // Cualquier otra acción (gain, solo, salida, tipo, setBusVolume, edición de setlist, biblioteca, interfaz, modo en vivo, alternar) está prohibida.
            return .failure(.error(
                statusCode: 403,
                reasonPhrase: "Forbidden",
                code: "action_not_allowed",
                messageES: "La acción «\(actionName)» no está permitida desde el control remoto."
            ))
        }
    }

    private func pruneExpiredCommandCacheLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-configuration.commandDeduplicationTTLSeconds)
        completedCommands = completedCommands.filter { $0.value.storedAt >= cutoff }
    }

    private func enforceCommandCacheLimitLocked() {
        let limit = configuration.maxCachedCommandResults
        guard completedCommands.count > limit else { return }
        let sorted = completedCommands.sorted { $0.value.storedAt < $1.value.storedAt }
        let overflow = completedCommands.count - limit
        for entry in sorted.prefix(overflow) {
            completedCommands.removeValue(forKey: entry.key)
        }
    }

    private func sanitizeDeviceName(_ raw: String?) -> String {
        let trimmed = (raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if trimmed.isEmpty {
            return "Dispositivo remoto"
        }
        return String(trimmed.prefix(48))
    }
}
