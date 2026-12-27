import Foundation

/// Pista individual dentro de una canción, ya normalizada a PCM de 48 kHz en la biblioteca local.
public struct Track: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    /// Nombre visible de la pista (derivado del archivo original sin extensión).
    public var name: String
    /// Nombre del archivo original tal como se importó.
    public let originalFileName: String
    /// Formato del archivo original antes de convertirse a PCM 48 kHz.
    public let originalFormat: AudioFileFormat
    /// Ruta relativa al directorio raíz de la biblioteca (por ejemplo: `Songs/<songID>/<trackID>.wav`).
    public let relativeAudioPath: String
    /// Categoría detectada o corregida por el usuario.
    public var category: TrackCategory
    /// Bus asignado para mezcla y ruteo.
    public var busID: BusID
    /// Número de canales de la pista en la biblioteca (1 = mono, 2 = estéreo).
    public let channelCount: Int
    /// Frecuencia de muestreo almacenada en biblioteca (siempre 48 000 Hz).
    public let sampleRate: Double
    /// Duración total en muestras tras alinear y rellenar con silencio al final.
    public let frameCount: Int64
    /// Duración original en muestras a 48 kHz antes del relleno de silencio.
    public let originalFrameCountAt48k: Int64
    /// Volumen lineal del fader de pista (0.0 = -∞, 1.0 = 0 dB, ~1.995 = +6 dB).
    public var volume: Float
    /// Ganancia previa de entrada en decibelios (-12.0 a +12.0 dB; 0.0 dB por defecto).
    public var gainDB: Float
    /// Estado de silencio (mute).
    public var isMuted: Bool
    /// Estado de solo.
    public var isSolo: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case originalFileName
        case originalFormat
        case relativeAudioPath
        case category
        case busID
        case channelCount
        case sampleRate
        case frameCount
        case originalFrameCountAt48k
        case volume
        case gainDB
        case isMuted
        case isSolo
    }

    public init(
        id: UUID = UUID(),
        name: String,
        originalFileName: String,
        originalFormat: AudioFileFormat,
        relativeAudioPath: String,
        category: TrackCategory,
        busID: BusID? = nil,
        channelCount: Int,
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        frameCount: Int64,
        originalFrameCountAt48k: Int64? = nil,
        volume: Float = 1.0,
        gainDB: Float = MixerGainBounds.defaultGainDB,
        isMuted: Bool = false,
        isSolo: Bool = false
    ) {
        self.id = id
        self.name = name
        self.originalFileName = originalFileName
        self.originalFormat = originalFormat
        self.relativeAudioPath = relativeAudioPath
        self.category = category
        self.busID = busID ?? category.defaultBusID
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.originalFrameCountAt48k = originalFrameCountAt48k ?? frameCount
        self.volume = MixerGainBounds.clamp(volume)
        self.gainDB = MixerGainBounds.clampGainDB(gainDB)
        self.isMuted = isMuted
        self.isSolo = isSolo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.originalFileName = try container.decode(String.self, forKey: .originalFileName)
        self.originalFormat = try container.decode(AudioFileFormat.self, forKey: .originalFormat)
        self.relativeAudioPath = try container.decode(String.self, forKey: .relativeAudioPath)
        self.category = try container.decode(TrackCategory.self, forKey: .category)
        self.busID = try container.decodeIfPresent(BusID.self, forKey: .busID) ?? self.category.defaultBusID
        self.channelCount = try container.decode(Int.self, forKey: .channelCount)
        self.sampleRate = try container.decode(Double.self, forKey: .sampleRate)
        self.frameCount = try container.decode(Int64.self, forKey: .frameCount)
        self.originalFrameCountAt48k = try container.decodeIfPresent(Int64.self, forKey: .originalFrameCountAt48k) ?? self.frameCount
        let decodedVolume = try container.decodeIfPresent(Float.self, forKey: .volume) ?? MixerGainBounds.unity
        self.volume = MixerGainBounds.clamp(decodedVolume)
        let decodedGainDB = try container.decodeIfPresent(Float.self, forKey: .gainDB) ?? MixerGainBounds.defaultGainDB
        self.gainDB = MixerGainBounds.clampGainDB(decodedGainDB)
        self.isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        self.isSolo = try container.decodeIfPresent(Bool.self, forKey: .isSolo) ?? false
    }

    /// Ganancia lineal combinada (fader × gain) aplicada por el motor cuando la pista no está silenciada.
    public var combinedLinearGain: Float {
        MixerGainBounds.combinedTrackLinearGain(faderLinear: volume, gainDB: gainDB)
    }

    /// Indica si la pista fue rellenada con silencio al final para igualar la duración de la canción.
    public var wasPaddedWithSilence: Bool {
        frameCount > originalFrameCountAt48k
    }

    /// Duración de la pista en segundos.
    public var durationSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(frameCount) / sampleRate
    }
}

/// Canción multipista importada en la biblioteca local.
public struct Song: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    /// Título editable de la canción.
    public var title: String
    /// Autor o intérprete, opcional. Los archivos anteriores no lo traen y se leen igual.
    public var author: String?
    /// Nombre de la carpeta de origen al importar.
    public let sourceFolderName: String
    /// Tempo en pulsaciones por minuto (BPM), opcional.
    public var tempoBPM: Double?
    /// Compás musical (por defecto 4/4).
    public var timeSignature: TimeSignature
    /// Tonalidad musical, opcional.
    public var musicalKey: MusicalKey?
    /// Frecuencia de muestreo común de todas las pistas (48 000 Hz).
    public let sampleRate: Double
    /// Duración total alineada en muestras de todas las pistas de la canción.
    public let durationFrames: Int64
    /// Punto de inicio reproducible en muestras (por defecto 0).
    public var trimStartFrame: Int64
    /// Punto final reproducible en muestras (por defecto `durationFrames`).
    public var trimEndFrame: Int64
    /// Pistas ordenadas de la canción.
    public var tracks: [Track]
    /// Fecha de importación.
    public let createdAt: Date
    /// Fecha de última modificación de metadatos.
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        author: String? = nil,
        sourceFolderName: String,
        tempoBPM: Double? = nil,
        timeSignature: TimeSignature = .common,
        musicalKey: MusicalKey? = nil,
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        durationFrames: Int64,
        trimStartFrame: Int64 = 0,
        trimEndFrame: Int64? = nil,
        tracks: [Track],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.sourceFolderName = sourceFolderName
        self.tempoBPM = tempoBPM
        self.timeSignature = timeSignature
        self.musicalKey = musicalKey
        self.sampleRate = sampleRate
        self.durationFrames = durationFrames
        self.trimStartFrame = trimStartFrame
        self.trimEndFrame = trimEndFrame ?? durationFrames
        self.tracks = tracks
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Duración total en segundos sin recorte.
    public var totalDurationSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(durationFrames) / sampleRate
    }

    /// Duración efectiva en muestras respetando inicio y final.
    public var effectiveDurationFrames: Int64 {
        max(0, trimEndFrame - trimStartFrame)
    }

    /// Duración efectiva en segundos respetando inicio y final.
    public var effectiveDurationSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(effectiveDurationFrames) / sampleRate
    }

    /// Inicio efectivo en segundos.
    public var trimStartSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(trimStartFrame) / sampleRate
    }

    /// Final efectivo en segundos.
    public var trimEndSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(trimEndFrame) / sampleRate
    }
}

/// Cambios editables sobre los metadatos de una canción (R1).
public struct SongMetadataUpdate: Equatable, Sendable {
    public var title: String?
    /// `nil` no cambia el autor; `.some(nil)` lo borra.
    public var author: String??
    public var tempoBPM: Double??
    public var timeSignature: TimeSignature?
    public var musicalKey: MusicalKey??
    public var trimStartFrame: Int64?
    public var trimEndFrame: Int64?

    public init(
        title: String? = nil,
        author: String?? = nil,
        tempoBPM: Double?? = nil,
        timeSignature: TimeSignature? = nil,
        musicalKey: MusicalKey?? = nil,
        trimStartFrame: Int64? = nil,
        trimEndFrame: Int64? = nil
    ) {
        self.title = title
        self.author = author
        self.tempoBPM = tempoBPM
        self.timeSignature = timeSignature
        self.musicalKey = musicalKey
        self.trimStartFrame = trimStartFrame
        self.trimEndFrame = trimEndFrame
    }
}
