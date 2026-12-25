import Foundation

private struct SetlistSchemaProbe: Decodable {
    let schemaVersion: Int
}

private struct SetlistDocument: Codable {
    var schemaVersion: Int
    var setlists: [Setlist]
    var lastActiveSetlistID: UUID?

    static let currentSchemaVersion = 1
}

/// Almacén persistente de setlists con guardado automático y atómico (R2 / A5).
/// Al reabrir recupera el último setlist activo, siempre en estado detenido.
public final class SetlistStore: @unchecked Sendable {
    public let rootURL: URL
    public let storageURL: URL

    private let lock = NSLock()
    private var setlists: [Setlist]
    private var lastActiveSetlistID: UUID?

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.storageURL = rootURL.appendingPathComponent("setlists.json")

        if FileManager.default.fileExists(atPath: storageURL.path),
           let raw = try? Data(contentsOf: storageURL),
           let probe = try? AtomicFileStore.makeDecoder().decode(SetlistSchemaProbe.self, from: raw),
           probe.schemaVersion > SetlistDocument.currentSchemaVersion {
            throw SequenceCoreError.unsupportedFutureSchemaVersion(
                fileName: "setlists.json",
                foundVersion: probe.schemaVersion,
                maxSupportedVersion: SetlistDocument.currentSchemaVersion
            )
        }

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        if let document = try AtomicFileStore.readJSON(SetlistDocument.self, from: storageURL) {
            self.setlists = document.setlists
            if let activeID = document.lastActiveSetlistID,
               document.setlists.contains(where: { $0.id == activeID }) {
                self.lastActiveSetlistID = activeID
            } else {
                self.lastActiveSetlistID = document.setlists.first?.id
            }
        } else {
            self.setlists = []
            self.lastActiveSetlistID = nil
        }
    }

    // MARK: - Consulta y recuperación de sesión

    public func allSetlists() -> [Setlist] {
        lock.withLock { setlists }
    }

    public func setlist(id: UUID) -> Setlist? {
        lock.withLock {
            setlists.first { $0.id == id }
        }
    }

    public func activeSetlistID() -> UUID? {
        lock.withLock { lastActiveSetlistID }
    }

    /// Recupera el último setlist usado al abrir la aplicación, garantizando siempre estado detenido (R2).
    public func restoreLastSession() -> RestoredSetlistSession {
        lock.withLock {
            let active: Setlist?
            if let activeID = lastActiveSetlistID {
                active = setlists.first { $0.id == activeID } ?? setlists.first
            } else {
                active = setlists.first
            }
            return RestoredSetlistSession(activeSetlist: active, playbackState: .stopped)
        }
    }

    /// Define y persiste atómicamente el setlist activo actual.
    public func selectActiveSetlist(id: UUID?) throws {
        try lock.withLock {
            if let id, !setlists.contains(where: { $0.id == id }) {
                throw SequenceCoreError.setlistNotFound(id)
            }
            try persistLocked(setlists: setlists, activeID: id)
            lastActiveSetlistID = id
        }
    }

    // MARK: - Operaciones CRUD sobre setlists

    @discardableResult
    public func createSetlist(
        name: String,
        defaultTransitionMode: SongTransitionMode = .waitAtNext
    ) throws -> Setlist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SequenceCoreError.invalidMetadata("El nombre del setlist no puede estar vacío.")
        }

        return try lock.withLock {
            let now = Date()
            let created = Setlist(
                id: UUID(),
                name: trimmed,
                items: [],
                defaultTransitionMode: defaultTransitionMode,
                createdAt: now,
                updatedAt: now
            )
            var updated = setlists
            updated.append(created)
            let nextActiveID = lastActiveSetlistID ?? created.id
            try persistLocked(setlists: updated, activeID: nextActiveID)
            setlists = updated
            lastActiveSetlistID = nextActiveID
            return created
        }
    }

    @discardableResult
    public func renameSetlist(id: UUID, newName: String) throws -> Setlist {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SequenceCoreError.invalidMetadata("El nombre del setlist no puede estar vacío.")
        }

        return try lock.withLock {
            guard let index = setlists.firstIndex(where: { $0.id == id }) else {
                throw SequenceCoreError.setlistNotFound(id)
            }
            var updated = setlists
            updated[index].name = trimmed
            updated[index].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[index]
        }
    }

    @discardableResult
    public func duplicateSetlist(id: UUID, newName: String? = nil) throws -> Setlist {
        try lock.withLock {
            guard let sourceIndex = setlists.firstIndex(where: { $0.id == id }) else {
                throw SequenceCoreError.setlistNotFound(id)
            }

            let source = setlists[sourceIndex]
            let resolvedName: String
            if let provided = newName?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
                resolvedName = provided
            } else {
                resolvedName = "\(source.name) (copia)"
            }

            let copiedItems = source.items.map { item in
                SetlistItem(
                    id: UUID(),
                    songID: item.songID,
                    transitionMode: item.transitionMode
                )
            }

            let now = Date()
            let duplicate = Setlist(
                id: UUID(),
                name: resolvedName,
                items: copiedItems,
                defaultTransitionMode: source.defaultTransitionMode,
                createdAt: now,
                updatedAt: now
            )

            var updated = setlists
            updated.insert(duplicate, at: sourceIndex + 1)
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return duplicate
        }
    }

    /// Genera el token de confirmación requerido antes de borrar un setlist (R2).
    public func prepareDeletion(of id: UUID) throws -> SetlistDeleteConfirmation {
        try lock.withLock {
            guard let target = setlists.first(where: { $0.id == id }) else {
                throw SequenceCoreError.setlistNotFound(id)
            }
            return SetlistDeleteConfirmation(
                setlistID: target.id,
                setlistName: target.name,
                itemCount: target.items.count
            )
        }
    }

    /// Borra un setlist únicamente cuando se entrega su token de confirmación explícito (R2).
    public func deleteSetlist(id: UUID, confirmation: SetlistDeleteConfirmation?) throws {
        try lock.withLock {
            guard let index = setlists.firstIndex(where: { $0.id == id }) else {
                throw SequenceCoreError.setlistNotFound(id)
            }
            let target = setlists[index]
            guard let confirmation else {
                throw SequenceCoreError.deleteConfirmationRequired(setlistName: target.name)
            }
            guard confirmation.setlistID == id else {
                throw SequenceCoreError.invalidDeleteConfirmation(expectedSetlistID: id)
            }

            var updated = setlists
            updated.remove(at: index)

            let nextActiveID: UUID?
            if lastActiveSetlistID == id {
                if updated.isEmpty {
                    nextActiveID = nil
                } else {
                    let fallbackIndex = min(index, updated.count - 1)
                    nextActiveID = updated[fallbackIndex].id
                }
            } else {
                nextActiveID = lastActiveSetlistID
            }

            try persistLocked(setlists: updated, activeID: nextActiveID)
            setlists = updated
            lastActiveSetlistID = nextActiveID
        }
    }

    /// Reordena los setlists en la lista general.
    public func moveSetlist(fromIndex: Int, toIndex: Int) throws {
        try lock.withLock {
            guard setlists.indices.contains(fromIndex),
                  toIndex >= 0 && toIndex < setlists.count else {
                throw SequenceCoreError.invalidMetadata("Índices fuera de rango al reordenar setlists.")
            }
            guard fromIndex != toIndex else { return }

            var updated = setlists
            let moved = updated.remove(at: fromIndex)
            updated.insert(moved, at: toIndex)
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
        }
    }

    // MARK: - Gestión de canciones dentro de un setlist

    @discardableResult
    public func addSong(
        _ songID: UUID,
        toSetlist setlistID: UUID,
        transitionMode: SongTransitionMode? = nil
    ) throws -> Setlist {
        try lock.withLock {
            guard let index = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }

            var updated = setlists
            let mode = transitionMode ?? updated[index].defaultTransitionMode
            updated[index].items.append(SetlistItem(songID: songID, transitionMode: mode))
            updated[index].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[index]
        }
    }

    @discardableResult
    public func removeItem(_ itemID: UUID, fromSetlist setlistID: UUID) throws -> Setlist {
        try lock.withLock {
            guard let setlistIndex = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }
            var updated = setlists
            guard let itemIndex = updated[setlistIndex].items.firstIndex(where: { $0.id == itemID }) else {
                throw SequenceCoreError.setlistItemNotFound(itemID)
            }
            updated[setlistIndex].items.remove(at: itemIndex)
            updated[setlistIndex].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[setlistIndex]
        }
    }

    /// Reordena una canción dentro de un setlist moviéndola de `fromIndex` a `toIndex`.
    @discardableResult
    public func moveItem(inSetlist setlistID: UUID, fromIndex: Int, toIndex: Int) throws -> Setlist {
        try lock.withLock {
            guard let setlistIndex = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }
            var updated = setlists
            let itemCount = updated[setlistIndex].items.count
            guard fromIndex >= 0 && fromIndex < itemCount,
                  toIndex >= 0 && toIndex < itemCount else {
                throw SequenceCoreError.invalidMetadata("Índices fuera de rango al reordenar canciones del setlist.")
            }
            if fromIndex != toIndex {
                let item = updated[setlistIndex].items.remove(at: fromIndex)
                updated[setlistIndex].items.insert(item, at: toIndex)
                updated[setlistIndex].updatedAt = Date()
                try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
                setlists = updated
            }
            return updated[setlistIndex]
        }
    }

    /// Reordena todas las canciones de un setlist según el orden explícito de identificadores de elemento.
    @discardableResult
    public func reorderItems(inSetlist setlistID: UUID, orderedItemIDs: [UUID]) throws -> Setlist {
        try lock.withLock {
            guard let setlistIndex = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }
            let currentItems = setlists[setlistIndex].items
            guard orderedItemIDs.count == currentItems.count,
                  Set(orderedItemIDs) == Set(currentItems.map(\.id)) else {
                throw SequenceCoreError.invalidMetadata("El orden proporcionado no coincide con las canciones actuales del setlist.")
            }

            let itemsByID = Dictionary(uniqueKeysWithValues: currentItems.map { ($0.id, $0) })
            let reordered = orderedItemIDs.compactMap { itemsByID[$0] }

            var updated = setlists
            updated[setlistIndex].items = reordered
            updated[setlistIndex].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[setlistIndex]
        }
    }

    /// Cambia el comportamiento al terminar una canción específica (esperar en la siguiente o continuar).
    @discardableResult
    public func setTransitionMode(
        _ mode: SongTransitionMode,
        forItem itemID: UUID,
        inSetlist setlistID: UUID
    ) throws -> Setlist {
        try lock.withLock {
            guard let setlistIndex = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }
            var updated = setlists
            guard let itemIndex = updated[setlistIndex].items.firstIndex(where: { $0.id == itemID }) else {
                throw SequenceCoreError.setlistItemNotFound(itemID)
            }
            updated[setlistIndex].items[itemIndex].transitionMode = mode
            updated[setlistIndex].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[setlistIndex]
        }
    }

    /// Cambia el modo de transición predeterminado de un setlist (opcionalmente aplicándolo a las canciones existentes).
    @discardableResult
    public func setDefaultTransitionMode(
        _ mode: SongTransitionMode,
        forSetlist setlistID: UUID,
        applyToExistingItems: Bool = false
    ) throws -> Setlist {
        try lock.withLock {
            guard let setlistIndex = setlists.firstIndex(where: { $0.id == setlistID }) else {
                throw SequenceCoreError.setlistNotFound(setlistID)
            }
            var updated = setlists
            updated[setlistIndex].defaultTransitionMode = mode
            if applyToExistingItems {
                for i in updated[setlistIndex].items.indices {
                    updated[setlistIndex].items[i].transitionMode = mode
                }
            }
            updated[setlistIndex].updatedAt = Date()
            try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
            setlists = updated
            return updated[setlistIndex]
        }
    }

    /// Limpia referencias a una canción eliminada de la biblioteca en todos los setlists.
    public func removeAllReferences(toSongID songID: UUID) throws {
        try lock.withLock {
            var updated = setlists
            var changed = false
            let now = Date()
            for index in updated.indices {
                let before = updated[index].items.count
                updated[index].items.removeAll { $0.songID == songID }
                if updated[index].items.count != before {
                    updated[index].updatedAt = now
                    changed = true
                }
            }
            if changed {
                try persistLocked(setlists: updated, activeID: lastActiveSetlistID)
                setlists = updated
            }
        }
    }

    // MARK: - Persistencia

    private func persistLocked(setlists candidateSetlists: [Setlist], activeID: UUID?) throws {
        let document = SetlistDocument(
            schemaVersion: SetlistDocument.currentSchemaVersion,
            setlists: candidateSetlists,
            lastActiveSetlistID: activeID
        )
        try AtomicFileStore.writeJSON(document, to: storageURL)
    }
}
