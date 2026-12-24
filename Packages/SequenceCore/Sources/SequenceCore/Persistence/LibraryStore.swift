import Foundation

private struct LibraryDocument: Codable {
    var schemaVersion: Int
    var songs: [Song]

    static let currentSchemaVersion = 1
}

/// Almacén local persistente de canciones importadas y sus metadatos (R1 / A5).
/// Cada modificación se guarda de forma automática y atómica.
public final class LibraryStore: @unchecked Sendable {
    public let rootURL: URL
    public let catalogURL: URL
    public let songsRootURL: URL
    public let stagingRootURL: URL

    private let lock = NSLock()
    private var songs: [Song]

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.catalogURL = rootURL.appendingPathComponent("library.json")
        self.songsRootURL = rootURL.appendingPathComponent("Songs", isDirectory: true)
        self.stagingRootURL = rootURL.appendingPathComponent(".staging", isDirectory: true)

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        // Limpiar cualquier importación interrumpida por un cierre forzado anterior.
        if FileManager.default.fileExists(atPath: stagingRootURL.path) {
            try? FileManager.default.removeItem(at: stagingRootURL)
        }

        if let document = try AtomicFileStore.readJSON(LibraryDocument.self, from: catalogURL) {
            self.songs = document.songs
            // Eliminar carpetas UUID huérfanas en `Songs/` únicamente cuando `library.json` existe y se leyó correctamente.
            Self.cleanupOrphanSongDirectories(
                in: songsRootURL,
                validSongIDs: Set(document.songs.map(\.id))
            )
        } else {
            self.songs = []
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

    /// Actualiza volumen, mute, solo y/o bus de una pista y persiste de forma atómica (R4).
    @discardableResult
    public func updateTrackMix(
        songID: UUID,
        trackID: UUID,
        volume: Float? = nil,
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

    // MARK: - Limpieza segura de huérfanos

    /// Elimina subcarpetas de `Songs/` cuyo nombre sea un UUID no presente en el catálogo.
    /// Solo debe invocarse después de leer `library.json` correctamente. Nunca toca elementos cuyo nombre no sea un UUID.
    private static func cleanupOrphanSongDirectories(in songsRootURL: URL, validSongIDs: Set<UUID>) {
        let fileManager = FileManager.default
        var isSongsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: songsRootURL.path, isDirectory: &isSongsDir),
              isSongsDir.boolValue else {
            return
        }

        guard let contents = try? fileManager.contentsOfDirectory(
            at: songsRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return
        }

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
            try? fileManager.removeItem(at: itemURL)
        }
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
