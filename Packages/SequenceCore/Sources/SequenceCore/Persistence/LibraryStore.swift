import Foundation

private struct LibrarySchemaProbe: Decodable {
    let schemaVersion: Int
}

private struct LibraryDocument: Codable {
    var schemaVersion: Int
    var songs: [Song]

    static let currentSchemaVersion = 2
}

/// Almacén local persistente de canciones importadas y sus metadatos (R1 / A5).
/// Cada modificación se guarda de forma automática y atómica.
public final class LibraryStore: @unchecked Sendable {
    public static let recoveredAudioSubpath = "recovered-audio"

    public let rootURL: URL
    public let catalogURL: URL
    public let songsRootURL: URL
    public let stagingRootURL: URL

    /// Carpeta de recuperación con fecha donde se movieron carpetas de `Songs/` no presentes en el catálogo, si existían.
    public let recoveredOrphanAudioURL: URL?
    /// Nombres de las carpetas de `Songs/` movidas a recuperación al abrir.
    public let recoveredOrphanSongDirectoryNames: [String]
    /// Aviso claro en español cuando se movieron carpetas de audio huérfanas a recuperación.
    public let recoveryWarningES: String?

    private let lock = NSLock()
    private var songs: [Song]

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.catalogURL = rootURL.appendingPathComponent("library.json")
        self.songsRootURL = rootURL.appendingPathComponent("Songs", isDirectory: true)
        self.stagingRootURL = rootURL.appendingPathComponent(".staging", isDirectory: true)

        // Comprobar versión futura antes de crear o modificar nada.
        if FileManager.default.fileExists(atPath: catalogURL.path),
           let raw = try? Data(contentsOf: catalogURL),
           let probe = try? AtomicFileStore.makeDecoder().decode(LibrarySchemaProbe.self, from: raw),
           probe.schemaVersion > LibraryDocument.currentSchemaVersion {
            throw SequenceCoreError.unsupportedFutureSchemaVersion(
                fileName: "library.json",
                foundVersion: probe.schemaVersion,
                maxSupportedVersion: LibraryDocument.currentSchemaVersion
            )
        }

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        // Limpiar cualquier importación interrumpida por un cierre forzado anterior.
        if FileManager.default.fileExists(atPath: stagingRootURL.path) {
            try? FileManager.default.removeItem(at: stagingRootURL)
        }

        if let document = try AtomicFileStore.readJSON(LibraryDocument.self, from: catalogURL) {
            self.songs = document.songs
            // Mover carpetas UUID huérfanas en `Songs/` a una carpeta de recuperación con fecha (nunca borrarlas al abrir).
            let recovery = Self.moveOrphanSongDirectoriesToRecovery(
                in: songsRootURL,
                workspaceRootURL: rootURL,
                validSongIDs: Set(document.songs.map(\.id))
            )
            self.recoveredOrphanAudioURL = recovery.directoryURL
            self.recoveredOrphanSongDirectoryNames = recovery.movedNames
            self.recoveryWarningES = recovery.warningES
        } else {
            self.songs = []
            self.recoveredOrphanAudioURL = nil
            self.recoveredOrphanSongDirectoryNames = []
            self.recoveryWarningES = nil
        }
    }

    /// Devuelve la carpeta de audio asignada a una canción.
    public func songDirectoryURL(for songID: UUID) -> URL {
        songsRootURL.appendingPathComponent(songID.uuidString, isDirectory: true)
    }

    /// Resuelve la URL absoluta en disco del archivo PCM 48 kHz de una pista.
    public func audioURL(for track: Track) -> URL {
        rootURL.appendingPathComponent(track.relativeAudioPath)
    }

    /// Lista todas las canciones en la biblioteca local.
    public func allSongs() -> [Song] {
        lock.withLock { songs }
    }

    /// Busca una canción por identificador.
    public func song(id: UUID) -> Song? {
        lock.withLock {
            songs.first { $0.id == id }
        }
    }

    /// Registra una nueva canción en el catálogo y la persiste atómicamente.
    public func addSong(_ song: Song) throws {
        try lock.withLock {
            var updated = songs
            updated.append(song)
            try persistLocked(updated)
            songs = updated
        }
    }

    /// Edita título, tempo, compás, tono e inicio/final de una canción (R1).
    @discardableResult
    public func updateSongMetadata(songID: UUID, update: SongMetadataUpdate) throws -> Song {
        try lock.withLock {
            guard let index = songs.firstIndex(where: { $0.id == songID }) else {
                throw SequenceCoreError.songNotFound(songID)
            }

            var candidate = songs[index]

            if let newTitle = update.title {
                let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw SequenceCoreError.invalidMetadata("El título de la canción no puede estar vacío.")
                }
                candidate.title = trimmed
            }

            if let authorPatch = update.author {
                let trimmed = authorPatch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                candidate.author = trimmed.isEmpty ? nil : trimmed
            }

            if let tempoPatch = update.tempoBPM {
                if let bpm = tempoPatch {
                    guard bpm.isFinite && bpm > 0 && bpm <= 400 else {
                        throw SequenceCoreError.invalidMetadata("El tempo debe ser mayor que 0 y como máximo 400 BPM.")
                    }
                    candidate.tempoBPM = bpm
                } else {
                    candidate.tempoBPM = nil
                }
            }

            if let newTimeSignature = update.timeSignature {
                guard newTimeSignature.isValid else {
                    throw SequenceCoreError.invalidMetadata("El compás «\(newTimeSignature)» no es válido.")
                }
                candidate.timeSignature = newTimeSignature
            }

            if let keyPatch = update.musicalKey {
                if let key = keyPatch {
                    let trimmed = key.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    candidate.musicalKey = trimmed.isEmpty ? nil : MusicalKey(trimmed)
                } else {
                    candidate.musicalKey = nil
                }
            }

            let targetStart = update.trimStartFrame ?? candidate.trimStartFrame
            let targetEnd = update.trimEndFrame ?? candidate.trimEndFrame
            guard targetStart >= 0,
                  targetEnd <= candidate.durationFrames,
                  targetStart < targetEnd else {
                throw SequenceCoreError.invalidTrimRange(
                    startFrame: targetStart,
                    endFrame: targetEnd,
                    durationFrames: candidate.durationFrames
                )
            }
            candidate.trimStartFrame = targetStart
            candidate.trimEndFrame = targetEnd
            candidate.updatedAt = Date()

            var updated = songs
            updated[index] = candidate
            try persistLocked(updated)
            songs = updated
            return candidate
        }
    }

    /// Corrige la categoría de una pista (R1). Opcionalmente actualiza su bus al bus predeterminado de la nueva categoría.
    @discardableResult
    public func updateTrackCategory(
        songID: UUID,
        trackID: UUID,
        category: TrackCategory,
        updateBusToDefault: Bool = true
    ) throws -> Song {
        try lock.withLock {
            guard let songIndex = songs.firstIndex(where: { $0.id == songID }) else {
                throw SequenceCoreError.songNotFound(songID)
            }
            var candidate = songs[songIndex]
            guard let trackIndex = candidate.tracks.firstIndex(where: { $0.id == trackID }) else {
                throw SequenceCoreError.trackNotFound(trackID)
            }

            candidate.tracks[trackIndex].category = category
            if updateBusToDefault {
                candidate.tracks[trackIndex].busID = category.defaultBusID
            }
            candidate.updatedAt = Date()

            var updated = songs
            updated[songIndex] = candidate
            try persistLocked(updated)
            songs = updated
            return candidate
        }
    }

    /// Cambia el bus asignado a una pista y guarda atómicamente.
    @discardableResult
    public func updateTrackBus(songID: UUID, trackID: UUID, busID: BusID) throws -> Song {
        try updateTrackMix(songID: songID, trackID: trackID, busID: busID)
    }

    /// Actualiza volumen (fader), gain en dB, mute, solo y/o bus de una pista y persiste de forma atómica.
    @discardableResult
    public func updateTrackMix(
        songID: UUID,
        trackID: UUID,
        volume: Float? = nil,
        gainDB: Float? = nil,
        isMuted: Bool? = nil,
        isSolo: Bool? = nil,
        busID: BusID? = nil
    ) throws -> Song {
        try lock.withLock {
            guard let songIndex = songs.firstIndex(where: { $0.id == songID }) else {
                throw SequenceCoreError.songNotFound(songID)
            }
            var candidate = songs[songIndex]
            guard let trackIndex = candidate.tracks.firstIndex(where: { $0.id == trackID }) else {
                throw SequenceCoreError.trackNotFound(trackID)
            }

            if let volume {
                candidate.tracks[trackIndex].volume = MixerGainBounds.clamp(volume)
            }
            if let gainDB {
                candidate.tracks[trackIndex].gainDB = MixerGainBounds.clampGainDB(gainDB)
            }
            if let isMuted {
                candidate.tracks[trackIndex].isMuted = isMuted
            }
            if let isSolo {
                candidate.tracks[trackIndex].isSolo = isSolo
            }
            if let busID {
                candidate.tracks[trackIndex].busID = busID
            }
            candidate.updatedAt = Date()

            var updated = songs
            updated[songIndex] = candidate
            try persistLocked(updated)
            songs = updated
            return candidate
        }
    }

    /// Cambia el nombre visible de una pista y guarda atómicamente.
    @discardableResult
    public func updateTrackName(songID: UUID, trackID: UUID, name: String) throws -> Song {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SequenceCoreError.invalidMetadata("El nombre de la pista no puede estar vacío.")
        }

        return try lock.withLock {
            guard let songIndex = songs.firstIndex(where: { $0.id == songID }) else {
                throw SequenceCoreError.songNotFound(songID)
            }
            var candidate = songs[songIndex]
            guard let trackIndex = candidate.tracks.firstIndex(where: { $0.id == trackID }) else {
                throw SequenceCoreError.trackNotFound(trackID)
            }

            candidate.tracks[trackIndex].name = trimmed
            candidate.updatedAt = Date()

            var updated = songs
            updated[songIndex] = candidate
            try persistLocked(updated)
            songs = updated
            return candidate
        }
    }

    /// Elimina una canción del catálogo local y borra sus archivos convertidos de la biblioteca (nunca los originales).
    public func deleteSong(id: UUID) throws {
        try lock.withLock {
            guard let index = songs.firstIndex(where: { $0.id == id }) else {
                throw SequenceCoreError.songNotFound(id)
            }

            var updated = songs
            updated.remove(at: index)
            try persistLocked(updated)
            songs = updated
        }

        let directory = songDirectoryURL(for: id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Recuperación segura de carpetas huérfanas (sin borrar audio)

    private struct OrphanRecoveryResult {
        let directoryURL: URL?
        let movedNames: [String]
        let warningES: String?
    }

    /// Mueve subcarpetas de `Songs/` cuyo nombre sea un UUID no presente en el catálogo a una carpeta
    /// de recuperación con fecha dentro de los datos de la app (`recovered-audio/<fecha>/`), sin borrarlas.
    /// Solo debe invocarse después de leer `library.json` correctamente. Nunca toca elementos cuyo nombre no sea un UUID.
    private static func moveOrphanSongDirectoriesToRecovery(
        in songsRootURL: URL,
        workspaceRootURL: URL,
        validSongIDs: Set<UUID>
    ) -> OrphanRecoveryResult {
        let fileManager = FileManager.default
        var isSongsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: songsRootURL.path, isDirectory: &isSongsDir),
              isSongsDir.boolValue else {
            return OrphanRecoveryResult(directoryURL: nil, movedNames: [], warningES: nil)
        }

        guard let contents = try? fileManager.contentsOfDirectory(
            at: songsRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return OrphanRecoveryResult(directoryURL: nil, movedNames: [], warningES: nil)
        }

        var orphanURLs: [URL] = []
        for itemURL in contents {
            let name = itemURL.lastPathComponent
            guard let folderUUID = UUID(uuidString: name) else {
                continue
            }
            guard !validSongIDs.contains(folderUUID) else {
                continue
            }
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else {
                continue
            }
            orphanURLs.append(itemURL)
        }

        guard !orphanURLs.isEmpty else {
            return OrphanRecoveryResult(directoryURL: nil, movedNames: [], warningES: nil)
        }

        let recoveryDir = makeTimestampedRecoveryDirectoryURL(in: workspaceRootURL)
        do {
            try fileManager.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        } catch {
            return OrphanRecoveryResult(
                directoryURL: nil,
                movedNames: [],
                warningES: "Se detectaron \(orphanURLs.count) carpetas de audio no catalogadas en «Songs», pero no se pudo crear la carpeta de recuperación. Se conservaron sin cambios."
            )
        }

        var movedNames: [String] = []
        for itemURL in orphanURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = itemURL.lastPathComponent
            let destinationURL = recoveryDir.appendingPathComponent(name, isDirectory: true)
            if (try? fileManager.moveItem(at: itemURL, to: destinationURL)) != nil {
                movedNames.append(name)
            }
        }

        guard !movedNames.isEmpty else {
            try? fileManager.removeItem(at: recoveryDir)
            return OrphanRecoveryResult(directoryURL: nil, movedNames: [], warningES: nil)
        }

        let relativeFolder = "\(recoveredAudioSubpath)/\(recoveryDir.lastPathComponent)"
        let warning: String
        if movedNames.count == 1 {
            warning = "Se encontró 1 carpeta de audio en «Songs» que no estaba en el catálogo; no se borró y se movió a «\(relativeFolder)» para recuperación."
        } else {
            warning = "Se encontraron \(movedNames.count) carpetas de audio en «Songs» que no estaban en el catálogo; no se borraron y se movieron a «\(relativeFolder)» para recuperación."
        }
        return OrphanRecoveryResult(directoryURL: recoveryDir, movedNames: movedNames, warningES: warning)
    }

    private static func makeTimestampedRecoveryDirectoryURL(in workspaceRootURL: URL) -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let recoveryRoot = workspaceRootURL.appendingPathComponent(recoveredAudioSubpath, isDirectory: true)
        var candidate = recoveryRoot.appendingPathComponent(stamp, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = recoveryRoot.appendingPathComponent("\(stamp)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    // MARK: - Persistencia

    private func persistLocked(_ candidateSongs: [Song]) throws {
        let document = LibraryDocument(
            schemaVersion: LibraryDocument.currentSchemaVersion,
            songs: candidateSongs
        )
        try AtomicFileStore.writeJSON(document, to: catalogURL)
    }
}
