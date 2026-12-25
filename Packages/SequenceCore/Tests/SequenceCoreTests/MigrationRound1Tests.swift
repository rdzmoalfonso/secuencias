import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas de corrección Ronda 1 para `WorkspaceMigrator`, `LibraryStore`, `RoutingStore`, `SetlistStore` y escala unificada.
final class MigrationRound1Tests: XCTestCase {
    private var tempDir: URL!

    private struct V1LibraryDoc: Codable {
        var schemaVersion: Int
        var songs: [Song]
    }

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "MigrationRound1Tests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeSongWithAudio(
        in wsRoot: URL,
        title: String,
        trackVolume: Float = 1.0,
        trackGainDB: Float = 0.0,
        category: TrackCategory = .piano,
        busID: BusID = .keysPadsAndGuitars
    ) throws -> Song {
        let songID = UUID()
        let songDir = wsRoot.appendingPathComponent("Songs/\(songID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: songDir, withIntermediateDirectories: true)

        let relPath = "Songs/\(songID.uuidString)/track.wav"
        try TestAudioFixtures.writeWAV(
            to: wsRoot.appendingPathComponent(relPath),
            sampleRate: 48_000,
            channels: 2,
            frameCount: 4_800
        )

        let track = Track(
            name: "\(title) Pista",
            originalFileName: "track.wav",
            originalFormat: .wav,
            relativeAudioPath: relPath,
            category: category,
            busID: busID,
            channelCount: 2,
            frameCount: 4_800,
            volume: trackVolume,
            gainDB: trackGainDB
        )
        return Song(
            id: songID,
            title: title,
            sourceFolderName: title,
            durationFrames: 4_800,
            tracks: [track]
        )
    }

    private func makeV1Routing(
        deviceUID: String = "dev-1",
        deviceName: String = "Interfaz 1",
        channelCount: Int = 10,
        keysBusVolume: Float = 0.5,
        keysOutput: OutputChannelAssignment = .stereo(leftChannel: 7, rightChannel: 8)
    ) -> LegacyRoutingDocumentV1 {
        let profile = DeviceRoutingProfile(
            deviceUID: deviceUID,
            deviceName: deviceName,
            lastKnownOutputChannelCount: channelCount,
            buses: [
                BusMixState(busID: .click, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 1)),
                BusMixState(busID: .guide, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 2)),
                BusMixState(busID: .drumsAndPercussion, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                BusMixState(busID: .bassAndLoops, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 5, rightChannel: 6)),
                BusMixState(busID: .keysPadsAndGuitars, volume: keysBusVolume, isMuted: false, outputAssignment: keysOutput),
                BusMixState(busID: .vocalsEffectsAndOther, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 9, rightChannel: 10))
            ]
        )
        return LegacyRoutingDocumentV1(
            schemaVersion: 1,
            lastSelectedDeviceUID: deviceUID,
            profilesByDeviceUID: [deviceUID: profile]
        )
    }

    // MARK: - 1. v1 -> v2 -> aparece un v1 nuevo con una canción más: se conservan las 2 canciones y su audio

    func testNewV1LibraryAfterCompletedMigrationPreservesBothSongsAudioAndV2RoutingWithoutDoubleVolume() throws {
        let wsRoot = tempDir.appendingPathComponent("NewV1AfterComplete", isDirectory: true)
        let song1 = try makeSongWithAudio(in: wsRoot, title: "Canción 1", trackVolume: 0.8)

        let v1LibInitial = V1LibraryDoc(schemaVersion: 1, songs: [song1])
        let v1Routing = makeV1Routing(keysBusVolume: 0.5)
        try AtomicFileStore.writeJSON(v1LibInitial, to: wsRoot.appendingPathComponent("library.json"))
        try AtomicFileStore.writeJSON(v1Routing, to: wsRoot.appendingPathComponent("routing.json"))

        // 1) Primera migración v1 -> v2
        let ws1 = try SequenceWorkspace(rootURL: wsRoot)
        XCTAssertTrue(ws1.migrationReport.didMigrate)
        let origBackupDir = try XCTUnwrap(ws1.migrationReport.backupDirectoryURL)
        let origBackupLibBytes = try Data(contentsOf: origBackupDir.appendingPathComponent("library.json"))

        let migratedSong1 = try XCTUnwrap(ws1.library.song(id: song1.id))
        // Volumen de pista 0.8 * bus 0.5 = 0.40
        XCTAssertEqual(migratedSong1.tracks[0].volume, 0.40, accuracy: 1e-6)

        // Personalizar en v2: ruta propia para Canción 1, maestro y plantilla
        let dev = AudioOutputDeviceInfo(uid: "dev-1", name: "Interfaz 1", outputChannelCount: 10)
        try ws1.routing.setSongRoutes([song1.tracks[0].id: .stereo(leftChannel: 5, rightChannel: 6)], forSongID: song1.id, device: dev)
        _ = try ws1.routing.setMasterVolume(0.75, deviceUID: dev.uid, deviceName: dev.name, outputChannelCount: 10)
        _ = try ws1.routing.saveDeviceTemplate(from: migratedSong1, device: dev)

        // 2) Simular que reaparece un library.json v1 NUEVO con Canción 1 (ya con 0.40) + Canción 2 agregada
        let song2 = try makeSongWithAudio(in: wsRoot, title: "Canción 2", trackVolume: 0.9)
        let v1LibNew = V1LibraryDoc(schemaVersion: 1, songs: [migratedSong1, song2])
        try AtomicFileStore.writeJSON(v1LibNew, to: wsRoot.appendingPathComponent("library.json"))

        // 3) Reabrir workspace: NO debe sobrescribir desde el respaldo viejo ni borrar el audio de Canción 2
        let ws2 = try SequenceWorkspace(rootURL: wsRoot)
        XCTAssertTrue(ws2.migrationReport.didMigrate)

        // Debe haber creado OTRO respaldo con fecha sin tocar el original
        let secondBackupDir = try XCTUnwrap(ws2.migrationReport.backupDirectoryURL)
        XCTAssertNotEqual(secondBackupDir.path, origBackupDir.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondBackupDir.appendingPathComponent("library.json").path))
        XCTAssertEqual(
            try Data(contentsOf: origBackupDir.appendingPathComponent("library.json")),
            origBackupLibBytes,
            "El respaldo original nunca debe modificarse"
        )

        // Ambas canciones y sus archivos de audio se conservan
        XCTAssertEqual(Set(ws2.library.allSongs().map(\.id)), Set([song1.id, song2.id]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ws2.library.audioURL(for: song1.tracks[0]).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ws2.library.audioURL(for: song2.tracks[0]).path))
        XCTAssertNil(ws2.library.recoveredOrphanAudioURL, "Ninguna canción catalogada debe moverse como huérfana")

        // No se volvió a multiplicar por el volumen de grupo (0.5): Canción 1 sigue en 0.40 y Canción 2 en 0.90
        let finalSong1 = try XCTUnwrap(ws2.library.song(id: song1.id))
        let finalSong2 = try XCTUnwrap(ws2.library.song(id: song2.id))
        XCTAssertEqual(finalSong1.tracks[0].volume, 0.40, accuracy: 1e-6)
        XCTAssertEqual(finalSong2.tracks[0].volume, 0.90, accuracy: 1e-6)

        // Se conservaron las rutas v2 de Canción 1, el maestro y la plantilla del dispositivo
        XCTAssertEqual(ws2.routing.resolvedRoutes(for: finalSong1, device: dev)[song1.tracks[0].id], .stereo(leftChannel: 5, rightChannel: 6))
        XCTAssertEqual(ws2.routing.masterVolume(forDeviceUID: dev.uid), 0.75, accuracy: 1e-6)
        XCTAssertEqual(ws2.routing.deviceConfiguration(forDeviceUID: dev.uid)?.templateByCategory?[.piano], .stereo(leftChannel: 5, rightChannel: 6))
        // Canción 2 (nueva) toma la plantilla v2 preservada
        XCTAssertEqual(ws2.routing.resolvedRoutes(for: finalSong2, device: dev)[song2.tracks[0].id], .stereo(leftChannel: 5, rightChannel: 6))
    }

    // MARK: - 2. Interrupción en cada escritura (respaldo 1, respaldo 2, routing v2, library v2, y archivo divergente)

    func testInterruptionAtEveryWriteStepRecoversCleanlyWithoutDoubleSumming() throws {
        // Caso A: interrupción tras escribir backup/library.json (antes de backup/routing.json)
        do {
            let wsRoot = tempDir.appendingPathComponent("InterruptAfterBackup1", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Int A", trackVolume: 0.8)
            let libDoc = V1LibraryDoc(schemaVersion: 1, songs: [song])
            let routeDoc = makeV1Routing(keysBusVolume: 0.5)
            try AtomicFileStore.writeJSON(libDoc, to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(routeDoc, to: wsRoot.appendingPathComponent("routing.json"))

            let backupDir = wsRoot.appendingPathComponent(WorkspaceMigrator.backupSubpath, isDirectory: true)
            try AtomicFileStore.writeData(
                try Data(contentsOf: wsRoot.appendingPathComponent("library.json")),
                to: backupDir.appendingPathComponent("library.json")
            )

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("routing.json").path))
            XCTAssertEqual(ws.library.song(id: song.id)?.tracks[0].volume ?? -1, 0.40, accuracy: 1e-6)
        }

        // Caso B: interrupción tras escribir ambos respaldos (antes de escribir routing.json v2)
        do {
            let wsRoot = tempDir.appendingPathComponent("InterruptAfterBothBackups", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Int B", trackVolume: 0.8)
            let libDoc = V1LibraryDoc(schemaVersion: 1, songs: [song])
            let routeDoc = makeV1Routing(keysBusVolume: 0.5)
            try AtomicFileStore.writeJSON(libDoc, to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(routeDoc, to: wsRoot.appendingPathComponent("routing.json"))

            let backupDir = wsRoot.appendingPathComponent(WorkspaceMigrator.backupSubpath, isDirectory: true)
            try AtomicFileStore.writeData(try Data(contentsOf: wsRoot.appendingPathComponent("library.json")), to: backupDir.appendingPathComponent("library.json"))
            try AtomicFileStore.writeData(try Data(contentsOf: wsRoot.appendingPathComponent("routing.json")), to: backupDir.appendingPathComponent("routing.json"))

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.library.song(id: song.id)?.tracks[0].volume ?? -1, 0.40, accuracy: 1e-6)
        }

        // Caso C: interrupción tras escribir routing.json v2 (antes de escribir library.json v2 y marcador)
        do {
            let wsRoot = tempDir.appendingPathComponent("InterruptAfterRoutingV2", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Int C", trackVolume: 0.8)
            let libDoc = V1LibraryDoc(schemaVersion: 1, songs: [song])
            let routeDoc = makeV1Routing(keysBusVolume: 0.5)
            try AtomicFileStore.writeJSON(libDoc, to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(routeDoc, to: wsRoot.appendingPathComponent("routing.json"))

            // Completar una vez, luego restaurar library.json v1 exacto del respaldo y borrar marcador
            _ = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)
            let backupDir = wsRoot.appendingPathComponent(WorkspaceMigrator.backupSubpath, isDirectory: true)
            try FileManager.default.removeItem(at: backupDir.appendingPathComponent(".migration-v2-complete"))
            let backedUpLib = try Data(contentsOf: backupDir.appendingPathComponent("library.json"))
            try AtomicFileStore.writeData(backedUpLib, to: wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.library.song(id: song.id)?.tracks[0].volume ?? -1, 0.40, accuracy: 1e-6)
        }

        // Caso D: interrupción tras escribir routing.json v2 y library.json v2 (justo antes del marcador)
        do {
            let wsRoot = tempDir.appendingPathComponent("InterruptBeforeMarker", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Int D", trackVolume: 0.8)
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [song]), to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(makeV1Routing(keysBusVolume: 0.5), to: wsRoot.appendingPathComponent("routing.json"))
            _ = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)

            // Borrar solo el marcador (los dos archivos v2 ya están escritos)
            let backupDir = wsRoot.appendingPathComponent(WorkspaceMigrator.backupSubpath, isDirectory: true)
            let markerURL = backupDir.appendingPathComponent(".migration-v2-complete")
            try FileManager.default.removeItem(at: markerURL)

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertFalse(ws.migrationReport.didMigrate)
            XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
            XCTAssertEqual(ws.library.song(id: song.id)?.tracks[0].volume ?? -1, 0.40, accuracy: 1e-6)
        }

        // Caso E: marcador ausente (interrupción aparente), pero el library.json v1 actual DIFIERE del respaldado -> dato nuevo!
        do {
            let wsRoot = tempDir.appendingPathComponent("InterruptWithDivergentV1", isDirectory: true)
            let song1 = try makeSongWithAudio(in: wsRoot, title: "Original", trackVolume: 0.8)
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [song1]), to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(makeV1Routing(keysBusVolume: 0.5), to: wsRoot.appendingPathComponent("routing.json"))
            _ = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)

            let backupDir = wsRoot.appendingPathComponent(WorkspaceMigrator.backupSubpath, isDirectory: true)
            try FileManager.default.removeItem(at: backupDir.appendingPathComponent(".migration-v2-complete"))

            // Escribir un library.json v1 DISTINTO del respaldado (con canción extra)
            let song2 = try makeSongWithAudio(in: wsRoot, title: "Nueva Tras Corte", trackVolume: 0.7)
            let migrated1 = try XCTUnwrap(try LibraryStore(rootURL: wsRoot).song(id: song1.id))
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [migrated1, song2]), to: wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(Set(ws.library.allSongs().map(\.id)), Set([song1.id, song2.id]), "No debe sobrescribir datos nuevos con el respaldo viejo")
            XCTAssertNotEqual(ws.migrationReport.backupDirectoryURL?.path, backupDir.path, "Debe crear un respaldo separado con fecha")
            XCTAssertEqual(ws.library.song(id: song1.id)?.tracks[0].volume ?? -1, 0.40, accuracy: 1e-6)
            XCTAssertEqual(ws.library.song(id: song2.id)?.tracks[0].volume ?? -1, 0.70, accuracy: 1e-6)
        }
    }

    // MARK: - 3. Un archivo v1 y el otro v2 en ambos sentidos (sin duplicar volúmenes)

    func testMixedV1AndV2InBothDirectionsNeverDoubleSumVolumes() throws {
        // Sentido 1: library.json v2 existente + routing.json v1 nuevo (con bus volume 0.5)
        do {
            let wsRoot = tempDir.appendingPathComponent("LibV2RouteV1", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Solo Ruta V1", trackVolume: 0.65, trackGainDB: 3.0)
            let libV2 = V1LibraryDoc(schemaVersion: 2, songs: [song])
            let routeV1 = makeV1Routing(keysBusVolume: 0.5, keysOutput: .stereo(leftChannel: 3, rightChannel: 4))

            try AtomicFileStore.writeJSON(libV2, to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(routeV1, to: wsRoot.appendingPathComponent("routing.json"))

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.migrationReport.migratedDeviceCount, 1)
            XCTAssertEqual(ws.migrationReport.migratedSongCount, 0)

            // library.json v2 NO se tocó y sus volúmenes NO se volvieron a multiplicar por 0.5
            let keptSong = try XCTUnwrap(ws.library.song(id: song.id))
            XCTAssertEqual(keptSong.tracks[0].volume, 0.65, accuracy: 1e-6)
            XCTAssertEqual(keptSong.tracks[0].gainDB, 3.0, accuracy: 1e-6)

            // routing.json v1 se migró a v2 con las rutas de la canción v2 y su plantilla
            let dev = AudioOutputDeviceInfo(uid: "dev-1", name: "Interfaz 1", outputChannelCount: 10)
            XCTAssertEqual(ws.routing.resolvedRoutes(for: keptSong, device: dev)[song.tracks[0].id], .stereo(leftChannel: 3, rightChannel: 4))
            XCTAssertEqual(ws.routing.deviceConfiguration(forDeviceUID: dev.uid)?.templateByCategory?[.piano], .stereo(leftChannel: 3, rightChannel: 4))
        }

        // Sentido 2: library.json v1 nuevo + routing.json v2 existente (con rutas propias, maestro y plantilla)
        do {
            let wsRoot = tempDir.appendingPathComponent("LibV1RouteV2", isDirectory: true)
            let song = try makeSongWithAudio(in: wsRoot, title: "Solo Lib V1", trackVolume: 0.72)
            let dev = AudioOutputDeviceInfo(uid: "dev-2", name: "Interfaz 2", outputChannelCount: 10)

            // Crear routing.json v2 con ruta propia, maestro 0.85 y plantilla
            let routingStore = try RoutingStore(rootURL: wsRoot)
            try routingStore.setSongRoutes([song.tracks[0].id: .mono(channel: 9)], forSongID: song.id, device: dev)
            _ = try routingStore.setMasterVolume(0.85, deviceUID: dev.uid, deviceName: dev.name, outputChannelCount: 10)
            _ = try routingStore.saveDeviceTemplate(from: song, device: dev)

            // Escribir library.json v1
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [song]), to: wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.migrationReport.migratedSongCount, 1)
            XCTAssertEqual(ws.migrationReport.migratedDeviceCount, 0)

            let migratedSong = try XCTUnwrap(ws.library.song(id: song.id))
            XCTAssertEqual(migratedSong.tracks[0].volume, 0.72, accuracy: 1e-6)
            XCTAssertEqual(ws.routing.resolvedRoutes(for: migratedSong, device: dev)[song.tracks[0].id], .mono(channel: 9))
            XCTAssertEqual(ws.routing.masterVolume(forDeviceUID: dev.uid), 0.85, accuracy: 1e-6)
            XCTAssertEqual(ws.routing.deviceConfiguration(forDeviceUID: dev.uid)?.templateByCategory?[.piano], .mono(channel: 9))
        }
    }

    // MARK: - 4. Versión futura (schemaVersion > conocido): no se abre ni se sobrescribe, se avisa

    func testFutureSchemaVersionRefusesToOpenOrOverwriteAndWarns() throws {
        // library.json v99
        do {
            let wsRoot = tempDir.appendingPathComponent("FutureLib", isDirectory: true)
            try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
            let futureBytes = Data(#"{"schemaVersion":99,"futureField":true}"#.utf8)
            let libURL = wsRoot.appendingPathComponent("library.json")
            try futureBytes.write(to: libURL)

            XCTAssertThrowsError(try SequenceWorkspace(rootURL: wsRoot)) { error in
                XCTAssertEqual(
                    error as? SequenceCoreError,
                    .unsupportedFutureSchemaVersion(fileName: "library.json", foundVersion: 99, maxSupportedVersion: 2)
                )
                XCTAssertTrue(error.localizedDescription.contains("library.json"))
            }
            XCTAssertEqual(try Data(contentsOf: libURL), futureBytes, "El archivo de versión futura nunca debe modificarse")
        }

        // routing.json v5
        do {
            let wsRoot = tempDir.appendingPathComponent("FutureRouting", isDirectory: true)
            try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
            let futureBytes = Data(#"{"schemaVersion":5,"devices":{}}"#.utf8)
            let routingURL = wsRoot.appendingPathComponent("routing.json")
            try futureBytes.write(to: routingURL)

            XCTAssertThrowsError(try SequenceWorkspace(rootURL: wsRoot)) { error in
                XCTAssertEqual(
                    error as? SequenceCoreError,
                    .unsupportedFutureSchemaVersion(fileName: "routing.json", foundVersion: 5, maxSupportedVersion: 2)
                )
            }
            XCTAssertThrowsError(try RoutingStore(rootURL: wsRoot)) { error in
                XCTAssertEqual(
                    error as? SequenceCoreError,
                    .unsupportedFutureSchemaVersion(fileName: "routing.json", foundVersion: 5, maxSupportedVersion: 2)
                )
            }
            XCTAssertEqual(try Data(contentsOf: routingURL), futureBytes)
        }

        // setlists.json v3
        do {
            let wsRoot = tempDir.appendingPathComponent("FutureSetlists", isDirectory: true)
            try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
            let futureBytes = Data(#"{"schemaVersion":3,"setlists":[]}"#.utf8)
            let setlistsURL = wsRoot.appendingPathComponent("setlists.json")
            try futureBytes.write(to: setlistsURL)

            XCTAssertThrowsError(try SequenceWorkspace(rootURL: wsRoot)) { error in
                XCTAssertEqual(
                    error as? SequenceCoreError,
                    .unsupportedFutureSchemaVersion(fileName: "setlists.json", foundVersion: 3, maxSupportedVersion: 1)
                )
            }
            XCTAssertThrowsError(try SetlistStore(rootURL: wsRoot)) { error in
                XCTAssertEqual(
                    error as? SequenceCoreError,
                    .unsupportedFutureSchemaVersion(fileName: "setlists.json", foundVersion: 3, maxSupportedVersion: 1)
                )
            }
            XCTAssertEqual(try Data(contentsOf: setlistsURL), futureBytes)
        }
    }

    // MARK: - 5. Carpeta de audio huérfana movida a recuperación (no borrada) y borrado explícito intacto

    func testOrphanSongFolderMovedToDatedRecoveryAndExplicitDeleteStillDeletes() throws {
        let fm = FileManager.default
        let wsRoot = tempDir.appendingPathComponent("OrphanRecovery", isDirectory: true)
        let keptSong = try makeSongWithAudio(in: wsRoot, title: "En Catálogo")
        let orphanSong = try makeSongWithAudio(in: wsRoot, title: "Audio Huérfano")

        // Solo `keptSong` está en library.json; la carpeta de `orphanSong` queda en `Songs/`
        try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 2, songs: [keptSong]), to: wsRoot.appendingPathComponent("library.json"))

        let ws = try SequenceWorkspace(rootURL: wsRoot)
        XCTAssertEqual(ws.library.allSongs().map(\.id), [keptSong.id])

        // La carpeta huérfana ya no está en `Songs/`, pero su audio está intacto en `recovered-audio/<fecha>/<uuid>/track.wav`
        let oldOrphanPath = wsRoot.appendingPathComponent("Songs/\(orphanSong.id.uuidString)/track.wav")
        XCTAssertFalse(fm.fileExists(atPath: oldOrphanPath.path))

        let recoveryDir = try XCTUnwrap(ws.library.recoveredOrphanAudioURL)
        XCTAssertEqual(ws.migrationReport.recoveredOrphanAudioURL, recoveryDir)
        let recoveredAudio = recoveryDir
            .appendingPathComponent(orphanSong.id.uuidString, isDirectory: true)
            .appendingPathComponent("track.wav")
        XCTAssertTrue(fm.fileExists(atPath: recoveredAudio.path), "El audio huérfano debe conservarse en recuperación")
        XCTAssertFalse(ws.migrationReport.warningsES.isEmpty, "Debe incluir un aviso claro en español")

        // Borrar una canción a propósito sigue eliminando su carpeta de audio convertida
        let keptAudioDir = ws.library.songDirectoryURL(for: keptSong.id)
        XCTAssertTrue(fm.fileExists(atPath: keptAudioDir.path))
        try ws.deleteSong(id: keptSong.id)
        XCTAssertFalse(fm.fileExists(atPath: keptAudioDir.path), "Eliminar a propósito sigue borrando la carpeta de la canción")
    }

    // MARK: - 6. Escala unificada entre fader, marcas y medidor (Punto 4)

    func testUnifiedScalePositionMatchesForFaderScaleAndMeter() {
        let anchors: [(db: Float, expectedPosition: Double)] = [
            (6.0, 1.00),
            (0.0, 0.80),
            (-12.0, 0.56),
            (-24.0, 0.34),
            (-48.0, 0.12)
        ]

        for anchor in anchors {
            let linear = MixerGainBounds.linearGain(fromDecibels: anchor.db)
            let scalePos = MixerGainBounds.consoleScalePosition(forDecibels: anchor.db)
            let faderPos = MixerGainBounds.faderPosition(forLinearGain: linear)
            let meterPos = MixerGainBounds.meterFill(forLinearPeak: linear)

            XCTAssertEqual(scalePos, anchor.expectedPosition, accuracy: 1e-4, "Escala en \(anchor.db) dB")
            XCTAssertEqual(faderPos, scalePos, accuracy: 1e-4, "Fader debe coincidir con escala en \(anchor.db) dB")
            XCTAssertEqual(meterPos, scalePos, accuracy: 1e-4, "Medidor debe coincidir exactamente con escala en \(anchor.db) dB")
        }

        // Silencio -> 0.0
        XCTAssertEqual(MixerGainBounds.meterFill(forLinearPeak: 0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(MixerGainBounds.faderPosition(forLinearGain: 0.0), 0.0, accuracy: 1e-6)

        // Por encima de 0 dB (> 1.0): supera la marca 0 (0.80) y activa indicador de saturación
        XCTAssertFalse(MixerGainBounds.isOverZeroDB(1.0))
        XCTAssertTrue(MixerGainBounds.isOverZeroDB(1.05))
        XCTAssertGreaterThan(MixerGainBounds.meterFill(forLinearPeak: 1.05), 0.80)
    }

    // MARK: - Corrección 2, Punto 2: Migración repetida e interrumpida en cada escritura

    func testSecondMigrationInterruptedAtEveryWriteMatchesUninterruptedResult() throws {
        let fm = FileManager.default

        /// Construye un workspace ya migrado una primera vez (con `.migration-v2-complete` presente),
        /// y después deposita DOS archivos v1 nuevos (`library.json` con pista normal, pista silenciada por bus
        /// y pista que supera +6 dB; y `routing.json` con 2 dispositivos de mezcla distinta).
        struct SecondMigrationFixture {
            let wsRoot: URL
            let normalSongID: UUID
            let pianoTrackID: UUID
            let mutedBassTrackID: UUID
            let boostedDrumsTrackID: UUID
            let rawV1Lib: Data
            let rawV1Route: Data
            let devPrimary: AudioOutputDeviceInfo
        }

        func makePreparedSecondMigrationFixture(named name: String) throws -> SecondMigrationFixture {
            let wsRoot = tempDir.appendingPathComponent(name, isDirectory: true)

            // 1) Primera migración v1 -> v2 (completa -> escribe `.migration-v2-complete` en `migration-backups/v1-to-v2/`)
            let initialSong = try makeSongWithAudio(in: wsRoot, title: "Inicial", trackVolume: 0.9)
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [initialSong]), to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(makeV1Routing(keysBusVolume: 0.7), to: wsRoot.appendingPathComponent("routing.json"))
            let firstReport = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)
            XCTAssertTrue(firstReport.didMigrate)
            let origMarker = wsRoot.appendingPathComponent("\(WorkspaceMigrator.backupSubpath)/.migration-v2-complete")
            XCTAssertTrue(fm.fileExists(atPath: origMarker.path))

            // 2) Preparar DOS archivos v1 nuevos (segunda migración)
            let songID = UUID()
            let songDir = wsRoot.appendingPathComponent("Songs/\(songID.uuidString)", isDirectory: true)
            try fm.createDirectory(at: songDir, withIntermediateDirectories: true)

            func makeTrack(name: String, file: String, category: TrackCategory, busID: BusID, volume: Float) throws -> Track {
                let relPath = "Songs/\(songID.uuidString)/\(file)"
                try TestAudioFixtures.writeWAV(
                    to: wsRoot.appendingPathComponent(relPath),
                    sampleRate: 48_000,
                    channels: 2,
                    frameCount: 4_800
                )
                return Track(
                    name: name,
                    originalFileName: file,
                    originalFormat: .wav,
                    relativeAudioPath: relPath,
                    category: category,
                    busID: busID,
                    channelCount: 2,
                    frameCount: 4_800,
                    volume: volume,
                    gainDB: 0.0
                )
            }

            let tPiano = try makeTrack(name: "Piano", file: "piano.wav", category: .piano, busID: .keysPadsAndGuitars, volume: 0.8)
            let tBass = try makeTrack(name: "Bajo Silenciado", file: "bass.wav", category: .bass, busID: .bassAndLoops, volume: 1.0)
            let tDrums = try makeTrack(name: "Batería Fuerte", file: "drums.wav", category: .drums, busID: .drumsAndPercussion, volume: 1.5)
            let newSong = Song(
                id: songID,
                title: "Segunda Migración",
                sourceFolderName: "SegundaMigracion",
                durationFrames: 4_800,
                tracks: [tPiano, tBass, tDrums]
            )

            let primaryProfile = DeviceRoutingProfile(
                deviceUID: "dev-main",
                deviceName: "Interfaz Principal",
                lastKnownOutputChannelCount: 10,
                buses: [
                    BusMixState(busID: .click, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 1)),
                    BusMixState(busID: .guide, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 2)),
                    BusMixState(busID: .drumsAndPercussion, volume: 1.5, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                    BusMixState(busID: .bassAndLoops, volume: 0.6, isMuted: true, outputAssignment: .stereo(leftChannel: 5, rightChannel: 6)),
                    BusMixState(busID: .keysPadsAndGuitars, volume: 0.5, isMuted: false, outputAssignment: .stereo(leftChannel: 7, rightChannel: 8)),
                    BusMixState(busID: .vocalsEffectsAndOther, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 9, rightChannel: 10))
                ]
            )
            let secondaryProfile = DeviceRoutingProfile(
                deviceUID: "dev-alt",
                deviceName: "Interfaz Alterna",
                lastKnownOutputChannelCount: 6,
                buses: [
                    BusMixState(busID: .click, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 1)),
                    BusMixState(busID: .guide, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 2)),
                    BusMixState(busID: .drumsAndPercussion, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                    BusMixState(busID: .bassAndLoops, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                    BusMixState(busID: .keysPadsAndGuitars, volume: 0.9, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                    BusMixState(busID: .vocalsEffectsAndOther, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4))
                ]
            )

            let v1Lib = V1LibraryDoc(schemaVersion: 1, songs: [newSong])
            let v1Route = LegacyRoutingDocumentV1(
                schemaVersion: 1,
                lastSelectedDeviceUID: primaryProfile.deviceUID,
                profilesByDeviceUID: [
                    primaryProfile.deviceUID: primaryProfile,
                    secondaryProfile.deviceUID: secondaryProfile
                ]
            )
            try AtomicFileStore.writeJSON(v1Lib, to: wsRoot.appendingPathComponent("library.json"))
            try AtomicFileStore.writeJSON(v1Route, to: wsRoot.appendingPathComponent("routing.json"))

            let rawLib = try Data(contentsOf: wsRoot.appendingPathComponent("library.json"))
            let rawRoute = try Data(contentsOf: wsRoot.appendingPathComponent("routing.json"))

            return SecondMigrationFixture(
                wsRoot: wsRoot,
                normalSongID: songID,
                pianoTrackID: tPiano.id,
                mutedBassTrackID: tBass.id,
                boostedDrumsTrackID: tDrums.id,
                rawV1Lib: rawLib,
                rawV1Route: rawRoute,
                devPrimary: AudioOutputDeviceInfo(uid: "dev-main", name: "Interfaz Principal", outputChannelCount: 10)
            )
        }

        // Referencia sin interrupción
        let ref = try makePreparedSecondMigrationFixture(named: "SecondMig_Uninterrupted")
        let refWS = try SequenceWorkspace(rootURL: ref.wsRoot)
        XCTAssertTrue(refWS.migrationReport.didMigrate)
        let refSong = try XCTUnwrap(refWS.library.song(id: ref.normalSongID))
        let refPiano = try XCTUnwrap(refSong.tracks.first(where: { $0.id == ref.pianoTrackID }))
        let refBass = try XCTUnwrap(refSong.tracks.first(where: { $0.id == ref.mutedBassTrackID }))
        let refDrums = try XCTUnwrap(refSong.tracks.first(where: { $0.id == ref.boostedDrumsTrackID }))
        let refRoutes = refWS.routing.resolvedRoutes(for: refSong, device: ref.devPrimary)
        let refTemplate = refWS.routing.deviceConfiguration(forDeviceUID: ref.devPrimary.uid)?.templateByCategory

        // Validar expectativas de referencia:
        // Piano: 0.8 * 0.5 = 0.40, no silenciado
        XCTAssertEqual(refPiano.volume, 0.40, accuracy: 1e-6)
        XCTAssertFalse(refPiano.isMuted)
        // Bajo: bus silenciado -> pista silenciada + volumen 1.0 * 0.6 = 0.60
        XCTAssertTrue(refBass.isMuted, "El silencio de grupo debe aplicarse a la pista")
        XCTAssertEqual(refBass.volume, 0.60, accuracy: 1e-6)
        // Batería: 1.5 * 1.5 = 2.25 -> fader al máximo + gainDB compensatorio
        XCTAssertEqual(refDrums.combinedLinearGain, 2.25, accuracy: 1e-6)
        XCTAssertEqual(refWS.migrationReport.devicesWithDifferentBusMix, ["Interfaz Alterna"])

        func assertMatchesReference(ws: SequenceWorkspace, fixture: SecondMigrationFixture, stepLabel: String) throws {
            let song = try XCTUnwrap(ws.library.song(id: fixture.normalSongID), "\(stepLabel): falta la canción")
            let piano = try XCTUnwrap(song.tracks.first(where: { $0.id == fixture.pianoTrackID }))
            let bass = try XCTUnwrap(song.tracks.first(where: { $0.id == fixture.mutedBassTrackID }))
            let drums = try XCTUnwrap(song.tracks.first(where: { $0.id == fixture.boostedDrumsTrackID }))

            XCTAssertEqual(piano.volume, refPiano.volume, accuracy: 1e-6, "\(stepLabel): volumen de Piano")
            XCTAssertEqual(piano.gainDB, refPiano.gainDB, accuracy: 1e-6, "\(stepLabel): gainDB de Piano")
            XCTAssertEqual(piano.isMuted, refPiano.isMuted, "\(stepLabel): mute de Piano")

            XCTAssertEqual(bass.volume, refBass.volume, accuracy: 1e-6, "\(stepLabel): volumen de Bajo")
            XCTAssertEqual(bass.gainDB, refBass.gainDB, accuracy: 1e-6, "\(stepLabel): gainDB de Bajo")
            XCTAssertEqual(bass.isMuted, refBass.isMuted, "\(stepLabel): Bajo silenciado NO debe sonar")

            XCTAssertEqual(drums.volume, refDrums.volume, accuracy: 1e-6, "\(stepLabel): volumen de Batería")
            XCTAssertEqual(drums.gainDB, refDrums.gainDB, accuracy: 1e-6, "\(stepLabel): gainDB de Batería")
            XCTAssertEqual(drums.combinedLinearGain, refDrums.combinedLinearGain, accuracy: 1e-6, "\(stepLabel): ganancia combinada de Batería")

            let routes = ws.routing.resolvedRoutes(for: song, device: fixture.devPrimary)
            XCTAssertEqual(routes[fixture.pianoTrackID], refRoutes[ref.pianoTrackID], "\(stepLabel): ruta de Piano")
            XCTAssertEqual(routes[fixture.mutedBassTrackID], refRoutes[ref.mutedBassTrackID], "\(stepLabel): ruta de Bajo")
            XCTAssertEqual(routes[fixture.boostedDrumsTrackID], refRoutes[ref.boostedDrumsTrackID], "\(stepLabel): ruta de Batería")
            XCTAssertEqual(ws.routing.deviceConfiguration(forDeviceUID: fixture.devPrimary.uid)?.templateByCategory, refTemplate, "\(stepLabel): plantilla")
        }

        // Escritura 1: interrupción tras escribir `<tsBackup>/library.json` (antes de `<tsBackup>/routing.json`)
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_IntAfterBackupLib")
            let tsBackup = f.wsRoot.appendingPathComponent("migration-backups/v1-to-v2-20261224-120001", isDirectory: true)
            try AtomicFileStore.writeData(f.rawV1Lib, to: tsBackup.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.migrationReport.backupDirectoryURL?.standardizedFileURL, tsBackup.standardizedFileURL)
            XCTAssertTrue(fm.fileExists(atPath: tsBackup.appendingPathComponent("routing.json").path))
            XCTAssertTrue(fm.fileExists(atPath: tsBackup.appendingPathComponent(".migration-v2-complete").path))
            XCTAssertEqual(ws.migrationReport.devicesWithDifferentBusMix, ["Interfaz Alterna"])
            try assertMatchesReference(ws: ws, fixture: f, stepLabel: "Int Escritura 1 (backup library)")
        }

        // Escritura 2: interrupción tras escribir ambos respaldos en `<tsBackup>/` (antes de `routing.json` v2)
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_IntAfterBothBackups")
            let tsBackup = f.wsRoot.appendingPathComponent("migration-backups/v1-to-v2-20261224-120002", isDirectory: true)
            try AtomicFileStore.writeData(f.rawV1Lib, to: tsBackup.appendingPathComponent("library.json"))
            try AtomicFileStore.writeData(f.rawV1Route, to: tsBackup.appendingPathComponent("routing.json"))

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.migrationReport.backupDirectoryURL?.standardizedFileURL, tsBackup.standardizedFileURL)
            XCTAssertTrue(fm.fileExists(atPath: tsBackup.appendingPathComponent(".migration-v2-complete").path))
            XCTAssertEqual(ws.migrationReport.devicesWithDifferentBusMix, ["Interfaz Alterna"])
            try assertMatchesReference(ws: ws, fixture: f, stepLabel: "Int Escritura 2 (ambos backups)")
        }

        // Escritura 3 (caso crítico): interrupción tras escribir `routing.json` v2 y ANTES de `library.json` v2
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_IntAfterRoutingV2")
            // Ejecutar migración completa para obtener exactamente el `routing.json` v2 y el respaldo con fecha,
            // y luego retroceder justo al punto previo a escribir `library.json` v2 y la marca de esa migración.
            let doneReport = try WorkspaceMigrator.migrateIfNeeded(in: f.wsRoot)
            let tsBackup = try XCTUnwrap(doneReport.backupDirectoryURL)
            try fm.removeItem(at: tsBackup.appendingPathComponent(".migration-v2-complete"))
            try AtomicFileStore.writeData(f.rawV1Lib, to: f.wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertEqual(ws.migrationReport.backupDirectoryURL?.standardizedFileURL, tsBackup.standardizedFileURL)
            XCTAssertTrue(fm.fileExists(atPath: tsBackup.appendingPathComponent(".migration-v2-complete").path))
            XCTAssertEqual(ws.migrationReport.devicesWithDifferentBusMix, ["Interfaz Alterna"])
            try assertMatchesReference(ws: ws, fixture: f, stepLabel: "Int Escritura 3 (tras routing v2)")
        }

        // Escritura 4: interrupción tras escribir `library.json` v2 y ANTES de la marca de completado del respaldo con fecha
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_IntBeforeMarker")
            let doneReport = try WorkspaceMigrator.migrateIfNeeded(in: f.wsRoot)
            let tsBackup = try XCTUnwrap(doneReport.backupDirectoryURL)
            let tsMarker = tsBackup.appendingPathComponent(".migration-v2-complete")
            try fm.removeItem(at: tsMarker)

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertFalse(ws.migrationReport.didMigrate)
            XCTAssertTrue(fm.fileExists(atPath: tsMarker.path), "Debe completar la marca del respaldo con fecha")
            try assertMatchesReference(ws: ws, fixture: f, stepLabel: "Int Escritura 4 (antes de marcador)")
        }

        // Caso de seguridad A: respaldo con fecha incompleto tras `routing.json` v2, pero el `library.json` actual
        // NO es idéntico al del respaldo -> NO debe reanudar ni aplicar volúmenes/silencios del respaldo.
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_DivergentLib")
            let doneReport = try WorkspaceMigrator.migrateIfNeeded(in: f.wsRoot)
            let tsBackup = try XCTUnwrap(doneReport.backupDirectoryURL)
            try fm.removeItem(at: tsBackup.appendingPathComponent(".migration-v2-complete"))

            // Poner un `library.json` v1 diferente (otra canción)
            let otherSong = try makeSongWithAudio(in: f.wsRoot, title: "Otra Canción V1", trackVolume: 0.77, category: .bass, busID: .bassAndLoops)
            try AtomicFileStore.writeJSON(V1LibraryDoc(schemaVersion: 1, songs: [otherSong]), to: f.wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertNotEqual(ws.migrationReport.backupDirectoryURL?.standardizedFileURL, tsBackup.standardizedFileURL, "Debe crear un respaldo con fecha nuevo")
            let migratedOther = try XCTUnwrap(ws.library.song(id: otherSong.id))
            XCTAssertEqual(migratedOther.tracks[0].volume, 0.77, accuracy: 1e-6, "No debe plegar volúmenes del respaldo distinto")
            XCTAssertFalse(migratedOther.tracks[0].isMuted, "No debe aplicar silencios del respaldo distinto")
        }

        // Caso de seguridad B: segunda migración YA completada (respaldo con fecha TIENE `.migration-v2-complete`),
        // luego aparece un `library.json` v1 (incluso igual) junto a `routing.json` v2 -> NO debe volver a plegar volúmenes ni silencios.
        do {
            let f = try makePreparedSecondMigrationFixture(named: "SecondMig_CompletedNoRefold")
            let doneReport = try WorkspaceMigrator.migrateIfNeeded(in: f.wsRoot)
            let tsBackup = try XCTUnwrap(doneReport.backupDirectoryURL)
            XCTAssertTrue(fm.fileExists(atPath: tsBackup.appendingPathComponent(".migration-v2-complete").path))

            // Volver a poner el mismo `library.json` v1 estando `routing.json` ya en v2 y la segunda migración completada
            try AtomicFileStore.writeData(f.rawV1Lib, to: f.wsRoot.appendingPathComponent("library.json"))

            let ws = try SequenceWorkspace(rootURL: f.wsRoot)
            XCTAssertTrue(ws.migrationReport.didMigrate)
            XCTAssertNotEqual(ws.migrationReport.backupDirectoryURL?.standardizedFileURL, tsBackup.standardizedFileURL)
            let song = try XCTUnwrap(ws.library.song(id: f.normalSongID))
            let piano = try XCTUnwrap(song.tracks.first(where: { $0.id == f.pianoTrackID }))
            let bass = try XCTUnwrap(song.tracks.first(where: { $0.id == f.mutedBassTrackID }))
            XCTAssertEqual(piano.volume, 0.80, accuracy: 1e-6, "No debe re-plegar desde un respaldo con fecha ya completado")
            XCTAssertFalse(bass.isMuted, "No debe re-aplicar mute desde un respaldo con fecha ya completado")
        }
    }
}
