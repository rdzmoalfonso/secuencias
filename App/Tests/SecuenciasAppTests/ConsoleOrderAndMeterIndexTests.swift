import Foundation
import SequenceCore
import XCTest
@testable import SecuenciasAppCore

@MainActor
final class ConsoleOrderAndMeterIndexTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmpPath = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmpPath, isDirectory: true)
            .appendingPathComponent("SecuenciasConsoleOrderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func writePCM48kWAV(
        to url: URL,
        channels: Int = 1,
        frameCount: Int = 48_000,
        generator: (_ frame: Int, _ channel: Int) -> Float
    ) throws {
        let sampleRate: UInt32 = 48_000
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = UInt16(channels) * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataByteCount = frameCount * Int(blockAlign)
        let riffChunkSize = UInt32(36 + dataByteCount)

        var data = Data()
        data.reserveCapacity(44 + dataByteCount)
        data.append(contentsOf: "RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: riffChunkSize.littleEndian) { Array($0) })
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(channels).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        data.append(contentsOf: "data".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(dataByteCount).littleEndian) { Array($0) })

        for f in 0..<frameCount {
            for ch in 0..<channels {
                let s = max(-1.0, min(1.0, generator(f, ch)))
                let i16 = Int16(max(-32767.0, min(32767.0, Double(s) * 32767.0)))
                data.append(contentsOf: withUnsafeBytes(of: i16.littleEndian) { Array($0) })
            }
        }
        try data.write(to: url, options: .atomic)
    }

    private func makeSyntheticUniversalPackDir() throws -> URL {
        let packDir = tempRoot.appendingPathComponent("SyntheticPack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)

        var entries: [UniversalCueEntry] = []
        for def in UniversalCuePreset.all {
            let wavURL = packDir.appendingPathComponent(def.fileName)
            let samples = (0..<4_800).map { i -> Float in
                Float(0.65 * sin(2.0 * Double.pi * 660.0 * Double(i) / 48_000.0))
            }
            try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: wavURL)
            entries.append(UniversalCueEntry(
                id: def.id,
                golpeMs: 10,
                nombre: def.displayName,
                texto: def.displayName,
                archivo: def.fileName,
                tipo: def.kind
            ))
        }
        let catalog = UniversalCueCatalog(version: 1, idioma: "es", voz: "Test", indicaciones: entries)
        let data = try JSONEncoder().encode(catalog)
        try data.write(to: packDir.appendingPathComponent("indicaciones.json"), options: .atomic)
        return packDir
    }

    private func makeStore(
        subdir: String,
        packDir: URL
    ) throws -> (store: AppSessionStore, backend: SimulatedAudioOutputBackend, dataDir: URL) {
        let dataDir = tempRoot.appendingPathComponent(subdir, isDirectory: true)
        let config = AppLaunchConfiguration(useSimulatedAudio: true, simulatedChannelCount: 10, dataDirectoryURL: dataDir)
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        let store = AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
        return (store, backend, dataDir)
    }

    private func fetchRemoteState(router: RemoteControlRouter, token: String) async throws -> RemoteStateSnapshot {
        let request = RemoteHTTPRequest(
            method: "GET",
            rawTarget: "/api/state",
            headers: [
                "host": "127.0.0.1:8080",
                "origin": "http://127.0.0.1:8080",
                "authorization": "Bearer \(token)"
            ],
            body: Data(),
            remoteAddress: "127.0.0.1"
        )
        let response = await router.handle(request)
        XCTAssertEqual(response.statusCode, 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RemoteStateSnapshot.self, from: response.body)
    }

    private func pairRemote(router: RemoteControlRouter) async throws -> String {
        let code = router.regeneratePairingCode().code
        let body = try JSONSerialization.data(withJSONObject: [
            "code": code,
            "deviceName": "iPad Pruebas"
        ])
        let request = RemoteHTTPRequest(
            method: "POST",
            rawTarget: "/api/pair",
            headers: [
                "host": "127.0.0.1:8080",
                "origin": "http://127.0.0.1:8080",
                "content-type": "application/json"
            ],
            body: body,
            remoteAddress: "127.0.0.1"
        )
        let response = await router.handle(request)
        XCTAssertEqual(response.statusCode, 200)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return try XCTUnwrap(obj["token"] as? String)
    }

    // MARK: - 1. Orden unificado Mac + Remoto, actualización al cambiar categoría, e inmutabilidad de Song.tracks y library.json

    func testConsoleAndRemoteShareExactOrderUpdateOnCategoryChangeAndPreserveLibraryOrder() async throws {
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _, dataDir) = try makeStore(subdir: "OrderParity", packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        // Orden de archivos deliberadamente mezclado (NO coincide con el orden de presentación).
        let songFolder = tempRoot.appendingPathComponent("MixedOrderSong", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)
        let specs: [(String, Float)] = [
            ("01_Bass.wav", 0.2),
            ("02_Click_A.wav", 0.3),
            ("03_Piano.wav", 0.25),
            ("04_Guide_A.wav", 0.2),
            ("05_Click_B.wav", 0.3),
            ("06_Guide_B.wav", 0.2),
            ("07_Drums.wav", 0.3)
        ]
        for (fileName, amp) in specs {
            try writePCM48kWAV(to: songFolder.appendingPathComponent(fileName), channels: 1, frameCount: 48_000) { f, _ in
                amp * Float(sin(2.0 * Double.pi * 440.0 * Double(f) / 48_000.0))
            }
        }

        await store.importSongFolders([songFolder], addToActiveSetlist: true)
        let importedSong = try XCTUnwrap(store.currentSong)
        let originalTrackIDs = importedSong.tracks.map(\.id)
        let cueID = CueTrackSupport.trackID(forSongID: importedSong.id)

        let bass = try XCTUnwrap(importedSong.tracks.first(where: { $0.name.contains("Bass") }))
        let clickA = try XCTUnwrap(importedSong.tracks.first(where: { $0.name.contains("Click A") || $0.originalFileName == "02_Click_A.wav" }))
        let piano = try XCTUnwrap(importedSong.tracks.first(where: { $0.name.contains("Piano") }))
        let guideA = try XCTUnwrap(importedSong.tracks.first(where: { $0.originalFileName == "04_Guide_A.wav" }))
        let clickB = try XCTUnwrap(importedSong.tracks.first(where: { $0.originalFileName == "05_Click_B.wav" }))
        let guideB = try XCTUnwrap(importedSong.tracks.first(where: { $0.originalFileName == "06_Guide_B.wav" }))
        let drums = try XCTUnwrap(importedSong.tracks.first(where: { $0.name.contains("Drums") }))

        // Confirmar orden original importado (motor y biblioteca).
        XCTAssertEqual(originalTrackIDs, [bass.id, clickA.id, piano.id, guideA.id, clickB.id, guideB.id, drums.id])
        XCTAssertEqual(store.activeTracks.map(\.id), originalTrackIDs)

        let router = store.makeDetachedRemoteRouter()
        let token = try await pairRemote(router: router)

        // A) Antes de generar Indicaciones:
        // Mac muestra Indicaciones en su lugar (después de guías, antes de clicks); remoto omite sin huecos.
        XCTAssertEqual(
            store.consoleTracksIncludingCues.map(\.id),
            [guideA.id, guideB.id, cueID, clickA.id, clickB.id, bass.id, piano.id, drums.id]
        )
        XCTAssertEqual(store.engineTrackIndex(for: cueID), AppSessionStore.unloadedTrackMeterIndex)

        let stateWithoutCue = try await fetchRemoteState(router: router, token: token)
        XCTAssertEqual(
            stateWithoutCue.tracks.map(\.id),
            [guideA.id, guideB.id, clickA.id, clickB.id, bass.id, piano.id, drums.id]
        )

        // B) Al agregar una indicación y renderizar indicaciones.wav:
        // Mac y remoto devuelven EXACTAMENTE el mismo orden, mientras activeTracks / Song.tracks / library.json NO se reordenan.
        _ = await store.addCue(atFrame: 12_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.refreshEnginePoll()

        let expectedWithCue = [guideA.id, guideB.id, cueID, clickA.id, clickB.id, bass.id, piano.id, drums.id]
        XCTAssertEqual(store.consoleTracksIncludingCues.map(\.id), expectedWithCue)

        let stateWithCue = try await fetchRemoteState(router: router, token: token)
        XCTAssertEqual(stateWithCue.tracks.map(\.id), expectedWithCue, "El control remoto debe devolver exactamente el mismo orden que la Mac.")
        XCTAssertEqual(store.activeTracks.map(\.id), originalTrackIDs + [cueID], "El motor mantiene el orden original con Indicaciones al final.")
        XCTAssertEqual(store.currentSong?.tracks.map(\.id), originalTrackIDs, "Song.tracks no debe cambiar de orden.")

        // C) Al corregir el tipo de pista (Piano -> .guide, Bass -> .click), el orden se actualiza solo en Mac y remoto.
        await store.updateTrackCategory(songID: importedSong.id, trackID: piano.id, category: .guide)
        // Piano estaba antes de Guide A y Guide B en el orden original, así que dentro del grupo .guide queda primero.
        let expectedAfterPianoGuide = [piano.id, guideA.id, guideB.id, cueID, clickA.id, clickB.id, bass.id, drums.id]
        XCTAssertEqual(store.consoleTracksIncludingCues.map(\.id), expectedAfterPianoGuide)
        let stateAfterPianoGuide = try await fetchRemoteState(router: router, token: token)
        XCTAssertEqual(stateAfterPianoGuide.tracks.map(\.id), expectedAfterPianoGuide)

        await store.updateTrackCategory(songID: importedSong.id, trackID: bass.id, category: .click)
        // Bass estaba antes de Click A y Click B en el orden original.
        let expectedAfterBassClick = [piano.id, guideA.id, guideB.id, cueID, bass.id, clickA.id, clickB.id, drums.id]
        XCTAssertEqual(store.consoleTracksIncludingCues.map(\.id), expectedAfterBassClick)
        let stateAfterBassClick = try await fetchRemoteState(router: router, token: token)
        XCTAssertEqual(stateAfterBassClick.tracks.map(\.id), expectedAfterBassClick)

        // D) Verificar que Song.tracks y library.json en disco conservan el orden original exacto.
        XCTAssertEqual(store.currentSong?.tracks.map(\.id), originalTrackIDs)
        XCTAssertEqual(store.activeTracks.map(\.id), originalTrackIDs + [cueID])

        let reloadedLibrary = try LibraryStore(rootURL: dataDir)
        let persistedSong = try XCTUnwrap(reloadedLibrary.song(id: importedSong.id))
        XCTAssertEqual(persistedSong.tracks.map(\.id), originalTrackIDs, "library.json no debe reordenar las pistas.")
    }

    // MARK: - 2. Medidores y limpieza de saturación tras reordenar (incluyendo pista no cargada en el motor)

    func testMetersAndClipClearingUseRealEngineIndexAfterReordering() async throws {
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, backend, _) = try makeStore(subdir: "MeterIndices", packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        // Orden de motor: [0: Bass (bajo), 1: Click (fuerte/clip), 2: Drums (silencio), 3: Guide (fuerte/clip)]
        // Orden visual (sin indicaciones generadas aún):
        // [0: Guide (motor 3), 1: Indicaciones (no cargada -> -1), 2: Click (motor 1), 3: Bass (motor 0), 4: Drums (motor 2)]
        let songFolder = tempRoot.appendingPathComponent("MeterOrderSong", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        try writePCM48kWAV(to: songFolder.appendingPathComponent("01_Bass.wav"), channels: 1, frameCount: 96_000) { f, _ in
            0.05 * Float(sin(2.0 * Double.pi * 110.0 * Double(f) / 48_000.0))
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("02_Click.wav"), channels: 1, frameCount: 96_000) { f, _ in
            0.90 * Float(sin(2.0 * Double.pi * 880.0 * Double(f) / 48_000.0))
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("03_Drums.wav"), channels: 1, frameCount: 96_000) { _, _ in
            0.0
        }
        try writePCM48kWAV(to: songFolder.appendingPathComponent("04_Guide.wav"), channels: 1, frameCount: 96_000) { f, _ in
            0.90 * Float(sin(2.0 * Double.pi * 520.0 * Double(f) / 48_000.0))
        }

        await store.importSongFolders([songFolder], addToActiveSetlist: true)
        let song = try XCTUnwrap(store.currentSong)
        let cueID = CueTrackSupport.trackID(forSongID: song.id)

        let bass = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "01_Bass.wav" }))
        let click = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "02_Click.wav" }))
        let drums = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "03_Drums.wav" }))
        let guide = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "04_Guide.wav" }))

        // Confirmar que orden visual != orden del motor.
        XCTAssertEqual(store.activeTracks.map(\.id), [bass.id, click.id, drums.id, guide.id])
        XCTAssertEqual(store.consoleTracksIncludingCues.map(\.id), [guide.id, cueID, click.id, bass.id, drums.id])

        // Comprobar mapa de índices reales del motor.
        let indexMap = store.engineTrackIndicesByID()
        XCTAssertEqual(indexMap[guide.id], 3)
        XCTAssertNil(indexMap[cueID], "Indicaciones sin generar no debe existir en el mapa de índices del motor.")
        XCTAssertEqual(store.engineTrackIndex(for: cueID), AppSessionStore.unloadedTrackMeterIndex)
        XCTAssertEqual(indexMap[click.id], 1)
        XCTAssertEqual(indexMap[bass.id], 0)
        XCTAssertEqual(indexMap[drums.id], 2)

        // Subir GAIN de Guide y Click para provocar saturación real (> 0 dBFS) solo en esas dos pistas.
        store.setTrackGainDB(6.0, trackID: guide.id)
        store.setTrackGainDB(6.0, trackID: click.id)
        // `flushPendingMixerChangesSync` es para el cierre (guarda sin enviar al motor): esperar la sincronización en vivo.
        try await Task.sleep(for: .milliseconds(400))

        let meterStore = ConsoleMeterStore()
        meterStore.start(with: store.engineController)
        defer { meterStore.stop() }

        await store.play()
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        meterStore.applySnapshot(store.engineController.consumeMeters())

        let guideEngineIdx = store.engineTrackIndex(for: guide.id)
        let cueEngineIdx = store.engineTrackIndex(for: cueID)
        let clickEngineIdx = store.engineTrackIndex(for: click.id)
        let bassEngineIdx = store.engineTrackIndex(for: bass.id)
        let drumsEngineIdx = store.engineTrackIndex(for: drums.id)

        // Verificar niveles y saturación por índice real de motor (no por índice visual).
        XCTAssertGreaterThan(meterStore.level(forTrackIndex: guideEngineIdx), 1.0, "Guide (visual 0, motor 3) debe leer su propio pico > 1.0")
        XCTAssertTrue(meterStore.isClipped(trackIndex: guideEngineIdx))

        XCTAssertEqual(meterStore.level(forTrackIndex: cueEngineIdx), 0.0, accuracy: 1e-6, "Indicaciones sin cargar debe reportar nivel 0")
        XCTAssertFalse(meterStore.isClipped(trackIndex: cueEngineIdx), "Indicaciones sin cargar nunca debe marcar saturación")

        XCTAssertGreaterThan(meterStore.level(forTrackIndex: clickEngineIdx), 1.0, "Click (visual 2, motor 1) debe leer su propio pico > 1.0")
        XCTAssertTrue(meterStore.isClipped(trackIndex: clickEngineIdx))

        XCTAssertGreaterThan(meterStore.level(forTrackIndex: bassEngineIdx), 0.01)
        XCTAssertLessThan(meterStore.level(forTrackIndex: bassEngineIdx), 0.2, "Bass (visual 3, motor 0) debe leer su señal baja")
        XCTAssertFalse(meterStore.isClipped(trackIndex: bassEngineIdx))

        XCTAssertEqual(meterStore.level(forTrackIndex: drumsEngineIdx), 0.0, accuracy: 1e-5, "Drums (visual 4, motor 2) está en silencio")
        XCTAssertFalse(meterStore.isClipped(trackIndex: drumsEngineIdx))

        // Pausar para que no vuelva a dispararse el clip y probar limpieza selectiva.
        await store.pause()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        meterStore.applySnapshot(store.engineController.consumeMeters())

        // 1) Limpiar saturación en la pista no cargada (Indicaciones -> -1) NO debe limpiar Click ni Guide.
        meterStore.clearTrackClip(index: cueEngineIdx)
        let afterInvalidClear = store.engineController.consumeMeters()
        XCTAssertTrue(afterInvalidClear.trackClipped[clickEngineIdx], "Limpiar clip con índice inválido no debe afectar a Click")
        XCTAssertTrue(afterInvalidClear.trackClipped[guideEngineIdx], "Limpiar clip con índice inválido no debe afectar a Guide")

        // 2) Limpiar saturación de Guide usando su índice real (3) limpia Guide y deja intacto el clip de Click (1).
        meterStore.clearTrackClip(index: guideEngineIdx)
        let afterGuideClear = store.engineController.consumeMeters()
        meterStore.applySnapshot(afterGuideClear)
        XCTAssertFalse(afterGuideClear.trackClipped[guideEngineIdx], "Debe limpiarse la saturación de Guide en el motor")
        XCTAssertFalse(meterStore.isClipped(trackIndex: guideEngineIdx))
        XCTAssertTrue(afterGuideClear.trackClipped[clickEngineIdx], "Click debe conservar su saturación")
        XCTAssertTrue(meterStore.isClipped(trackIndex: clickEngineIdx))

        // 3) Limpiar saturación de Click usando su índice real (1).
        meterStore.clearTrackClip(index: clickEngineIdx)
        let afterClickClear = store.engineController.consumeMeters()
        meterStore.applySnapshot(afterClickClear)
        XCTAssertFalse(afterClickClear.trackClipped[clickEngineIdx], "Debe limpiarse la saturación de Click en el motor")
        XCTAssertFalse(meterStore.isClipped(trackIndex: clickEngineIdx))

        // 4) Generar indicaciones.wav: ahora Indicaciones está en visual 1 pero en índice de motor 4 y lee su propio medidor.
        await store.stop()
        _ = await store.addCue(atFrame: 4_800, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.refreshEnginePoll()

        XCTAssertEqual(store.activeTracks.map(\.id), [bass.id, click.id, drums.id, guide.id, cueID])
        XCTAssertEqual(store.consoleTracksIncludingCues.map(\.id), [guide.id, cueID, click.id, bass.id, drums.id])
        XCTAssertEqual(store.engineTrackIndex(for: cueID), 4)

        // Silenciar todas excepto Indicaciones y verificar que el nivel aparece en el índice real de Indicaciones (4).
        await store.setTrackMuted(true, trackID: bass.id)
        await store.setTrackMuted(true, trackID: click.id)
        await store.setTrackMuted(true, trackID: drums.id)
        await store.setTrackMuted(true, trackID: guide.id)

        await store.play()
        _ = backend.renderTotalFrames(9_600, blockSize: 256)
        let loadedCueSnap = store.engineController.consumeMeters()
        meterStore.applySnapshot(loadedCueSnap)

        let loadedCueEngineIdx = store.engineTrackIndex(for: cueID)
        XCTAssertEqual(loadedCueEngineIdx, 4)
        XCTAssertGreaterThan(loadedCueSnap.trackPeaks[loadedCueEngineIdx], 0.2, "Indicaciones cargada debe mostrar su nivel en su índice real de motor (4)")
        XCTAssertEqual(loadedCueSnap.trackPeaks[clickEngineIdx], 0.0, accuracy: 1e-5, "Click silenciado debe quedar en 0 en índice 1")
        XCTAssertEqual(loadedCueSnap.trackPeaks[guideEngineIdx], 0.0, accuracy: 1e-5, "Guide silenciada debe quedar en 0 en índice 3")
    }
}
