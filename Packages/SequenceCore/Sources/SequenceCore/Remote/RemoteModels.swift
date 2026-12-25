import Foundation

/// Configuración del servidor HTTP de control remoto en red local (R6).
/// El servidor permanece apagado de forma predeterminada hasta que el usuario lo enciende explícitamente.
public struct RemoteServerConfiguration: Equatable, Sendable {
    /// Puerto TCP de escucha (`0` solicita un puerto libre efímero al sistema, útil en pruebas).
    public var port: UInt16
    /// Si es `true`, enlaza únicamente en `127.0.0.1` (loopback) para pruebas locales sin exponer en LAN.
    public var bindLoopbackOnly: Bool
    /// Vigencia en segundos del código de vinculación antes de vencer.
    public var pairingCodeTTLSeconds: TimeInterval
    /// Número máximo de intentos fallidos antes de bloquear el código de vinculación actual.
    public var maxFailedPairingAttempts: Int
    /// Límite de conexiones TCP simultáneas aceptadas por el servidor.
    public var maxConcurrentConnections: Int
    /// Límite de conexiones TCP simultáneas por dirección remota (evita acaparamiento de cupos).
    public var maxConnectionsPerRemoteAddress: Int
    /// Límite en bytes para la cabecera HTTP de una petición.
    public var maxRequestHeaderBytes: Int
    /// Límite en bytes para el cuerpo HTTP de una petición.
    public var maxRequestBodyBytes: Int
    /// Plazo corto (en segundos) para recibir la petición HTTP completa antes de cerrar la conexión incompleta.
    public var requestReceiveTimeoutSeconds: TimeInterval
    /// Tiempo máximo de espera para procesar y responder una petición completa antes de cerrar la conexión.
    public var connectionTimeoutSeconds: TimeInterval
    /// Límite máximo de equipos vinculados simultáneamente.
    public var maxPairedDevices: Int
    /// Límite máximo de órdenes en curso simultáneas por sesión vinculada.
    public var maxInFlightCommandsPerSession: Int
    /// Capacidad máxima de la caché de idempotencia de órdenes recientes.
    public var maxCachedCommandResults: Int
    /// Vigencia en segundos de la caché de idempotencia para órdenes repetidas.
    public var commandDeduplicationTTLSeconds: TimeInterval
    /// Hosts adicionales permitidos en la validación de cabecera `Host` (p. ej. para pruebas).
    public var additionalAllowedHosts: Set<String>

    public init(
        port: UInt16 = 8080,
        bindLoopbackOnly: Bool = false,
        pairingCodeTTLSeconds: TimeInterval = 300,
        maxFailedPairingAttempts: Int = 5,
        maxConcurrentConnections: Int = 16,
        maxConnectionsPerRemoteAddress: Int = 8,
        maxRequestHeaderBytes: Int = 8_192,
        maxRequestBodyBytes: Int = 16_384,
        requestReceiveTimeoutSeconds: TimeInterval = 1.0,
        connectionTimeoutSeconds: TimeInterval = 5.0,
        maxPairedDevices: Int = 8,
        maxInFlightCommandsPerSession: Int = 8,
        maxCachedCommandResults: Int = 512,
        commandDeduplicationTTLSeconds: TimeInterval = 300,
        additionalAllowedHosts: Set<String> = []
    ) {
        self.port = port
        self.bindLoopbackOnly = bindLoopbackOnly
        self.pairingCodeTTLSeconds = max(10, pairingCodeTTLSeconds)
        self.maxFailedPairingAttempts = max(1, maxFailedPairingAttempts)
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.maxConnectionsPerRemoteAddress = max(1, min(self.maxConcurrentConnections, maxConnectionsPerRemoteAddress))
        self.maxRequestHeaderBytes = max(1_024, min(65_536, maxRequestHeaderBytes))
        self.maxRequestBodyBytes = max(512, min(1_048_576, maxRequestBodyBytes))
        self.requestReceiveTimeoutSeconds = max(0.1, requestReceiveTimeoutSeconds)
        self.connectionTimeoutSeconds = max(0.5, connectionTimeoutSeconds)
        self.maxPairedDevices = max(1, maxPairedDevices)
        self.maxInFlightCommandsPerSession = max(1, maxInFlightCommandsPerSession)
        self.maxCachedCommandResults = max(32, maxCachedCommandResults)
        self.commandDeduplicationTTLSeconds = max(10, commandDeduplicationTTLSeconds)
        self.additionalAllowedHosts = Set(additionalAllowedHosts.map { $0.lowercased() })
    }
}

/// Código criptográfico de vinculación mostrado en la Mac para enlazar clientes remotos (R6).
/// Su descripción de depuración redacta el valor para impedir fugas en registros.
public struct RemotePairingCode: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: String
    public let createdAt: Date
    public let expiresAt: Date
    public let failedAttempts: Int
    public let maxAttempts: Int

    public init(
        code: String,
        createdAt: Date,
        expiresAt: Date,
        failedAttempts: Int = 0,
        maxAttempts: Int = 5
    ) {
        self.code = code
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.failedAttempts = max(0, failedAttempts)
        self.maxAttempts = max(1, maxAttempts)
    }

    /// Código con espacio central para lectura rápida en cabina (ej. `482 913`).
    public var formattedCode: String {
        guard code.count == 6 else { return code }
        let mid = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<mid]) \(code[mid...])"
    }

    public var isLockedOut: Bool {
        failedAttempts >= maxAttempts
    }

    public var remainingAttempts: Int {
        max(0, maxAttempts - failedAttempts)
    }

    public func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }

    public func isUsable(at date: Date = Date()) -> Bool {
        !isLockedOut && !isExpired(at: date)
    }

    public var description: String {
        "RemotePairingCode(redacted, attempts=\(failedAttempts)/\(maxAttempts))"
    }

    public var debugDescription: String {
        description
    }
}

/// Metadatos públicos de un equipo remoto vinculado (nunca expone el token secreto).
public struct RemotePairedDevice: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let deviceName: String
    public let pairedAt: Date
    public let lastSeenAt: Date
    public let remoteAddress: String?

    public init(
        id: UUID,
        deviceName: String,
        pairedAt: Date,
        lastSeenAt: Date,
        remoteAddress: String? = nil
    ) {
        self.id = id
        self.deviceName = deviceName
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.remoteAddress = remoteAddress
    }
}

/// Estado compacto de una pista visible y controlable (volumen y silencio) desde el control remoto.
public struct RemoteTrackState: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let category: TrackCategory
    public let volume: Float
    public let isMuted: Bool
    public let isCueTrack: Bool

    public init(
        id: UUID,
        name: String,
        category: TrackCategory,
        volume: Float,
        isMuted: Bool,
        isCueTrack: Bool = false
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.volume = MixerGainBounds.clamp(volume)
        self.isMuted = isMuted
        self.isCueTrack = isCueTrack
    }
}

/// Resumen de un elemento del setlist activo enviado al cliente remoto (solo lectura/selección).
public struct RemoteSetlistItemSummary: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let songID: UUID
    public let title: String
    public let tempoBPM: Double?
    public let timeSignature: String
    public let musicalKey: String?
    public let durationSeconds: TimeInterval
    public let isCurrent: Bool
    public let isNext: Bool

    public init(
        id: UUID,
        songID: UUID,
        title: String,
        tempoBPM: Double?,
        timeSignature: String,
        musicalKey: String?,
        durationSeconds: TimeInterval,
        isCurrent: Bool,
        isNext: Bool
    ) {
        self.id = id
        self.songID = songID
        self.title = title
        self.tempoBPM = tempoBPM
        self.timeSignature = timeSignature
        self.musicalKey = musicalKey
        self.durationSeconds = max(0, durationSeconds)
        self.isCurrent = isCurrent
        self.isNext = isNext
    }
}

/// Alerta operativa resumida para mostrar en el cliente remoto (solo lectura).
public struct RemoteAlertSummary: Codable, Equatable, Sendable {
    public let severity: String
    public let title: String
    public let message: String

    public init(severity: String, title: String, message: String) {
        self.severity = severity
        self.title = title
        self.message = message
    }
}

/// Confirmación pendiente de cambio de canción vinculada a una sesión remota específica (R6).
/// Cada sesión mantiene su propio token de confirmación para que dos teléfonos no se confirmen entre sí.
public struct RemotePendingSongSwitch: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let itemID: UUID
    public let songTitle: String
    public let confirmationToken: String
    public let expiresAt: Date

    public init(
        itemID: UUID,
        songTitle: String,
        confirmationToken: String,
        expiresAt: Date
    ) {
        self.itemID = itemID
        self.songTitle = songTitle
        self.confirmationToken = confirmationToken
        self.expiresAt = expiresAt
    }

    public var description: String {
        "RemotePendingSongSwitch(itemID=\(itemID), songTitle=\(songTitle), token=redacted)"
    }

    public var debugDescription: String {
        description
    }
}

/// Fotografía completa del estado en vivo enviada al cliente remoto autenticado.
public struct RemoteStateSnapshot: Codable, Equatable, Sendable {
    public let stateSequence: UInt64
    public let serverTime: Date
    public let transportState: AudioTransportState
    public let isPlaying: Bool
    public let isMusicalFaded: Bool
    public let musicalFadeGain: Float
    public let isLiveModeActive: Bool
    public let isBusyLoadingSong: Bool
    public let activeSetlistName: String?
    public let currentItemID: UUID?
    public let currentSongID: UUID?
    public let currentSongTitle: String?
    public let currentSongTempoBPM: Double?
    public let currentSongTimeSignature: String?
    public let currentSongKey: String?
    public let nextSongTitle: String?
    public let isNextSongPreloaded: Bool
    public let elapsedSeconds: TimeInterval
    public let remainingSeconds: TimeInterval
    public let durationSeconds: TimeInterval
    public let deviceName: String?
    public let deviceConnected: Bool
    public let masterVolume: Float
    public let setlistItems: [RemoteSetlistItemSummary]
    public let tracks: [RemoteTrackState]
    public let alerts: [RemoteAlertSummary]
    public let pendingSongSwitch: RemotePendingSongSwitch?

    public init(
        stateSequence: UInt64 = 0,
        serverTime: Date = Date(),
        transportState: AudioTransportState = .stopped,
        isPlaying: Bool = false,
        isMusicalFaded: Bool = false,
        musicalFadeGain: Float = 1.0,
        isLiveModeActive: Bool = false,
        isBusyLoadingSong: Bool = false,
        activeSetlistName: String? = nil,
        currentItemID: UUID? = nil,
        currentSongID: UUID? = nil,
        currentSongTitle: String? = nil,
        currentSongTempoBPM: Double? = nil,
        currentSongTimeSignature: String? = nil,
        currentSongKey: String? = nil,
        nextSongTitle: String? = nil,
        isNextSongPreloaded: Bool = false,
        elapsedSeconds: TimeInterval = 0,
        remainingSeconds: TimeInterval = 0,
        durationSeconds: TimeInterval = 0,
        deviceName: String? = nil,
        deviceConnected: Bool = false,
        masterVolume: Float = MixerGainBounds.unity,
        setlistItems: [RemoteSetlistItemSummary] = [],
        tracks: [RemoteTrackState] = [],
        alerts: [RemoteAlertSummary] = [],
        pendingSongSwitch: RemotePendingSongSwitch? = nil
    ) {
        self.stateSequence = stateSequence
        self.serverTime = serverTime
        self.transportState = transportState
        self.isPlaying = isPlaying
        self.isMusicalFaded = isMusicalFaded
        self.musicalFadeGain = musicalFadeGain
        self.isLiveModeActive = isLiveModeActive
        self.isBusyLoadingSong = isBusyLoadingSong
        self.activeSetlistName = activeSetlistName
        self.currentItemID = currentItemID
        self.currentSongID = currentSongID
        self.currentSongTitle = currentSongTitle
        self.currentSongTempoBPM = currentSongTempoBPM
        self.currentSongTimeSignature = currentSongTimeSignature
        self.currentSongKey = currentSongKey
        self.nextSongTitle = nextSongTitle
        self.isNextSongPreloaded = isNextSongPreloaded
        self.elapsedSeconds = max(0, elapsedSeconds)
        self.remainingSeconds = max(0, remainingSeconds)
        self.durationSeconds = max(0, durationSeconds)
        self.deviceName = deviceName
        self.deviceConnected = deviceConnected
        self.masterVolume = MixerGainBounds.clamp(masterVolume)
        self.setlistItems = setlistItems
        self.tracks = tracks
        self.alerts = alerts
        self.pendingSongSwitch = pendingSongSwitch
    }
}

/// Únicas acciones explícitas permitidas desde el control remoto (R6 / Entrega 3B Parte 2).
/// No existen acciones de gain, solo, salida, tipo, edición de setlists, biblioteca, interfaz ni modo en vivo.
public enum RemoteCommandAction: Equatable, Sendable {
    /// Orden explícita de reproducir (nunca alterna a pausa).
    case play
    /// Orden explícita de pausar (nunca alterna a reproducir).
    case pause
    /// Volver al inicio de la canción actual.
    case returnToStart
    /// Orden explícita de fade musical: `true` baja las pistas musicales (click y guía siguen); `false` restaura.
    case setMusicalFade(active: Bool)
    /// Seleccionar una canción del setlist activo; incluye token de confirmación si otra está sonando.
    case selectSong(itemID: UUID, confirmationToken: String?)
    /// Cancelar la confirmación pendiente de cambio de canción propia de esta sesión remota.
    case cancelSongSwitch
    /// Ajustar el volumen lineal (`0.0...+6 dB`) de una pista específica de la canción actual.
    case setTrackVolume(songID: UUID, trackID: UUID, volume: Float)
    /// Establecer explícitamente el silencio (`true` / `false`, nunca alternar) de una pista de la canción actual.
    case setTrackMuted(songID: UUID, trackID: UUID, muted: Bool)
    /// Ajustar el volumen maestro lineal (`0.0...+6 dB`) asociado a la canción actual.
    case setMasterVolume(songID: UUID, volume: Float)
}

/// Resultado interno devuelto por el puente de la aplicación al ejecutar una acción remota.
public enum RemoteCommandExecutionOutcome: Equatable, Sendable {
    case executed(messageES: String)
    case confirmationRequired(RemotePendingSongSwitch, messageES: String)
    case rejected(messageES: String)
    case unauthorized(messageES: String)
}

/// Respuesta JSON de una orden remota (`/api/command`).
public struct RemoteCommandResponse: Codable, Equatable, Sendable {
    public let commandID: String
    public let status: String
    public let deduplicated: Bool
    public let message: String
    public let pendingSongSwitch: RemotePendingSongSwitch?
    public let state: RemoteStateSnapshot?

    public init(
        commandID: String,
        status: String,
        deduplicated: Bool,
        message: String,
        pendingSongSwitch: RemotePendingSongSwitch? = nil,
        state: RemoteStateSnapshot? = nil
    ) {
        self.commandID = commandID
        self.status = status
        self.deduplicated = deduplicated
        self.message = message
        self.pendingSongSwitch = pendingSongSwitch
        self.state = state
    }
}

/// Estado observable del servidor remoto para la interfaz de la Mac (R6).
public struct RemoteServerStatusSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let port: UInt16?
    public let urls: [String]
    public let hasLANAddress: Bool
    public let pairingCode: RemotePairingCode?
    public let pairedDevices: [RemotePairedDevice]
    public let activeConnectionCount: Int
    public let lastErrorMessageES: String?

    public init(
        isRunning: Bool = false,
        port: UInt16? = nil,
        urls: [String] = [],
        hasLANAddress: Bool = false,
        pairingCode: RemotePairingCode? = nil,
        pairedDevices: [RemotePairedDevice] = [],
        activeConnectionCount: Int = 0,
        lastErrorMessageES: String? = nil
    ) {
        self.isRunning = isRunning
        self.port = port
        self.urls = urls
        self.hasLANAddress = hasLANAddress
        self.pairingCode = pairingCode
        self.pairedDevices = pairedDevices
        self.activeConnectionCount = activeConnectionCount
        self.lastErrorMessageES = lastErrorMessageES
    }

    public static let stopped = RemoteServerStatusSnapshot()
}

/// Contrato que conecta el servidor remoto con el estado de sesión de la aplicación (en macOS: `AppSessionStore`).
public protocol RemoteControlBridge: AnyObject, Sendable {
    func remoteStateSnapshot(forSession sessionID: UUID) async -> RemoteStateSnapshot
    func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID
    ) async -> RemoteCommandExecutionOutcome
    func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID,
        isSessionStillValid: @escaping @Sendable () -> Bool
    ) async -> RemoteCommandExecutionOutcome
    func clearPendingConfirmation(forSession sessionID: UUID) async
    func clearAllPendingConfirmations() async
}

public extension RemoteControlBridge {
    func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID,
        isSessionStillValid: @escaping @Sendable () -> Bool
    ) async -> RemoteCommandExecutionOutcome {
        guard isSessionStillValid() else {
            return .unauthorized(messageES: "Sesión no vinculada o revocada. Vincula este equipo con el código de la Mac.")
        }
        return await executeRemoteCommand(action, sessionID: sessionID)
    }
}
