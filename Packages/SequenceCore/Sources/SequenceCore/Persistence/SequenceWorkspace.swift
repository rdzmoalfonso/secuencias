import Foundation

/// Punto de entrada unificado para biblioteca, importador, setlists y ruteo de audio sobre una carpeta local.
public final class SequenceWorkspace: Sendable {
    public let rootURL: URL
    public let library: LibraryStore
    public let setlists: SetlistStore
    public let routing: RoutingStore
    public let importer: SongImporter
    /// Informe de la migración automática v1 -> v2 (incluye copias de seguridad y avisos de archivos dañados o mezclas distintas).
    public let migrationReport: WorkspaceMigrationReport

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        let report = try WorkspaceMigrator.migrateIfNeeded(in: rootURL)
        self.library = try LibraryStore(rootURL: rootURL)
        self.setlists = try SetlistStore(rootURL: rootURL)
        self.routing = try RoutingStore(rootURL: rootURL)
        self.importer = SongImporter(library: self.library)

        // Combinar avisos de archivo dañado en RoutingStore o carpetas de audio movidas a recuperación en LibraryStore.
        var allWarnings = report.warningsES
        var allDamaged = report.damagedFiles
        if let routingWarn = self.routing.loadWarningES, !allWarnings.contains(routingWarn) {
            allWarnings.append(routingWarn)
            if !allDamaged.contains("routing.json") {
                allDamaged.append("routing.json")
            }
        }
        if let recoveryWarn = self.library.recoveryWarningES, !allWarnings.contains(recoveryWarn) {
            allWarnings.append(recoveryWarn)
        }

        self.migrationReport = WorkspaceMigrationReport(
            didMigrate: report.didMigrate,
            backupDirectoryURL: report.backupDirectoryURL,
            recoveredOrphanAudioURL: self.library.recoveredOrphanAudioURL,
            migratedSongCount: report.migratedSongCount,
            migratedDeviceCount: report.migratedDeviceCount,
            damagedFiles: allDamaged,
            devicesWithDifferentBusMix: report.devicesWithDifferentBusMix,
            warningsES: allWarnings
        )
    }

    /// Recupera la última sesión guardada (último setlist activo, siempre en estado detenido).
    public func restoreSession() -> RestoredSetlistSession {
        setlists.restoreLastSession()
    }

    /// Elimina una canción de la biblioteca local y limpia sus referencias en setlists y rutas guardadas.
    public func deleteSong(id: UUID) throws {
        try setlists.removeAllReferences(toSongID: id)
        try? routing.removeSongRoutes(forSongID: id)
        try library.deleteSong(id: id)
    }
}
