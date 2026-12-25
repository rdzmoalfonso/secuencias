import Foundation
import Network

/// Errores del servidor de control remoto en red local (R6).
public enum RemoteServerError: Error, LocalizedError, Equatable, Sendable {
    case alreadyRunning
    case invalidPort(UInt16)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "El servidor de control remoto ya está encendido."
        case .invalidPort(let port):
            return "El puerto \(port) no es válido para el servidor remoto."
        case .listenerFailed(let detail):
            return "No se pudo iniciar el servidor de control remoto en la red local: \(detail)"
        }
    }
}

/// Política determinista de admisión y expulsión de conexiones HTTP incompletas (protección contra acaparamiento).
internal struct RemoteConnectionAdmissionTable: Sendable {
    internal struct Entry: Equatable, Sendable {
        let id: UUID
        let sequence: UInt64
        let addressKey: String
        var isHandlingRequest: Bool
    }

    internal enum Decision: Equatable, Sendable {
        case accepted(evictedIDs: [UUID])
        case rejected
    }

    let maxConcurrentConnections: Int
    let maxConnectionsPerRemoteAddress: Int

    private var nextSequence: UInt64 = 0
    private var entries: [UUID: Entry] = [:]

    init(maxConcurrentConnections: Int, maxConnectionsPerRemoteAddress: Int) {
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.maxConnectionsPerRemoteAddress = max(1, min(self.maxConcurrentConnections, maxConnectionsPerRemoteAddress))
    }

    var count: Int {
        entries.count
    }

    func contains(_ id: UUID) -> Bool {
        entries[id] != nil
    }

    mutating func admit(id: UUID, remoteAddress: String?) -> Decision {
        let addressKey = remoteAddress?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "__unknown__"
        var evictedIDs: [UUID] = []

        // 1) Límite por dirección remota: si se llena, expulsar la conexión incompleta más antigua de esa misma dirección.
        let sameAddressCount = entries.values.reduce(0) { partial, entry in
            partial + (entry.addressKey == addressKey ? 1 : 0)
        }
        if sameAddressCount >= maxConnectionsPerRemoteAddress {
            guard let oldestSameAddress = entries.values
                .filter({ $0.addressKey == addressKey && !$0.isHandlingRequest })
                .min(by: { $0.sequence < $1.sequence }) else {
                return .rejected
            }
            entries.removeValue(forKey: oldestSameAddress.id)
            evictedIDs.append(oldestSameAddress.id)
        }

        // 2) Límite global de conexiones: si sigue lleno, expulsar la conexión incompleta más antigua en todo el servidor.
        if entries.count >= maxConcurrentConnections {
            guard let oldestGlobal = entries.values
                .filter({ !$0.isHandlingRequest })
                .min(by: { $0.sequence < $1.sequence }) else {
                return .rejected
            }
            entries.removeValue(forKey: oldestGlobal.id)
            evictedIDs.append(oldestGlobal.id)
        }

        nextSequence &+= 1
        entries[id] = Entry(
            id: id,
            sequence: nextSequence,
            addressKey: addressKey,
            isHandlingRequest: false
        )
        return .accepted(evictedIDs: evictedIDs)
    }

    mutating func markHandlingRequest(id: UUID) {
        entries[id]?.isHandlingRequest = true
    }

    mutating func remove(id: UUID) {
        entries.removeValue(forKey: id)
    }

    mutating func removeAll() {
        entries.removeAll()
    }
}

/// Servidor HTTP/1.1 local sobre `Network.framework` (`NWListener` + `NWConnection`) con su propia cola dedicada.
/// - Apagado de forma predeterminada; nunca comparte hilo con el motor ni el callback de audio (R6 / A7).
/// - Limita conexiones simultáneas globales y por dirección remota, tamaño de petición y plazo corto de recepción.
/// - Un cliente lento o que se desconecta bruscamente jamás afecta el audio ni la pantalla.
public final class LocalRemoteServer: @unchecked Sendable {
    private final class ClientConnectionContext: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        let remoteAddress: String?
        var receiveBuffer = Data()
        var receiveTimeoutWorkItem: DispatchWorkItem?
        var responseTimeoutWorkItem: DispatchWorkItem?
        var isClosed = false
        var isHandlingRequest = false

        init(connection: NWConnection, remoteAddress: String?) {
            self.connection = connection
            self.remoteAddress = remoteAddress
        }
    }

    public let configuration: RemoteServerConfiguration
    public let router: RemoteControlRouter

    private let networkQueue = DispatchQueue(
        label: "com.secuencias.remote.network",
        qos: .utility
    )
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var activeConnections: [UUID: ClientConnectionContext] = [:]
    private var admissionTable: RemoteConnectionAdmissionTable
    private var isRunningFlag = false
    private var boundPort: UInt16?
    private var lastErrorMessageES: String?
    private var statusHandler: (@Sendable (RemoteServerStatusSnapshot) -> Void)?

    public init(
        configuration: RemoteServerConfiguration = RemoteServerConfiguration(),
        bridge: (any RemoteControlBridge)?,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.admissionTable = RemoteConnectionAdmissionTable(
            maxConcurrentConnections: configuration.maxConcurrentConnections,
            maxConnectionsPerRemoteAddress: configuration.maxConnectionsPerRemoteAddress
        )
        self.router = RemoteControlRouter(
            configuration: configuration,
            bridge: bridge,
            clock: clock
        )
        self.router.onStateDidChange = { [weak self] in
            self?.emitStatusChanged()
        }
    }

    deinit {
        stopSync()
    }

    /// Notificación cada vez que cambia el estado del servidor (encendido/apagado, código, dispositivos o conexiones).
    public var onStatusChanged: (@Sendable (RemoteServerStatusSnapshot) -> Void)? {
        get { stateLock.withLock { statusHandler } }
        set { stateLock.withLock { statusHandler = newValue } }
    }

    /// Inicia el servidor en su cola dedicada, genera un código criptográfico y devuelve el estado listo.
    @discardableResult
    public func start() async throws -> RemoteServerStatusSnapshot {
        let alreadyRunning = stateLock.withLock { isRunningFlag }
        if alreadyRunning {
            return statusSnapshot()
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if configuration.bindLoopbackOnly {
            let nwPort: NWEndpoint.Port = configuration.port == 0
                ? .any
                : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        }

        let createdListener: NWListener
        do {
            if configuration.bindLoopbackOnly {
                createdListener = try NWListener(using: parameters)
            } else if configuration.port == 0 {
                createdListener = try NWListener(using: parameters)
            } else if let nwPort = NWEndpoint.Port(rawValue: configuration.port) {
                createdListener = try NWListener(using: parameters, on: nwPort)
            } else {
                throw RemoteServerError.invalidPort(configuration.port)
            }
        } catch let err as RemoteServerError {
            recordError(err.localizedDescription)
            throw err
        } catch {
            let wrapped = RemoteServerError.listenerFailed(error.localizedDescription)
            recordError(wrapped.localizedDescription)
            throw wrapped
        }

        final class OnceContinuationBox<T: Sendable>: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<T, Error>?

            init(_ continuation: CheckedContinuation<T, Error>) {
                self.continuation = continuation
            }

            func resume(with result: Result<T, Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
                    let existing = continuation
                    continuation = nil
                    return existing
                }
                cont?.resume(with: result)
            }
        }

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let box = OnceContinuationBox(continuation)

            createdListener.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .ready:
                    let actualPort = createdListener.port?.rawValue ?? self?.configuration.port ?? 0
                    self?.handleListenerReady(listener: createdListener, port: actualPort)
                    box.resume(with: .success(actualPort))
                case .waiting(let nwError):
                    let message = "La red local rechazó el inicio del servidor (\(nwError))."
                    self?.handleListenerFailed(message: message)
                    createdListener.cancel()
                    box.resume(with: .failure(RemoteServerError.listenerFailed(message)))
                case .failed(let nwError):
                    let message = "Error de red local (\(nwError))."
                    self?.handleListenerFailed(message: message)
                    createdListener.cancel()
                    box.resume(with: .failure(RemoteServerError.listenerFailed(message)))
                case .cancelled:
                    box.resume(with: .failure(RemoteServerError.listenerFailed("El servidor fue cancelado antes de iniciar.")))
                default:
                    break
                }
            }

            createdListener.newConnectionHandler = { [weak self] connection in
                self?.acceptIncomingConnection(connection)
            }

            stateLock.withLock {
                self.listener = createdListener
                self.lastErrorMessageES = nil
            }
            createdListener.start(queue: networkQueue)
        }

        router.configureNetworkContext(port: readyPort)
        _ = router.regeneratePairingCode()
        emitStatusChanged()
        return statusSnapshot()
    }

    /// Apaga el servidor, cierra el puerto, desconecta todos los clientes y revoca todas las sesiones.
    public func stop(isolation: isolated (any Actor)? = #isolation) async {
        closeListenerAndConnections()
        router.invalidateAllSync()
        await router.revokeAllSessions(invalidatePairingCode: true)
        router.configureNetworkContext(port: nil)
        emitStatusChanged()
    }

    /// Cierre síncrono seguro (p. ej. al salir de la aplicación o en `deinit`).
    public func stopSync() {
        closeListenerAndConnections()
        router.invalidateAllSync()
        emitStatusChanged()
    }

    /// Genera un código de vinculación nuevo desde la Mac (desbloquea o reemplaza uno vencido).
    @discardableResult
    public func regeneratePairingCode() -> RemotePairingCode? {
        guard stateLock.withLock({ isRunningFlag }) else {
            return nil
        }
        let code = router.regeneratePairingCode()
        emitStatusChanged()
        return code
    }

    /// Revoca una sesión remota específica desde la Mac.
    public func revokeSession(
        id: UUID,
        isolation: isolated (any Actor)? = #isolation
    ) async {
        await router.revokeSession(id: id)
        emitStatusChanged()
    }

    /// Revoca todas las sesiones activas manteniendo el servidor encendido si ya lo estaba.
    public func revokeAllSessions(
        isolation: isolated (any Actor)? = #isolation
    ) async {
        await router.revokeAllSessions(invalidatePairingCode: false)
        emitStatusChanged()
    }

    /// Fotografía actual del servidor remoto para la interfaz de la Mac.
    public func statusSnapshot() -> RemoteServerStatusSnapshot {
        let (running, port, activeCount, errorMsg) = stateLock.withLock {
            (isRunningFlag, boundPort, activeConnections.count, lastErrorMessageES)
        }

        let urls: [String]
        let hasLAN: Bool
        if running, let port, port > 0 {
            if configuration.bindLoopbackOnly {
                urls = ["http://127.0.0.1:\(port)"]
                hasLAN = false
            } else {
                let discovered = RemoteNetworkAddresses.discover()
                if !discovered.lanIPv4.isEmpty {
                    urls = discovered.lanIPv4.map { "http://\($0):\(port)" }
                    hasLAN = true
                } else {
                    urls = ["http://127.0.0.1:\(port)"]
                    hasLAN = false
                }
            }
        } else {
            urls = []
            hasLAN = false
        }

        return RemoteServerStatusSnapshot(
            isRunning: running,
            port: port,
            urls: urls,
            hasLANAddress: hasLAN,
            pairingCode: running ? router.currentPairingCode() : nil,
            pairedDevices: running ? router.pairedDevices() : [],
            activeConnectionCount: activeCount,
            lastErrorMessageES: errorMsg
        )
    }

    // MARK: - Manejo interno en `networkQueue`

    private func handleListenerReady(listener: NWListener, port: UInt16) {
        stateLock.withLock {
            if self.listener === listener {
                self.isRunningFlag = true
                self.boundPort = port
                self.lastErrorMessageES = nil
            }
        }
    }

    private func handleListenerFailed(message: String) {
        stateLock.withLock {
            self.isRunningFlag = false
            self.boundPort = nil
            self.lastErrorMessageES = message
            self.listener = nil
        }
        emitStatusChanged()
    }

    private func recordError(_ message: String) {
        stateLock.withLock {
            self.lastErrorMessageES = message
        }
        emitStatusChanged()
    }

    private func closeListenerAndConnections() {
        let (oldListener, oldConnections) = stateLock.withLock { () -> (NWListener?, [(ClientConnectionContext, DispatchWorkItem?, DispatchWorkItem?)]) in
            let l = self.listener
            self.listener = nil
            self.isRunningFlag = false
            self.boundPort = nil
            let conns = self.activeConnections.values.map { ctx -> (ClientConnectionContext, DispatchWorkItem?, DispatchWorkItem?) in
                ctx.isClosed = true
                let rt = ctx.receiveTimeoutWorkItem
                let respt = ctx.responseTimeoutWorkItem
                ctx.receiveTimeoutWorkItem = nil
                ctx.responseTimeoutWorkItem = nil
                return (ctx, rt, respt)
            }
            self.activeConnections.removeAll()
            self.admissionTable.removeAll()
            return (l, conns)
        }

        oldListener?.stateUpdateHandler = nil
        oldListener?.newConnectionHandler = nil
        oldListener?.cancel()

        for (ctx, receiveTimer, responseTimer) in oldConnections {
            receiveTimer?.cancel()
            responseTimer?.cancel()
            ctx.connection.stateUpdateHandler = nil
            ctx.connection.cancel()
        }
    }

    private func acceptIncomingConnection(_ connection: NWConnection) {
        let remoteAddress = extractRemoteAddress(from: connection.endpoint)
        let context = ClientConnectionContext(connection: connection, remoteAddress: remoteAddress)

        let receiveTimeoutItem = DispatchWorkItem { [weak self, weak context] in
            guard let self, let context else { return }
            self.closeConnection(context)
        }

        let (accepted, evicted) = stateLock.withLock { () -> (Bool, [(ClientConnectionContext, DispatchWorkItem?, DispatchWorkItem?)]) in
            guard isRunningFlag else { return (false, []) }
            switch admissionTable.admit(id: context.id, remoteAddress: remoteAddress) {
            case .rejected:
                return (false, [])
            case .accepted(let evictedIDs):
                var toCancel: [(ClientConnectionContext, DispatchWorkItem?, DispatchWorkItem?)] = []
                for evictedID in evictedIDs {
                    if let evictedCtx = activeConnections.removeValue(forKey: evictedID) {
                        evictedCtx.isClosed = true
                        let rt = evictedCtx.receiveTimeoutWorkItem
                        let respt = evictedCtx.responseTimeoutWorkItem
                        evictedCtx.receiveTimeoutWorkItem = nil
                        evictedCtx.responseTimeoutWorkItem = nil
                        toCancel.append((evictedCtx, rt, respt))
                    }
                }
                context.receiveTimeoutWorkItem = receiveTimeoutItem
                activeConnections[context.id] = context
                return (true, toCancel)
            }
        }

        for (evictedCtx, rt, respt) in evicted {
            rt?.cancel()
            respt?.cancel()
            evictedCtx.connection.stateUpdateHandler = nil
            evictedCtx.connection.cancel()
        }

        guard accepted else {
            receiveTimeoutItem.cancel()
            connection.cancel()
            return
        }

        // Plazo corto exclusivamente para recibir la petición HTTP completa (evita conexiones incompletas colgadas).
        networkQueue.asyncAfter(deadline: .now() + configuration.requestReceiveTimeoutSeconds, execute: receiveTimeoutItem)

        connection.stateUpdateHandler = { [weak self, weak context] state in
            guard let self, let context else { return }
            switch state {
            case .failed, .cancelled:
                self.closeConnection(context)
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
        receiveNextChunk(for: context)
    }

    private func receiveNextChunk(for context: ClientConnectionContext) {
        let canContinue = stateLock.withLock { !context.isClosed && !context.isHandlingRequest }
        guard canContinue else { return }

        let maxAllowedBuffer = configuration.maxRequestHeaderBytes + configuration.maxRequestBodyBytes + 2_048
        context.connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self, weak context] data, _, isComplete, error in
            guard let self, let context else { return }
            let stillActive = self.stateLock.withLock { !context.isClosed && !context.isHandlingRequest }
            guard stillActive else { return }

            if let data, !data.isEmpty {
                context.receiveBuffer.append(data)
            }

            if context.receiveBuffer.count > maxAllowedBuffer {
                self.transitionToHandlingRequest(context)
                let tooLarge = RemoteHTTPResponse.error(
                    statusCode: 413,
                    reasonPhrase: "Payload Too Large",
                    code: "payload_too_large",
                    messageES: "La petición supera el tamaño máximo permitido."
                )
                self.sendAndClose(response: tooLarge, on: context)
                return
            }

            let parsed = RemoteHTTPParser.parse(
                buffer: context.receiveBuffer,
                maxHeaderBytes: self.configuration.maxRequestHeaderBytes,
                maxBodyBytes: self.configuration.maxRequestBodyBytes,
                remoteAddress: context.remoteAddress
            )

            switch parsed {
            case .complete(let request):
                // Cancelar el plazo corto de recepción y activar el plazo completo para la respuesta del motor.
                guard self.transitionToHandlingRequest(context) else { return }
                Task { [weak self, weak context] in
                    guard let self, let context else { return }
                    let response = await self.router.handle(request)
                    self.networkQueue.async {
                        self.sendAndClose(response: response, on: context)
                    }
                }

            case .error(let statusCode, let reasonPhrase, let code, let messageES):
                guard self.transitionToHandlingRequest(context) else { return }
                let errResp = RemoteHTTPResponse.error(
                    statusCode: statusCode,
                    reasonPhrase: reasonPhrase,
                    code: code,
                    messageES: messageES
                )
                self.sendAndClose(response: errResp, on: context)

            case .incomplete:
                if error != nil || isComplete {
                    // Cliente se desconectó antes de terminar la petición: cerrar limpiamente sin afectar audio.
                    self.closeConnection(context)
                } else {
                    self.receiveNextChunk(for: context)
                }
            }
        }
    }

    @discardableResult
    private func transitionToHandlingRequest(_ context: ClientConnectionContext) -> Bool {
        let responseTimeoutItem = DispatchWorkItem { [weak self, weak context] in
            guard let self, let context else { return }
            self.closeConnection(context)
        }
        let (transitioned, oldReceiveTimer) = stateLock.withLock { () -> (Bool, DispatchWorkItem?) in
            guard !context.isClosed, !context.isHandlingRequest else {
                return (false, nil)
            }
            context.isHandlingRequest = true
            admissionTable.markHandlingRequest(id: context.id)
            let oldReceive = context.receiveTimeoutWorkItem
            context.receiveTimeoutWorkItem = nil
            context.responseTimeoutWorkItem = responseTimeoutItem
            return (true, oldReceive)
        }
        oldReceiveTimer?.cancel()
        guard transitioned else {
            responseTimeoutItem.cancel()
            return false
        }
        networkQueue.asyncAfter(deadline: .now() + configuration.connectionTimeoutSeconds, execute: responseTimeoutItem)
        return true
    }

    private func sendAndClose(response: RemoteHTTPResponse, on context: ClientConnectionContext) {
        let isClosed = stateLock.withLock { context.isClosed }
        guard !isClosed else { return }
        let wireData = response.serialized()
        context.connection.send(
            content: wireData,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self, weak context] _ in
                guard let self, let context else { return }
                self.closeConnection(context)
            }
        )
    }

    private func closeConnection(_ context: ClientConnectionContext) {
        let (shouldCancel, receiveTimer, responseTimer) = stateLock.withLock { () -> (Bool, DispatchWorkItem?, DispatchWorkItem?) in
            if context.isClosed {
                return (false, nil, nil)
            }
            context.isClosed = true
            activeConnections.removeValue(forKey: context.id)
            admissionTable.remove(id: context.id)
            let rt = context.receiveTimeoutWorkItem
            let respt = context.responseTimeoutWorkItem
            context.receiveTimeoutWorkItem = nil
            context.responseTimeoutWorkItem = nil
            return (true, rt, respt)
        }
        guard shouldCancel else { return }
        receiveTimer?.cancel()
        responseTimer?.cancel()
        context.connection.stateUpdateHandler = nil
        context.connection.cancel()
    }

    private func emitStatusChanged() {
        let handler = stateLock.withLock { statusHandler }
        guard let handler else { return }
        let snap = statusSnapshot()
        handler(snap)
    }

    private func extractRemoteAddress(from endpoint: NWEndpoint) -> String? {
        switch endpoint {
        case .hostPort(let host, _):
            let raw = "\(host)"
            if let percentIdx = raw.firstIndex(of: "%") {
                return String(raw[..<percentIdx])
            }
            return raw
        default:
            return nil
        }
    }
}
