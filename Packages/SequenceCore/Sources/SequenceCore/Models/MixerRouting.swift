import Foundation

/// Límites y conversiones de ganancia en decibelios y lineal para la consola por pista y el fader maestro.
/// - Perilla GAIN por pista: -12 dB a +12 dB (0 dB por defecto).
/// - Fader por pista y fader maestro: -∞ (0.0) a +6 dB (~1.9952623 lineal; 1.0 = 0 dB).
/// - Ganancia combinada máxima por pista: +18 dB (~7.9432823 lineal).
public enum MixerGainBounds {
    public static let minimum: Float = 0.0
    public static let unity: Float = 1.0
    /// +6.0 dB en escala lineal (`10^(6/20)`).
    public static let maximum: Float = powf(10.0, 6.0 / 20.0)
    public static let minGainDB: Float = -12.0
    public static let maxGainDB: Float = 12.0
    public static let defaultGainDB: Float = 0.0
    public static let maxFaderDB: Float = 6.0
    /// +18.0 dB en escala lineal (`10^(18/20)`), suma de +12 dB de gain y +6 dB de fader.
    public static let maxCombinedTrackLinear: Float = powf(10.0, 18.0 / 20.0)

    /// Restringe el valor lineal de un fader (pista o maestro) al rango `[0.0, +6 dB]`.
    public static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return unity }
        return min(maximum, max(minimum, value))
    }

    /// Restringe la perilla GAIN al rango `[-12.0, +12.0]` dB.
    public static func clampGainDB(_ db: Float) -> Float {
        guard db.isFinite else { return defaultGainDB }
        return min(maxGainDB, max(minGainDB, db))
    }

    /// Convierte decibelios a ganancia lineal (`-∞` o `<= -96 dB` devuelve `0.0`).
    public static func linearGain(fromDecibels db: Float) -> Float {
        guard db.isFinite, db > -96.0 else { return 0.0 }
        return powf(10.0, db / 20.0)
    }

    /// Convierte ganancia lineal a decibelios (`<= 0.0` devuelve `-∞`).
    public static func decibels(fromLinearGain linear: Float) -> Float {
        guard linear.isFinite, linear > 0.0 else { return -.infinity }
        return 20.0 * log10f(linear)
    }

    /// Ganancia lineal combinada de una pista (`fader × 10^(gainDB / 20)`), limitada a +18 dB.
    public static func combinedTrackLinearGain(faderLinear: Float, gainDB: Float) -> Float {
        let fader = clamp(faderLinear)
        guard fader > 0.0 else { return 0.0 }
        let preGain = linearGain(fromDecibels: clampGainDB(gainDB))
        return min(maxCombinedTrackLinear, fader * preGain)
    }

    // MARK: - Curva de fader vertical tipo consola (0.0 abajo = -∞, 1.0 arriba = +6 dB)
    // Anclas exactas para alinear la escala 0 / -12 / -24 / -48 con la posición del fader:
    //   1.00 -> +6 dB
    //   0.80 ->  0 dB
    //   0.56 -> -12 dB
    //   0.34 -> -24 dB
    //   0.12 -> -48 dB
    //   0.00 -> -∞ (silencio exacto)

    public static let faderAnchorPositions: [(db: Float, position: Double)] = [
        (6.0, 1.00),
        (0.0, 0.80),
        (-12.0, 0.56),
        (-24.0, 0.34),
        (-48.0, 0.12)
    ]

    /// Función única de posición normalizada (`0.0` abajo = -∞ a `1.0` arriba = +6 dB)
    /// compartida por la escala `0 / -12 / -24 / -48`, el fader y el medidor.
    public static func consoleScalePosition(forDecibels db: Float) -> Double {
        guard db.isFinite else { return db > 0 ? 1.0 : 0.0 }
        let d = Double(db)
        if d >= 6.0 { return 1.0 }
        if d >= 0.0 {
            return 0.80 + (d / 6.0) * 0.20
        }
        if d >= -12.0 {
            return 0.56 + ((d + 12.0) / 12.0) * 0.24
        }
        if d >= -24.0 {
            return 0.34 + ((d + 24.0) / 12.0) * 0.22
        }
        if d >= -48.0 {
            return 0.12 + ((d + 48.0) / 24.0) * 0.22
        }
        if d >= -72.0 {
            return max(0.0, ((d + 72.0) / 24.0) * 0.12)
        }
        return 0.0
    }

    /// Función única de posición normalizada (`0.0` a `1.0`) a partir de un nivel lineal (`1.0` = 0 dB -> `0.80`).
    public static func consoleScalePosition(forLinearLevel linear: Float) -> Double {
        guard linear.isFinite, linear > 0.0001 else {
            return 0.0
        }
        return consoleScalePosition(forDecibels: decibels(fromLinearGain: linear))
    }

    public static func faderPosition(forLinearGain linear: Float) -> Double {
        consoleScalePosition(forLinearLevel: clamp(linear))
    }

    public static func linearGain(forFaderPosition position: Double) -> Float {
        let t = max(0.0, min(1.0, position))
        if t <= 0.004 {
            return 0.0
        }
        let db: Double
        if t >= 0.80 {
            db = ((t - 0.80) / 0.20) * 6.0
        } else if t >= 0.56 {
            db = -12.0 + ((t - 0.56) / 0.24) * 12.0
        } else if t >= 0.34 {
            db = -24.0 + ((t - 0.34) / 0.22) * 12.0
        } else if t >= 0.12 {
            db = -48.0 + ((t - 0.12) / 0.22) * 24.0
        } else {
            db = -72.0 + (t / 0.12) * 24.0
        }
        return clamp(linearGain(fromDecibels: Float(db)))
    }

    /// Posición normalizada (`0.0` abajo a `1.0` arriba) de un pico lineal en el medidor,
    /// usando exactamente la misma curva que la escala `0 / -12 / -24 / -48` y el fader.
    public static func meterFill(forLinearPeak peak: Float) -> Double {
        consoleScalePosition(forLinearLevel: peak)
    }

    /// Indica si un pico lineal supera 0 dBFS (`> 1.0`) y debe encender saturación.
    public static func isOverZeroDB(_ peak: Float) -> Bool {
        peak.isFinite && peak > 1.0
    }
}

/// Asignación de salida de una pista hacia canales físicos/lógicos de la interfaz (índices 1-based).
/// Permite elegir cualquier canal reportado por la interfaz sin asumir que todos son analógicos.
public enum OutputChannelAssignment: Codable, Equatable, Hashable, Sendable {
    /// Salida mono hacia un único canal (1-based, p. ej. 1 = Salida 1).
    case mono(channel: Int)
    /// Salida estéreo hacia un par de canales (1-based, p. ej. 3 y 4).
    case stereo(leftChannel: Int, rightChannel: Int)
    /// Sin salida asignada (no envía señal a ningún canal).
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

    /// Etiqueta legible en español independiente del dispositivo.
    public var displayNameES: String {
        switch self {
        case .mono(let channel):
            return "Salida \(channel) (Mono)"
        case .stereo(let left, let right):
            return "Salidas \(left)–\(right) (Estéreo)"
        case .unassigned:
            return "Sin salida"
        }
    }

    /// Etiqueta con número y nombre real de Core Audio si existe (p. ej. «3», «3 Aux», «3–4 Aux», «Sin salida»).
    public func formattedLabel(for device: AudioOutputDeviceInfo?) -> String {
        switch self {
        case .unassigned:
            return "Sin salida"
        case .mono(let channel):
            return device?.formattedMonoLabel(forChannel: channel) ?? "\(channel)"
        case .stereo(let left, let right):
            return device?.formattedStereoLabel(left: left, right: right) ?? "\(left)–\(right)"
        }
    }

    /// Lista todas las salidas disponibles de un dispositivo: pares estéreo adyacentes y salidas mono.
    public static func availableOptions(for channelCount: Int) -> (stereoPairs: [OutputChannelAssignment], monoChannels: [OutputChannelAssignment]) {
        guard channelCount > 0 else { return ([], []) }
        let mono = (1...channelCount).map { OutputChannelAssignment.mono(channel: $0) }
        let stereo: [OutputChannelAssignment]
        if channelCount >= 2 {
            stereo = (1..<channelCount).map { OutputChannelAssignment.stereo(leftChannel: $0, rightChannel: $0 + 1) }
        } else {
            stereo = []
        }
        return (stereo, mono)
    }
}

/// Estado heredado de mezcla y ruteo de un bus individual (mantenido para lectura y migración desde v1).
public struct BusMixState: Codable, Equatable, Hashable, Sendable {
    public let busID: BusID
    /// Volumen lineal heredado del bus.
    public var volume: Float
    /// Estado de silencio heredado del bus.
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
    /// Número total de canales de salida expuestos por la interfaz (analógicos, S/PDIF, ADAT, virtuales, etc.).
    public let outputChannelCount: Int
    /// Nombres descriptivos por canal 1-based (p. ej. "Salida 1" o el nombre reportado por Core Audio).
    public let channelNames: [String]
    /// Frecuencia de muestreo nominal actual del dispositivo en Hz.
    public let nominalSampleRate: Double
    /// Frecuencias de muestreo soportadas reportadas por el dispositivo.
    public let supportedSampleRates: [Double]
    /// Indica si corresponde a las bocinas/salida integrada del equipo (nunca usar como respaldo automático).
    public let isBuiltIn: Bool
    /// Indica si el dispositivo se conecta por Bluetooth (suena con retraso; usar solo para ensayo).
    public let isBluetooth: Bool

    public init(
        uid: String,
        name: String,
        manufacturer: String = "",
        outputChannelCount: Int,
        channelNames: [String]? = nil,
        nominalSampleRate: Double = LibraryAudioFormat.sampleRate,
        supportedSampleRates: [Double] = [LibraryAudioFormat.sampleRate],
        isBuiltIn: Bool = false,
        isBluetooth: Bool = false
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
        self.isBluetooth = isBluetooth
    }

    private enum CodingKeys: String, CodingKey {
        case uid, name, manufacturer, outputChannelCount, channelNames
        case nominalSampleRate, supportedSampleRates, isBuiltIn, isBluetooth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let uid = try c.decode(String.self, forKey: .uid)
        let name = try c.decode(String.self, forKey: .name)
        let manufacturer = try c.decodeIfPresent(String.self, forKey: .manufacturer) ?? ""
        let outputChannelCount = try c.decode(Int.self, forKey: .outputChannelCount)
        let channelNames = try c.decodeIfPresent([String].self, forKey: .channelNames)
        let nominalSampleRate = try c.decodeIfPresent(Double.self, forKey: .nominalSampleRate) ?? LibraryAudioFormat.sampleRate
        let supportedSampleRates = try c.decodeIfPresent([Double].self, forKey: .supportedSampleRates) ?? [nominalSampleRate]
        let isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        let isBluetooth = try c.decodeIfPresent(Bool.self, forKey: .isBluetooth) ?? false
        self.init(
            uid: uid,
            name: name,
            manufacturer: manufacturer,
            outputChannelCount: outputChannelCount,
            channelNames: channelNames,
            nominalSampleRate: nominalSampleRate,
            supportedSampleRates: supportedSampleRates,
            isBuiltIn: isBuiltIn,
            isBluetooth: isBluetooth
        )
    }

    /// Indica si la interfaz está operando actualmente a 48 kHz.
    public var isOperatingAt48kHz: Bool {
        abs(nominalSampleRate - LibraryAudioFormat.sampleRate) <= 1.0
    }

    /// Indica si la interfaz soporta la frecuencia nativa de 48 kHz.
    public var supports48kHz: Bool {
        if isOperatingAt48kHz {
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

    /// Devuelve el nombre reportado por Core Audio si existe y no es la etiqueta genérica «Salida N».
    public func coreAudioName(forChannel channel: Int) -> String? {
        guard channel >= 1 && channel <= channelNames.count else {
            return nil
        }
        let raw = channelNames[channel - 1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.caseInsensitiveCompare("Salida \(channel)") == .orderedSame
            || raw.caseInsensitiveCompare("Output \(channel)") == .orderedSame
            || raw == "\(channel)" {
            return nil
        }
        return raw
    }

    /// Etiqueta concisa para una salida mono: «3» o «3 Aux» si Core Audio provee nombre.
    public func formattedMonoLabel(forChannel channel: Int) -> String {
        if let name = coreAudioName(forChannel: channel) {
            return "\(channel) \(name)"
        }
        return "\(channel)"
    }

    /// Etiqueta concisa para un par estéreo: «3–4» o «3–4 Aux» si Core Audio provee nombre.
    public func formattedStereoLabel(left: Int, right: Int) -> String {
        let leftName = coreAudioName(forChannel: left)
        let rightName = coreAudioName(forChannel: right)
        switch (leftName, rightName) {
        case (nil, nil):
            return "\(left)–\(right)"
        case (let l?, let r?):
            let lBase = Self.stripPairSuffix(l, channelNumber: left, isLeft: true)
            let rBase = Self.stripPairSuffix(r, channelNumber: right, isLeft: false)
            if !lBase.isEmpty && lBase.caseInsensitiveCompare(rBase) == .orderedSame {
                return "\(left)–\(right) \(lBase)"
            }
            return "\(left)–\(right) \(l) / \(r)"
        case (let l?, nil):
            return "\(left)–\(right) \(l)"
        case (nil, let r?):
            return "\(left)–\(right) \(r)"
        }
    }

    private static func stripPairSuffix(_ name: String, channelNumber: Int, isLeft: Bool) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var suffixes = [
            " \(channelNumber)", "-\(channelNumber)", "_\(channelNumber)",
            " Left", " Right", " L", " R", " (L)", " (R)", " Izq", " Der", " Izquierda", " Derecha"
        ]
        suffixes.append(isLeft ? " 1" : " 2")
        for suffix in suffixes {
            if s.count > suffix.count && s.lowercased().hasSuffix(suffix.lowercased()) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return s
    }
}

/// Configuración persistente por dispositivo (v2): plantilla de salidas por tipo de instrumento y fader maestro.
public struct DeviceAudioConfiguration: Codable, Equatable, Hashable, Sendable {
    public let deviceUID: String
    public var deviceName: String
    public var lastKnownOutputChannelCount: Int
    /// Fader maestro del dispositivo (lineal: `0.0` = -∞, `1.0` = 0 dB, ~`1.995` = +6 dB).
    public var masterVolume: Float
    /// Plantilla opcional de salida por tipo de instrumento para canciones nuevas en este dispositivo.
    public var templateByCategory: [TrackCategory: OutputChannelAssignment]?
    public var updatedAt: Date

    public init(
        deviceUID: String,
        deviceName: String,
        lastKnownOutputChannelCount: Int,
        masterVolume: Float = MixerGainBounds.unity,
        templateByCategory: [TrackCategory: OutputChannelAssignment]? = nil,
        updatedAt: Date = Date()
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.lastKnownOutputChannelCount = max(0, lastKnownOutputChannelCount)
        self.masterVolume = MixerGainBounds.clamp(masterVolume)
        self.templateByCategory = templateByCategory
        self.updatedAt = updatedAt
    }

    /// Resuelve la salida predeterminada para una categoría en este dispositivo:
    /// usa la plantilla guardada si existe, o las predeterminadas de `DefaultRoutingFactory`.
    public func defaultAssignment(for category: TrackCategory, availableChannels: Int? = nil) -> OutputChannelAssignment {
        if let templateAssignment = templateByCategory?[category] {
            return templateAssignment
        }
        let channels = availableChannels ?? lastKnownOutputChannelCount
        return DefaultRoutingFactory.defaultAssignment(for: category, outputChannelCount: channels)
    }
}

/// Conflicto al guardar una plantilla de dispositivo cuando varias pistas del mismo tipo tienen salidas distintas (A6).
public struct CategoryTemplateConflictOption: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(assignment.displayNameES)|\(trackNames.joined(separator: ","))" }
    public let assignment: OutputChannelAssignment
    public let trackNames: [String]

    public init(assignment: OutputChannelAssignment, trackNames: [String]) {
        self.assignment = assignment
        self.trackNames = trackNames
    }
}

public struct CategoryTemplateConflict: Equatable, Hashable, Sendable, Identifiable {
    public var id: TrackCategory { category }
    public let category: TrackCategory
    public let options: [CategoryTemplateConflictOption]

    public init(category: TrackCategory, options: [CategoryTemplateConflictOption]) {
        self.category = category
        self.options = options
    }
}

/// Pista cuya salida asignada no existe en la interfaz activa (A8).
public struct InvalidTrackRoute: Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID { trackID }
    public let trackID: UUID
    public let trackName: String
    public let assignment: OutputChannelAssignment
    public let missingChannels: [Int]
    public let availableChannels: Int
    public let messageES: String

    public init(
        trackID: UUID,
        trackName: String,
        assignment: OutputChannelAssignment,
        missingChannels: [Int],
        availableChannels: Int
    ) {
        self.trackID = trackID
        self.trackName = trackName
        self.assignment = assignment
        self.missingChannels = missingChannels
        self.availableChannels = availableChannels
        let channelList = missingChannels.map(String.init).joined(separator: ", ")
        if availableChannels <= 0 {
            self.messageES = "La pista «\(trackName)» apunta a \(assignment.displayNameES), pero la interfaz no tiene salidas disponibles. Quedará en silencio."
        } else {
            self.messageES = "La pista «\(trackName)» apunta a la salida \(channelList), que no existe en esta interfaz (disponibles: 1 a \(availableChannels)). Quedará en silencio."
        }
    }
}

/// Resultado de validar las rutas por pista de una canción contra el número real de canales de una interfaz.
public struct TrackRoutingValidationResult: Equatable, Sendable {
    public let deviceUID: String
    public let availableChannels: Int
    public let invalidTracks: [InvalidTrackRoute]

    public var isValid: Bool {
        invalidTracks.isEmpty
    }

    public var warningsES: [String] {
        invalidTracks.map(\.messageES)
    }

    public init(deviceUID: String, availableChannels: Int, invalidTracks: [InvalidTrackRoute]) {
        self.deviceUID = deviceUID
        self.availableChannels = availableChannels
        self.invalidTracks = invalidTracks
    }
}

/// Aviso cuando Click o Guía comparten salida con pistas musicales (C3).
public struct CueMusicOverlapReport: Equatable, Sendable {
    public struct RecommendedTrackChange: Identifiable, Equatable, Sendable {
        public var id: UUID { trackID }
        public let trackID: UUID
        public let trackName: String
        public let category: TrackCategory
        public let currentAssignment: OutputChannelAssignment
        public let recommendedAssignment: OutputChannelAssignment

        public init(
            trackID: UUID,
            trackName: String,
            category: TrackCategory,
            currentAssignment: OutputChannelAssignment,
            recommendedAssignment: OutputChannelAssignment
        ) {
            self.trackID = trackID
            self.trackName = trackName
            self.category = category
            self.currentAssignment = currentAssignment
            self.recommendedAssignment = recommendedAssignment
        }
    }

    public let sharedChannels: [Int]
    public let cueTrackNames: [String]
    public let musicTrackNames: [String]
    public let recommendedChanges: [RecommendedTrackChange]
    public let messageES: String

    public init(
        sharedChannels: [Int],
        cueTrackNames: [String],
        musicTrackNames: [String],
        recommendedChanges: [RecommendedTrackChange]
    ) {
        self.sharedChannels = sharedChannels
        self.cueTrackNames = cueTrackNames
        self.musicTrackNames = musicTrackNames
        self.recommendedChanges = recommendedChanges
        let chList = sharedChannels.map(String.init).joined(separator: ", ")
        let plural = sharedChannels.count == 1 ? "la salida \(chList)" : "las salidas \(chList)"
        self.messageES = "Click o Guía comparten \(plural) con pistas musicales. El público podría escuchar la guía o el metrónomo."
    }
}

/// Lectura atómica de medidores post-fader por pista y en el maestro (E4).
public struct AudioMeterSnapshot: Equatable, Sendable {
    public let trackPeaks: [Float]
    public let trackClipped: [Bool]
    public let masterPeak: Float
    public let masterClipped: Bool

    public init(
        trackPeaks: [Float] = [],
        trackClipped: [Bool] = [],
        masterPeak: Float = 0.0,
        masterClipped: Bool = false
    ) {
        self.trackPeaks = trackPeaks
        self.trackClipped = trackClipped
        self.masterPeak = masterPeak
        self.masterClipped = masterClipped
    }

    public static let empty = AudioMeterSnapshot()
}

/// Informe de migración automática desde v1 (rutas/volúmenes por bus) a v2 (por pista).
public struct WorkspaceMigrationReport: Equatable, Sendable {
    public let didMigrate: Bool
    public let backupDirectoryURL: URL?
    public let recoveredOrphanAudioURL: URL?
    public let migratedSongCount: Int
    public let migratedDeviceCount: Int
    public let damagedFiles: [String]
    public let devicesWithDifferentBusMix: [String]
    public let warningsES: [String]

    public init(
        didMigrate: Bool = false,
        backupDirectoryURL: URL? = nil,
        recoveredOrphanAudioURL: URL? = nil,
        migratedSongCount: Int = 0,
        migratedDeviceCount: Int = 0,
        damagedFiles: [String] = [],
        devicesWithDifferentBusMix: [String] = [],
        warningsES: [String] = []
    ) {
        self.didMigrate = didMigrate
        self.backupDirectoryURL = backupDirectoryURL
        self.recoveredOrphanAudioURL = recoveredOrphanAudioURL
        self.migratedSongCount = migratedSongCount
        self.migratedDeviceCount = migratedDeviceCount
        self.damagedFiles = damagedFiles
        self.devicesWithDifferentBusMix = devicesWithDifferentBusMix
        self.warningsES = warningsES
    }

    public static let none = WorkspaceMigrationReport()
}

/// Perfil heredado completo de mezcla y ruteo de buses (mantenido para lectura y migración desde v1).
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

    public mutating func setState(_ state: BusMixState) {
        if let index = buses.firstIndex(where: { $0.busID == state.busID }) {
            buses[index] = state
        } else {
            buses.append(state)
        }
        updatedAt = Date()
    }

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

/// Bus cuya ruta apunta a una salida que no existe en la interfaz activa (heredado).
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

/// Resultado de validar una ruta contra el número real de canales de una interfaz.
public struct RoutingValidationResult: Equatable, Sendable {
    public let deviceUID: String
    public let availableChannels: Int
    public let invalidRoutes: [InvalidBusRoute]
    public let invalidTracks: [InvalidTrackRoute]

    public var isValid: Bool {
        invalidRoutes.isEmpty && invalidTracks.isEmpty
    }

    public var warningsES: [String] {
        invalidTracks.map(\.messageES) + invalidRoutes.map(\.messageES)
    }

    public init(
        deviceUID: String,
        availableChannels: Int,
        invalidRoutes: [InvalidBusRoute] = [],
        invalidTracks: [InvalidTrackRoute] = []
    ) {
        self.deviceUID = deviceUID
        self.availableChannels = availableChannels
        self.invalidRoutes = invalidRoutes
        self.invalidTracks = invalidTracks
    }
}

/// Informe emitido al seleccionar o cambiar de interfaz de audio.
public struct DeviceSwitchReport: Equatable, Sendable {
    public let previousDeviceUID: String?
    public let device: AudioOutputDeviceInfo
    public let deviceConfiguration: DeviceAudioConfiguration
    public let profile: DeviceRoutingProfile
    public let validation: RoutingValidationResult
    /// Siempre `true` cuando cambia la interfaz de audio o existen rutas inválidas.
    public let requiresRoutingReview: Bool
    /// Mensajes en español para presentar al operador.
    public let messagesES: [String]

    public init(
        previousDeviceUID: String?,
        device: AudioOutputDeviceInfo,
        deviceConfiguration: DeviceAudioConfiguration? = nil,
        profile: DeviceRoutingProfile,
        validation: RoutingValidationResult,
        requiresRoutingReview: Bool
    ) {
        self.previousDeviceUID = previousDeviceUID
        self.device = device
        self.deviceConfiguration = deviceConfiguration ?? DeviceAudioConfiguration(
            deviceUID: device.uid,
            deviceName: device.name,
            lastKnownOutputChannelCount: device.outputChannelCount
        )
        self.profile = profile
        self.validation = validation
        self.requiresRoutingReview = requiresRoutingReview

        var messages: [String] = []
        if previousDeviceUID != nil && previousDeviceUID != device.uid {
            messages.append("Se cambió la interfaz de audio a «\(device.name)» (\(device.outputChannelCount) salidas). Revisa la ruta de salidas antes de reproducir.")
        } else if requiresRoutingReview && validation.isValid {
            messages.append("Revisa la ruta de salidas configurada para «\(device.name)» (\(device.outputChannelCount) salidas).")
        }
        messages.append(contentsOf: validation.warningsES)
        self.messagesES = messages
    }
}

/// Generador de rutas predeterminadas por tipo de instrumento según el número de salidas de la interfaz (C1).
public enum DefaultRoutingFactory {
    /// Nota informativa requerida en la pantalla de rutas (C1).
    public static let virtualOutputsNoticeES = "Algunas salidas pueden ser virtuales o digitales; compruébalas con el tono de prueba."

    /// Crea un perfil heredado predeterminado (compatibilidad).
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

    /// Calcula la asignación de salida predeterminada para un tipo de instrumento (`TrackCategory`) según C1:
    /// - 1 salida: todo en 1.
    /// - 2 salidas: 1 Click y Guía, 2 música.
    /// - 3 salidas: 1 Click y Guía, 2–3 música en estéreo.
    /// - 4 a 9 salidas: 1 Click, 2 Guía, 3–4 toda la música (nunca >= 5).
    /// - 10 o más: 1 Click, 2 Guía, 3–4 batería/percusión, 5–6 bajo/loops,
    ///   7–8 teclas/pads/guitarras, 9–10 voces/efectos/demás (nunca >= 11).
    public static func defaultAssignment(
        for category: TrackCategory,
        outputChannelCount: Int
    ) -> OutputChannelAssignment {
        guard outputChannelCount > 0 else {
            return .unassigned
        }

        switch outputChannelCount {
        case 1:
            return .mono(channel: 1)

        case 2:
            switch category {
            case .click, .guide:
                return .mono(channel: 1)
            default:
                return .mono(channel: 2)
            }

        case 3:
            switch category {
            case .click, .guide:
                return .mono(channel: 1)
            default:
                return .stereo(leftChannel: 2, rightChannel: 3)
            }

        case 4...9:
            switch category {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            default:
                return .stereo(leftChannel: 3, rightChannel: 4)
            }

        default:
            // 10 o más salidas: nunca asignar automáticamente por encima de la 10.
            switch category {
            case .click:
                return .mono(channel: 1)
            case .guide:
                return .mono(channel: 2)
            case .drums, .percussion:
                return .stereo(leftChannel: 3, rightChannel: 4)
            case .bass, .loops:
                return .stereo(leftChannel: 5, rightChannel: 6)
            case .piano, .keys, .pads, .guitars:
                return .stereo(leftChannel: 7, rightChannel: 8)
            case .vocals, .effects, .strings, .brass, .other:
                return .stereo(leftChannel: 9, rightChannel: 10)
            }
        }
    }

    /// Calcula la asignación predeterminada equivalente para un `BusID` según las mismas reglas de C1.
    public static func defaultAssignment(for busID: BusID, outputChannelCount: Int) -> OutputChannelAssignment {
        switch busID {
        case .click:
            return defaultAssignment(for: TrackCategory.click, outputChannelCount: outputChannelCount)
        case .guide:
            return defaultAssignment(for: TrackCategory.guide, outputChannelCount: outputChannelCount)
        case .drumsAndPercussion:
            return defaultAssignment(for: TrackCategory.drums, outputChannelCount: outputChannelCount)
        case .bassAndLoops:
            return defaultAssignment(for: TrackCategory.bass, outputChannelCount: outputChannelCount)
        case .keysPadsAndGuitars:
            return defaultAssignment(for: TrackCategory.keys, outputChannelCount: outputChannelCount)
        case .vocalsEffectsAndOther:
            return defaultAssignment(for: TrackCategory.vocals, outputChannelCount: outputChannelCount)
        }
    }

    /// Valida las rutas resueltas de las pistas de una canción contra `1...availableChannels` (A8).
    public static func validateTrackRoutes(
        tracks: [Track],
        routes: [UUID: OutputChannelAssignment],
        deviceUID: String,
        availableChannels: Int
    ) -> TrackRoutingValidationResult {
        var invalid: [InvalidTrackRoute] = []
        for track in tracks {
            let assignment = routes[track.id] ?? defaultAssignment(for: track.category, outputChannelCount: availableChannels)
            let missing = assignment.referencedChannels.filter { $0 < 1 || $0 > availableChannels }
            if !missing.isEmpty {
                invalid.append(
                    InvalidTrackRoute(
                        trackID: track.id,
                        trackName: track.name,
                        assignment: assignment,
                        missingChannels: missing,
                        availableChannels: availableChannels
                    )
                )
            }
        }
        return TrackRoutingValidationResult(
            deviceUID: deviceUID,
            availableChannels: availableChannels,
            invalidTracks: invalid
        )
    }

    /// Detecta si Click o Guía comparten salida con pistas musicales (C3).
    /// Con 1 o 2 salidas, solo avisa si las pistas no coinciden con la ruta predeterminada.
    public static func detectCueMusicOverlap(
        tracks: [Track],
        routes: [UUID: OutputChannelAssignment],
        outputChannelCount: Int
    ) -> CueMusicOverlapReport? {
        guard outputChannelCount > 0, !tracks.isEmpty else { return nil }

        var cueChannels = Set<Int>()
        var musicChannels = Set<Int>()
        var cueTracksByChannel: [Int: [String]] = [:]
        var musicTracksByChannel: [Int: [String]] = [:]

        for track in tracks {
            let assignment = routes[track.id] ?? defaultAssignment(for: track.category, outputChannelCount: outputChannelCount)
            let validChannels = assignment.referencedChannels.filter { $0 >= 1 && $0 <= outputChannelCount }
            // Si la ruta tiene algún canal inexistente, la pista queda en silencio (A8), no suena por esa salida.
            guard validChannels.count == assignment.referencedChannels.count, !validChannels.isEmpty else {
                continue
            }
            if track.category.isCueSignal {
                for ch in validChannels {
                    cueChannels.insert(ch)
                    cueTracksByChannel[ch, default: []].append(track.name)
                }
            } else {
                for ch in validChannels {
                    musicChannels.insert(ch)
                    musicTracksByChannel[ch, default: []].append(track.name)
                }
            }
        }

        let shared = cueChannels.intersection(musicChannels).sorted()
        guard !shared.isEmpty else { return nil }

        // Con 1 o 2 salidas, solo avisar si no es la ruta predeterminada.
        if outputChannelCount <= 2 {
            let allMatchDefault = tracks.allSatisfy { track in
                let actual = routes[track.id] ?? defaultAssignment(for: track.category, outputChannelCount: outputChannelCount)
                let recommended = defaultAssignment(for: track.category, outputChannelCount: outputChannelCount)
                return actual == recommended
            }
            if allMatchDefault {
                return nil
            }
        }

        var cueNames: [String] = []
        var musicNames: [String] = []
        for ch in shared {
            for name in cueTracksByChannel[ch] ?? [] where !cueNames.contains(name) {
                cueNames.append(name)
            }
            for name in musicTracksByChannel[ch] ?? [] where !musicNames.contains(name) {
                musicNames.append(name)
            }
        }

        let recommendedChanges = tracks.map { track in
            let current = routes[track.id] ?? defaultAssignment(for: track.category, outputChannelCount: outputChannelCount)
            let recommended = defaultAssignment(for: track.category, outputChannelCount: outputChannelCount)
            return CueMusicOverlapReport.RecommendedTrackChange(
                trackID: track.id,
                trackName: track.name,
                category: track.category,
                currentAssignment: current,
                recommendedAssignment: recommended
            )
        }

        return CueMusicOverlapReport(
            sharedChannels: shared,
            cueTrackNames: cueNames,
            musicTrackNames: musicNames,
            recommendedChanges: recommendedChanges
        )
    }

    /// Valida un perfil heredado contra `1...availableChannels`.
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
