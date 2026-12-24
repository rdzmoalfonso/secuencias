import XCTest
@testable import SequenceCore

final class LibraryStoreTests: XCTestCase {
    private var tempRoot: URL!
    private var libraryRoot: URL!

    override func setUpWithError() throws {
        tempRoot = try TestAudioFixtures.makeTemporaryDirectory(prefix: "LibraryStoreTests")
        libraryRoot = tempRoot.appendingPathComponent("Library", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testEditSongMetadataAndValidateConstraints() async throws {
        let library = try LibraryStore(rootURL: libraryRoot)
        let importer = SongImporter(library: library)

        let folder = tempRoot.appendingPathComponent("Gracia Sublime", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try TestAudioFixtures.writeWAV(
            to: folder.appendingPathComponent("01_UnknownStem.wav"),
            sampleRate: 48_000,
            channels: 2,
            frameCount: 48_000
        )

        let imported = try await importer.importSong(from: folder)
        XCTAssertEqual(imported.tracks.first?.category, .other)

        // Editar título, tempo, compás, tono, inicio y final.
        let updated = try library.updateSongMetadata(
            songID: imported.id,
            update: SongMetadataUpdate(
                title: "Gracia Sublime (En Vivo)",
                tempoBPM: .some(126.5),
                timeSignature: TimeSignature(numerator: 6, denominator: 8),
                musicalKey: .some(MusicalKey("Bb")),
                trimStartFrame: 4_800,
                trimEndFrame: 43_200
            )
        )

        XCTAssertEqual(updated.title, "Gracia Sublime (En Vivo)")
        XCTAssertEqual(updated.tempoBPM, 126.5)
        XCTAssertEqual(updated.timeSignature, TimeSignature(numerator: 6, denominator: 8))
        XCTAssertEqual(updated.musicalKey, MusicalKey("Bb"))
        XCTAssertEqual(updated.trimStartFrame, 4_800)
        XCTAssertEqual(updated.trimEndFrame, 43_200)
        XCTAssertEqual(updated.effectiveDurationFrames, 38_400)
        XCTAssertEqual(updated.effectiveDurationSeconds, 0.8, accuracy: 0.0001)

        // Corregir categoría de pista manualmente.
        let trackID = try XCTUnwrap(updated.tracks.first?.id)
        let recategorized = try library.updateTrackCategory(
            songID: imported.id,
            trackID: trackID,
            category: .keys,
            updateBusToDefault: true
        )
        XCTAssertEqual(recategorized.tracks.first?.category, .keys)
        XCTAssertEqual(recategorized.tracks.first?.busID, .keysPadsAndGuitars)

        // Validar rechazo de metadatos inválidos.
        XCTAssertThrowsError(
            try library.updateSongMetadata(songID: imported.id, update: SongMetadataUpdate(title: "   "))
        )
        XCTAssertThrowsError(
            try library.updateSongMetadata(songID: imported.id, update: SongMetadataUpdate(tempoBPM: .some(-10)))
        )
        XCTAssertThrowsError(
            try library.updateSongMetadata(songID: imported.id, update: SongMetadataUpdate(timeSignature: TimeSignature(numerator: 4, denominator: 3)))
        )
        XCTAssertThrowsError(
            try library.updateSongMetadata(songID: imported.id, update: SongMetadataUpdate(trimStartFrame: 44_000, trimEndFrame: 40_000))
        )
        XCTAssertThrowsError(
            try library.updateSongMetadata(songID: imported.id, update: SongMetadataUpdate(trimEndFrame: 99_999))
        )

        // Recargar desde disco y comprobar que todas las ediciones sobrevivieron.
        let reloaded = try LibraryStore(rootURL: libraryRoot)
        let persisted = try XCTUnwrap(reloaded.song(id: imported.id))
        XCTAssertEqual(persisted.title, "Gracia Sublime (En Vivo)")
        XCTAssertEqual(persisted.tempoBPM, 126.5)
        XCTAssertEqual(persisted.timeSignature, TimeSignature(numerator: 6, denominator: 8))
        XCTAssertEqual(persisted.musicalKey, MusicalKey("Bb"))
        XCTAssertEqual(persisted.trimStartFrame, 4_800)
        XCTAssertEqual(persisted.trimEndFrame, 43_200)
        XCTAssertEqual(persisted.tracks.first?.category, .keys)
        XCTAssertEqual(persisted.tracks.first?.busID, .keysPadsAndGuitars)
    }
}
