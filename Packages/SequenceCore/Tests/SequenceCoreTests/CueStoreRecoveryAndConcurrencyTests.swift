import Darwin
import Foundation
@testable import SequenceCore
import XCTest

/// Pruebas de Corrección 1 (Puntos 2 y 5):
/// - Punto 2: Archivos `Cues/<id>.json` y `Voices/library.json` truncados, vacíos, versión futura e ilegibles,
///   conservando copias con fecha sin sobrescribir previas, sin borrar WAVs, avisos en español, solo lectura en versión futura
///   y sin tratar errores temporales de lectura como vacíos, editando después.
/// - Punto 5: Concurrencia bajo el mismo candado en `updateMixState` / `markRenderedTrack`, no recrear documentos
///   de canciones borradas y borrar indicaciones en `deleteSong` solo después de que la canción se haya borrado con éxito.
final class CueStoreRecoveryAndConcurrencyTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("CueStoreRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    private static func restorePermissions(in root: URL) {
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                _ = Darwin.chmod(url.path, 0o755)
            }
        }
    }

    override func tearDown() async throws {
        if let tempRoot {
            Self.restorePermissions(in: tempRoot)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    private func makeWorkspaceWithSong(subdir: String, title: String = "Gracia Sublime") async throws -> (SequenceWorkspace, Song) {
        let root = tempRoot.appendingPathComponent(subdir, isDirectory: true)
        let ws = try SequenceWorkspace(rootURL: root)
        let srcDir = tempRoot.appendingPathComponent("Src-\(subdir)", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let samples = (0..<24_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0)) }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: srcDir.appendingPathComponent("01_Piano.wav"))
        let song = try await ws.importer.importSong(from: srcDir, title: title)
        return (ws, song)
    }

    // MARK: - Punto 2: Cues/<id>.json — truncado, vacío, versión futura, ilegible y sin schemaVersion

    func testSongCueTruncatedEmptyBackupsWithoutOverwritingAndEditAfter() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "SongTruncated")
        let docURL = ws.cues.songCueDocumentURL(for: song.id)
        try FileManager.default.createDirectory(at: ws.cues.cuesRootURL, withIntermediateDirectories: true)

        // 1) JSON truncado
        let truncatedBytes = Data("{\"schemaVersion\":1,\"songID\":\"\(song.id.uuidString)\",\"cues\":[".utf8)
        try truncatedBytes.write(to: docURL, options: .atomic)

        let reopened1 = try CueStore(rootURL: ws.rootURL)
        let loaded1 = reopened1.document(for: song.id)
        XCTAssertTrue(loaded1.cues.isEmpty)

        let issue1 = try XCTUnwrap(reopened1.songCueIssue(for: song.id))
        guard case .damaged(let backup1URL) = issue1.kind else {
            return XCTFail("Se esperaba .damaged para JSON truncado")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup1URL.path))
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes, "La copia debe conservar exactamente el contenido truncado")
        let msg1 = issue1.formattedMessageES(songTitle: song.title)
        XCTAssertTrue(msg1.contains(song.title), "El aviso debe nombrar la canción afectada")
        XCTAssertTrue(msg1.contains(backup1URL.path), "El aviso debe indicar dónde quedó la copia")

        // Editar después debe guardar un documento válido con schemaVersion sin borrar ni sobrescribir la copia.
        var edited = loaded1
        edited.cues.append(CueEvent(targetFrame: 12_000, phrase: .universal(id: "coro")))
        try reopened1.saveDocument(edited)

        let verifiedAfterEdit = try CueStore(rootURL: ws.rootURL)
        XCTAssertEqual(verifiedAfterEdit.document(for: song.id).cues.count, 1)
        XCTAssertEqual(verifiedAfterEdit.document(for: song.id).schemaVersion, SongCueDocument.currentSchemaVersion)
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes)

        // 2) JSON vacío (0 bytes) en la misma canción -> debe crear OTRA copia sin sobrescribir la primera.
        try Data().write(to: docURL, options: .atomic)
        let reopened2 = try CueStore(rootURL: ws.rootURL)
        _ = reopened2.document(for: song.id)
        let issue2 = try XCTUnwrap(reopened2.songCueIssue(for: song.id))
        guard case .damaged(let backup2URL) = issue2.kind else {
            return XCTFail("Se esperaba .damaged para JSON vacío")
        }
        XCTAssertNotEqual(backup1URL, backup2URL, "No debe sobrescribir copias anteriores")
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes, "La copia anterior debe seguir intacta")
        XCTAssertEqual(try Data(contentsOf: backup2URL), Data(), "La segunda copia debe conservar el archivo vacío")

        // Editar después de archivo vacío debe funcionar normalmente.
        var edited2 = reopened2.document(for: song.id)
        edited2.cues.append(CueEvent(targetFrame: 6_000, phrase: .universal(id: "verso")))
        try reopened2.saveDocument(edited2)
        XCTAssertEqual(try CueStore(rootURL: ws.rootURL).document(for: song.id).cues.count, 1)
    }

    func testSongCueFutureSchemaVersionIsReadOnlyAndMusicStillLoads() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "SongFutureSchema")
        let docURL = ws.cues.songCueDocumentURL(for: song.id)
        try FileManager.default.createDirectory(at: ws.cues.cuesRootURL, withIntermediateDirectories: true)

        let futureJSON = """
        {
          "schemaVersion": 99,
          "songID": "\(song.id.uuidString)",
          "cues": [],
          "futureOnlyField": "no-perder-este-campo"
        }
        """
        let futureBytes = Data(futureJSON.utf8)
        try futureBytes.write(to: docURL, options: .atomic)

        // La música y el workspace deben seguir cargando sin error.
        let reopenedWorkspace = try SequenceWorkspace(rootURL: ws.rootURL)
        let reloadedSong = try XCTUnwrap(reopenedWorkspace.library.allSongs().first(where: { $0.id == song.id }))
        let playbackSong = reopenedWorkspace.playbackSong(for: reloadedSong)
        XCTAssertEqual(playbackSong.id, song.id)

        _ = reopenedWorkspace.cues.document(for: song.id)
        XCTAssertTrue(reopenedWorkspace.cues.isSongCueReadOnly(for: song.id))
        let issue = try XCTUnwrap(reopenedWorkspace.cues.songCueIssue(for: song.id))
        guard case .futureSchemaVersion(let found, _) = issue.kind else {
            return XCTFail("Se esperaba .futureSchemaVersion")
        }
        XCTAssertEqual(found, 99)
        XCTAssertTrue(issue.formattedMessageES(songTitle: song.title).contains("solo lectura"))

        // Intentar editar o guardar debe rechazarse sin tocar ni una letra del archivo futuro.
        var attempt = SongCueDocument(songID: song.id)
        attempt.cues.append(CueEvent(targetFrame: 4_000, phrase: .universal(id: "coro")))
        XCTAssertThrowsError(try reopenedWorkspace.cues.saveDocument(attempt))
        XCTAssertThrowsError(try reopenedWorkspace.cues.updateMixState(for: song.id, volume: 0.5))
        XCTAssertThrowsError(try reopenedWorkspace.cues.markRenderedTrack(for: song.id, signature: "sig", relativePath: "x.wav"))

        XCTAssertEqual(try Data(contentsOf: docURL), futureBytes, "El archivo de versión futura NO debe modificarse")
    }

    func testSongCueUnreadableErrorIsNotTreatedAsEmptyAndDoesNotOverwrite() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "SongUnreadable")
        let originalCue = CueEvent(targetFrame: 8_000, phrase: .universal(id: "puente"))
        try ws.cues.saveDocument(SongCueDocument(songID: song.id, cues: [originalCue]))
        let docURL = ws.cues.songCueDocumentURL(for: song.id)
        let originalBytes = try Data(contentsOf: docURL)

        // Hacer el archivo ilegible (error temporal de permisos).
        XCTAssertEqual(Darwin.chmod(docURL.path, 0o000), 0)
        defer { _ = Darwin.chmod(docURL.path, 0o644) }

        let reopened = try CueStore(rootURL: ws.rootURL)
        _ = reopened.document(for: song.id)
        XCTAssertTrue(reopened.isSongCueReadOnly(for: song.id))
        let issue = try XCTUnwrap(reopened.songCueIssue(for: song.id))
        guard case .unreadable = issue.kind else {
            return XCTFail("Se esperaba .unreadable cuando hay error de permisos")
        }

        // Editar mientras es ilegible debe fallar y NO sobrescribir el archivo.
        var attempt = SongCueDocument(songID: song.id)
        attempt.cues.append(CueEvent(targetFrame: 1_000, phrase: .universal(id: "intro")))
        XCTAssertThrowsError(try reopened.saveDocument(attempt))
        XCTAssertThrowsError(try reopened.updateMixState(for: song.id, volume: 0.4))

        // Al restaurar permisos, el contenido original debe seguir intacto y recuperarse automáticamente.
        XCTAssertEqual(Darwin.chmod(docURL.path, 0o644), 0)
        XCTAssertEqual(try Data(contentsOf: docURL), originalBytes, "El error de lectura no debe sobrescribir el archivo")
        let recovered = reopened.document(for: song.id)
        XCTAssertEqual(recovered.cues.count, 1)
        XCTAssertEqual(recovered.cues.first?.id, originalCue.id)
        XCTAssertFalse(reopened.isSongCueReadOnly(for: song.id))
    }

    func testSongCueWithoutSchemaVersionDecodesAndAddsSchemaVersionOnSave() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "SongNoSchemaVersion")
        let docURL = ws.cues.songCueDocumentURL(for: song.id)
        try FileManager.default.createDirectory(at: ws.cues.cuesRootURL, withIntermediateDirectories: true)

        // JSON heredado sin el campo `schemaVersion`.
        let docWithCue = SongCueDocument(songID: song.id, cues: [CueEvent(targetFrame: 4_800, phrase: .universal(id: "coro"))])
        let fullData = try AtomicFileStore.makeEncoder().encode(docWithCue)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: fullData) as? [String: Any])
        obj.removeValue(forKey: "schemaVersion")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        try legacyData.write(to: docURL, options: .atomic)

        let reopened = try CueStore(rootURL: ws.rootURL)
        let loaded = reopened.document(for: song.id)
        XCTAssertNil(reopened.songCueIssue(for: song.id), "Un documento sin schemaVersion debe leerse sin marcarse como dañado")
        XCTAssertEqual(loaded.cues.count, 1)
        XCTAssertEqual(loaded.schemaVersion, SongCueDocument.currentSchemaVersion)

        try reopened.saveDocument(loaded)
        let savedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: docURL)) as? [String: Any])
        XCTAssertEqual(savedObj["schemaVersion"] as? Int, SongCueDocument.currentSchemaVersion)
    }

    // MARK: - Punto 2: Voices/library.json — truncado, vacío, versión futura e ilegible (sin borrar WAVs)

    func testVoiceLibraryTruncatedAndEmptyPreserveWAVsAndBackupsAndAllowEditAfter() async throws {
        let (ws, _) = try await makeWorkspaceWithSong(subdir: "VoicesDamaged")
        let phrase = try ws.cues.createCustomPhrase(name: "Con palmas")
        let samples = [Float](repeating: 0.3, count: 4_800)
        _ = try ws.cues.saveCustomPhraseAudio(phraseID: phrase.id, samples48kMono: samples)
        _ = try ws.cues.setUniversalVoiceOverride(universalID: "coro", samples48kMono: samples)

        let customWAV = ws.cues.customVoicesDirectoryURL.appendingPathComponent("\(phrase.id.uuidString).wav")
        let overrideWAV = ws.cues.overrideVoicesDirectoryURL.appendingPathComponent("coro.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: customWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideWAV.path))

        // 1) Truncado
        let truncatedBytes = Data("{\"schemaVersion\":1,\"customPhrases\":[{\"name\":\"Con".utf8)
        try truncatedBytes.write(to: ws.cues.voiceLibraryURL, options: .atomic)

        let reopenedWS1 = try SequenceWorkspace(rootURL: ws.rootURL)
        let issue1 = try XCTUnwrap(reopenedWS1.cues.voiceLibraryIssue())
        guard case .damaged(let backup1URL) = issue1.kind else {
            return XCTFail("Se esperaba .damaged para Voices/library.json truncado")
        }
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes)
        XCTAssertTrue(reopenedWS1.migrationReport.warningsES.contains(where: { $0.contains(backup1URL.path) }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customWAV.path), "Los WAV de Voices/Custom NO deben borrarse")
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideWAV.path), "Los WAV de Voices/Overrides NO deben borrarse")

        // Editar después debe guardar una biblioteca válida sin borrar los WAV previos ni la copia.
        _ = try reopenedWS1.cues.createCustomPhrase(name: "Nueva frase")
        XCTAssertTrue(FileManager.default.fileExists(atPath: customWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideWAV.path))
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes)

        // 2) Vacío (0 bytes) -> segunda copia distinta, sin sobrescribir la primera ni borrar WAVs.
        try Data().write(to: ws.cues.voiceLibraryURL, options: .atomic)
        let reopenedWS2 = try SequenceWorkspace(rootURL: ws.rootURL)
        let issue2 = try XCTUnwrap(reopenedWS2.cues.voiceLibraryIssue())
        guard case .damaged(let backup2URL) = issue2.kind else {
            return XCTFail("Se esperaba .damaged para Voices/library.json vacío")
        }
        XCTAssertNotEqual(backup1URL, backup2URL)
        XCTAssertEqual(try Data(contentsOf: backup1URL), truncatedBytes)
        XCTAssertEqual(try Data(contentsOf: backup2URL), Data())
        XCTAssertTrue(FileManager.default.fileExists(atPath: customWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideWAV.path))

        _ = try reopenedWS2.cues.createCustomPhrase(name: "Otra frase")
        XCTAssertEqual(try CueStore(rootURL: ws.rootURL).currentVoiceLibrary().customPhrases.count, 1)
    }

    func testVoiceLibraryFutureSchemaVersionIsReadOnlyAndMusicStillLoads() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "VoicesFutureSchema")
        try FileManager.default.createDirectory(at: ws.cues.voicesRootURL, withIntermediateDirectories: true)
        let futureBytes = Data("""
        {
          "schemaVersion": 42,
          "customPhrases": [],
          "universalOverrides": {},
          "futureVoiceMetadata": true
        }
        """.utf8)
        try futureBytes.write(to: ws.cues.voiceLibraryURL, options: .atomic)

        // La música y el workspace deben cargar sin error.
        let reopenedWS = try SequenceWorkspace(rootURL: ws.rootURL)
        XCTAssertEqual(reopenedWS.library.allSongs().first?.id, song.id)
        XCTAssertTrue(reopenedWS.cues.isVoiceLibraryReadOnly())
        let issue = try XCTUnwrap(reopenedWS.cues.voiceLibraryIssue())
        guard case .futureSchemaVersion(let found, _) = issue.kind else {
            return XCTFail("Se esperaba .futureSchemaVersion")
        }
        XCTAssertEqual(found, 42)
        XCTAssertTrue(reopenedWS.migrationReport.warningsES.contains(where: { $0.contains("solo lectura") }))

        // Intentar editar debe fallar y dejar el archivo intacto.
        XCTAssertThrowsError(try reopenedWS.cues.createCustomPhrase(name: "Bloqueada"))
        XCTAssertThrowsError(try reopenedWS.cues.setUniversalVoiceOverride(universalID: "coro", samples48kMono: [0.2, 0.3]))
        XCTAssertEqual(try Data(contentsOf: ws.cues.voiceLibraryURL), futureBytes)
    }

    func testVoiceLibraryUnreadableIsReadOnlyAndRecoversWhenPermissionsReturn() async throws {
        let (ws, _) = try await makeWorkspaceWithSong(subdir: "VoicesUnreadable")
        let created = try ws.cues.createCustomPhrase(name: "Espontáneo")
        let originalBytes = try Data(contentsOf: ws.cues.voiceLibraryURL)

        XCTAssertEqual(Darwin.chmod(ws.cues.voiceLibraryURL.path, 0o000), 0)
        defer { _ = Darwin.chmod(ws.cues.voiceLibraryURL.path, 0o644) }

        let reopenedWS = try SequenceWorkspace(rootURL: ws.rootURL)
        XCTAssertTrue(reopenedWS.cues.isVoiceLibraryReadOnly())
        let issue = try XCTUnwrap(reopenedWS.cues.voiceLibraryIssue())
        guard case .unreadable = issue.kind else {
            return XCTFail("Se esperaba .unreadable")
        }

        // Editar debe rechazarse sin sobrescribir el archivo.
        XCTAssertThrowsError(try reopenedWS.cues.createCustomPhrase(name: "No sobrescribir"))

        // Al restaurar permisos, se recuperan las frases originales.
        XCTAssertEqual(Darwin.chmod(ws.cues.voiceLibraryURL.path, 0o644), 0)
        XCTAssertEqual(try Data(contentsOf: ws.cues.voiceLibraryURL), originalBytes)
        let recoveredLib = reopenedWS.cues.currentVoiceLibrary()
        XCTAssertEqual(recoveredLib.customPhrases.first?.id, created.id)
        XCTAssertFalse(reopenedWS.cues.isVoiceLibraryReadOnly())
    }

    // MARK: - Punto 5: Guardado concurrente, markRenderedTrack en canción borrada y orden en deleteSong

    func testConcurrentUpdateMixStateAndMarkRenderedTrackPreserveEdits() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "ConcurrentCues")
        let initialCue = CueEvent(targetFrame: 12_000, phrase: .universal(id: "coro"))
        try ws.cues.saveDocument(SongCueDocument(songID: song.id, cues: [initialCue]))

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<25 {
                group.addTask {
                    _ = try? ws.cues.updateMixState(
                        for: song.id,
                        volume: Float(0.5 + Double(i % 5) * 0.1),
                        isMuted: (i % 2 == 0)
                    )
                }
                group.addTask {
                    _ = try? ws.cues.markRenderedTrack(
                        for: song.id,
                        signature: "sig-\(i)",
                        relativePath: CueTrackSupport.relativeAudioPath(forSongID: song.id)
                    )
                }
            }
        }

        // El documento en disco debe ser válido y conservar la indicación intacta.
        let reloaded = try CueStore(rootURL: ws.rootURL).document(for: song.id)
        XCTAssertEqual(reloaded.cues.count, 1)
        XCTAssertEqual(reloaded.cues.first?.id, initialCue.id)
        XCTAssertNotNil(reloaded.renderedTrackSignature)
    }

    func testMarkRenderedTrackDoesNotRecreateDocumentForDeletedSong() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "DeletedSongNoRecreate")
        let doc = SongCueDocument(songID: song.id, cues: [CueEvent(targetFrame: 4_800, phrase: .universal(id: "coro"))])
        try ws.cues.saveDocument(doc)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ws.cues.songCueDocumentURL(for: song.id).path))

        // Borrar la canción.
        try ws.deleteSong(id: song.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.cues.songCueDocumentURL(for: song.id).path))

        // Simular que un render en segundo plano termina tarde y llama a `markRenderedTrack`.
        _ = try ws.cues.markRenderedTrack(
            for: song.id,
            signature: "late-sig",
            relativePath: CueTrackSupport.relativeAudioPath(forSongID: song.id)
        )

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: ws.cues.songCueDocumentURL(for: song.id).path),
            "markRenderedTrack NO debe recrear el documento de una canción ya borrada"
        )
    }

    func testDeleteSongDeletesCuesOnlyAfterSongDeletionSucceeds() async throws {
        let (ws, song) = try await makeWorkspaceWithSong(subdir: "DeleteSongOrder")
        let fakeSongID = UUID()
        // Guardar un archivo de indicaciones para un ID que NO existe en `library` (library.deleteSong fallará).
        let orphanDoc = SongCueDocument(songID: fakeSongID, cues: [CueEvent(targetFrame: 2_400, phrase: .universal(id: "intro"))])
        try ws.cues.saveDocument(orphanDoc)
        let orphanURL = ws.cues.songCueDocumentURL(for: fakeSongID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanURL.path))

        XCTAssertThrowsError(try ws.deleteSong(id: fakeSongID))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: orphanURL.path),
            "Si library.deleteSong falla, las indicaciones NO deben borrarse"
        )

        // En cambio, al borrar una canción existente con éxito, sus indicaciones sí se borran.
        try ws.cues.saveDocument(SongCueDocument(songID: song.id, cues: [CueEvent(targetFrame: 2_400, phrase: .universal(id: "coro"))]))
        let realURL = ws.cues.songCueDocumentURL(for: song.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: realURL.path))
        try ws.deleteSong(id: song.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realURL.path))
    }
}
