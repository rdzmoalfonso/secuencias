import XCTest
@testable import SequenceCore

final class SongImporterTests: XCTestCase {
    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var library: LibraryStore!
    private var importer: SongImporter!

    override func setUpWithError() throws {
        tempRoot = try TestAudioFixtures.makeTemporaryDirectory(prefix: "SongImporterTests")
        libraryRoot = tempRoot.appendingPathComponent("Library", isDirectory: true)
        library = try LibraryStore(rootURL: libraryRoot)
        importer = SongImporter(library: library, chunkFrameCapacity: 2_048)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testImportWAVAndMP3ConvertsTo48kPCMAndNeverModifiesOriginals() async throws {
        let songFolder = tempRoot.appendingPathComponent("Canto de Alabanza", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        let clickURL = songFolder.appendingPathComponent("01_Click.wav")
        let padsURL = songFolder.appendingPathComponent("02_Pads.mp3")
        let egURL = songFolder.appendingPathComponent("03_EG1.wav")
        let dsStoreURL = songFolder.appendingPathComponent(".DS_Store")

        try TestAudioFixtures.writeWAV(to: clickURL, sampleRate: 44_100, channels: 1, frameCount: 11_025, frequency: 1_000)
        try TestAudioFixtures.writeValidMP3(to: padsURL, mp3FrameCount: 10)
        try TestAudioFixtures.writeWAV(to: egURL, sampleRate: 96_000, channels: 2, frameCount: 24_000, frequency: 440)
        try Data([0x00, 0x01, 0x02]).write(to: dsStoreURL)

        let originalHashes = [
            clickURL: try TestAudioFixtures.sha256Hex(of: clickURL),
            padsURL: try TestAudioFixtures.sha256Hex(of: padsURL),
            egURL: try TestAudioFixtures.sha256Hex(of: egURL)
        ]

        let song = try await importer.importSong(from: songFolder)

        XCTAssertEqual(song.title, "Canto de Alabanza")
        XCTAssertEqual(song.sampleRate, 48_000)
        XCTAssertEqual(song.tracks.count, 3)
        XCTAssertEqual(song.trimStartFrame, 0)
        XCTAssertEqual(song.trimEndFrame, song.durationFrames)
        XCTAssertGreaterThan(song.durationFrames, 0)

        // Verificar categorías y buses detectados.
        let clickTrack = try XCTUnwrap(song.tracks.first { $0.originalFileName == "01_Click.wav" })
        let padsTrack = try XCTUnwrap(song.tracks.first { $0.originalFileName == "02_Pads.mp3" })
        let egTrack = try XCTUnwrap(song.tracks.first { $0.originalFileName == "03_EG1.wav" })

        XCTAssertEqual(clickTrack.category, .click)
        XCTAssertEqual(clickTrack.channelCount, 1)
        XCTAssertEqual(clickTrack.originalFormat, .wav)

        XCTAssertEqual(padsTrack.category, .pads)
        XCTAssertEqual(padsTrack.channelCount, 2)
        XCTAssertEqual(padsTrack.originalFormat, .mp3)

        XCTAssertEqual(egTrack.category, .guitars)
        XCTAssertEqual(egTrack.channelCount, 2)
        XCTAssertEqual(egTrack.originalFormat, .wav)

        // Verificar que cada archivo en la biblioteca es PCM de 48 kHz legible por AVAudioFile y con igual longitud.
        for track in song.tracks {
            let convertedURL = library.audioURL(for: track)
            let audio = try TestAudioFixtures.readConvertedAudio(from: convertedURL)
            XCTAssertEqual(audio.sampleRate, 48_000)
            XCTAssertEqual(audio.channels, track.channelCount)
            XCTAssertEqual(audio.frameCount, song.durationFrames)
            XCTAssertEqual(track.frameCount, song.durationFrames)
        }

        // Verificar que los archivos originales no fueron modificados en lo absoluto.
        for (url, expectedHash) in originalHashes {
            XCTAssertEqual(try TestAudioFixtures.sha256Hex(of: url), expectedHash)
        }
    }

    func testImportOptionalCoreAudioFormatsAIFFM4AAndFLAC() async throws {
        let songFolder = tempRoot.appendingPathComponent("Formatos CoreAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        try TestAudioFixtures.writeAIFF(
            to: songFolder.appendingPathComponent("01_Piano.aiff"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820
        )
        try TestAudioFixtures.writeM4A(
            to: songFolder.appendingPathComponent("02_BGVS.m4a"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820
        )
        try TestAudioFixtures.writeFLAC(
            to: songFolder.appendingPathComponent("03_Bass.flac"),
            sampleRate: 44_100,
            channels: 1,
            frameCount: 8_820
        )

        let song = try await importer.importSong(from: songFolder)
        XCTAssertEqual(song.tracks.count, 3)

        for track in song.tracks {
            let audio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: track))
            XCTAssertEqual(audio.sampleRate, 48_000)
            XCTAssertEqual(audio.frameCount, song.durationFrames)
        }

        XCTAssertEqual(song.tracks.first { $0.originalFormat == .aiff }?.category, .piano)
        XCTAssertEqual(song.tracks.first { $0.originalFormat == .m4a }?.category, .vocals)
        XCTAssertEqual(song.tracks.first { $0.originalFormat == .flac }?.category, .bass)
    }

    func testShorterTrackIsAlignedAtStartAndPaddedWithSilence() async throws {
        let songFolder = tempRoot.appendingPathComponent("Alineacion Silencio", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        let shortFrames = 12_000 // 0.25 s a 48 kHz
        let longFrames = 36_000  // 0.75 s a 48 kHz

        try TestAudioFixtures.writeWAV(
            to: songFolder.appendingPathComponent("01_Click.wav"),
            sampleRate: 48_000,
            channels: 1,
            frameCount: shortFrames,
            frequency: 1_000,
            amplitude: 0.5
        )
        try TestAudioFixtures.writeWAV(
            to: songFolder.appendingPathComponent("02_Drums.wav"),
            sampleRate: 48_000,
            channels: 2,
            frameCount: longFrames,
            frequency: 220,
            amplitude: 0.3
        )

        let song = try await importer.importSong(from: songFolder)
        XCTAssertEqual(song.durationFrames, Int64(longFrames))

        let shortTrack = try XCTUnwrap(song.tracks.first { $0.originalFileName == "01_Click.wav" })
        let longTrack = try XCTUnwrap(song.tracks.first { $0.originalFileName == "02_Drums.wav" })

        XCTAssertTrue(shortTrack.wasPaddedWithSilence)
        XCTAssertEqual(shortTrack.originalFrameCountAt48k, Int64(shortFrames))
        XCTAssertEqual(shortTrack.frameCount, Int64(longFrames))

        XCTAssertFalse(longTrack.wasPaddedWithSilence)
        XCTAssertEqual(longTrack.frameCount, Int64(longFrames))

        let shortAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: shortTrack))
        XCTAssertEqual(shortAudio.frameCount, Int64(longFrames))

        // La señal original debe permanecer alineada al inicio (no desplazada).
        let activePeak = shortAudio.channel0[0..<shortFrames].map(abs).max() ?? 0
        XCTAssertGreaterThan(activePeak, 0.4)

        // Todas las muestras de relleno al final deben ser exactamente silencio (0.0).
        let paddedMax = shortAudio.channel0[shortFrames..<longFrames].map(abs).max() ?? 1.0
        XCTAssertEqual(paddedMax, 0.0)
    }

    func testUnreadableOpusFileRejectsWithClearMessageAndDoesNotImportIncompleteSong() async throws {
        let songFolder = tempRoot.appendingPathComponent("Cancion Con Opus", isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        try TestAudioFixtures.writeWAV(
            to: songFolder.appendingPathComponent("01_Click.wav"),
            sampleRate: 48_000,
            channels: 1,
            frameCount: 4_800
        )
        // Archivo Opus no legible por Core Audio.
        try TestAudioFixtures.writeRawBytes(
            Array("OggS-invalid-opus-payload".utf8),
            to: songFolder.appendingPathComponent("02_Pads.opus")
        )

        do {
            _ = try await importer.importSong(from: songFolder)
            XCTFail("Debió rechazar la importación cuando Core Audio no puede abrir un archivo .opus")
        } catch let error as SequenceCoreError {
            guard case .unsupportedOpusFile(let fileName, _) = error else {
                return XCTFail("Error inesperado: \(error)")
            }
            XCTAssertEqual(fileName, "02_Pads.opus")
            let description = error.errorDescription ?? ""
            XCTAssertTrue(description.contains("02_Pads.opus"))
            XCTAssertTrue(description.localizedCaseInsensitiveContains("opus"))
        }

        // Nunca debe quedar una canción incompleta en la biblioteca ni residuos en disco.
        XCTAssertTrue(library.allSongs().isEmpty)
        let stagingItems = (try? FileManager.default.contentsOfDirectory(atPath: library.stagingRootURL.path)) ?? []
        XCTAssertTrue(stagingItems.isEmpty)
        let songDirs = (try? FileManager.default.contentsOfDirectory(atPath: library.songsRootURL.path)) ?? []
        XCTAssertTrue(songDirs.isEmpty)
    }

    func testCorruptOrUnsupportedFilesReportErrorAndDoNotAffectOtherSongs_A6() async throws {
        // Importar primero una canción válida existente.
        let existingFolder = tempRoot.appendingPathComponent("Cancion Existente", isDirectory: true)
        try FileManager.default.createDirectory(at: existingFolder, withIntermediateDirectories: true)
        try TestAudioFixtures.writeWAV(
            to: existingFolder.appendingPathComponent("01_Piano.wav"),
            sampleRate: 48_000,
            channels: 2,
            frameCount: 4_800
        )
        let existingSong = try await importer.importSong(from: existingFolder)

        // Preparar un lote con: 1 buena, 1 con WAV dañado, 1 con extensión no compatible, 1 buena.
        let validA = tempRoot.appendingPathComponent("Cancion Valida A", isDirectory: true)
        let corruptFolder = tempRoot.appendingPathComponent("Cancion Danada", isDirectory: true)
        let unsupportedFolder = tempRoot.appendingPathComponent("Cancion Formato Invalido", isDirectory: true)
        let validB = tempRoot.appendingPathComponent("Cancion Valida B", isDirectory: true)

        for dir in [validA, corruptFolder, unsupportedFolder, validB] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try TestAudioFixtures.writeWAV(to: validA.appendingPathComponent("01_Click.wav"), sampleRate: 48_000, channels: 1, frameCount: 4_800)

        try TestAudioFixtures.writeWAV(to: corruptFolder.appendingPathComponent("01_Click.wav"), sampleRate: 48_000, channels: 1, frameCount: 4_800)
        try TestAudioFixtures.writeRawBytes([0x13, 0x37, 0xDE, 0xAD, 0xBE, 0xEF], to: corruptFolder.appendingPathComponent("02_Bass.wav"))

        try TestAudioFixtures.writeWAV(to: unsupportedFolder.appendingPathComponent("01_Click.wav"), sampleRate: 48_000, channels: 1, frameCount: 4_800)
        try TestAudioFixtures.writeRawBytes([0x01, 0x02, 0x03], to: unsupportedFolder.appendingPathComponent("02_Guia.wma"))

        try TestAudioFixtures.writeWAV(to: validB.appendingPathComponent("01_Synth.wav"), sampleRate: 44_100, channels: 2, frameCount: 4_410)

        let outcomes = await importer.importSongs(from: [validA, corruptFolder, unsupportedFolder, validB])
        XCTAssertEqual(outcomes.count, 4)

        if case .success(_, let song) = outcomes[0] {
            XCTAssertEqual(song.title, "Cancion Valida A")
        } else {
            XCTFail("Cancion Valida A debió importarse correctamente")
        }

        if case .failure(_, let error) = outcomes[1] {
            if case .corruptOrUnreadableAudioFile(let fileName, _) = error {
                XCTAssertEqual(fileName, "02_Bass.wav")
            } else {
                XCTFail("Se esperaba corruptOrUnreadableAudioFile, recibido: \(error)")
            }
        } else {
            XCTFail("Cancion Danada debió fallar")
        }

        if case .failure(_, let error) = outcomes[2] {
            XCTAssertEqual(error, .unsupportedFileFormat(fileName: "02_Guia.wma", fileExtension: "wma"))
        } else {
            XCTFail("Cancion Formato Invalido debió fallar")
        }

        if case .success(_, let song) = outcomes[3] {
            XCTAssertEqual(song.title, "Cancion Valida B")
        } else {
            XCTFail("Cancion Valida B debió importarse correctamente")
        }

        // La canción original y las dos válidas siguen intactas; ninguna canción fallida quedó registrada.
        let allSongs = library.allSongs()
        XCTAssertEqual(allSongs.count, 3)
        XCTAssertTrue(allSongs.contains { $0.id == existingSong.id })
        let songDirs = try FileManager.default.contentsOfDirectory(atPath: library.songsRootURL.path)
        XCTAssertEqual(songDirs.count, 3)
    }
}
