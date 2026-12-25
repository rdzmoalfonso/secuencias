import CSequenceAudio
import Foundation

/// Configuración del motor de audio en tiempo real (R3).
public struct AudioEngineConfiguration: Equatable, Sendable {
    /// Capacidad por banco del buffer circular de cada pista en muestras a 48 kHz (potencia de 2; 65 536 ≈ 1.36 s).
    public var ringBufferFrames: Int
    /// Duración en milisegundos de las rampas cortas anti-chasquido (inicio, pausa, salto, mute, tono de prueba).
    public var rampDurationMs: Double
    /// Bloques de lectura de disco por pista en el hilo lector (en muestras).
    public var diskChunkFrames: Int
    /// Duración predeterminada en segundos del fade de salida de pistas musicales (mientras click y guía siguen).
    public var defaultMusicalFadeDurationSeconds: TimeInterval
    /// Frecuencia predeterminada en Hz del tono de prueba por salida.
    public var defaultTestToneFrequencyHz: Float
    /// Amplitud lineal predeterminada del tono de prueba (bajo nivel: 0.1 ≈ -20 dBFS, tope seguro 0.25).
    public var defaultTestToneAmplitude: Float

    public init(
        ringBufferFrames: Int = Int(SEQ_DEFAULT_RING_BUFFER_FRAMES),
        rampDurationMs: Double = 5.0,
        diskChunkFrames: Int = 16_384,
        defaultMusicalFadeDurationSeconds: TimeInterval = 3.0,
        defaultTestToneFrequencyHz: Float = 1_000.0,
        defaultTestToneAmplitude: Float = 0.1
    ) {
        self.ringBufferFrames = max(1_024, ringBufferFrames)
        self.rampDurationMs = max(0.5, min(100.0, rampDurationMs))
        self.diskChunkFrames = max(1_024, diskChunkFrames)
        self.defaultMusicalFadeDurationSeconds = max(0.05, defaultMusicalFadeDurationSeconds)
        self.defaultTestToneFrequencyHz = max(40.0, min(12_000.0, defaultTestToneFrequencyHz))
        self.defaultTestToneAmplitude = max(0.01, min(0.25, defaultTestToneAmplitude))
    }

    /// Número de muestras de rampa a 48 kHz.
    public var rampFrames: Int {
        max(1, Int((rampDurationMs / 1_000.0) * LibraryAudioFormat.sampleRate))
    }
}

/// Estado de transporte del motor de audio.
public enum AudioTransportState: String, Codable, Equatable, Sendable {
    case stopped
    case playing
    case paused
    case pausing
    case stopping

    public var isActivelyPlaying: Bool {
        self == .playing || self == .pausing || self == .stopping
    }
}

/// Modo de operación respecto a la frecuencia de muestreo de salida (Entrega 3B Parte 3).
public enum OutputSampleRateMode: Equatable, Sendable {
    /// Operando de forma nativa a 48 kHz (el convertidor de frecuencia no actúa).
    case native48kHz
    /// El dispositivo admite 48 kHz pero está en otra frecuencia; requiere acción explícita del usuario.
    case awaitingSwitchTo48kHz(currentSampleRate: Double)
    /// El dispositivo no admite 48 kHz; el motor convierte en C al final de la mezcla (solo para ensayo).
    case convertingForRehearsal(outputSampleRate: Double)

    public var isConverting: Bool {
        if case .convertingForRehearsal = self { return true }
        return false
    }

    public var isAwaitingSwitchTo48kHz: Bool {
        if case .awaitingSwitchTo48kHz = self { return true }
        return false
    }
}

/// Estado de conexión de la interfaz de audio seleccionada (R3).
public enum DeviceConnectionState: Equatable, Sendable {
    /// Todavía no se selecciona ninguna interfaz.
    case unselected
    /// Interfaz conectada y lista.
    case connected(AudioOutputDeviceInfo)
    /// La interfaz seleccionada se desconectó; reproducción detenida sin cambiar a bocinas de la Mac.
    case disconnected(deviceUID: String, deviceName: String, wasPlaying: Bool)
    /// La interfaz se reconectó; permanece detenida esperando orden explícita del operador.
    case reconnectedAwaitingOperator(AudioOutputDeviceInfo)

    public var isConnected: Bool {
        switch self {
        case .connected, .reconnectedAwaitingOperator:
            return true
        case .unselected, .disconnected:
            return false
        }
    }
}

/// Diagnóstico en vivo del motor de audio para el panel de diagnóstico (R3).
public struct AudioDiagnosticsSnapshot: Equatable, Sendable {
    public let underrunCount: UInt64
    public let underrunFrames: UInt64
    public let totalCallbacks: UInt64
    public let totalFramesRendered: UInt64
    public let minimumBufferFillFrames: Int
    public let bufferCapacityFrames: Int
    public let lastCallbackDurationMicroseconds: Double
    public let maxCallbackDurationMicroseconds: Double
    public let sampleRate: Double
    public let internalSampleRate: Double
    public let isSampleRateConverting: Bool
    public let outputSampleRateMode: OutputSampleRateMode
    public let outputChannelCount: Int
    public let deviceName: String?
    public let deviceConnectionState: DeviceConnectionState
    public let lastAlertMessageES: String?
    public let diskReadErrorCount: UInt64
    public let failedTrackNames: [String]
    public let lastFailedTrackName: String?

    public init(
        underrunCount: UInt64,
        underrunFrames: UInt64,
        totalCallbacks: UInt64,
        totalFramesRendered: UInt64,
        minimumBufferFillFrames: Int,
        bufferCapacityFrames: Int,
        lastCallbackDurationMicroseconds: Double,
        maxCallbackDurationMicroseconds: Double,
        sampleRate: Double,
        internalSampleRate: Double = LibraryAudioFormat.sampleRate,
        isSampleRateConverting: Bool = false,
        outputSampleRateMode: OutputSampleRateMode = .native48kHz,
        outputChannelCount: Int,
        deviceName: String?,
        deviceConnectionState: DeviceConnectionState,
        lastAlertMessageES: String?,
        diskReadErrorCount: UInt64 = 0,
        failedTrackNames: [String] = [],
        lastFailedTrackName: String? = nil
    ) {
        self.underrunCount = underrunCount
        self.underrunFrames = underrunFrames
        self.totalCallbacks = totalCallbacks
        self.totalFramesRendered = totalFramesRendered
        self.minimumBufferFillFrames = minimumBufferFillFrames
        self.bufferCapacityFrames = bufferCapacityFrames
        self.lastCallbackDurationMicroseconds = lastCallbackDurationMicroseconds
        self.maxCallbackDurationMicroseconds = maxCallbackDurationMicroseconds
        self.sampleRate = sampleRate
        self.internalSampleRate = internalSampleRate
        self.isSampleRateConverting = isSampleRateConverting
        self.outputSampleRateMode = outputSampleRateMode
        self.outputChannelCount = outputChannelCount
        self.deviceName = deviceName
        self.deviceConnectionState = deviceConnectionState
        self.lastAlertMessageES = lastAlertMessageES
        self.diskReadErrorCount = diskReadErrorCount
        self.failedTrackNames = failedTrackNames
        self.lastFailedTrackName = lastFailedTrackName
    }
}

/// Fotografía completa del estado actual del motor de audio.
public struct AudioEngineSnapshot: Equatable, Sendable {
    public let transportState: AudioTransportState
    public let activeSongID: UUID?
    public let preloadedNextSongID: UUID?
    public let isNextSongPreloaded: Bool
    public let currentFrame: Int64
    public let trimStartFrame: Int64
    public let trimEndFrame: Int64
    public let elapsedSeconds: TimeInterval
    public let remainingSeconds: TimeInterval
    public let musicalFadeGain: Float
    public let isMusicalFadeActive: Bool
    public let isTestToneActive: Bool
    public let canPlayTestTone: Bool
    public let isLiveModeActive: Bool
    public let isPreventingSleep: Bool
    public let deviceConnectionState: DeviceConnectionState
    public let activeDevice: AudioOutputDeviceInfo?
    public let outputSampleRateMode: OutputSampleRateMode
    public let routingValidation: RoutingValidationResult?
    public let requiresRoutingReview: Bool

    public var isConvertingSampleRate: Bool {
        outputSampleRateMode.isConverting
    }

    public var canSwitchDeviceTo48kHz: Bool {
        outputSampleRateMode.isAwaitingSwitchTo48kHz
    }

    public init(
        transportState: AudioTransportState,
        activeSongID: UUID?,
        preloadedNextSongID: UUID?,
        isNextSongPreloaded: Bool,
        currentFrame: Int64,
        trimStartFrame: Int64,
        trimEndFrame: Int64,
        elapsedSeconds: TimeInterval,
        remainingSeconds: TimeInterval,
        musicalFadeGain: Float,
        isMusicalFadeActive: Bool,
        isTestToneActive: Bool,
        canPlayTestTone: Bool,
        isLiveModeActive: Bool,
        isPreventingSleep: Bool,
        deviceConnectionState: DeviceConnectionState,
        activeDevice: AudioOutputDeviceInfo?,
        outputSampleRateMode: OutputSampleRateMode = .native48kHz,
        routingValidation: RoutingValidationResult?,
        requiresRoutingReview: Bool
    ) {
        self.transportState = transportState
        self.activeSongID = activeSongID
        self.preloadedNextSongID = preloadedNextSongID
        self.isNextSongPreloaded = isNextSongPreloaded
        self.currentFrame = currentFrame
        self.trimStartFrame = trimStartFrame
        self.trimEndFrame = trimEndFrame
        self.elapsedSeconds = elapsedSeconds
        self.remainingSeconds = remainingSeconds
        self.musicalFadeGain = musicalFadeGain
        self.isMusicalFadeActive = isMusicalFadeActive
        self.isTestToneActive = isTestToneActive
        self.canPlayTestTone = canPlayTestTone
        self.isLiveModeActive = isLiveModeActive
        self.isPreventingSleep = isPreventingSleep
        self.deviceConnectionState = deviceConnectionState
        self.activeDevice = activeDevice
        self.outputSampleRateMode = outputSampleRateMode
        self.routingValidation = routingValidation
        self.requiresRoutingReview = requiresRoutingReview
    }
}

/// Eventos de alto nivel emitidos por `AudioEngine` hacia la capa de interfaz o pruebas.
public enum AudioEngineEvent: Equatable, Sendable {
    case deviceChanged(DeviceSwitchReport)
    case deviceDisconnected(deviceUID: String, deviceName: String, wasPlaying: Bool, messageES: String)
    case deviceReconnectedAwaitingOperator(device: AudioOutputDeviceInfo, messageES: String)
    case sampleRateError(deviceName: String, actualSampleRate: Double, messageES: String)
    case sampleRateSwitchRequired(deviceName: String, currentSampleRate: Double, messageES: String)
    case sampleRateConversionChanged(deviceName: String, outputSampleRate: Double, isBluetooth: Bool, isActive: Bool, messageES: String)
    case songFinished(songID: UUID, nextSongID: UUID?, didAutoAdvance: Bool)
    case activeSongChanged(songID: UUID?)
    case routingInvalidated(RoutingValidationResult)
    case diskReadError(trackName: String, songID: UUID?, messageES: String)
}

/// Eventos reportados por un backend de salida de audio (hardware Core Audio HAL o simulado).
public enum AudioBackendEvent: Equatable, Sendable {
    case deviceListChanged([AudioOutputDeviceInfo])
    case deviceDisconnected(deviceUID: String, deviceName: String)
    case deviceReconnected(AudioOutputDeviceInfo)
    case sampleRateChanged(deviceUID: String, newSampleRate: Double)
    case channelConfigurationChanged(AudioOutputDeviceInfo)
}

/// Abstracción de salida multicanal directa que permite ejecutar el mismo callback C tanto
/// sobre Core Audio HAL real en macOS como sobre una salida simulada en pruebas automáticas (A1, A2).
public protocol AudioOutputBackend: AnyObject, Sendable {
    var currentDevice: AudioOutputDeviceInfo? { get }
    var isRunning: Bool { get }
    var onEvent: (@Sendable (AudioBackendEvent) -> Void)? { get set }

    /// Lista todas las interfaces con canales de salida disponibles.
    func availableDevices() -> [AudioOutputDeviceInfo]

    /// Selecciona explícitamente una interfaz por su `uid` persistente (nunca cambia sola a otra).
    @discardableResult
    func selectDevice(uid: String) throws -> AudioOutputDeviceInfo

    /// Consulta el estado actual (frecuencia y canales) de la interfaz seleccionada sin modificar el hardware.
    func refreshCurrentDevice() -> AudioOutputDeviceInfo?

    /// Cambia explícitamente la frecuencia nominal de la interfaz seleccionada (solo bajo acción del usuario).
    /// Lanza `SequenceCoreError.sampleRateMismatch` si el dispositivo no admite esa frecuencia o rechaza el cambio.
    @discardableResult
    func setSampleRate(_ targetSampleRate: Double) throws -> AudioOutputDeviceInfo

    /// Inicia la entrega de bloques hacia el callback de render C (`SeqEngine *`) a la frecuencia actual del dispositivo.
    func start(enginePointer: OpaquePointer) throws

    /// Detiene la entrega de bloques del dispositivo.
    func stop()
}

public extension AudioOutputBackend {
    func refreshCurrentDevice() -> AudioOutputDeviceInfo? {
        currentDevice
    }
}

extension BusID {
    /// Índice fijo en el motor C (`0..<SEQ_BUS_COUNT`).
    internal var engineIndex: Int32 {
        switch self {
        case .click: return 0
        case .guide: return 1
        case .drumsAndPercussion: return 2
        case .bassAndLoops: return 3
        case .keysPadsAndGuitars: return 4
        case .vocalsEffectsAndOther: return 5
        }
    }
}
