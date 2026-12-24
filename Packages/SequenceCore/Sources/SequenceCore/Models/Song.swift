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
    /// Volumen lineal de pista (0.0 a 1.5; 1.0 = 0 dB).
    public var volume: Float
    /// Estado de silencio (mute).
    public var isMuted: Bool
    /// Estado de solo.
    public var isSolo: Bool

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
        self.volume = volume
        self.isMuted = isMuted
        self.isSolo = isSolo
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
    public var tempoBPM: Double??
    public var timeSignature: TimeSignature?
    public var musicalKey: MusicalKey??
    public var trimStartFrame: Int64?
    public var trimEndFrame: Int64?

    public init(
        title: String? = nil,
        tempoBPM: Double?? = nil,
        timeSignature: TimeSignature? = nil,
        musicalKey: MusicalKey?? = nil,
        trimStartFrame: Int64? = nil,
        trimEndFrame: Int64? = nil
    ) {
        self.title = title
        self.tempoBPM = tempoBPM
        self.timeSignature = timeSignature
        self.musicalKey = musicalKey
        self.trimStartFrame = trimStartFrame
        self.trimEndFrame = trimEndFrame
    }
}
