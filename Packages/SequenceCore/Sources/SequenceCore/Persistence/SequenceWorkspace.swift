import Foundation

/// Punto de entrada unificado para biblioteca, importador, setlists y ruteo de audio sobre una carpeta local.
public final class SequenceWorkspace: Sendable {
    public let rootURL: URL
    public let library: LibraryStore
    public let setlists: SetlistStore
    public let routing: RoutingStore
    public let importer: SongImporter

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.library = try LibraryStore(rootURL: rootURL)
        self.setlists = try SetlistStore(rootURL: rootURL)
        self.routing = try RoutingStore(rootURL: rootURL)
        self.importer = SongImporter(library: self.library)
    }

    /// Recupera la última sesión guardada (último setlist activo, siempre en estado detenido).
    public func restoreSession() -> RestoredSetlistSession {
        setlists.restoreLastSession()
    }

    /// Elimina una canción de la biblioteca local y limpia sus referencias en todos los setlists.
    public func deleteSong(id: UUID) throws {
        try setlists.removeAllReferences(toSongID: id)
        try library.deleteSong(id: id)
    }
}
