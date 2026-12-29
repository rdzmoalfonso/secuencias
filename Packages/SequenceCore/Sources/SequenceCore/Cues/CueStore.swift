import Darwin
import Foundation

private struct CueSchemaVersionProbe: Decodable {
    let schemaVersion: Int?
}

/// Diagnóstico estructurado de problemas de lectura, corrupción o versión futura en archivos de `CueStore`.
public struct CueStorageIssue: Equatable, Sendable {
    public enum Target: Equatable, Hashable, Sendable {
        case voiceLibrary
        case songCues(songID: UUID)
    }

    public enum Kind: Equatable, Sendable {
        /// El archivo JSON estaba vacío, truncado o mal formado; se conservó copia con fecha antes de cualquier escritura.
        case damaged(backupURL: URL)
        /// El archivo pertenece a una versión futura del esquema; queda en modo solo lectura y no se reescribe.
        case futureSchemaVersion(foundVersion: Int, maxSupportedVersion: Int)
        /// Error temporal de lectura (permiso, disco); no se trata como vacío ni se sobrescribe.
        case unreadable(errorDescription: String)
    }

    public let target: Target
    public let kind: Kind
    public let fileURL: URL

    public init(target: Target, kind: Kind, fileURL: URL) {
        self.target = target
        self.kind = kind
        self.fileURL = fileURL
    }

    /// Indica si el archivo afectado debe permanecer en solo lectura (no se permite sobrescribirlo).
    public var isReadOnly: Bool {
        switch kind {
        case .damaged:
            return false
        case .futureSchemaVersion, .unreadable:
            return true
        }
    }

    /// Mensaje claro en español indicando qué canción o biblioteca resultó afectada y dónde quedó la copia si estaba dañada.
    public func formattedMessageES(songTitle: String? = nil) -> String {
        switch (target, kind) {
        case (.voiceLibrary, .damaged(let backupURL)):
            return "La biblioteca de voces («Voices/library.json») estaba dañada. Se guardó una copia en «\(backupURL.path)» y tus audios en Voices/Custom y Voices/Overrides se conservaron intactos."
        case (.songCues(let songID), .damaged(let backupURL)):
            let label = songTitle.map { "«\($0)»" } ?? "la canción \(songID.uuidString)"
            return "El archivo de indicaciones de \(label) estaba dañado. Se guardó una copia en «\(backupURL.path)»."

        case (.voiceLibrary, .futureSchemaVersion(let found, let maxSupported)):
            return "La biblioteca de voces («Voices/library.json») fue creada con una versión más reciente de Secuencias (formato v\(found); esta versión admite hasta v\(maxSupported)). Las voces quedan en modo solo lectura y el archivo no se modificará."
        case (.songCues(let songID), .futureSchemaVersion(let found, let maxSupported)):
            let label = songTitle.map { "«\($0)»" } ?? "la canción \(songID.uuidString)"
            return "Las indicaciones de \(label) fueron creadas con una versión más reciente de Secuencias (formato v\(found); esta versión admite hasta v\(maxSupported)). Quedan en modo solo lectura y no se modificarán; la música sigue cargando con normalidad."

        case (.voiceLibrary, .unreadable(let detail)):
            return "No se pudo leer la biblioteca de voces («Voices/library.json»): \(detail). No se tratará como vacía ni se sobrescribirá."
        case (.songCues(let songID), .unreadable(let detail)):
            let label = songTitle.map { "«\($0)»" } ?? "la canción \(songID.uuidString)"
            return "No se pudieron leer las indicaciones de \(label): \(detail). No se tratarán como vacías ni se sobrescribirá el archivo."
        }
    }
}

/// Almacén persistente atómico de indicaciones por canción, mapa de pulso, voces personalizadas
/// y reemplazos de voces universales (A1–A5, B1–B3, C2–C5, D1–D4).
/// - Cada archivo se escribe de forma atómica (`AtomicFileStore`) para resistir cierres forzados (I4).
/// - Protege contra corrupción, archivos de versión futura y errores temporales de lectura:
///   - Dañado/truncado/vacío: conserva copia aparte con fecha sin sobrescribir copias anteriores y avisa.
///   - Versión futura (`schemaVersion` mayor): modo solo lectura con aviso, sin reescribir.
///   - Error temporal de lectura (permisos/disco): no se trata como vacío ni se sobrescribe.
/// - Nunca modifica `library.json` ni las pistas importadas de ninguna canción (D2).
public final class CueStore: @unchecked Sendable {
    public let rootURL: URL
    public let cuesRootURL: URL
    public let voicesRootURL: URL
    public let customVoicesDirectoryURL: URL
    public let overrideVoicesDirectoryURL: URL
    public let voiceLibraryURL: URL
    public let damagedBackupsDirectoryURL: URL

    private enum LoadOutcome<T> {
        case missing
        case healthy(T)
        case damaged(rawData: Data)
        case futureSchema(foundVersion: Int, maxSupportedVersion: Int)
        case unreadable(errorDescription: String)
    }

    private enum FileStatus {
        case healthy
        case damagedPreserved(backupURL: URL)
        case futureSchemaReadOnly(foundVersion: Int, maxSupportedVersion: Int)
        case unreadableReadOnly(errorDescription: String)
    }

    private let lock = NSLock()
    private var voiceLibrary: CueVoiceLibrary
    private var voiceLibraryStatus: FileStatus = .healthy
    private var voiceLibraryActiveIssue: CueStorageIssue?

    private var cachedDocuments: [UUID: SongCueDocument] = [:]
    private var songStatuses: [UUID: FileStatus] = [:]
    private var songIssues: [UUID: CueStorageIssue] = [:]
    private var deletedSongIDs: Set<UUID> = []

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.cuesRootURL = rootURL.appendingPathComponent("Cues", isDirectory: true)
        self.voicesRootURL = rootURL.appendingPathComponent("Voices", isDirectory: true)
        self.customVoicesDirectoryURL = voicesRootURL.appendingPathComponent("Custom", isDirectory: true)
        self.overrideVoicesDirectoryURL = voicesRootURL.appendingPathComponent("Overrides", isDirectory: true)
        self.voiceLibraryURL = voicesRootURL.appendingPathComponent("library.json")
        self.damagedBackupsDirectoryURL = rootURL.appendingPathComponent("migration-backups", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if fm.fileExists(atPath: cuesRootURL.path) {
            AtomicFileStore.cleanupOrphanTempFiles(in: cuesRootURL)
        }
        if fm.fileExists(atPath: voicesRootURL.path) {
            AtomicFileStore.cleanupOrphanTempFiles(in: voicesRootURL)
        }

        self.voiceLibrary = CueVoiceLibrary()
        lock.withLock {
            loadVoiceLibraryLocked()
        }
    }

    // MARK: - Rutas

    public func songCueDirectoryURL(for songID: UUID) -> URL {
        cuesRootURL.appendingPathComponent(songID.uuidString, isDirectory: true)
    }

    public func songCueDocumentURL(for songID: UUID) -> URL {
        cuesRootURL.appendingPathComponent("\(songID.uuidString).json")
    }

    public func renderedTrackURL(for songID: UUID) -> URL {
        rootURL.appendingPathComponent(CueTrackSupport.relativeAudioPath(forSongID: songID))
    }

    /// Devuelve la URL de la pista `indicaciones.wav` únicamente si existe en disco y es legible.
    public func existingRenderedTrackURL(for songID: UUID) -> URL? {
        let url = renderedTrackURL(for: songID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    public func resolveRelativeURL(_ relativePath: String) -> URL {
        rootURL.appendingPathComponent(relativePath)
    }

    // MARK: - Diagnóstico y estado de solo lectura

    public func voiceLibraryIssue() -> CueStorageIssue? {
        lock.withLock { voiceLibraryActiveIssue }
    }

    public func isVoiceLibraryReadOnly() -> Bool {
        lock.withLock {
            switch voiceLibraryStatus {
            case .futureSchemaReadOnly, .unreadableReadOnly:
                return true
            case .healthy, .damagedPreserved:
                return false
            }
        }
    }

    public func songCueIssue(for songID: UUID) -> CueStorageIssue? {
        lock.withLock { songIssues[songID] }
    }

    public func isSongCueReadOnly(for songID: UUID) -> Bool {
        lock.withLock {
            if songStatuses[songID] == nil {
                _ = documentLocked(for: songID)
            }
            switch songStatuses[songID] {
            case .futureSchemaReadOnly, .unreadableReadOnly:
                return true
            case .healthy, .damagedPreserved, .none:
                return isExistingFileReadOnlyOnDisk(songCueDocumentURL(for: songID))
            }
        }
    }

    public func allActiveIssues() -> [CueStorageIssue] {
        lock.withLock {
            var issues: [CueStorageIssue] = []
            if let voiceIssue = voiceLibraryActiveIssue {
                issues.append(voiceIssue)
            }
            issues.append(contentsOf: songIssues.values)
            return issues
        }
    }

    public func isSongDeleted(_ songID: UUID) -> Bool {
        lock.withLock { deletedSongIDs.contains(songID) }
    }

    // MARK: - Documento de indicaciones por canción

    /// Lee el documento de indicaciones de una canción.
    /// - Si no existe en disco, devuelve uno vacío sin escribir nada.
    /// - Si está dañado/truncado/vacío, conserva una copia con fecha (sin sobrescribir copias previas), registra aviso y devuelve uno vacío en memoria.
    /// - Si tiene `schemaVersion` futura o es ilegible, registra aviso y deja esa canción en modo solo lectura sin sobrescribir el archivo.
    public func document(for songID: UUID) -> SongCueDocument {
        lock.withLock {
            documentLocked(for: songID)
        }
    }

    /// Guarda de forma atómica el documento completo de indicaciones de una canción.
    @discardableResult
    public func saveDocument(_ document: SongCueDocument) throws -> SongCueDocument {
        try lock.withLock {
            deletedSongIDs.remove(document.songID)
            return try saveDocumentLocked(document)
        }
    }

    /// Actualiza solo el estado de mezcla del canal «Indicaciones» de una canción.
    /// Lectura, cambio y escritura ocurren bajo el mismo candado para evitar carreras con el generador.
    @discardableResult
    public func updateMixState(
        for songID: UUID,
        volume: Float? = nil,
        gainDB: Float? = nil,
        isMuted: Bool? = nil,
        isSolo: Bool? = nil
    ) throws -> SongCueDocument {
        try lock.withLock {
            var doc = documentLocked(for: songID)
            if let volume { doc.mixState.volume = MixerGainBounds.clamp(volume) }
            if let gainDB { doc.mixState.gainDB = MixerGainBounds.clampGainDB(gainDB) }
            if let isMuted { doc.mixState.isMuted = isMuted }
            if let isSolo { doc.mixState.isSolo = isSolo }
            return try saveDocumentLocked(doc)
        }
    }

    /// Registra que la pista `indicaciones.wav` fue generada atómicamente con una firma específica.
    /// Lectura, cambio y escritura ocurren bajo el mismo candado; nunca recrea el documento de una canción ya borrada.
    @discardableResult
    public func markRenderedTrack(
        for songID: UUID,
        signature: String,
        relativePath: String
    ) throws -> SongCueDocument {
        try lock.withLock {
            let docURL = songCueDocumentURL(for: songID)
            if deletedSongIDs.contains(songID) {
                // La canción fue borrada mientras se generaba la pista: limpiar cualquier rastro y no recrear el documento.
                try? FileManager.default.removeItem(at: docURL)
                try? FileManager.default.removeItem(at: songCueDirectoryURL(for: songID))
                return SongCueDocument(songID: songID)
            }
            // Si no existe en caché ni en disco, tampoco recrear el documento de una canción inexistente o ya borrada.
            let existsInCache = (cachedDocuments[songID] != nil)
            let existsOnDisk = FileManager.default.fileExists(atPath: docURL.path)
            guard existsInCache || existsOnDisk else {
                return SongCueDocument(songID: songID)
            }

            var doc = documentLocked(for: songID)
            doc.renderedTrackSignature = signature
            doc.renderedTrackRelativePath = relativePath
            return try saveDocumentLocked(doc)
        }
    }

    /// Borra todos los datos y pista generada de indicaciones al eliminar una canción.
    public func removeAllData(for songID: UUID) {
        lock.withLock {
            deletedSongIDs.insert(songID)
            _ = cachedDocuments.removeValue(forKey: songID)
            _ = songStatuses.removeValue(forKey: songID)
            _ = songIssues.removeValue(forKey: songID)
            try? FileManager.default.removeItem(at: songCueDocumentURL(for: songID))
            try? FileManager.default.removeItem(at: songCueDirectoryURL(for: songID))
        }
    }

    // MARK: - Biblioteca de voces personalizadas y reemplazos universales (A2, C3, C4, C5)

    public func currentVoiceLibrary() -> CueVoiceLibrary {
        lock.withLock {
            if case .unreadableReadOnly = voiceLibraryStatus {
                // Reintentar lectura en caso de que el error temporal (permisos/disco) se haya resuelto.
                loadVoiceLibraryLocked()
            }
            return voiceLibrary
        }
    }

    /// Crea una indicación personalizada reutilizable (inicialmente «Falta grabar» si no se adjunta audio).
    @discardableResult
    public func createCustomPhrase(name: String) throws -> CustomCuePhrase {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SequenceCoreError.invalidMetadata("El texto de la indicación personalizada no puede estar vacío.")
        }
        return try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            if let existing = voiceLibrary.customPhrases.first(where: {
                $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return existing
            }
            var updated = voiceLibrary
            let phrase = CustomCuePhrase(name: trimmed)
            updated.customPhrases.append(phrase)
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return phrase
        }
    }

    /// Renombra una frase personalizada existente.
    @discardableResult
    public func renameCustomPhrase(id: UUID, newName: String) throws -> CustomCuePhrase {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SequenceCoreError.invalidMetadata("El nombre de la indicación no puede estar vacío.")
        }
        return try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard let idx = voiceLibrary.customPhrases.firstIndex(where: { $0.id == id }) else {
                throw SequenceCoreError.invalidMetadata("No se encontró la indicación personalizada.")
            }
            var updated = voiceLibrary
            updated.customPhrases[idx].name = trimmed
            updated.customPhrases[idx].updatedAt = Date()
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return updated.customPhrases[idx]
        }
    }

    /// Guarda una grabación o audio importado (mono 48 kHz Float32) para una frase personalizada,
    /// calculando automáticamente `golpe_ms` si no se especificó manualmente (C3, C5).
    @discardableResult
    public func saveCustomPhraseAudio(
        phraseID: UUID,
        samples48kMono: [Float],
        golpeMs: Double? = nil
    ) throws -> CustomCuePhrase {
        guard !samples48kMono.isEmpty else {
            throw SequenceCoreError.emptyAudioTrack(fileName: "\(phraseID.uuidString).wav")
        }
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard voiceLibrary.customPhrases.contains(where: { $0.id == phraseID }) else {
                throw SequenceCoreError.invalidMetadata("No se encontró la indicación personalizada.")
            }
        }

        let relativePath = "Voices/Custom/\(phraseID.uuidString).wav"
        let destURL = resolveRelativeURL(relativePath)
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples48kMono, to: destURL)
        let hash = try CueAudioIO.sha256Hex(of: destURL)
        let computedGolpe = max(0, golpeMs ?? CueAudioIO.detectGolpeMs(samples: samples48kMono))

        return try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard let idx = voiceLibrary.customPhrases.firstIndex(where: { $0.id == phraseID }) else {
                throw SequenceCoreError.invalidMetadata("No se encontró la indicación personalizada.")
            }
            var updated = voiceLibrary
            updated.customPhrases[idx].relativeAudioPath = relativePath
            updated.customPhrases[idx].golpeMs = computedGolpe
            updated.timingAdjustmentsMs["custom:\(phraseID.uuidString)"] = nil // Era para el audio anterior.
            updated.customPhrases[idx].durationFrames = Int64(samples48kMono.count)
            updated.customPhrases[idx].contentHash = hash
            updated.customPhrases[idx].updatedAt = Date()
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return updated.customPhrases[idx]
        }
    }

    /// Importa un archivo de audio (WAV, MP3, M4A, AIFF, FLAC) convirtiéndolo a mono 48 kHz Float32 para una frase personalizada.
    @discardableResult
    public func importCustomPhraseAudio(
        phraseID: UUID,
        from sourceURL: URL,
        trimSilence: Bool = false,
        golpeMs: Double? = nil
    ) throws -> CustomCuePhrase {
        var samples = try CueAudioIO.readMonoFloat48k(from: sourceURL)
        if trimSilence {
            samples = CueAudioIO.trimSilence(samples: samples).samples
        }
        return try saveCustomPhraseAudio(phraseID: phraseID, samples48kMono: samples, golpeMs: golpeMs)
    }

    /// Ajusta manualmente `golpe_ms` de una frase personalizada (C5).
    @discardableResult
    public func updateCustomPhraseGolpeMs(phraseID: UUID, golpeMs: Double) throws -> CustomCuePhrase {
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard let idx = voiceLibrary.customPhrases.firstIndex(where: { $0.id == phraseID }) else {
                throw SequenceCoreError.invalidMetadata("No se encontró la indicación personalizada.")
            }
            var updated = voiceLibrary
            let maxMs = Double(updated.customPhrases[idx].durationFrames) / LibraryAudioFormat.sampleRate * 1000.0
            updated.customPhrases[idx].golpeMs = max(0, min(maxMs > 0 ? maxMs : golpeMs, golpeMs))
            updated.customPhrases[idx].updatedAt = Date()
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return updated.customPhrases[idx]
        }
    }

    /// Elimina una frase personalizada de la biblioteca de voces.
    public func deleteCustomPhrase(id: UUID) throws {
        let removedPath: String? = try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard let idx = voiceLibrary.customPhrases.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            var updated = voiceLibrary
            let path = updated.customPhrases[idx].relativeAudioPath
            updated.customPhrases.remove(at: idx)
            updated.timingAdjustmentsMs["custom:\(id.uuidString)"] = nil
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return path
        }
        if let removedPath {
            try? FileManager.default.removeItem(at: resolveRelativeURL(removedPath))
        }
    }

    /// Reemplaza cualquier audio universal (incluidos los números 1..8) por una grabación propia (C4).
    @discardableResult
    public func setUniversalVoiceOverride(
        universalID: String,
        samples48kMono: [Float],
        golpeMs: Double? = nil
    ) throws -> UniversalVoiceOverride {
        guard UniversalCuePreset.definition(forID: universalID) != nil else {
            throw SequenceCoreError.invalidMetadata("Indicación universal desconocida: «\(universalID)».")
        }
        guard !samples48kMono.isEmpty else {
            throw SequenceCoreError.emptyAudioTrack(fileName: "\(universalID).wav")
        }
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
        }

        let relativePath = "Voices/Overrides/\(universalID).wav"
        let destURL = resolveRelativeURL(relativePath)
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples48kMono, to: destURL)
        let hash = try CueAudioIO.sha256Hex(of: destURL)
        let computedGolpe = max(0, golpeMs ?? CueAudioIO.detectGolpeMs(samples: samples48kMono))

        let override = UniversalVoiceOverride(
            universalID: universalID,
            relativeAudioPath: relativePath,
            golpeMs: computedGolpe,
            durationFrames: Int64(samples48kMono.count),
            contentHash: hash
        )

        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            var updated = voiceLibrary
            updated.universalOverrides[universalID] = override
            updated.timingAdjustmentsMs["universal:\(universalID)"] = nil
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
        }
        return override
    }

    /// Importa un archivo de audio para reemplazar un audio universal (C4).
    @discardableResult
    public func importUniversalVoiceOverride(
        universalID: String,
        from sourceURL: URL,
        trimSilence: Bool = false,
        golpeMs: Double? = nil
    ) throws -> UniversalVoiceOverride {
        var samples = try CueAudioIO.readMonoFloat48k(from: sourceURL)
        if trimSilence {
            samples = CueAudioIO.trimSilence(samples: samples).samples
        }
        return try setUniversalVoiceOverride(universalID: universalID, samples48kMono: samples, golpeMs: golpeMs)
    }

    /// Ajusta manualmente `golpe_ms` de un reemplazo de voz universal (C5).
    @discardableResult
    public func updateUniversalOverrideGolpeMs(universalID: String, golpeMs: Double) throws -> UniversalVoiceOverride {
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard var override = voiceLibrary.universalOverrides[universalID] else {
                throw SequenceCoreError.invalidMetadata("No existe reemplazo grabado para «\(universalID)».")
            }
            let maxMs = Double(override.durationFrames) / LibraryAudioFormat.sampleRate * 1000.0
            override.golpeMs = max(0, min(maxMs > 0 ? maxMs : golpeMs, golpeMs))
            override.updatedAt = Date()
            var updated = voiceLibrary
            updated.universalOverrides[universalID] = override
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return override
        }
    }

    /// Restaura la voz universal original eliminando el reemplazo, sin recolocar ninguna indicación (C4).
    public func restoreUniversalVoice(universalID: String) throws {
        let removedPath: String? = try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            guard let existing = voiceLibrary.universalOverrides[universalID] else {
                return nil
            }
            var updated = voiceLibrary
            updated.universalOverrides.removeValue(forKey: universalID)
            updated.timingAdjustmentsMs["universal:\(universalID)"] = nil
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
            return existing.relativeAudioPath
        }
        if let removedPath {
            try? FileManager.default.removeItem(at: resolveRelativeURL(removedPath))
        }
    }

    /// Adelanta (negativo) o atrasa (positivo) una voz en todas las canciones que la usan.
    public func setTimingAdjustment(for phrase: CuePhraseSource, milliseconds: Double) throws {
        guard let key = CueVoiceLibrary.timingKey(for: phrase) else { return }
        let limit = CueVoiceLibrary.timingAdjustmentLimitMs
        let value = max(-limit, min(limit, milliseconds.rounded()))
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            var updated = voiceLibrary
            updated.timingAdjustmentsMs[key] = value == 0 ? nil : value
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
        }
    }

    /// Recalcula una sola vez las grabaciones propias alineadas con el cálculo anterior.
    /// Las que se ajustaron a mano no coinciden con aquel cálculo y se respetan.
    public func realignRecordingsIfNeeded() throws {
        let library = currentVoiceLibrary()
        guard (library.alignmentVersion ?? 1) < CueVoiceLibrary.currentAlignmentVersion,
              library.customPhrases.contains(where: \.isRecorded) || !library.universalOverrides.isEmpty else { return }

        func realigned(_ path: String?, _ stored: Double) -> Double? {
            guard let path, let samples = try? CueAudioIO.readMonoFloat48k(from: resolveRelativeURL(path)),
                  abs(CueAudioIO.legacyGolpeMs(samples: samples) - stored) <= 0.6 else { return nil }
            return CueAudioIO.detectGolpeMs(samples: samples)
        }
        try lock.withLock {
            try ensureVoiceLibraryWritableLocked()
            var updated = voiceLibrary
            for i in updated.customPhrases.indices {
                let phrase = updated.customPhrases[i]
                if let value = realigned(phrase.relativeAudioPath, phrase.golpeMs) { updated.customPhrases[i].golpeMs = value }
            }
            for (id, override) in updated.universalOverrides {
                if let value = realigned(override.relativeAudioPath, override.golpeMs) { updated.universalOverrides[id]?.golpeMs = value }
            }
            updated.alignmentVersion = CueVoiceLibrary.currentAlignmentVersion
            try persistVoiceLibraryLocked(updated)
            voiceLibrary = updated
        }
    }

    // MARK: - Resolución de activos de voz y avisos de «Falta grabar» (C3, C4)

    public func resolveVoiceAsset(
        for phrase: CuePhraseSource,
        universalPack: UniversalCuePack?
    ) -> ResolvedVoiceAsset? {
        switch phrase {
        case .countOnly:
            return nil
        case .universal(let id):
            return resolveUniversalAsset(id: id, universalPack: universalPack)
        case .custom(let phraseID):
            let lib = currentVoiceLibrary()
            guard let custom = lib.customPhrase(id: phraseID) else {
                return ResolvedVoiceAsset(
                    key: "custom:\(phraseID.uuidString)",
                    displayName: "Personalizada",
                    audioURL: nil,
                    golpeMs: 0,
                    durationFrames: 0,
                    contentHash: nil,
                    isMissingRecording: true,
                    isOverride: false,
                    isUniversal: false
                )
            }
            if let relPath = custom.relativeAudioPath, custom.durationFrames > 0 {
                let url = resolveRelativeURL(relPath)
                if FileManager.default.fileExists(atPath: url.path) {
                    return ResolvedVoiceAsset(
                        key: "custom:\(custom.id.uuidString)",
                        displayName: custom.name,
                        audioURL: url,
                        golpeMs: custom.golpeMs - lib.timingAdjustmentMs(for: phrase),
                        durationFrames: custom.durationFrames,
                        contentHash: custom.contentHash,
                        isMissingRecording: false,
                        isOverride: false,
                        isUniversal: false
                    )
                }
            }
            return ResolvedVoiceAsset(
                key: "custom:\(custom.id.uuidString)",
                displayName: custom.name,
                audioURL: nil,
                golpeMs: custom.golpeMs,
                durationFrames: 0,
                contentHash: nil,
                isMissingRecording: true,
                isOverride: false,
                isUniversal: false
            )
        }
    }

    public func resolveUniversalAsset(
        id: String,
        universalPack: UniversalCuePack?
    ) -> ResolvedVoiceAsset {
        let lib = currentVoiceLibrary()
        let entry = universalPack?.catalog.entry(forID: id)
        let displayName = entry?.nombre ?? UniversalCuePreset.definition(forID: id)?.displayName ?? id

        if let override = lib.universalOverrides[id] {
            let url = resolveRelativeURL(override.relativeAudioPath)
            if FileManager.default.fileExists(atPath: url.path) {
                return ResolvedVoiceAsset(
                    key: "override:\(id)",
                    displayName: displayName,
                    audioURL: url,
                    golpeMs: override.golpeMs - lib.timingAdjustmentMs(for: .universal(id: id)),
                    durationFrames: override.durationFrames,
                    contentHash: override.contentHash,
                    isMissingRecording: false,
                    isOverride: true,
                    isUniversal: true
                )
            }
        }

        if let pack = universalPack, let entry = pack.catalog.entry(forID: id) {
            if let url = pack.audioURL(forID: id), let frames = pack.frameCountsByID[id] {
                return ResolvedVoiceAsset(
                    key: "universal:\(id)",
                    displayName: entry.nombre,
                    audioURL: url,
                    golpeMs: entry.golpeMs - lib.timingAdjustmentMs(for: .universal(id: id)),
                    durationFrames: frames,
                    contentHash: pack.fileHashesByID[id],
                    isMissingRecording: false,
                    isOverride: false,
                    isUniversal: true
                )
            }
        }

        return ResolvedVoiceAsset(
            key: "universal:\(id)",
            displayName: displayName,
            audioURL: nil,
            golpeMs: entry?.golpeMs ?? 0,
            durationFrames: 0,
            contentHash: nil,
            isMissingRecording: false,
            isMissingUniversalFile: true,
            isOverride: false,
            isUniversal: true
        )
    }

    /// Devuelve el nombre visible de una indicación (para la forma de onda y pantalla en vivo).
    public func displayName(for cue: CueEvent, universalPack: UniversalCuePack?) -> String {
        switch cue.phrase {
        case .countOnly:
            switch cue.countIn {
            case .oneBar: return "Conteo (1 compás)"
            case .twoBars: return "Conteo (2 compases)"
            case .none: return "Conteo"
            }
        case .universal(let id):
            return universalPack?.catalog.entry(forID: id)?.nombre
                ?? UniversalCuePreset.definition(forID: id)?.displayName
                ?? id
        case .custom(let phraseID):
            let lib = currentVoiceLibrary()
            return lib.customPhrase(id: phraseID)?.name ?? "Personalizada"
        }
    }

    /// Devuelve nombres de indicaciones «Falta grabar» usadas en una canción (C3).
    public func missingCustomPhraseNames(in songID: UUID) -> [String] {
        let doc = document(for: songID)
        let lib = currentVoiceLibrary()
        var names: [String] = []
        for cue in doc.cues {
            if case .custom(let phraseID) = cue.phrase {
                let phrase = lib.customPhrase(id: phraseID)
                let isRecorded: Bool = {
                    guard let p = phrase, let rel = p.relativeAudioPath, p.durationFrames > 0 else { return false }
                    return FileManager.default.fileExists(atPath: resolveRelativeURL(rel).path)
                }()
                if !isRecorded {
                    let name = phrase?.name ?? "Indicación personalizada"
                    if !names.contains(name) {
                        names.append(name)
                    }
                }
            }
        }
        return names
    }

    /// Revisa un conjunto de canciones (p. ej. el setlist activo) y devuelve cuáles tienen indicaciones «Falta grabar» (C3).
    public func missingRecordingsReport(for songs: [Song]) -> [(songTitle: String, phraseNames: [String])] {
        var result: [(songTitle: String, phraseNames: [String])] = []
        for song in songs {
            let missing = missingCustomPhraseNames(in: song.id)
            if !missing.isEmpty {
                result.append((song.title, missing))
            }
        }
        return result
    }

    // MARK: - Internos protegidos bajo `lock`

    private func inspectJSONFileLocked<T: Decodable>(
        _ type: T.Type,
        at url: URL,
        maxSupportedSchemaVersion: Int
    ) -> LoadOutcome<T> {
        var st = stat()
        if Darwin.lstat(url.path, &st) != 0 {
            if errno == ENOENT {
                return .missing
            }
            return .unreadable(errorDescription: String(cString: strerror(errno)))
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            return .unreadable(errorDescription: error.localizedDescription)
        }

        let decoder = AtomicFileStore.makeDecoder()
        if let probe = try? decoder.decode(CueSchemaVersionProbe.self, from: rawData),
           let foundVersion = probe.schemaVersion,
           foundVersion > maxSupportedSchemaVersion {
            return .futureSchema(foundVersion: foundVersion, maxSupportedVersion: maxSupportedSchemaVersion)
        }

        guard !rawData.isEmpty else {
            return .damaged(rawData: rawData)
        }

        do {
            let decoded = try decoder.decode(type, from: rawData)
            return .healthy(decoded)
        } catch {
            return .damaged(rawData: rawData)
        }
    }

    private func loadVoiceLibraryLocked() {
        let outcome = inspectJSONFileLocked(
            CueVoiceLibrary.self,
            at: voiceLibraryURL,
            maxSupportedSchemaVersion: CueVoiceLibrary.currentSchemaVersion
        )
        switch outcome {
        case .missing:
            voiceLibrary = CueVoiceLibrary()
            voiceLibraryStatus = .healthy
            voiceLibraryActiveIssue = nil

        case .healthy(let loaded):
            voiceLibrary = loaded
            voiceLibraryStatus = .healthy
            voiceLibraryActiveIssue = nil

        case .damaged(let rawData):
            let backupURL = preserveDamagedFileLocked(rawData: rawData, prefix: "damaged-voices-library")
            voiceLibrary = CueVoiceLibrary()
            voiceLibraryStatus = .damagedPreserved(backupURL: backupURL)
            voiceLibraryActiveIssue = CueStorageIssue(
                target: .voiceLibrary,
                kind: .damaged(backupURL: backupURL),
                fileURL: voiceLibraryURL
            )

        case .futureSchema(let found, let maxSupported):
            voiceLibrary = CueVoiceLibrary()
            voiceLibraryStatus = .futureSchemaReadOnly(foundVersion: found, maxSupportedVersion: maxSupported)
            voiceLibraryActiveIssue = CueStorageIssue(
                target: .voiceLibrary,
                kind: .futureSchemaVersion(foundVersion: found, maxSupportedVersion: maxSupported),
                fileURL: voiceLibraryURL
            )

        case .unreadable(let detail):
            voiceLibrary = CueVoiceLibrary()
            voiceLibraryStatus = .unreadableReadOnly(errorDescription: detail)
            voiceLibraryActiveIssue = CueStorageIssue(
                target: .voiceLibrary,
                kind: .unreadable(errorDescription: detail),
                fileURL: voiceLibraryURL
            )
        }
    }

    private func documentLocked(for songID: UUID) -> SongCueDocument {
        if let cached = cachedDocuments[songID],
           case .healthy = (songStatuses[songID] ?? .healthy) {
            return cached
        }

        if let existingStatus = songStatuses[songID] {
            switch existingStatus {
            case .damagedPreserved, .futureSchemaReadOnly:
                return cachedDocuments[songID] ?? SongCueDocument(songID: songID)
            case .unreadableReadOnly:
                // Error temporal de lectura: reintentar por si ya se restauraron los permisos o el disco.
                break
            case .healthy:
                if let cached = cachedDocuments[songID] {
                    return cached
                }
            }
        }

        let url = songCueDocumentURL(for: songID)
        let outcome = inspectJSONFileLocked(
            SongCueDocument.self,
            at: url,
            maxSupportedSchemaVersion: SongCueDocument.currentSchemaVersion
        )

        switch outcome {
        case .missing:
            songStatuses[songID] = .healthy
            songIssues.removeValue(forKey: songID)
            return SongCueDocument(songID: songID)

        case .healthy(let loaded):
            cachedDocuments[songID] = loaded
            songStatuses[songID] = .healthy
            songIssues.removeValue(forKey: songID)
            return loaded

        case .damaged(let rawData):
            let backupURL = preserveDamagedFileLocked(
                rawData: rawData,
                prefix: "damaged-cues-\(songID.uuidString)"
            )
            let fallback = SongCueDocument(songID: songID)
            cachedDocuments[songID] = fallback
            songStatuses[songID] = .damagedPreserved(backupURL: backupURL)
            songIssues[songID] = CueStorageIssue(
                target: .songCues(songID: songID),
                kind: .damaged(backupURL: backupURL),
                fileURL: url
            )
            return fallback

        case .futureSchema(let found, let maxSupported):
            let fallback = SongCueDocument(songID: songID)
            cachedDocuments[songID] = fallback
            songStatuses[songID] = .futureSchemaReadOnly(foundVersion: found, maxSupportedVersion: maxSupported)
            songIssues[songID] = CueStorageIssue(
                target: .songCues(songID: songID),
                kind: .futureSchemaVersion(foundVersion: found, maxSupportedVersion: maxSupported),
                fileURL: url
            )
            return fallback

        case .unreadable(let detail):
            songStatuses[songID] = .unreadableReadOnly(errorDescription: detail)
            songIssues[songID] = CueStorageIssue(
                target: .songCues(songID: songID),
                kind: .unreadable(errorDescription: detail),
                fileURL: url
            )
            return SongCueDocument(songID: songID)
        }
    }

    private func ensureSongCueWritableLocked(for songID: UUID) throws {
        // Si nunca se inspeccionó este archivo (o estaba ilegible por error temporal), inspeccionar disco antes de escribir.
        if songStatuses[songID] == nil {
            _ = documentLocked(for: songID)
        } else if case .unreadableReadOnly = songStatuses[songID] {
            _ = documentLocked(for: songID)
        }

        let url = songCueDocumentURL(for: songID)
        switch songStatuses[songID] {
        case .futureSchemaReadOnly(let found, let maxSupported):
            throw SequenceCoreError.unsupportedFutureSchemaVersion(
                fileName: "Cues/\(songID.uuidString).json",
                foundVersion: found,
                maxSupportedVersion: maxSupported
            )

        case .unreadableReadOnly(let detail):
            throw SequenceCoreError.persistenceFailed(
                "No se pueden modificar las indicaciones de «\(songID.uuidString)» porque el archivo no se pudo leer (\(detail)). Se protege sin sobrescribir."
            )

        case .damagedPreserved(let backupURL):
            // Verificar antes de cualquier escritura que la copia de seguridad del archivo dañado exista en disco.
            if !FileManager.default.fileExists(atPath: backupURL.path),
               let raw = try? Data(contentsOf: url) {
                _ = preserveDamagedFileLocked(rawData: raw, prefix: "damaged-cues-\(songID.uuidString)")
            }

        case .healthy, .none:
            break
        }

        if isExistingFileReadOnlyOnDisk(url) {
            throw SequenceCoreError.persistenceFailed(
                "El archivo de indicaciones («Cues/\(songID.uuidString).json») está en solo lectura y no se puede modificar."
            )
        }
    }

    private func isExistingFileReadOnlyOnDisk(_ url: URL) -> Bool {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            return false
        }
        return Darwin.access(url.path, W_OK) != 0
    }

    private func ensureVoiceLibraryWritableLocked() throws {
        if case .unreadableReadOnly = voiceLibraryStatus {
            loadVoiceLibraryLocked()
        }

        switch voiceLibraryStatus {
        case .futureSchemaReadOnly(let found, let maxSupported):
            throw SequenceCoreError.unsupportedFutureSchemaVersion(
                fileName: "Voices/library.json",
                foundVersion: found,
                maxSupportedVersion: maxSupported
            )

        case .unreadableReadOnly(let detail):
            throw SequenceCoreError.persistenceFailed(
                "No se puede modificar la biblioteca de voces («Voices/library.json») porque el archivo no se pudo leer (\(detail)). Se protege sin sobrescribir."
            )

        case .damagedPreserved(let backupURL):
            if !FileManager.default.fileExists(atPath: backupURL.path),
               let raw = try? Data(contentsOf: voiceLibraryURL) {
                _ = preserveDamagedFileLocked(rawData: raw, prefix: "damaged-voices-library")
            }

        case .healthy:
            break
        }
    }

    @discardableResult
    private func saveDocumentLocked(_ document: SongCueDocument) throws -> SongCueDocument {
        try ensureSongCueWritableLocked(for: document.songID)

        var normalized = document
        normalized.schemaVersion = SongCueDocument.currentSchemaVersion
        normalized.cues.sort { lhs, rhs in
            if lhs.targetFrame != rhs.targetFrame {
                return lhs.targetFrame < rhs.targetFrame
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        normalized.beatGrid.downbeatMarkers.sort { $0.frame < $1.frame }
        normalized.updatedAt = Date()

        try FileManager.default.createDirectory(at: cuesRootURL, withIntermediateDirectories: true)
        let url = songCueDocumentURL(for: normalized.songID)
        try AtomicFileStore.writeJSON(normalized, to: url)
        cachedDocuments[normalized.songID] = normalized
        songStatuses[normalized.songID] = .healthy
        return normalized
    }

    private func persistVoiceLibraryLocked(_ library: CueVoiceLibrary) throws {
        try ensureVoiceLibraryWritableLocked()
        var normalized = library
        normalized.schemaVersion = CueVoiceLibrary.currentSchemaVersion
        try FileManager.default.createDirectory(at: voicesRootURL, withIntermediateDirectories: true)
        try AtomicFileStore.writeJSON(normalized, to: voiceLibraryURL)
        voiceLibraryStatus = .healthy
    }

    /// Conserva el archivo dañado en `migration-backups/` con fecha/hora en el nombre y sin sobrescribir copias anteriores.
    private func preserveDamagedFileLocked(rawData: Data, prefix: String) -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: damagedBackupsDirectoryURL, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        var candidate = damagedBackupsDirectoryURL.appendingPathComponent("\(prefix)-\(stamp).json")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = damagedBackupsDirectoryURL.appendingPathComponent("\(prefix)-\(stamp)-\(suffix).json")
            suffix += 1
        }

        try? AtomicFileStore.writeData(rawData, to: candidate)
        return candidate
    }
}
