import Foundation

/// Rango válido de volumen lineal para pistas y buses (0.0 = silencio, 1.0 = 0 dB, 1.5 ≈ +3.5 dB).
public enum MixerGainBounds {
    public static let minimum: Float = 0.0
    public static let unity: Float = 1.0
    public static let maximum: Float = 1.5

    public static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return unity }
        return min(maximum, max(minimum, value))
    }
}

/// Asignación de salida de un bus hacia canales físicos/lógicos de la interfaz (índices 1-based).
/// Permite elegir cualquier canal reportado por la interfaz sin asumir que todos son analógicos (R4).
public enum OutputChannelAssignment: Codable, Equatable, Hashable, Sendable {
    /// Salida mono hacia un único canal (1-based, p. ej. 1 = Salida 1).
    case mono(channel: Int)
    /// Salida estéreo hacia un par de canales (1-based, p. ej. 3 y 4).
    case stereo(leftChannel: Int, rightChannel: Int)
    /// Bus sin salida asignada (no envía señal a ningún canal).
    case unassigned

    /// Lista de canales 1-based referenciados por esta asignación.
    public var referencedChannels: [Int] {
        switch self {
        case .mono(let channel):
            return [channel]
        case .stereo(let left, let right):
            return [left, right]
        case .unassigned:
            return []
        }
    }

    public var isStereo: Bool {
        if case .stereo = self { return true }
        return false
    }

    /// Etiqueta legible en español para mostrar en el mezclador y panel de ruteo.
    public var displayNameES: String {
        switch self {
        case .mono(let channel):
            return "Salida \(channel) (Mono)"
        case .stereo(let left, let right):
            return "Salidas \(left)–\(right) (Estéreo)"
        case .unassigned:
            return "Sin asignar"
        }
    }
}

/// Estado de mezcla y ruteo de un bus individual (R4).
public struct BusMixState: Codable, Equatable, Hashable, Sendable {
    public let busID: BusID
    /// Volumen lineal del bus (0.0 a 1.5; 1.0 = 0 dB).
    public var volume: Float
    /// Estado de silencio del bus.
    public var isMuted: Bool
    /// Canal mono o par estéreo asignado en la interfaz activa.
    public var outputAssignment: OutputChannelAssignment

    public init(
        busID: BusID,
        volume: Float = MixerGainBounds.unity,
        isMuted: Bool = false,
        outputAssignment: OutputChannelAssignment
    ) {
        self.busID = busID
        self.volume = MixerGainBounds.clamp(volume)
        self.isMuted = isMuted
        self.outputAssignment = outputAssignment
    }

    /// Ganancia efectiva aplicada por el motor en tiempo real.
    public var effectiveGain: Float {
        isMuted ? 0.0 : MixerGainBounds.clamp(volume)
    }
}

/// Descripción independiente de marca o modelo de una interfaz de audio reconocida por el sistema (R4).
public struct AudioOutputDeviceInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { uid }
    /// Identificador persistente del dispositivo (Core Audio `kAudioDevicePropertyDeviceUID`).
    public let uid: String
    /// Nombre visible del dispositivo.
    public let name: String
    /// Fabricante reportado por el sistema (informativo, nunca restringe compatibilidad).
    public let manufacturer: String
    /// Número total de canales de salida expuestos por la interfaz (analógicos, S/PDIF, ADAT, etc.).
    public let outputChannelCount: Int
    /// Nombres descriptivos por canal 1-based (p. ej. "Salida 1" o el nombre reportado por el controlador).
    public let channelNames: [String]
    /// Frecuencia de muestreo nominal actual del dispositivo en Hz.
    public let nominalSampleRate: Double
    /// Frecuencias de muestreo soportadas reportadas por el dispositivo.
    public let supportedSampleRates: [Double]
    /// Indica si corresponde a las bocinas/salida integrada del equipo (nunca usar como respaldo automático).
    public let isBuiltIn: Bool

    public init(
        uid: String,
        name: String,
        manufacturer: String = "",
        outputChannelCount: Int,
        channelNames: [String]? = nil,
        nominalSampleRate: Double = LibraryAudioFormat.sampleRate,
        supportedSampleRates: [Double] = [LibraryAudioFormat.sampleRate],
        isBuiltIn: Bool = false
    ) {
        self.uid = uid
        self.name = name
        self.manufacturer = manufacturer
        let clampedCount = max(0, outputChannelCount)
        self.outputChannelCount = clampedCount
        if let provided = channelNames, provided.count == clampedCount {
            self.channelNames = provided
        } else {
            self.channelNames = (1...max(1, clampedCount)).prefix(clampedCount).map { "Salida \($0)" }
        }
        self.nominalSampleRate = nominalSampleRate
        self.supportedSampleRates = supportedSampleRates
        self.isBuiltIn = isBuiltIn
    }

    /// Indica si la interfaz soporta la frecuencia obligatoria de 48 kHz.
    public var supports48kHz: Bool {
        if abs(nominalSampleRate - LibraryAudioFormat.sampleRate) <= 1.0 {
            return true
        }
        return supportedSampleRates.contains { abs($0 - LibraryAudioFormat.sampleRate) <= 1.0 }
    }

    /// Devuelve el nombre visible para un canal 1-based.
    public func displayName(forChannel channel: Int) -> String {
        guard channel >= 1 && channel <= channelNames.count else {
            return "Salida \(channel)"
        }
        return channelNames[channel - 1]
    }
}

/// Perfil completo de mezcla y ruteo de buses guardado para una interfaz de audio específica (R4).
public struct DeviceRoutingProfile: Codable, Equatable, Hashable, Sendable {
    public let deviceUID: String
    public var deviceName: String
    public var lastKnownOutputChannelCount: Int
    public var buses: [BusMixState]
    public var updatedAt: Date

    public init(
        deviceUID: String,
        deviceName: String,
        lastKnownOutputChannelCount: Int,
        buses: [BusMixState],
        updatedAt: Date = Date()
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.lastKnownOutputChannelCount = max(0, lastKnownOutputChannelCount)
        self.buses = Self.normalizedBuses(buses, outputChannelCount: lastKnownOutputChannelCount)
        self.updatedAt = updatedAt
    }

    /// Obtiene el estado de mezcla/ruteo para un bus concreto.
    public func state(for busID: BusID) -> BusMixState {
        if let existing = buses.first(where: { $0.busID == busID }) {
            return existing
        }
        return BusMixState(
            busID: busID,
            outputAssignment: DefaultRoutingFactory.defaultAssignment(
                for: busID,
                outputChannelCount: lastKnownOutputChannelCount
            )
        )
    }

    /// Actualiza el estado de un bus dentro del perfil.
    public mutating func setState(_ state: BusMixState) {
        if let index = buses.firstIndex(where: { $0.busID == state.busID }) {
            buses[index] = state
        } else {
            buses.append(state)
        }
        updatedAt = Date()
    }

    /// Garantiza que todos los buses definidos en `BusID.allCases` estén presentes en orden canónico.
    private static func normalizedBuses(_ input: [BusMixState], outputChannelCount: Int) -> [BusMixState] {
        let byID = Dictionary(uniqueKeysWithValues: input.map { ($0.busID, $0) })
        return BusID.allCases.map { busID in
            byID[busID] ?? BusMixState(
                busID: busID,
                outputAssignment: DefaultRoutingFactory.defaultAssignment(
                    for: busID,
                    outputChannelCount: outputChannelCount
                )
            )
        }
    }
}

/// Bus cuya ruta apunta a una salida que no existe en la interfaz activa (R4).
public struct InvalidBusRoute: Equatable, Hashable, Sendable {
    public let busID: BusID
    public let assignment: OutputChannelAssignment
    public let missingChannels: [Int]
    public let availableChannels: Int
    public let messageES: String

    public init(
        busID: BusID,
        assignment: OutputChannelAssignment,
        missingChannels: [Int],
        availableChannels: Int
    ) {
        self.busID = busID
        self.assignment = assignment
        self.missingChannels = missingChannels
        self.availableChannels = availableChannels
        let channelList = missingChannels.map(String.init).joined(separator: ", ")
        if availableChannels <= 0 {
            self.messageES = "El bus «\(busID.displayNameES)» apunta a \(assignment.displayNameES), pero la interfaz no tiene canales de salida disponibles."
        } else {
            self.messageES = "El bus «\(busID.displayNameES)» apunta a la salida \(channelList), que no existe en esta interfaz (disponibles: 1 a \(availableChannels))."
        }
    }
}

/// Resultado de validar una ruta de buses contra el número real de canales de una interfaz.
public struct RoutingValidationResult: Equatable, Sendable {
    public let deviceUID: String
    public let availableChannels: Int
    public let invalidRoutes: [InvalidBusRoute]

    public var isValid: Bool {
        invalidRoutes.isEmpty
    }

    public var warningsES: [String] {
        invalidRoutes.map(\.messageES)
    }

    public init(deviceUID: String, availableChannels: Int, invalidRoutes: [InvalidBusRoute]) {
        self.deviceUID = deviceUID
        self.availableChannels = availableChannels
        self.invalidRoutes = invalidRoutes
    }
}

/// Informe emitido al seleccionar o cambiar de interfaz de audio (R4).
public struct DeviceSwitchReport: Equatable, Sendable {
    public let previousDeviceUID: String?
    public let device: AudioOutputDeviceInfo
    public let profile: DeviceRoutingProfile
    public let validation: RoutingValidationResult
    /// Siempre `true` cuando cambia la interfaz de audio o existen rutas inválidas (R4).
    public let requiresRoutingReview: Bool
    /// Mensajes en español para presentar al operador.
    public let messagesES: [String]

    public init(
        previousDeviceUID: String?,
        device: AudioOutputDeviceInfo,
        profile: DeviceRoutingProfile,
        validation: RoutingValidationResult,
        requiresRoutingReview: Bool
    ) {
        self.previousDeviceUID = previousDeviceUID
        self.device = device
        self.profile = profile
        self.validation = validation
        self.requiresRoutingReview = requiresRoutingReview

        var messages: [String] = []
        if previousDeviceUID != nil && previousDeviceUID != device.uid {
            messages.append("Se cambió la interfaz de audio a «\(device.name)» (\(device.outputChannelCount) salidas). Revisa la ruta de buses antes de reproducir.")
        } else if requiresRoutingReview && validation.isValid {
            messages.append("Revisa la ruta de buses configurada para «\(device.name)» (\(device.outputChannelCount) salidas).")
        }
        messages.append(contentsOf: validation.warningsES)
        self.messagesES = messages
    }
}

/// Generador de rutas predeterminadas según el número de salidas de la interfaz (R4).
public enum DefaultRoutingFactory {
    /// Crea un perfil predeterminado para la interfaz indicada sin asumir marca ni modelo.
    public static func makeDefaultProfile(for device: AudioOutputDeviceInfo) -> DeviceRoutingProfile {
        let buses = BusID.allCases.map { busID in
            BusMixState(
                busID: busID,
                volume: MixerGainBounds.unity,
                isMuted: false,
                outputAssignment: defaultAssignment(for: busID, outputChannelCount: device.outputChannelCount)
            )
        }
        return DeviceRoutingProfile(
            deviceUID: device.uid,
            deviceName: device.name,
            lastKnownOutputChannelCount: device.outputChannelCount,
            buses: buses
        )
    }

    /// Calcula la asignación de salida predeterminada para un bus según el número de canales disponibles:
    /// - >= 10 salidas: 1 click, 2 guía, 3-4 batería/percusión, 5-6 bajo/loops, 7-8 teclas/pads/guitarras, 9-10 voces/efectos/demás.
    /// - 2 salidas: click y guía a la izquierda (1), pistas a la derecha (2).
    /// - Otros conteos: distribución segura dentro del rango disponible.
    public static func defaultAssignment(for busID: BusID, outputChannelCount: Int) -> OutputChannelAssignment {
        guard outputChannelCount > 0 else {
            return .unassigned
        }

        if outputChannelCount >= 10 {
            switch busID {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            case .drumsAndPercussion:
                return .stereo(leftChannel: 3, rightChannel: 4)
            case .bassAndLoops:
                return .stereo(leftChannel: 5, rightChannel: 6)
            case .keysPadsAndGuitars:
                return .stereo(leftChannel: 7, rightChannel: 8)
            case .vocalsEffectsAndOther:
                return .stereo(leftChannel: 9, rightChannel: 10)
            }
        }

        if outputChannelCount == 2 {
            switch busID {
            case .click, .guide:
                return .mono(channel: 1)
            case .drumsAndPercussion, .bassAndLoops, .keysPadsAndGuitars, .vocalsEffectsAndOther:
                return .mono(channel: 2)
            }
        }

        if outputChannelCount == 1 {
            return .mono(channel: 1)
        }

        if outputChannelCount == 3 {
            switch busID {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            case .drumsAndPercussion, .bassAndLoops, .keysPadsAndGuitars, .vocalsEffectsAndOther:
                return .mono(channel: 3)
            }
        }

        if outputChannelCount <= 5 {
            switch busID {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            case .drumsAndPercussion, .bassAndLoops, .keysPadsAndGuitars, .vocalsEffectsAndOther:
                return .stereo(leftChannel: 3, rightChannel: 4)
            }
        }

        if outputChannelCount <= 7 {
            switch busID {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            case .drumsAndPercussion, .bassAndLoops:
                return .stereo(leftChannel: 3, rightChannel: 4)
            case .keysPadsAndGuitars, .vocalsEffectsAndOther:
                return .stereo(leftChannel: 5, rightChannel: 6)
            }
        }

        // 8 o 9 salidas
        switch busID {
        case .click:
            return .mono(channel: 1)
        case .guide:
            return .mono(channel: 2)
        case .drumsAndPercussion:
            return .stereo(leftChannel: 3, rightChannel: 4)
        case .bassAndLoops:
            return .stereo(leftChannel: 5, rightChannel: 6)
        case .keysPadsAndGuitars, .vocalsEffectsAndOther:
            return .stereo(leftChannel: 7, rightChannel: 8)
        }
    }

    /// Valida que todos los canales referenciados por cada bus existan en `1...availableChannels`.
    public static func validate(profile: DeviceRoutingProfile, availableChannels: Int) -> RoutingValidationResult {
        var invalid: [InvalidBusRoute] = []
        for bus in profile.buses {
            let missing = bus.outputAssignment.referencedChannels.filter { $0 < 1 || $0 > availableChannels }
            if !missing.isEmpty {
                invalid.append(
                    InvalidBusRoute(
                        busID: bus.busID,
                        assignment: bus.outputAssignment,
                        missingChannels: missing,
                        availableChannels: availableChannels
                    )
                )
            }
        }
        return RoutingValidationResult(
            deviceUID: profile.deviceUID,
            availableChannels: availableChannels,
            invalidRoutes: invalid
        )
    }
}
