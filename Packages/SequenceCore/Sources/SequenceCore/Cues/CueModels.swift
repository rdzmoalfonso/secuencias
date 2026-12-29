import CryptoKit
import Foundation

// MARK: - Catálogo universal de indicaciones (C1)

/// Tipo de entrada en `indicaciones.json`.
public enum CueVoiceKind: String, Codable, Equatable, Hashable, Sendable {
    case indicacion
    case numero
}

/// Entrada individual del índice oficial `App/Resources/Indicaciones/indicaciones.json`.
public struct UniversalCueEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    /// Milisegundos desde el inicio del WAV hasta el inicio de la parte fuerte de la palabra.
    public let golpeMs: Double
    public let nombre: String
    public let texto: String
    public let archivo: String
    public let tipo: CueVoiceKind

    private enum CodingKeys: String, CodingKey {
        case id
        case golpeMs = "golpe_ms"
        case nombre
        case texto
        case archivo
        case tipo
    }

    public init(
        id: String,
        golpeMs: Double,
        nombre: String,
        texto: String,
        archivo: String,
        tipo: CueVoiceKind
    ) {
        self.id = id
        self.golpeMs = golpeMs
        self.nombre = nombre
        self.texto = texto
        self.archivo = archivo
        self.tipo = tipo
    }
}

/// Índice completo de indicaciones universales (`indicaciones.json`).
public struct UniversalCueCatalog: Codable, Equatable, Sendable {
    public let version: Int
    public let idioma: String
    public let voz: String
    public let indicaciones: [UniversalCueEntry]

    public init(version: Int, idioma: String, voz: String, indicaciones: [UniversalCueEntry]) {
        self.version = version
        self.idioma = idioma
        self.voz = voz
        self.indicaciones = indicaciones
    }

    public func entry(forID id: String) -> UniversalCueEntry? {
        indicaciones.first { $0.id == id }
    }

    public var cueEntries: [UniversalCueEntry] {
        indicaciones.filter { $0.tipo == .indicacion }
    }

    public var numberEntries: [UniversalCueEntry] {
        indicaciones.filter { $0.tipo == .numero }
    }
}

/// Definiciones base de las 33 indicaciones universales y 8 números (C1 / A2).
public enum UniversalCuePreset {
    public struct Definition: Equatable, Hashable, Sendable, Identifiable {
        public let id: String
        public let displayName: String
        public let fileName: String
        public let kind: CueVoiceKind

        public init(id: String, displayName: String, fileName: String, kind: CueVoiceKind) {
            self.id = id
            self.displayName = displayName
            self.fileName = fileName
            self.kind = kind
        }
    }

    public static let baseCues: [Definition] = [
        Definition(id: "intro", displayName: "Intro", fileName: "intro.wav", kind: .indicacion),
        Definition(id: "verso", displayName: "Verso", fileName: "verso.wav", kind: .indicacion),
        Definition(id: "verso-1", displayName: "Verso", fileName: "verso-1.wav", kind: .indicacion),
        Definition(id: "verso-2", displayName: "Segundo verso", fileName: "verso-2.wav", kind: .indicacion),
        Definition(id: "verso-3", displayName: "Tercer verso", fileName: "verso-3.wav", kind: .indicacion),
        Definition(id: "verso-4", displayName: "Cuarto verso", fileName: "verso-4.wav", kind: .indicacion),
        Definition(id: "precoro", displayName: "Precoro", fileName: "precoro.wav", kind: .indicacion),
        Definition(id: "coro", displayName: "Coro", fileName: "coro.wav", kind: .indicacion),
        Definition(id: "coro-1", displayName: "Coro", fileName: "coro-1.wav", kind: .indicacion),
        Definition(id: "coro-2", displayName: "Segundo coro", fileName: "coro-2.wav", kind: .indicacion),
        Definition(id: "coro-3", displayName: "Tercer coro", fileName: "coro-3.wav", kind: .indicacion),
        Definition(id: "coro-4", displayName: "Cuarto coro", fileName: "coro-4.wav", kind: .indicacion),
        Definition(id: "puente", displayName: "Puente", fileName: "puente.wav", kind: .indicacion),
        Definition(id: "puente-1", displayName: "Puente", fileName: "puente-1.wav", kind: .indicacion),
        Definition(id: "puente-2", displayName: "Segundo puente", fileName: "puente-2.wav", kind: .indicacion),
        Definition(id: "puente-3", displayName: "Tercer puente", fileName: "puente-3.wav", kind: .indicacion),
        Definition(id: "instrumental", displayName: "Instrumental", fileName: "instrumental.wav", kind: .indicacion),
        Definition(id: "solo", displayName: "Solo", fileName: "solo.wav", kind: .indicacion),
        Definition(id: "interludio", displayName: "Interludio", fileName: "interludio.wav", kind: .indicacion),
        Definition(id: "vamp", displayName: "Vamp", fileName: "vamp.wav", kind: .indicacion),
        Definition(id: "acapella", displayName: "Acapella", fileName: "acapella.wav", kind: .indicacion),
        Definition(id: "final", displayName: "Final", fileName: "final.wav", kind: .indicacion),
        Definition(id: "repetir", displayName: "Repetir", fileName: "repetir.wav", kind: .indicacion),
        Definition(id: "ultima-vez", displayName: "Última vez", fileName: "ultima-vez.wav", kind: .indicacion),
        Definition(id: "otra-vez", displayName: "Otra vez", fileName: "otra-vez.wav", kind: .indicacion),
        Definition(id: "entra-bateria", displayName: "Entra batería", fileName: "entra-bateria.wav", kind: .indicacion),
        Definition(id: "sale-bateria", displayName: "Sale batería", fileName: "sale-bateria.wav", kind: .indicacion),
        Definition(id: "entra-banda", displayName: "Entra banda", fileName: "entra-banda.wav", kind: .indicacion),
        Definition(id: "solo-voces", displayName: "Solo voces", fileName: "solo-voces.wav", kind: .indicacion),
        Definition(id: "suave", displayName: "Suave", fileName: "suave.wav", kind: .indicacion),
        Definition(id: "sube", displayName: "Sube", fileName: "sube.wav", kind: .indicacion),
        Definition(id: "corte", displayName: "Corte", fileName: "corte.wav", kind: .indicacion),
        Definition(id: "todos", displayName: "Todos", fileName: "todos.wav", kind: .indicacion)
    ]

    /// Indicaciones retiradas de la lista por repetidas. Conservan su audio para las canciones que ya las usan.
    /// «verso-1», «coro-1» y «puente-1» dicen y muestran lo mismo que su versión sin número: un número hablado
    /// se confundía con el conteo.
    public static let retiredCueIDs: Set<String> = ["vamp", "otra-vez", "verso-1", "coro-1", "puente-1"]

    /// Indicaciones que se ofrecen al usuario.
    public static var selectableCues: [Definition] {
        baseCues.filter { !retiredCueIDs.contains($0.id) }
    }

    public static let numbers: [Definition] = [
        Definition(id: "numero-1", displayName: "Uno", fileName: "numero-1.wav", kind: .numero),
        Definition(id: "numero-2", displayName: "Dos", fileName: "numero-2.wav", kind: .numero),
        Definition(id: "numero-3", displayName: "Tres", fileName: "numero-3.wav", kind: .numero),
        Definition(id: "numero-4", displayName: "Cuatro", fileName: "numero-4.wav", kind: .numero),
        Definition(id: "numero-5", displayName: "Cinco", fileName: "numero-5.wav", kind: .numero),
        Definition(id: "numero-6", displayName: "Seis", fileName: "numero-6.wav", kind: .numero),
        Definition(id: "numero-7", displayName: "Siete", fileName: "numero-7.wav", kind: .numero),
        Definition(id: "numero-8", displayName: "Ocho", fileName: "numero-8.wav", kind: .numero)
    ]

    public static var all: [Definition] {
        baseCues + numbers
    }

    public static func definition(forID id: String) -> Definition? {
        all.first { $0.id == id }
    }

    /// Identificador universal para un número de tiempo (1..8, cíclico si el compás supera 8).
    public static func numberID(for beatNumber: Int) -> String {
        let clamped = ((max(1, beatNumber) - 1) % 8) + 1
        return "numero-\(clamped)"
    }
}

// MARK: - Voces personalizadas y reemplazos de universales (A2, C3, C4, C5)

/// Texto propio reutilizable entre canciones (puede quedar sin audio como «Falta grabar»).
public struct CustomCuePhrase: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// Ruta relativa al directorio raíz del workspace (p. ej. `Voices/Custom/<id>.wav`), o `nil` si falta grabar.
    public var relativeAudioPath: String?
    /// Tiempo en ms desde el inicio del archivo hasta la parte fuerte de la palabra.
    public var golpeMs: Double
    /// Duración en muestras a 48 kHz (0 si falta grabar).
    public var durationFrames: Int64
    /// Suma SHA-256 del archivo de audio para detectar cambios.
    public var contentHash: String?
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        relativeAudioPath: String? = nil,
        golpeMs: Double = 0,
        durationFrames: Int64 = 0,
        contentHash: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.relativeAudioPath = relativeAudioPath
        self.golpeMs = max(0, golpeMs)
        self.durationFrames = max(0, durationFrames)
        self.contentHash = contentHash
        self.updatedAt = updatedAt
    }

    public var isRecorded: Bool {
        relativeAudioPath != nil && durationFrames > 0
    }
}

/// Reemplazo personalizado de cualquier audio universal (incluidos los números 1..8) (C4).
public struct UniversalVoiceOverride: Codable, Equatable, Hashable, Sendable {
    public let universalID: String
    public var relativeAudioPath: String
    public var golpeMs: Double
    public var durationFrames: Int64
    public var contentHash: String
    public var updatedAt: Date

    public init(
        universalID: String,
        relativeAudioPath: String,
        golpeMs: Double,
        durationFrames: Int64,
        contentHash: String,
        updatedAt: Date = Date()
    ) {
        self.universalID = universalID
        self.relativeAudioPath = relativeAudioPath
        self.golpeMs = max(0, golpeMs)
        self.durationFrames = max(0, durationFrames)
        self.contentHash = contentHash
        self.updatedAt = updatedAt
    }
}

/// Biblioteca global de textos personalizados y reemplazos de voces universales.
public struct CueVoiceLibrary: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var customPhrases: [CustomCuePhrase]
    public var universalOverrides: [String: UniversalVoiceOverride]
    /// Ajuste a mano por voz, en ms: negativo la adelanta, positivo la atrasa. Se suma al cálculo automático.
    public var timingAdjustmentsMs: [String: Double] = [:]
    /// Versión del cálculo automático con la que se alinearon las grabaciones propias.
    public var alignmentVersion: Int?

    public static let currentAlignmentVersion = 2
    public static let timingAdjustmentLimitMs = 300.0

    public static func timingKey(for phrase: CuePhraseSource) -> String? {
        switch phrase {
        case .universal(let id): return "universal:\(id)"
        case .custom(let id): return "custom:\(id.uuidString)"
        case .countOnly: return nil
        }
    }

    public func timingAdjustmentMs(for phrase: CuePhraseSource) -> Double {
        Self.timingKey(for: phrase).flatMap { timingAdjustmentsMs[$0] } ?? 0
    }

    public init(
        schemaVersion: Int = CueVoiceLibrary.currentSchemaVersion,
        customPhrases: [CustomCuePhrase] = [],
        universalOverrides: [String: UniversalVoiceOverride] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.customPhrases = customPhrases
        self.universalOverrides = universalOverrides
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case customPhrases
        case universalOverrides
        case timingAdjustmentsMs
        case alignmentVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.customPhrases = try container.decode([CustomCuePhrase].self, forKey: .customPhrases)
        self.universalOverrides = try container.decode([String: UniversalVoiceOverride].self, forKey: .universalOverrides)
        self.timingAdjustmentsMs = try container.decodeIfPresent([String: Double].self, forKey: .timingAdjustmentsMs) ?? [:]
        self.alignmentVersion = try container.decodeIfPresent(Int.self, forKey: .alignmentVersion)
    }

    public func customPhrase(id: UUID) -> CustomCuePhrase? {
        customPhrases.first { $0.id == id }
    }
}

// MARK: - Indicaciones musicales por canción (A1–A5)

/// Fuente de la indicación hablada.
public enum CuePhraseSource: Codable, Equatable, Hashable, Sendable {
    case universal(id: String)
    case custom(phraseID: UUID)
    case countOnly
}

/// Anticipación con la que se dice la indicación antes del punto musical (A3).
public enum CueLeadIn: Codable, Equatable, Hashable, Sendable {
    case bars(Double)
    case beats(Double)
    case seconds(Double)

    public static let defaultOneBar: CueLeadIn = .bars(1.0)

    public var displayNameES: String {
        switch self {
        case .bars(let value):
            if abs(value) < 1e-6 { return "Sin anticipación (en el punto)" }
            if abs(value - 1.0) < 1e-6 { return "1 compás antes" }
            if abs(value - value.rounded()) < 1e-6 {
                return "\(Int(value.rounded())) compases antes"
            }
            return String(format: "%.1f compases antes", value)
        case .beats(let value):
            if abs(value) < 1e-6 { return "Sin anticipación" }
            if abs(value - 1.0) < 1e-6 { return "1 tiempo antes" }
            if abs(value - value.rounded()) < 1e-6 {
                return "\(Int(value.rounded())) tiempos antes"
            }
            return String(format: "%.1f tiempos antes", value)
        case .seconds(let value):
            if abs(value) < 1e-6 { return "Sin anticipación" }
            return String(format: "%.2f s antes", value)
        }
    }
}

/// Conteo opcional antes del punto musical (A4).
public enum CueCountIn: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none
    case oneBar
    case twoBars

    public var barCount: Int {
        switch self {
        case .none: return 0
        case .oneBar: return 1
        case .twoBars: return 2
        }
    }

    public var displayNameES: String {
        switch self {
        case .none: return "Sin conteo"
        case .oneBar: return "1 compás"
        case .twoBars: return "2 compases"
        }
    }
}

/// Indicación musical individual, separada del audio y con identificador estable para futuras repeticiones y saltos (A3).
public struct CueEvent: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    /// Punto musical al que se refiere la indicación (en muestras a 48 kHz, p. ej. donde empieza el coro).
    public var targetFrame: Int64
    /// Palabra o indicación a decir (universal, personalizada o solo conteo).
    public var phrase: CuePhraseSource
    /// Anticipación con la que se dice la indicación (1 compás por defecto, ajustable).
    public var leadIn: CueLeadIn
    /// Conteo opcional de 1 o 2 compases antes de `targetFrame`.
    public var countIn: CueCountIn
    /// Nota opcional para uso futuro o referencia visual.
    public var note: String?

    public init(
        id: UUID = UUID(),
        targetFrame: Int64,
        phrase: CuePhraseSource,
        leadIn: CueLeadIn = .defaultOneBar,
        countIn: CueCountIn = .none,
        note: String? = nil
    ) {
        self.id = id
        self.targetFrame = max(0, targetFrame)
        self.phrase = phrase
        self.leadIn = leadIn
        self.countIn = countIn
        self.note = note
    }
}

// MARK: - Pulso, subdivisiones y marcadores de compás «1» (B1–B3)

public enum BeatGridSource: String, Codable, Equatable, Hashable, Sendable {
    case detectedFromClick
    case manual
    case disabled
}

public enum ClickSubdivisionMode: Codable, Equatable, Hashable, Sendable {
    /// Cada golpe del click es un tiempo.
    case everyHitIsBeat
    /// El click marca subdivisiones 2:1 y los tiempos son los golpes pares (0, 2, 4, ...).
    case everySecondHitStartingEven
    /// El click marca subdivisiones 2:1 y los tiempos son los golpes impares (1, 3, 5, ...).
    case everySecondHitStartingOdd
    /// Subdivisión personalizada (cada `divisor` golpes iniciando en `phaseOffset`).
    case custom(divisor: Int, phaseOffset: Int)

    public var divisor: Int {
        switch self {
        case .everyHitIsBeat: return 1
        case .everySecondHitStartingEven, .everySecondHitStartingOdd: return 2
        case .custom(let divisor, _): return max(1, divisor)
        }
    }

    public var phaseOffset: Int {
        switch self {
        case .everyHitIsBeat, .everySecondHitStartingEven: return 0
        case .everySecondHitStartingOdd: return 1
        case .custom(let divisor, let phase):
            let d = max(1, divisor)
            return ((phase % d) + d) % d
        }
    }

    public var displayNameES: String {
        switch self {
        case .everyHitIsBeat:
            return "Cada golpe es un tiempo"
        case .everySecondHitStartingEven:
            return "Corcheas (tiempo en golpes 1, 3, 5…)"
        case .everySecondHitStartingOdd:
            return "Corcheas (tiempo en golpes 2, 4, 6…)"
        case .custom(let divisor, let phase):
            return "Cada \(divisor) golpes (inicio \(phase + 1))"
        }
    }
}

/// Propuesta automática de subdivisión cuando el click alterna tonos o va rápido (B2).
public struct ClickSubdivisionProposal: Codable, Equatable, Hashable, Sendable {
    public let rawHitBPM: Double
    public let proposedBeatBPM: Double
    public let rawIntervalMs: Double
    public let proposedBeatIntervalMs: Double
    public let recommendedMode: ClickSubdivisionMode
    public let hasAlternatingTones: Bool
    public let accentedIsEven: Bool
    public let explanationES: String

    public init(
        rawHitBPM: Double,
        proposedBeatBPM: Double,
        rawIntervalMs: Double,
        proposedBeatIntervalMs: Double,
        recommendedMode: ClickSubdivisionMode,
        hasAlternatingTones: Bool,
        accentedIsEven: Bool,
        explanationES: String
    ) {
        self.rawHitBPM = rawHitBPM
        self.proposedBeatBPM = proposedBeatBPM
        self.rawIntervalMs = rawIntervalMs
        self.proposedBeatIntervalMs = proposedBeatIntervalMs
        self.recommendedMode = recommendedMode
        self.hasAlternatingTones = hasAlternatingTones
        self.accentedIsEven = accentedIsEven
        self.explanationES = explanationES
    }
}

/// Marca confirmada por el usuario de un golpe como tiempo «1» del compás (B2).
/// Se pueden añadir varias si cambia el compás más adelante en la canción.
public struct DownbeatMarker: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var frame: Int64
    /// Compás opcional a partir de esta marca (si es `nil`, usa el compás de la canción o el de la marca anterior).
    public var timeSignature: TimeSignature?

    public init(id: UUID = UUID(), frame: Int64, timeSignature: TimeSignature? = nil) {
        self.id = id
        self.frame = max(0, frame)
        self.timeSignature = timeSignature
    }
}

/// Mapa de pulso de una canción (detectado del click, manual o desactivado) (B1–B3).
public struct SongBeatGrid: Codable, Equatable, Hashable, Sendable {
    public var source: BeatGridSource
    public var clickTrackID: UUID?
    /// Golpes crudos detectados en la pista de click (en muestras a 48 kHz).
    public var detectedOnsetsFrames: [Int64]
    /// Para cada golpe crudo, indica si pertenecía al tono/grupo acentuado cuando hay alternancia de dos tonos.
    public var detectedAccentFlags: [Bool]
    /// Secuencia cruda tras rellenar golpes faltantes (para re-aplicar subdivisión al instante sin re-leer audio).
    public var gapFilledOnsetsFrames: [Int64]
    public var subdivisionMode: ClickSubdivisionMode
    public var subdivisionProposal: ClickSubdivisionProposal?
    /// Marcas de «1» del compás confirmadas explícitamente por el usuario (nunca se adivina sin confirmación).
    public var downbeatMarkers: [DownbeatMarker]
    public var manualTempoBPM: Double?
    public var manualFirstBeatFrame: Int64?
    /// Permite apagar el ajuste al pulso (B3).
    public var snapToBeatEnabled: Bool
    /// Tiempos finales resueltos (en muestras a 48 kHz) listos para alinear indicaciones y conteos.
    public var beatFrames: [Int64]
    /// Confianza de la detección automática (`0.0...1.0`).
    public var confidence: Double
    /// Huella del audio de click analizado.
    public var analysisAudioHash: String?

    public init(
        source: BeatGridSource = .disabled,
        clickTrackID: UUID? = nil,
        detectedOnsetsFrames: [Int64] = [],
        detectedAccentFlags: [Bool] = [],
        gapFilledOnsetsFrames: [Int64] = [],
        subdivisionMode: ClickSubdivisionMode = .everyHitIsBeat,
        subdivisionProposal: ClickSubdivisionProposal? = nil,
        downbeatMarkers: [DownbeatMarker] = [],
        manualTempoBPM: Double? = nil,
        manualFirstBeatFrame: Int64? = nil,
        snapToBeatEnabled: Bool = true,
        beatFrames: [Int64] = [],
        confidence: Double = 0.0,
        analysisAudioHash: String? = nil
    ) {
        self.source = source
        self.clickTrackID = clickTrackID
        self.detectedOnsetsFrames = detectedOnsetsFrames
        self.detectedAccentFlags = detectedAccentFlags
        self.gapFilledOnsetsFrames = gapFilledOnsetsFrames
        self.subdivisionMode = subdivisionMode
        self.subdivisionProposal = subdivisionProposal
        self.downbeatMarkers = downbeatMarkers.sorted { $0.frame < $1.frame }
        self.manualTempoBPM = manualTempoBPM
        self.manualFirstBeatFrame = manualFirstBeatFrame
        self.snapToBeatEnabled = snapToBeatEnabled
        self.beatFrames = beatFrames
        self.confidence = confidence
        self.analysisAudioHash = analysisAudioHash
    }

    public static let empty = SongBeatGrid()

    public var isDownbeatConfirmed: Bool {
        !downbeatMarkers.isEmpty
    }

    public var isReliableDetection: Bool {
        source == .detectedFromClick && confidence >= 0.55 && beatFrames.count >= 4
    }
}

// MARK: - Estado de mezcla del canal Indicaciones y documento por canción (D1–D4)

public struct CueTrackMixState: Codable, Equatable, Hashable, Sendable {
    public var volume: Float
    public var gainDB: Float
    public var isMuted: Bool
    public var isSolo: Bool

    public init(
        volume: Float = MixerGainBounds.unity,
        gainDB: Float = MixerGainBounds.defaultGainDB,
        isMuted: Bool = false,
        isSolo: Bool = false
    ) {
        self.volume = MixerGainBounds.clamp(volume)
        self.gainDB = MixerGainBounds.clampGainDB(gainDB)
        self.isMuted = isMuted
        self.isSolo = isSolo
    }

    public static let `default` = CueTrackMixState()
}

/// Documento atómico de indicaciones, pulso y mezcla de la pista «Indicaciones» para una canción.
public struct SongCueDocument: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public let songID: UUID
    public var cues: [CueEvent]
    public var beatGrid: SongBeatGrid
    public var mixState: CueTrackMixState
    /// Firma de versión/hash de la pista generada actualmente en disco (para detectar cambios en audios universales o propios, C2).
    public var renderedTrackSignature: String?
    /// Ruta relativa al directorio raíz del workspace (p. ej. `Cues/<songID>/indicaciones.wav`).
    public var renderedTrackRelativePath: String?
    public var updatedAt: Date

    public init(
        schemaVersion: Int = SongCueDocument.currentSchemaVersion,
        songID: UUID,
        cues: [CueEvent] = [],
        beatGrid: SongBeatGrid = .empty,
        mixState: CueTrackMixState = .default,
        renderedTrackSignature: String? = nil,
        renderedTrackRelativePath: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.songID = songID
        self.cues = cues.sorted { $0.targetFrame < $1.targetFrame }
        self.beatGrid = beatGrid
        self.mixState = mixState
        self.renderedTrackSignature = renderedTrackSignature
        self.renderedTrackRelativePath = renderedTrackRelativePath
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case songID
        case cues
        case beatGrid
        case mixState
        case renderedTrackSignature
        case renderedTrackRelativePath
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.songID = try container.decode(UUID.self, forKey: .songID)
        let decodedCues = try container.decode([CueEvent].self, forKey: .cues)
        self.cues = decodedCues.sorted { $0.targetFrame < $1.targetFrame }
        self.beatGrid = try container.decode(SongBeatGrid.self, forKey: .beatGrid)
        self.mixState = try container.decode(CueTrackMixState.self, forKey: .mixState)
        self.renderedTrackSignature = try container.decodeIfPresent(String.self, forKey: .renderedTrackSignature)
        self.renderedTrackRelativePath = try container.decodeIfPresent(String.self, forKey: .renderedTrackRelativePath)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

// MARK: - Soporte de pista sintética «Indicaciones» (D1, D4)

/// Utilidades deterministas para representar el canal «Indicaciones» como una pista más del motor
/// sin modificar jamás las pistas importadas de `Song.tracks`.
public enum CueTrackSupport {
    public static let displayName = "Indicaciones"
    public static let fileName = "indicaciones.wav"

    /// Identificador determinista único de la pista «Indicaciones» para cada canción.
    /// Permite persistir su salida propia en `RoutingStore` de forma estable entre sesiones.
    public static func trackID(forSongID songID: UUID) -> UUID {
        let seed = Data("secuencias.cue-track.v1:\(songID.uuidString)".utf8)
        let digest = SHA256.hash(data: seed)
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // UUID v5 layout
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    public static func isCueTrack(_ track: Track, songID: UUID) -> Bool {
        track.id == trackID(forSongID: songID)
    }

    public static func relativeAudioPath(forSongID songID: UUID) -> String {
        "Cues/\(songID.uuidString)/\(fileName)"
    }

    /// Construye la pista «Indicaciones» (mono, 48 kHz, categoría `.guide` para que sobreviva al fade musical).
    public static func makeTrack(
        for song: Song,
        mixState: CueTrackMixState = .default,
        relativeAudioPath: String? = nil
    ) -> Track {
        Track(
            id: trackID(forSongID: song.id),
            name: displayName,
            originalFileName: fileName,
            originalFormat: .wav,
            relativeAudioPath: relativeAudioPath ?? Self.relativeAudioPath(forSongID: song.id),
            category: .guide,
            busID: .guide,
            channelCount: 1,
            sampleRate: LibraryAudioFormat.sampleRate,
            frameCount: song.durationFrames,
            originalFrameCountAt48k: song.durationFrames,
            volume: mixState.volume,
            gainDB: mixState.gainDB,
            isMuted: mixState.isMuted,
            isSolo: mixState.isSolo
        )
    }

    /// Devuelve una copia de `song` con la pista «Indicaciones» añadida al final para reproducción en el motor,
    /// sin alterar nunca el catálogo importado.
    public static func appendingCueTrack(
        to song: Song,
        mixState: CueTrackMixState,
        relativeAudioPath: String
    ) -> Song {
        let cueID = trackID(forSongID: song.id)
        if song.tracks.contains(where: { $0.id == cueID }) {
            return song
        }
        var copy = song
        copy.tracks.append(makeTrack(for: song, mixState: mixState, relativeAudioPath: relativeAudioPath))
        return copy
    }

    /// Orden de presentación unificado para la consola de la Mac y del control remoto:
    /// (1) todas las pistas importadas de categoría `.guide`,
    /// (2) el canal generado «Indicaciones» identificado por `isCueTrack(_:songID:)`,
    /// (3) todas las pistas de categoría `.click`,
    /// (4) todas las demás pistas en su orden original.
    /// Dentro de cada grupo se conserva el orden original y si algún grupo está vacío se omite sin dejar huecos.
    public static func orderedForConsolePresentation(
        _ tracks: [Track],
        songID: UUID
    ) -> [Track] {
        var importedGuides: [Track] = []
        var cueTracks: [Track] = []
        var clicks: [Track] = []
        var others: [Track] = []

        importedGuides.reserveCapacity(tracks.count)
        clicks.reserveCapacity(tracks.count)
        others.reserveCapacity(tracks.count)

        for track in tracks {
            if isCueTrack(track, songID: songID) {
                cueTracks.append(track)
            } else if track.category == .guide {
                importedGuides.append(track)
            } else if track.category == .click {
                clicks.append(track)
            } else {
                others.append(track)
            }
        }

        var result: [Track] = []
        result.reserveCapacity(tracks.count)
        result.append(contentsOf: importedGuides)
        result.append(contentsOf: cueTracks)
        result.append(contentsOf: clicks)
        result.append(contentsOf: others)
        return result
    }
}
