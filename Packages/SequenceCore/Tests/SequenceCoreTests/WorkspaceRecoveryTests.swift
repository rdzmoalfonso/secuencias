import XCTest
@testable import SequenceCore

final class WorkspaceRecoveryTests: XCTestCase {
    private var tempRoot: URL!
    private var workspaceRoot: URL!

    override func setUpWithError() throws {
        tempRoot = try TestAudioFixtures.makeTemporaryDirectory(prefix: "WorkspaceRecoveryTests")
        workspaceRoot = tempRoot.appendingPathComponent("Workspace", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    /// Verifica A5 y R2: cerrar a la fuerza y reabrir conserva biblioteca, setlists y recupera el último setlist siempre detenido.
    func testForceQuitAndReopenPreservesLibraryAndRestoresLastSetlistStopped_A5() async throws {
        let songFolder1 = tempRoot.appendingPathComponent("Cancion Uno", isDirectory: true)
        let songFolder2 = tempRoot.appendingPathComponent("Cancion Dos", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: songFolder2, withIntermediateDirectories: true)

        try TestAudioFixtures.writeWAV(to: songFolder1.appendingPathComponent("01_Click.wav"), sampleRate: 44_100, channels: 1, frameCount: 4_410)
        try TestAudioFixtures.writeWAV(to: songFolder2.appendingPathComponent("01_Guia.wav"), sampleRate: 48_000, channels: 1, frameCount: 4_800)

        let workspace1 = try SequenceWorkspace(rootURL: workspaceRoot)
        let song1 = try await workspace1.importer.importSong(from: songFolder1)
        let song2 = try await workspace1.importer.importSong(from: songFolder2)

        try workspace1.library.updateSongMetadata(
            songID: song1.id,
            update: SongMetadataUpdate(title: "Cancion Uno Editada", tempoBPM: .some(72))
        )

        let setlistA = try workspace1.setlists.createSetlist(name: "Ensayo Jueves")
        var setlistB = try workspace1.setlists.createSetlist(name: "Servicio Domingo")
        setlistB = try workspace1.setlists.addSong(song2.id, toSetlist: setlistB.id, transitionMode: .continueToNext)
        setlistB = try workspace1.setlists.addSong(song1.id, toSetlist: setlistB.id, transitionMode: .waitAtNext)
        try workspace1.setlists.selectActiveSetlist(id: setlistB.id)

        // Simular archivos huérfanos dejados por un cierre forzado a mitad de una escritura o importación.
        let orphanTemp = workspaceRoot.appendingPathComponent(".atomic-tmp-setlists.json.aborted.tmp")
        try Data("JSON TRUNCADO".utf8).write(to: orphanTemp)
        let orphanStaging = workspaceRoot.appendingPathComponent(".staging/aborted-import", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanStaging, withIntermediateDirectories: true)
        try Data([0x00, 0x01]).write(to: orphanStaging.appendingPathComponent("parcial.wav"))

        // Reabrir espacio de trabajo desde cero (como al relanzar la app tras un cierre forzado).
        let workspace2 = try SequenceWorkspace(rootURL: workspaceRoot)

        // Los archivos temporales huérfanos deben limpiarse sin dañar los datos guardados.
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanTemp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanStaging.path))

        // Biblioteca intacta con metadatos editados y archivos PCM accesibles.
        XCTAssertEqual(workspace2.library.allSongs().count, 2)
        let restoredSong1 = try XCTUnwrap(workspace2.library.song(id: song1.id))
        XCTAssertEqual(restoredSong1.title, "Cancion Uno Editada")
        XCTAssertEqual(restoredSong1.tempoBPM, 72)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace2.library.audioURL(for: restoredSong1.tracks[0]).path))

        // Setlists intactos y sesión restaurada en el último setlist activo, SIEMPRE detenida.
        XCTAssertEqual(workspace2.setlists.allSetlists().map(\.id), [setlistA.id, setlistB.id])
        let session = workspace2.restoreSession()
        XCTAssertEqual(session.playbackState, .stopped)
        XCTAssertEqual(session.activeSetlist?.id, setlistB.id)
        XCTAssertEqual(session.activeSetlist?.items.map(\.songID), [song2.id, song1.id])
        XCTAssertEqual(session.activeSetlist?.items.map(\.transitionMode), [.continueToNext, .waitAtNext])
    }
}
