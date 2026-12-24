import Foundation

/// Comportamiento al terminar una canción dentro de un setlist (R2).
public enum SongTransitionMode: String, Codable, CaseIterable, Sendable, Hashable {
    /// Esperar detenido en la siguiente canción (comportamiento predeterminado).
    case waitAtNext
    /// Continuar reproduciendo automáticamente la siguiente canción.
    case continueToNext

    public var displayNameES: String {
        switch self {
        case .waitAtNext:
            return "Esperar en la siguiente"
        case .continueToNext:
            return "Continuar con la siguiente"
        }
    }
}

/// Estado inicial garantizado de la sesión al abrir la aplicación (R2).
public enum InitialPlaybackState: String, Codable, Equatable, Sendable {
    case stopped
}

/// Elemento individual dentro de un setlist. Permite incluir la misma canción más de una vez.
public struct SetlistItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let songID: UUID
    /// Acción al terminar esta canción (predeterminado: esperar en la siguiente).
    public var transitionMode: SongTransitionMode

    public init(
        id: UUID = UUID(),
        songID: UUID,
        transitionMode: SongTransitionMode = .waitAtNext
    ) {
        self.id = id
        self.songID = songID
        self.transitionMode = transitionMode
    }
}

/// Lista ordenada de canciones para un culto o presentación (R2).
public struct Setlist: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var items: [SetlistItem]
    /// Modo de transición predeterminado al agregar nuevas canciones a este setlist.
    public var defaultTransitionMode: SongTransitionMode
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        items: [SetlistItem] = [],
        defaultTransitionMode: SongTransitionMode = .waitAtNext,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.items = items
        self.defaultTransitionMode = defaultTransitionMode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Devuelve el siguiente elemento del setlist después del elemento indicado, si existe.
    public func nextItem(after itemID: UUID) -> SetlistItem? {
        guard let index = items.firstIndex(where: { $0.id == itemID }),
              index + 1 < items.count else {
            return nil
        }
        return items[index + 1]
    }
}

/// Token de confirmación explícita para borrar un setlist (R2).
public struct SetlistDeleteConfirmation: Equatable, Sendable {
    public let setlistID: UUID
    public let setlistName: String
    public let itemCount: Int

    public init(setlistID: UUID, setlistName: String, itemCount: Int) {
        self.setlistID = setlistID
        self.setlistName = setlistName
        self.itemCount = itemCount
    }
}

/// Resultado de restaurar la sesión al abrir la aplicación (siempre detenida).
public struct RestoredSetlistSession: Equatable, Sendable {
    public let activeSetlist: Setlist?
    public let playbackState: InitialPlaybackState

    public init(activeSetlist: Setlist?, playbackState: InitialPlaybackState = .stopped) {
        self.activeSetlist = activeSetlist
        self.playbackState = playbackState
    }
}
