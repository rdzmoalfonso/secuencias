import Darwin
import Foundation

/// Persistencia atómica y durable (archivo temporal en el mismo directorio + `fsync` + `rename`).
/// Protege la biblioteca y los setlists ante cierres forzados o cortes inesperados (R2 / A5).
enum AtomicFileStore {
    private static let tempPrefix = ".atomic-tmp-"

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Escribe un objeto `Encodable` de forma atómica en `destinationURL`.
    static func writeJSON<T: Encodable>(_ value: T, to destinationURL: URL) throws {
        let data: Data
        do {
            data = try makeEncoder().encode(value)
        } catch {
            throw SequenceCoreError.persistenceFailed("Error al serializar JSON: \(error.localizedDescription)")
        }
        try writeData(data, to: destinationURL)
    }

    /// Lee un objeto `Decodable` desde `sourceURL`, devolviendo `nil` si el archivo todavía no existe.
    static func readJSON<T: Decodable>(_ type: T.Type, from sourceURL: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: sourceURL)
            return try makeDecoder().decode(type, from: data)
        } catch {
            throw SequenceCoreError.persistenceFailed(
                "Error al leer «\(sourceURL.lastPathComponent)»: \(error.localizedDescription)"
            )
        }
    }

    /// Escribe datos crudos de forma atómica con `fsync` antes del reemplazo definitivo.
    static func writeData(_ data: Data, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        let directoryURL = destinationURL.deletingLastPathComponent()

        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            throw SequenceCoreError.persistenceFailed(
                "No se pudo crear el directorio «\(directoryURL.path)»: \(error.localizedDescription)"
            )
        }

        let tempFileName = "\(tempPrefix)\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
        let tempURL = directoryURL.appendingPathComponent(tempFileName)

        var renamed = false
        defer {
            if !renamed {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            let message = String(cString: strerror(errno))
            throw SequenceCoreError.persistenceFailed("No se pudo crear archivo temporal: \(message)")
        }

        var writeError: String?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = String(cString: strerror(errno))
                    break
                }
                totalWritten += written
            }
        }

        if writeError == nil {
            if fsync(fd) != 0 {
                writeError = String(cString: strerror(errno))
            }
        }

        let closeResult = Darwin.close(fd)
        if let writeError {
            throw SequenceCoreError.persistenceFailed("Error al escribir archivo temporal: \(writeError)")
        }
        if closeResult != 0 {
            let message = String(cString: strerror(errno))
            throw SequenceCoreError.persistenceFailed("Error al cerrar archivo temporal: \(message)")
        }

        // Reemplazo atómico en el mismo sistema de archivos.
        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let message = String(cString: strerror(errno))
            throw SequenceCoreError.persistenceFailed("No se pudo reemplazar «\(destinationURL.lastPathComponent)»: \(message)")
        }
        renamed = true

        // Sincronizar metadatos del directorio padre (mejor esfuerzo).
        let dirFD = open(directoryURL.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    /// Limpia archivos temporales huérfanos dejados por un cierre forzado a mitad de una escritura.
    static func cleanupOrphanTempFiles(in directoryURL: URL) {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for url in contents where url.lastPathComponent.hasPrefix(tempPrefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
