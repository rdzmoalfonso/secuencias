import Foundation

/// Resultado de validar la carpeta de indicaciones universales (`indicaciones.json` + 30 WAV).
public struct UniversalPackValidationResult: Equatable, Sendable {
    public let directoryURL: URL
    public let catalogVersion: Int?
    public let entryCount: Int
    public let missingFiles: [String]
    public let invalidFormatFiles: [String]
    public let errorMessagesES: [String]

    public var isValid: Bool {
        catalogVersion != nil && missingFiles.isEmpty && invalidFormatFiles.isEmpty && errorMessagesES.isEmpty
    }

    public init(
        directoryURL: URL,
        catalogVersion: Int?,
        entryCount: Int,
        missingFiles: [String] = [],
        invalidFormatFiles: [String] = [],
        errorMessagesES: [String] = []
    ) {
        self.directoryURL = directoryURL
        self.catalogVersion = catalogVersion
        self.entryCount = entryCount
        self.missingFiles = missingFiles
        self.invalidFormatFiles = invalidFormatFiles
        self.errorMessagesES = errorMessagesES
    }
}

/// Activo de voz resuelto listo para planificar o mezclar en la pista de indicaciones.
public struct ResolvedVoiceAsset: Equatable, Sendable {
    public let key: String
    public let displayName: String
    public let audioURL: URL?
    /// Punto del archivo que cae en el click, ya con el ajuste a mano. Puede ser negativo si la voz se atrasa.
    public let golpeMs: Double
    public let durationFrames: Int64
    public let contentHash: String?
    public let isMissingRecording: Bool
    public let isMissingUniversalFile: Bool
    public let isOverride: Bool
    public let isUniversal: Bool

    public init(
        key: String,
        displayName: String,
        audioURL: URL?,
        golpeMs: Double,
        durationFrames: Int64,
        contentHash: String?,
        isMissingRecording: Bool,
        isMissingUniversalFile: Bool = false,
        isOverride: Bool,
        isUniversal: Bool
    ) {
        self.key = key
        self.displayName = displayName
        self.audioURL = audioURL
        self.golpeMs = golpeMs
        self.durationFrames = max(0, durationFrames)
        self.contentHash = contentHash
        self.isMissingRecording = isMissingRecording
        self.isMissingUniversalFile = isMissingUniversalFile
        self.isOverride = isOverride
        self.isUniversal = isUniversal
    }

    public var durationSeconds: TimeInterval {
        Double(durationFrames) / LibraryAudioFormat.sampleRate
    }
}

/// Paquete cargado de audios universales (`indicaciones.json` + sus WAV) con verificación de integridad y sumas SHA-256 (C1, C2).
public struct UniversalCuePack: Equatable, Sendable {
    public let directoryURL: URL
    public let catalog: UniversalCueCatalog
    /// Suma SHA-256 del archivo `indicaciones.json`.
    public let indexHash: String
    /// Suma SHA-256 por `id` de cada archivo WAV existente.
    public let fileHashesByID: [String: String]
    /// Duración en muestras a 48 kHz por `id` de cada archivo WAV existente.
    public let frameCountsByID: [String: Int64]
    /// Archivos declarados en `indicaciones.json` que faltan en disco.
    public let missingFiles: [String]

    public init(
        directoryURL: URL,
        catalog: UniversalCueCatalog,
        indexHash: String,
        fileHashesByID: [String: String],
        frameCountsByID: [String: Int64],
        missingFiles: [String]
    ) {
        self.directoryURL = directoryURL
        self.catalog = catalog
        self.indexHash = indexHash
        self.fileHashesByID = fileHashesByID
        self.frameCountsByID = frameCountsByID
        self.missingFiles = missingFiles
    }

    /// Huella combinada de versión, índice y sumas de todos los WAV (detecta cambios sin tocar código, C2).
    public var packFingerprint: String {
        var components: [String] = [
            "v\(catalog.version)",
            "idx:\(indexHash)"
        ]
        for entry in catalog.indicaciones.sorted(by: { $0.id < $1.id }) {
            let hash = fileHashesByID[entry.id] ?? "missing"
            components.append("\(entry.id):\(entry.golpeMs):\(hash)")
        }
        return CueAudioIO.sha256Hex(of: Data(components.joined(separator: "|").utf8))
    }

    public func audioURL(forID id: String) -> URL? {
        guard let entry = catalog.entry(forID: id) else { return nil }
        let url = directoryURL.appendingPathComponent(entry.archivo)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Carga el índice `indicaciones.json` y calcula las sumas y duraciones de sus archivos WAV.
    public static func load(from directoryURL: URL) throws -> UniversalCuePack {
        let indexURL = directoryURL.appendingPathComponent("indicaciones.json")
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            throw SequenceCoreError.persistenceFailed(
                "No se encontró el índice de indicaciones universales en «\(indexURL.path)»."
            )
        }
        let indexData = try Data(contentsOf: indexURL)
        let catalog = try JSONDecoder().decode(UniversalCueCatalog.self, from: indexData)
        let indexHash = CueAudioIO.sha256Hex(of: indexData)

        var hashes: [String: String] = [:]
        var frameCounts: [String: Int64] = [:]
        var missing: [String] = []

        for entry in catalog.indicaciones {
            let fileURL = directoryURL.appendingPathComponent(entry.archivo)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                missing.append(entry.archivo)
                continue
            }
            if let hash = try? CueAudioIO.sha256Hex(of: fileURL) {
                hashes[entry.id] = hash
            }
            if let meta = try? CueAudioIO.inspectWAVHeader(at: fileURL) {
                if abs(meta.sampleRate - LibraryAudioFormat.sampleRate) <= 1.0 {
                    frameCounts[entry.id] = meta.frameCount
                } else if meta.sampleRate > 0 {
                    frameCounts[entry.id] = Int64((Double(meta.frameCount) * LibraryAudioFormat.sampleRate / meta.sampleRate).rounded())
                }
            }
        }

        return UniversalCuePack(
            directoryURL: directoryURL,
            catalog: catalog,
            indexHash: indexHash,
            fileHashesByID: hashes,
            frameCountsByID: frameCounts,
            missingFiles: missing
        )
    }

    /// Valida estrictamente el índice y que todos los archivos WAV existan y sean mono 48 kHz 16-bit PCM (C1, C2).
    public static func validateBundle(
        at directoryURL: URL,
        requirePCM16Mono48k: Bool = true
    ) -> UniversalPackValidationResult {
        let indexURL = directoryURL.appendingPathComponent("indicaciones.json")
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return UniversalPackValidationResult(
                directoryURL: directoryURL,
                catalogVersion: nil,
                entryCount: 0,
                errorMessagesES: ["Falta el archivo «indicaciones.json» en «\(directoryURL.path)»."]
            )
        }

        let catalog: UniversalCueCatalog
        do {
            let data = try Data(contentsOf: indexURL)
            catalog = try JSONDecoder().decode(UniversalCueCatalog.self, from: data)
        } catch {
            return UniversalPackValidationResult(
                directoryURL: directoryURL,
                catalogVersion: nil,
                entryCount: 0,
                errorMessagesES: ["No se pudo leer «indicaciones.json»: \(error.localizedDescription)"]
            )
        }

        var missing: [String] = []
        var invalidFormat: [String] = []
        var errors: [String] = []

        let expectedIDs = Set(UniversalCuePreset.all.map(\.id))
        let foundIDs = Set(catalog.indicaciones.map(\.id))
        let missingIDs = expectedIDs.subtracting(foundIDs).sorted()
        if !missingIDs.isEmpty {
            errors.append("Faltan entradas obligatorias en indicaciones.json: \(missingIDs.joined(separator: ", ")).")
        }

        for entry in catalog.indicaciones {
            let fileURL = directoryURL.appendingPathComponent(entry.archivo)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                missing.append(entry.archivo)
                continue
            }
            do {
                let meta = try CueAudioIO.inspectWAVHeader(at: fileURL)
                if meta.frameCount <= 0 {
                    invalidFormat.append("\(entry.archivo) (vacío)")
                } else if requirePCM16Mono48k {
                    if meta.audioFormat != 1 || meta.bitsPerSample != 16 || meta.channelCount != 1 || abs(meta.sampleRate - 48_000) > 1.0 {
                        invalidFormat.append(
                            "\(entry.archivo) (esperado WAV PCM 16-bit mono 48 kHz; encontrado fmt=\(meta.audioFormat) \(meta.bitsPerSample)-bit \(meta.channelCount)ch \(Int(meta.sampleRate)) Hz)"
                        )
                    }
                }
            } catch {
                invalidFormat.append("\(entry.archivo) (\(error.localizedDescription))")
            }
        }

        if !missing.isEmpty {
            errors.append("Faltan \(missing.count) archivos WAV del índice: \(missing.joined(separator: ", ")).")
        }
        if !invalidFormat.isEmpty {
            errors.append("Archivos WAV con formato inválido: \(invalidFormat.joined(separator: "; ")).")
        }

        return UniversalPackValidationResult(
            directoryURL: directoryURL,
            catalogVersion: catalog.version,
            entryCount: catalog.indicaciones.count,
            missingFiles: missing,
            invalidFormatFiles: invalidFormat,
            errorMessagesES: errors
        )
    }

    /// Localiza la carpeta `Indicaciones` en el paquete `.app` o en el árbol de desarrollo.
    public static func defaultResourceDirectoryURL() -> URL? {
        let fm = FileManager.default
        if let bundleResources = Bundle.main.resourceURL {
            let bundled = bundleResources.appendingPathComponent("Indicaciones", isDirectory: true)
            if fm.fileExists(atPath: bundled.appendingPathComponent("indicaciones.json").path) {
                return bundled
            }
        }
        // Respaldo para ejecución desde `swift run` o pruebas dentro del repositorio.
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        let candidates = [
            cwd.appendingPathComponent("App/Resources/Indicaciones", isDirectory: true),
            cwd.appendingPathComponent("Resources/Indicaciones", isDirectory: true),
            cwd.deletingLastPathComponent().appendingPathComponent("App/Resources/Indicaciones", isDirectory: true)
        ]
        for candidate in candidates {
            if fm.fileExists(atPath: candidate.appendingPathComponent("indicaciones.json").path) {
                return candidate
            }
        }
        return nil
    }
}
