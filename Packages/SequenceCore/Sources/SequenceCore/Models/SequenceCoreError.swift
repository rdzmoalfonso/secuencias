import Foundation

/// Errores del núcleo SequenceCore con mensajes claros en español.
public enum SequenceCoreError: Error, LocalizedError, Equatable, Sendable {
    case folderNotFound(String)
    case notADirectory(String)
    case emptySongFolder(String)
    case unsupportedFileFormat(fileName: String, fileExtension: String)
    case unsupportedOpusFile(fileName: String, detail: String)
    case corruptOrUnreadableAudioFile(fileName: String, detail: String)
    case unsupportedChannelCount(fileName: String, channelCount: Int)
    case emptyAudioTrack(fileName: String)
    case audioConversionFailed(fileName: String, detail: String)
    case songNotFound(UUID)
    case trackNotFound(UUID)
    case setlistNotFound(UUID)
    case setlistItemNotFound(UUID)
    case deleteConfirmationRequired(setlistName: String)
    case invalidDeleteConfirmation(expectedSetlistID: UUID)
    case invalidMetadata(String)
    case invalidTrimRange(startFrame: Int64, endFrame: Int64, durationFrames: Int64)
    case persistenceFailed(String)
    case unsupportedFutureSchemaVersion(fileName: String, foundVersion: Int, maxSupportedVersion: Int)
    case audioDeviceNotFound(String)
    case audioDeviceDisconnected(deviceName: String)
    case sampleRateMismatch(deviceName: String, actualSampleRate: Double, requiredSampleRate: Double)
    case sampleRateSwitchRequired(deviceName: String, currentSampleRate: Double, targetSampleRate: Double)
    case invalidOutputChannel(channel: Int, availableChannels: Int)
    case testToneUnavailableDuringPlayback
    case audioBackendFailed(String)
    case trackAudioFileInvalid(trackName: String, detail: String)
    case noSongLoaded

    public var errorDescription: String? {
        switch self {
        case .folderNotFound(let path):
            return "No se encontró la carpeta de la canción: \(path)."
        case .notADirectory(let path):
            return "La ruta seleccionada no es una carpeta: \(path)."
        case .emptySongFolder(let folderName):
            return "La carpeta «\(folderName)» no contiene archivos de audio para importar."
        case .unsupportedFileFormat(let fileName, let ext):
            let extLabel = ext.isEmpty ? "sin extensión" : ".\(ext)"
            return "El archivo «\(fileName)» (\(extLabel)) no es un formato de audio compatible. Se canceló la importación para evitar una canción incompleta."
        case .unsupportedOpusFile(let fileName, let detail):
            return "No se pudo abrir el archivo Opus «\(fileName)» con Core Audio (\(detail)). Convierte esta pista a WAV, MP3, AIFF, M4A o FLAC antes de importar. No se importó la canción incompleta."
        case .corruptOrUnreadableAudioFile(let fileName, let detail):
            return "El archivo «\(fileName)» está dañado o Core Audio no pudo leerlo (\(detail)). Se canceló la importación de esta canción."
        case .unsupportedChannelCount(let fileName, let channelCount):
            return "El archivo «\(fileName)» tiene \(channelCount) canales de audio y solo se admiten archivos mono (1 canal) o estéreo (2 canales). Exporta esta pista en mono o estéreo y vuelve a intentarlo. Se canceló la importación de esta canción."
        case .emptyAudioTrack(let fileName):
            return "La pista «\(fileName)» no contiene muestras de audio válidas. Se canceló la importación."
        case .audioConversionFailed(let fileName, let detail):
            return "Error al convertir «\(fileName)» a PCM de 48 kHz: \(detail)."
        case .songNotFound(let id):
            return "No se encontró la canción con identificador \(id.uuidString)."
        case .trackNotFound(let id):
            return "No se encontró la pista con identificador \(id.uuidString)."
        case .setlistNotFound(let id):
            return "No se encontró el setlist con identificador \(id.uuidString)."
        case .setlistItemNotFound(let id):
            return "No se encontró el elemento del setlist con identificador \(id.uuidString)."
        case .deleteConfirmationRequired(let setlistName):
            return "Borrar el setlist «\(setlistName)» requiere confirmación explícita del usuario."
        case .invalidDeleteConfirmation(let expectedID):
            return "La confirmación de borrado no corresponde al setlist \(expectedID.uuidString)."
        case .invalidMetadata(let message):
            return "Metadatos inválidos: \(message)"
        case .invalidTrimRange(let startFrame, let endFrame, let durationFrames):
            return "Rango de inicio y final inválido (\(startFrame) a \(endFrame) muestras; duración total: \(durationFrames) muestras)."
        case .persistenceFailed(let detail):
            return "No se pudieron guardar o leer los datos locales: \(detail)."
        case .unsupportedFutureSchemaVersion(let fileName, let foundVersion, let maxSupportedVersion):
            return "El archivo «\(fileName)» fue creado con una versión más reciente de Secuencias (formato v\(foundVersion); esta versión solo admite hasta v\(maxSupportedVersion)). No se abrió ni se modificó para proteger tus datos. Actualiza Secuencias antes de abrir esta carpeta."
        case .audioDeviceNotFound(let identifier):
            return "No se encontró la interfaz de audio «\(identifier)»."
        case .audioDeviceDisconnected(let deviceName):
            return "Se desconectó la interfaz de audio «\(deviceName)». La reproducción se detuvo por seguridad y no se cambiará a las bocinas de la Mac."
        case .sampleRateMismatch(let deviceName, let actual, let required):
            let actualStr = String(format: "%.0f", actual)
            let requiredStr = String(format: "%.0f", required)
            return "La interfaz «\(deviceName)» está configurada a \(actualStr) Hz y no se pudo cambiar a \(requiredStr) Hz. No se iniciará la reproducción para evitar reproducir a otra velocidad o tono."
        case .sampleRateSwitchRequired(let deviceName, let current, let target):
            let currentStr = String(format: "%.1f kHz", current / 1_000.0)
            let targetStr = String(format: "%.0f kHz", target / 1_000.0)
            return "La interfaz «\(deviceName)» está en \(currentStr) pero admite \(targetStr). Pulsa «Cambiar a 48 kHz» para cambiarla (esto afecta a otras apps que usan este dispositivo)."
        case .invalidOutputChannel(let channel, let available):
            return "La salida \(channel) no existe en la interfaz actual (salidas disponibles: 1 a \(available))."
        case .testToneUnavailableDuringPlayback:
            return "El tono de prueba está desactivado durante la reproducción. Detén o pausa la secuencia para probar una salida."
        case .audioBackendFailed(let detail):
            return "Error en la interfaz de audio: \(detail)"
        case .trackAudioFileInvalid(let trackName, let detail):
            return "No se pudo abrir la pista «\(trackName)» para reproducción: \(detail)"
        case .noSongLoaded:
            return "No hay ninguna canción cargada en el motor de audio."
        }
    }
}
