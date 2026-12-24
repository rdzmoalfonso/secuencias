import Foundation

/// Formatos de archivo de audio reconocidos durante la importación.
public enum AudioFileFormat: String, Codable, CaseIterable, Sendable, Hashable {
    case wav
    case mp3
    case aiff
    case m4a
    case flac
    case opus

    /// Determina el formato soportado a partir de la extensión de archivo (sin distinguir mayúsculas).
    public static func from(fileExtension ext: String) -> AudioFileFormat? {
        switch ext.lowercased() {
        case "wav", "wave":
            return .wav
        case "mp3":
            return .mp3
        case "aif", "aiff", "aifc":
            return .aiff
        case "m4a":
            return .m4a
        case "flac":
            return .flac
        case "opus":
            return .opus
        default:
            return nil
        }
    }

    /// Formatos obligatorios garantizados por la especificación (R1).
    public var isMandatory: Bool {
        self == .wav || self == .mp3
    }
}

/// Constantes canónicas del formato interno de biblioteca (PCM 48 kHz).
public enum LibraryAudioFormat {
    /// Frecuencia de muestreo interna fija para todas las pistas importadas (48 kHz).
    public static let sampleRate: Double = 48_000.0
    /// Frecuencia de muestreo entera en Hz.
    public static let sampleRateInt: Int = 48_000
    /// Bits por muestra en el archivo PCM interno (IEEE Float 32 bits).
    public static let bitsPerSample: Int = 32
    /// Extensión usada para pistas convertidas en la biblioteca local.
    public static let convertedFileExtension: String = "wav"
}
