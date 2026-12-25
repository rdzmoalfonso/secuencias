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

    // MARK: - Corrección 1: Punto 1 (WAV y AIFF truncados + casos WAV válidos especiales)

    func testTruncatedWAVAndAIFFAreRejectedWhileValidSpecialWAVsSucceed() async throws {
        // 1) WAV de 10 s a 44.1 kHz estéreo (16-bit = 1,764,044 bytes) cortado a 700,000 bytes -> debe rechazarse.
        let truncatedWAVFolder = tempRoot.appendingPathComponent("WAV Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedWAVFolder, withIntermediateDirectories: true)
        let truncatedWAVURL = truncatedWAVFolder.appendingPathComponent("01_Click.wav")
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: truncatedWAVURL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 441_000
        )
        try TestAudioFixtures.truncateFile(at: truncatedWAVURL, toByteCount: 700_000)

        do {
            _ = try await importer.importSong(from: truncatedWAVFolder)
            XCTFail("Debió rechazar un WAV truncado a 700000 bytes")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para WAV truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Click.wav")
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 2) AIFF truncado -> debe rechazarse.
        let truncatedAIFFFolder = tempRoot.appendingPathComponent("AIFF Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedAIFFFolder, withIntermediateDirectories: true)
        let truncatedAIFFURL = truncatedAIFFFolder.appendingPathComponent("01_Piano.aiff")
        try TestAudioFixtures.writeAIFF(to: truncatedAIFFURL, sampleRate: 44_100, channels: 2, frameCount: 88_200)
        try TestAudioFixtures.truncateFile(at: truncatedAIFFURL, toByteCount: 120_000)

        do {
            _ = try await importer.importSong(from: truncatedAIFFFolder)
            XCTFail("Debió rechazar un AIFF truncado")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para AIFF truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Piano.aiff")
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 3) RF64 truncado -> debe rechazarse.
        let truncatedRF64Folder = tempRoot.appendingPathComponent("RF64 Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedRF64Folder, withIntermediateDirectories: true)
        let truncatedRF64URL = truncatedRF64Folder.appendingPathComponent("01_Drums.wav")
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: truncatedRF64URL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 44_100,
            containerMagic: "RF64"
        )
        try TestAudioFixtures.truncateFile(at: truncatedRF64URL, toByteCount: 80_000)

        do {
            _ = try await importer.importSong(from: truncatedRF64Folder)
            XCTFail("Debió rechazar un RF64 truncado")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile = error else {
                return XCTFail("Error inesperado para RF64 truncado: \(error)")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 4) Casos WAV válidos que NO deben rechazarse:
        //    - bloques extra después de `data`
        //    - WAVE_FORMAT_EXTENSIBLE
        //    - RF64 válido
        //    - WAV streaming con tamaño 0xFFFFFFFF (y validación del inspector para tamaño 0 y BW64)
        let validSpecialWAVFolder = tempRoot.appendingPathComponent("WAV Especiales Validos", isDirectory: true)
        try FileManager.default.createDirectory(at: validSpecialWAVFolder, withIntermediateDirectories: true)

        try TestAudioFixtures.writeCustomPCM16WAV(
            to: validSpecialWAVFolder.appendingPathComponent("01_ExtraChunks.wav"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820,
            appendExtraChunksAfterData: true
        )
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: validSpecialWAVFolder.appendingPathComponent("02_Extensible.wav"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820,
            useExtensibleFormat: true
        )
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: validSpecialWAVFolder.appendingPathComponent("03_RF64.wav"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820,
            containerMagic: "RF64",
            appendExtraChunksAfterData: true
        )
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: validSpecialWAVFolder.appendingPathComponent("04_StreamingFFFF.wav"),
            sampleRate: 44_100,
            channels: 2,
            frameCount: 8_820,
            streamingDataSizeOverride: 0xFFFF_FFFF
        )

        let importedSpecial = try await importer.importSong(from: validSpecialWAVFolder)
        XCTAssertEqual(importedSpecial.tracks.count, 4)

        // Verificar además BW64 válido (y rechazo de BW64 truncado) y WAV streaming con tamaño 0.
        let bw64Folder = tempRoot.appendingPathComponent("WAV BW64 Valido", isDirectory: true)
        try FileManager.default.createDirectory(at: bw64Folder, withIntermediateDirectories: true)
        let validBW64URL = bw64Folder.appendingPathComponent("01_BW64.wav")
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: validBW64URL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 4_410,
            containerMagic: "BW64",
            appendExtraChunksAfterData: true
        )
        let bw64Exp = try AudioFileIntegrityValidator.inspectBeforeDecode(url: validBW64URL, format: .wav)
        XCTAssertEqual(bw64Exp.expectedSourceFrames, 4_410)
        let importedBW64 = try await importer.importSong(from: bw64Folder)
        XCTAssertEqual(importedBW64.tracks.count, 1)

        let streamingZeroFolder = tempRoot.appendingPathComponent("WAV Streaming Zero", isDirectory: true)
        try FileManager.default.createDirectory(at: streamingZeroFolder, withIntermediateDirectories: true)
        let streamingZeroURL = streamingZeroFolder.appendingPathComponent("01_StreamZero.wav")
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: streamingZeroURL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 4_410,
            streamingDataSizeOverride: 0
        )
        let streamingZeroExp = try AudioFileIntegrityValidator.inspectBeforeDecode(url: streamingZeroURL, format: .wav)
        XCTAssertTrue(streamingZeroExp.isStreamingUnknownLength)
        let importedStreamZero = try await importer.importSong(from: streamingZeroFolder)
        XCTAssertEqual(importedStreamZero.tracks.count, 1)

        let truncatedBW64URL = tempRoot.appendingPathComponent("truncated_bw64.wav")
        try TestAudioFixtures.writeCustomPCM16WAV(
            to: truncatedBW64URL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 22_050,
            containerMagic: "BW64"
        )
        try TestAudioFixtures.truncateFile(at: truncatedBW64URL, toByteCount: 20_000)
        XCTAssertThrowsError(try AudioFileIntegrityValidator.inspectBeforeDecode(url: truncatedBW64URL, format: .wav))
    }

    // MARK: - Corrección 1: Punto 2 (MP3 dañado + M4A y FLAC + MP3 sin Xing / VBR válidos)

    func testDamagedMP3M4AAndFLACAreRejectedWhileValidVBRAndNoXingMP3Succeed() async throws {
        // 1) MP3 de ~10 s (383 tramas a 44.1 kHz, 128 kbps ≈ 160 KB) con 60,000 bytes a cero en el centro (sin Xing y con Info).
        for includeInfo in [false, true] {
            let damagedMP3Folder = tempRoot.appendingPathComponent("MP3 Danado \(includeInfo)", isDirectory: true)
            try FileManager.default.createDirectory(at: damagedMP3Folder, withIntermediateDirectories: true)
            let mp3URL = damagedMP3Folder.appendingPathComponent("01_Pads.mp3")
            try TestAudioFixtures.writeValidMP3(to: mp3URL, mp3FrameCount: 383, includeInfoHeader: includeInfo)
            try TestAudioFixtures.zeroBytes(in: mp3URL, offset: 50_000, length: 60_000)

            do {
                _ = try await importer.importSong(from: damagedMP3Folder)
                XCTFail("Debió rechazar el MP3 dañado con 60000 bytes a cero (includeInfo=\(includeInfo))")
            } catch let error as SequenceCoreError {
                guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                    return XCTFail("Error inesperado para MP3 dañado: \(error)")
                }
                XCTAssertEqual(fileName, "01_Pads.mp3")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 2) MP3 con cabecera Xing truncado exactamente en límite de trama -> debe rechazarse.
        let truncatedXingFolder = tempRoot.appendingPathComponent("MP3 Xing Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedXingFolder, withIntermediateDirectories: true)
        let truncatedXingURL = truncatedXingFolder.appendingPathComponent("01_Synth.mp3")
        try TestAudioFixtures.writeValidMP3(to: truncatedXingURL, mp3FrameCount: 200, includeInfoHeader: true)
        // Truncar exactamente a 101 tramas (1 Info + 100 de audio en vez de 200).
        try TestAudioFixtures.truncateFile(at: truncatedXingURL, toByteCount: 417 * 101)

        do {
            _ = try await importer.importSong(from: truncatedXingFolder)
            XCTFail("Debió rechazar un MP3 cuya cabecera Info declara más tramas de las que existen")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile = error else {
                return XCTFail("Error inesperado para MP3 truncado con Info: \(error)")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 3) M4A truncado -> debe rechazarse.
        let truncatedM4AFolder = tempRoot.appendingPathComponent("M4A Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedM4AFolder, withIntermediateDirectories: true)
        let m4aURL = truncatedM4AFolder.appendingPathComponent("01_Vocals.m4a")
        try TestAudioFixtures.writeM4A(to: m4aURL, sampleRate: 44_100, channels: 2, frameCount: 132_300) // 3 s
        let m4aSize = try Data(contentsOf: m4aURL).count
        try TestAudioFixtures.truncateFile(at: m4aURL, toByteCount: m4aSize / 2)

        do {
            _ = try await importer.importSong(from: truncatedM4AFolder)
            XCTFail("Debió rechazar un M4A truncado")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para M4A truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Vocals.m4a")
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 4) FLAC truncado y FLAC con bytes a cero en el centro -> deben rechazarse.
        let truncatedFLACFolder = tempRoot.appendingPathComponent("FLAC Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedFLACFolder, withIntermediateDirectories: true)
        let flacURL = truncatedFLACFolder.appendingPathComponent("01_Bass.flac")
        try TestAudioFixtures.writeFLAC(to: flacURL, sampleRate: 44_100, channels: 2, frameCount: 132_300) // 3 s
        let flacSize = try Data(contentsOf: flacURL).count
        try TestAudioFixtures.truncateFile(at: flacURL, toByteCount: flacSize / 2)

        do {
            _ = try await importer.importSong(from: truncatedFLACFolder)
            XCTFail("Debió rechazar un FLAC truncado")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para FLAC truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Bass.flac")
        }

        let damagedFLACFolder = tempRoot.appendingPathComponent("FLAC Danado Centro", isDirectory: true)
        try FileManager.default.createDirectory(at: damagedFLACFolder, withIntermediateDirectories: true)
        let damagedFLACURL = damagedFLACFolder.appendingPathComponent("01_BassMid.flac")
        try TestAudioFixtures.writeFLAC(to: damagedFLACURL, sampleRate: 44_100, channels: 2, frameCount: 132_300)
        let damagedFLACSize = try Data(contentsOf: damagedFLACURL).count
        try TestAudioFixtures.zeroBytes(in: damagedFLACURL, offset: damagedFLACSize / 3, length: damagedFLACSize / 4)

        do {
            _ = try await importer.importSong(from: damagedFLACFolder)
            XCTFail("Debió rechazar un FLAC con bytes dañados a cero en el centro")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para FLAC dañado: \(error)")
            }
            XCTAssertEqual(fileName, "01_BassMid.flac")
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 5) MP3 válidos SIN cabecera Xing (CBR y VBR) y VBR CON cabecera Xing -> deben importarse sin error.
        let validMP3Folder = tempRoot.appendingPathComponent("MP3 Validos Sin Xing Y VBR", isDirectory: true)
        try FileManager.default.createDirectory(at: validMP3Folder, withIntermediateDirectories: true)
        try TestAudioFixtures.writeValidMP3(
            to: validMP3Folder.appendingPathComponent("01_CBR_SinXing.mp3"),
            mp3FrameCount: 40,
            includeInfoHeader: false
        )
        try TestAudioFixtures.writeValidVBRMP3(
            to: validMP3Folder.appendingPathComponent("02_VBR_SinXing.mp3"),
            mp3FrameCount: 40,
            includeXingHeader: false
        )
        try TestAudioFixtures.writeValidVBRMP3(
            to: validMP3Folder.appendingPathComponent("03_VBR_ConXing.mp3"),
            mp3FrameCount: 40,
            includeXingHeader: true
        )

        let validSong = try await importer.importSong(from: validMP3Folder)
        XCTAssertEqual(validSong.tracks.count, 3)
    }

    // MARK: - Corrección 1: Punto 3 (Más de 2 canales)

    func testMultichannelWAVOverTwoChannelsIsRejectedWithClearSpanishMessage() async throws {
        let quadFolder = tempRoot.appendingPathComponent("Cancion 4 Canales", isDirectory: true)
        let validFolder = tempRoot.appendingPathComponent("Cancion Estereo Valida", isDirectory: true)
        try FileManager.default.createDirectory(at: quadFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: validFolder, withIntermediateDirectories: true)

        try TestAudioFixtures.writeWAV(
            to: quadFolder.appendingPathComponent("01_Click.wav"),
            sampleRate: 48_000,
            channels: 1,
            frameCount: 4_800
        )
        try TestAudioFixtures.writeMultichannelWAVWithSignalOnSingleChannel(
            to: quadFolder.appendingPathComponent("02_SurroundStem.wav"),
            sampleRate: 44_100,
            channels: 4,
            activeChannelIndex: 3,
            frameCount: 11_025
        )
        try TestAudioFixtures.writeWAV(
            to: validFolder.appendingPathComponent("01_Piano.wav"),
            sampleRate: 48_000,
            channels: 2,
            frameCount: 4_800
        )

        let outcomes = await importer.importSongs(from: [quadFolder, validFolder])
        XCTAssertEqual(outcomes.count, 2)

        if case .failure(_, let error) = outcomes[0] {
            XCTAssertEqual(error, .unsupportedChannelCount(fileName: "02_SurroundStem.wav", channelCount: 4))
            let message = error.errorDescription ?? ""
            XCTAssertTrue(message.contains("4"))
            XCTAssertTrue(message.localizedCaseInsensitiveContains("mono"))
            XCTAssertTrue(message.localizedCaseInsensitiveContains("estéreo"))
        } else {
            XCTFail("Debió rechazar un archivo WAV de 4 canales")
        }

        if case .success(_, let song) = outcomes[1] {
            XCTAssertEqual(song.title, "Cancion Estereo Valida")
        } else {
            XCTFail("La canción estéreo válida no debió verse afectada por el fallo de la canción de 4 canales")
        }

        XCTAssertEqual(library.allSongs().count, 1)
    }

    // MARK: - Corrección 2: Punto 1 (Alineación WAV vs MP3 a 44.1 y 48 kHz, sin doble recorte y sin inventar recorte)

    func testMP3EncoderDelayAndPaddingAlignmentMatchesWAVAt44100And48000Hz() async throws {
        // Probamos tanto 48 kHz como 44.1 kHz con tramas MPEG-1 Layer III construidas a mano:
        // - Un MP3 con etiqueta `Lavc` en mono (Core Audio NO puebla `PacketTableInfo`: nuestro recortador
        //   debe recortar exactamente `encoderDelay` al inicio y `encoderPadding` al final).
        // - Un MP3 con etiqueta `LAME` en mono (Core Audio SÍ puebla `PacketTableInfo`: NO debe recortarse dos veces).
        // - Un WAV de referencia con los mismos tres picos alineados en tiempo real.
        // - Un MP3 sin etiqueta LAME/Lavc (no debe inventar recorte).
        for sampleRate in [48_000, 44_100] {
            let audioFrameCount = 80
            let impulseFrames = [15, 40, 65]
            let encoderDelay = 576
            let encoderPadding = (sampleRate == 48_000) ? 576 : 756

            let folder = tempRoot.appendingPathComponent("Alineacion MP3 \(sampleRate)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let lameURL = folder.appendingPathComponent("01_Click_LAME.mp3")
            let lavcURL = folder.appendingPathComponent("02_Guia_Lavc.mp3")
            try TestAudioFixtures.writeSyntheticImpulseMP3(
                to: lameURL,
                sampleRate: sampleRate,
                audioFrameCount: audioFrameCount,
                impulseFrameIndices: Set(impulseFrames),
                tagMode: .infoTag(vendor: "LAME3.100", encoderDelay: encoderDelay, encoderPadding: encoderPadding)
            )
            try TestAudioFixtures.writeSyntheticImpulseMP3(
                to: lavcURL,
                sampleRate: sampleRate,
                audioFrameCount: audioFrameCount,
                impulseFrameIndices: Set(impulseFrames),
                tagMode: .infoTag(vendor: "Lavc63.1.", encoderDelay: encoderDelay, encoderPadding: encoderPadding)
            )

            // Primero importamos LAME + Lavc juntos para obtener los índices exactos de los 3 picos en 48 kHz
            // y crear un WAV de referencia a `sampleRate` con los 3 impulsos en esas mismas posiciones temporales.
            let ratio = 48_000.0 / Double(sampleRate)
            let expectedValidSourceFrames = audioFrameCount * 1_152 - encoderDelay - encoderPadding
            let expectedValidAt48k = Int64((Double(expectedValidSourceFrames) * ratio).rounded())

            // Primero verificamos con un WAV que dura exactamente `expectedValidSourceFrames` a `sampleRate`.
            // En cada trama `k`, el pico del gránulo 0 aparece en `k * 1152 + offsetInterno - encoderDelay` en la tasa original.
            // Medimos el WAV colocándolo en los picos del MP3 LAME decodificado por Core Audio (que ya tiene diff=0)
            // para validar alineación directa WAV <-> MP3(Lavc) <-> MP3(LAME) en los 3 puntos y duración total.
            let probeSong = try await importer.importSong(from: folder)
            let lameTrack = try XCTUnwrap(probeSong.tracks.first { $0.originalFileName == "01_Click_LAME.mp3" })
            let lavcTrack = try XCTUnwrap(probeSong.tracks.first { $0.originalFileName == "02_Guia_Lavc.mp3" })

            // Duración original (antes de padding entre pistas) debe coincidir con la duración sin retardo ni relleno (±2 muestras).
            XCTAssertLessThanOrEqual(
                abs(lameTrack.originalFrameCountAt48k - expectedValidAt48k),
                2,
                "MP3 LAME a \(sampleRate) Hz no debe recortarse dos veces"
            )
            XCTAssertLessThanOrEqual(
                abs(lavcTrack.originalFrameCountAt48k - expectedValidAt48k),
                2,
                "MP3 Lavc a \(sampleRate) Hz debe recortar retardo y relleno final para coincidir con duración esperada"
            )

            let lameAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: lameTrack))
            let lavcAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: lavcTrack))

            // Medir los 3 picos en ventanas alrededor de cada trama con impulso.
            var peakPositionsAt48k: [Int] = []
            for frameIdx in impulseFrames {
                let approxSourceSample = frameIdx * 1_152 - encoderDelay
                let center48k = Int((Double(approxSourceSample) * ratio).rounded())
                let lamePeak = peakIndex(in: lameAudio.channel0, around: center48k, radius: 1_500)
                let lavcPeak = peakIndex(in: lavcAudio.channel0, around: center48k, radius: 1_500)
                XCTAssertLessThanOrEqual(
                    abs(lavcPeak - lamePeak),
                    2,
                    "Desfase entre MP3 Lavc (\(lavcPeak)) y MP3 LAME (\(lamePeak)) a \(sampleRate) Hz en trama \(frameIdx)"
                )
                peakPositionsAt48k.append(lamePeak)
            }

            // Ahora importamos una canción que mezcla WAV original (a `sampleRate`) con el MP3 `Lavc` y el MP3 `LAME`.
            let mixedFolder = tempRoot.appendingPathComponent("Mezcla WAV y MP3 \(sampleRate)", isDirectory: true)
            try FileManager.default.createDirectory(at: mixedFolder, withIntermediateDirectories: true)
            let wavImpulsesSource = peakPositionsAt48k.map { Int((Double($0) / ratio).rounded()) }
            try TestAudioFixtures.writeImpulseWAV(
                to: mixedFolder.appendingPathComponent("01_Click.wav"),
                sampleRate: Double(sampleRate),
                channels: 1,
                frameCount: expectedValidSourceFrames,
                impulseFrames: wavImpulsesSource
            )
            try FileManager.default.copyItem(at: lavcURL, to: mixedFolder.appendingPathComponent("02_Pads_Lavc.mp3"))
            try FileManager.default.copyItem(at: lameURL, to: mixedFolder.appendingPathComponent("03_Keys_LAME.mp3"))

            let mixedSong = try await importer.importSong(from: mixedFolder)
            let wavTrack = try XCTUnwrap(mixedSong.tracks.first { $0.originalFileName == "01_Click.wav" })
            let mixedLavcTrack = try XCTUnwrap(mixedSong.tracks.first { $0.originalFileName == "02_Pads_Lavc.mp3" })
            let mixedLameTrack = try XCTUnwrap(mixedSong.tracks.first { $0.originalFileName == "03_Keys_LAME.mp3" })

            XCTAssertLessThanOrEqual(abs(mixedLavcTrack.originalFrameCountAt48k - wavTrack.originalFrameCountAt48k), 2)
            XCTAssertLessThanOrEqual(abs(mixedLameTrack.originalFrameCountAt48k - wavTrack.originalFrameCountAt48k), 2)

            let wavAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: wavTrack))
            let mixedLavcAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: mixedLavcTrack))
            let mixedLameAudio = try TestAudioFixtures.readConvertedAudio(from: library.audioURL(for: mixedLameTrack))

            for expectedPeak in peakPositionsAt48k {
                let wavPeak = peakIndex(in: wavAudio.channel0, around: expectedPeak, radius: 500)
                let lavcPeak = peakIndex(in: mixedLavcAudio.channel0, around: expectedPeak, radius: 500)
                let lamePeak = peakIndex(in: mixedLameAudio.channel0, around: expectedPeak, radius: 500)
                XCTAssertLessThanOrEqual(
                    abs(lavcPeak - wavPeak),
                    2,
                    "MP3 Lavc a \(sampleRate) Hz quedó desfasado respecto al WAV (\(lavcPeak) vs \(wavPeak))"
                )
                XCTAssertLessThanOrEqual(
                    abs(lamePeak - wavPeak),
                    2,
                    "MP3 LAME a \(sampleRate) Hz quedó desfasado respecto al WAV (\(lamePeak) vs \(wavPeak))"
                )
            }

            // Verificar que un MP3 SIN etiqueta LAME/Lavc se importa tal cual (sin inventar recorte).
            let rawFolder = tempRoot.appendingPathComponent("MP3 Sin LAME \(sampleRate)", isDirectory: true)
            try FileManager.default.createDirectory(at: rawFolder, withIntermediateDirectories: true)
            try TestAudioFixtures.writeSyntheticImpulseMP3(
                to: rawFolder.appendingPathComponent("01_Raw.mp3"),
                sampleRate: sampleRate,
                audioFrameCount: audioFrameCount,
                impulseFrameIndices: Set(impulseFrames),
                tagMode: .none
            )
            let rawSong = try await importer.importSong(from: rawFolder)
            let rawTrack = try XCTUnwrap(rawSong.tracks.first)
            let rawExpectedAt48k = Int64((Double(audioFrameCount * 1_152) * ratio).rounded())
            XCTAssertLessThanOrEqual(
                abs(rawTrack.originalFrameCountAt48k - rawExpectedAt48k),
                2,
                "Un MP3 sin etiqueta LAME/Lavc no debe recortar muestras inventadas"
            )
        }
    }

    // MARK: - Corrección 2: Punto 2 (MP3 con inicio dañado rechazado; relleno a cero tras ID3v2 permitido)

    func testMP3WithDamagedLeadingBytesIsRejectedWhileID3v2ZeroPaddingIsAccepted() async throws {
        // 1) MP3 sano con los primeros 3000 bytes reemplazados por basura -> debe rechazarse.
        let damagedFolder = tempRoot.appendingPathComponent("MP3 Inicio Danado", isDirectory: true)
        try FileManager.default.createDirectory(at: damagedFolder, withIntermediateDirectories: true)
        let damagedURL = damagedFolder.appendingPathComponent("01_Pads.mp3")
        try TestAudioFixtures.writeValidMP3(to: damagedURL, mp3FrameCount: 80, includeInfoHeader: false)
        var bytes = try Data(contentsOf: damagedURL)
        let garbage = TestAudioFixtures.deterministicRandomBytes(count: 3_000, seed: 0xDEAD_BEEF_0001)
        bytes.replaceSubrange(0..<3_000, with: garbage)
        try bytes.write(to: damagedURL)

        do {
            _ = try await importer.importSong(from: damagedFolder)
            XCTFail("Debió rechazar un MP3 con los primeros 3000 bytes reemplazados por basura")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, let detail) = error else {
                return XCTFail("Error inesperado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Pads.mp3")
            XCTAssertFalse(detail.isEmpty)
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 2) MP3 sin ID3v2 con los primeros 3000 bytes puestos a cero -> también debe rechazarse.
        let zeroStartFolder = tempRoot.appendingPathComponent("MP3 Inicio Ceros Sin ID3", isDirectory: true)
        try FileManager.default.createDirectory(at: zeroStartFolder, withIntermediateDirectories: true)
        let zeroStartURL = zeroStartFolder.appendingPathComponent("01_Keys.mp3")
        try TestAudioFixtures.writeValidMP3(to: zeroStartURL, mp3FrameCount: 80, includeInfoHeader: false)
        try TestAudioFixtures.zeroBytes(in: zeroStartURL, offset: 0, length: 3_000)

        do {
            _ = try await importer.importSong(from: zeroStartFolder)
            XCTFail("Debió rechazar un MP3 sin ID3v2 cuyos primeros 3000 bytes están a cero")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile = error else {
                return XCTFail("Error inesperado: \(error)")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // 3) MP3 sano con etiqueta ID3v2 seguida de 256 bytes a cero (relleno inofensivo real) -> debe aceptarse.
        let id3PaddedFolder = tempRoot.appendingPathComponent("MP3 ID3v2 Relleno Cero", isDirectory: true)
        try FileManager.default.createDirectory(at: id3PaddedFolder, withIntermediateDirectories: true)
        try TestAudioFixtures.writeSyntheticImpulseMP3(
            to: id3PaddedFolder.appendingPathComponent("01_Piano.mp3"),
            sampleRate: 48_000,
            audioFrameCount: 40,
            impulseFrameIndices: [10],
            tagMode: .none,
            prependID3v2WithZeroPadding: 256
        )
        let imported = try await importer.importSong(from: id3PaddedFolder)
        XCTAssertEqual(imported.tracks.count, 1)
    }

    // MARK: - Corrección 2: Punto 3 (Basura al azar rechazada como MP3 con varias semillas fijas)

    func testRandomGarbageFilesAreRejectedAsMP3AcrossMultipleFixedSeeds() async throws {
        let seeds: [UInt64] = [1, 42, 1_337, 202_612_24, 0xCAFE_BABE_1234_5678]
        for seed in seeds {
            let folder = tempRoot.appendingPathComponent("MP3 Basura \(seed)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let garbageURL = folder.appendingPathComponent("01_Basura.mp3")
            let randomData = TestAudioFixtures.deterministicRandomBytes(count: 50_000, seed: seed)
            try TestAudioFixtures.writeRawBytes(randomData, to: garbageURL)

            do {
                _ = try await importer.importSong(from: folder)
                XCTFail("Debió rechazar el archivo de 50 000 bytes al azar (semilla \(seed)) como MP3")
            } catch let error as SequenceCoreError {
                guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                    return XCTFail("Error inesperado para basura MP3 (semilla \(seed)): \(error)")
                }
                XCTAssertEqual(fileName, "01_Basura.mp3")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)

        // También rechazar un MP3 con solo 2 tramas válidas seguidas de 20 000 bytes de basura (cobertura insuficiente).
        let partialGarbageFolder = tempRoot.appendingPathComponent("MP3 Cobertura Insuficiente", isDirectory: true)
        try FileManager.default.createDirectory(at: partialGarbageFolder, withIntermediateDirectories: true)
        let partialURL = partialGarbageFolder.appendingPathComponent("01_Parcial.mp3")
        try TestAudioFixtures.writeValidMP3(to: partialURL, mp3FrameCount: 2, includeInfoHeader: false)
        var data = try Data(contentsOf: partialURL)
        data.append(contentsOf: TestAudioFixtures.deterministicRandomBytes(count: 20_000, seed: 9_999))
        try data.write(to: partialURL)

        do {
            _ = try await importer.importSong(from: partialGarbageFolder)
            XCTFail("Debió rechazar un MP3 cuyas tramas válidas no cubren el archivo")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile = error else {
                return XCTFail("Error inesperado para cobertura insuficiente: \(error)")
            }
        }
        XCTAssertTrue(library.allSongs().isEmpty)
    }

    // MARK: - Corrección 2: Punto 4 (Opus sano aceptado; Opus truncado, con hueco, CRC inválido o sin EOS rechazado)

    func testValidOpusImportsWhileTruncatedOrMiddleHoleOrDamagedOpusIsRejected() async throws {
        // 1) Opus sano generado con Core Audio (5 s a 48 kHz = 240 000 muestras) -> debe importarse completo.
        let validFolder = tempRoot.appendingPathComponent("Opus Sano", isDirectory: true)
        try FileManager.default.createDirectory(at: validFolder, withIntermediateDirectories: true)
        let validOpusURL = validFolder.appendingPathComponent("01_Synth.opus")
        try TestAudioFixtures.writeValidOpus(to: validOpusURL, channels: 2, frameCount: 240_000, packetsPerPage: 4)

        let imported = try await importer.importSong(from: validFolder)
        XCTAssertEqual(imported.tracks.count, 1)
        let opusTrack = try XCTUnwrap(imported.tracks.first)
        XCTAssertEqual(opusTrack.originalFormat, .opus)
        XCTAssertLessThanOrEqual(abs(opusTrack.originalFrameCountAt48k - 240_000), 128)

        let originalOpusData = try Data(contentsOf: validOpusURL)
        XCTAssertGreaterThan(originalOpusData.count, 12_000, "El archivo Opus de prueba debe ser lo bastante largo para probar un hueco de 9000 bytes")

        // 2) Opus truncado a la mitad -> debe rechazarse.
        let truncatedFolder = tempRoot.appendingPathComponent("Opus Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedFolder, withIntermediateDirectories: true)
        let truncatedURL = truncatedFolder.appendingPathComponent("01_Synth.opus")
        try originalOpusData.prefix(originalOpusData.count / 2).write(to: truncatedURL)

        do {
            _ = try await importer.importSong(from: truncatedFolder)
            XCTFail("Debió rechazar un archivo Opus truncado a la mitad")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para Opus truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Synth.opus")
        }

        // 3) Opus al que se le elimina un tramo intermedio de 9000 bytes -> debe rechazarse.
        let holeFolder = tempRoot.appendingPathComponent("Opus Con Hueco", isDirectory: true)
        try FileManager.default.createDirectory(at: holeFolder, withIntermediateDirectories: true)
        let holeURL = holeFolder.appendingPathComponent("01_Synth.opus")
        let holeStart = min(1_500, originalOpusData.count / 4)
        let holeLength = min(9_000, originalOpusData.count - holeStart - 500)
        var holeData = Data(originalOpusData.prefix(holeStart))
        holeData.append(originalOpusData.suffix(from: holeStart + holeLength))
        try holeData.write(to: holeURL)

        do {
            _ = try await importer.importSong(from: holeFolder)
            XCTFail("Debió rechazar un archivo Opus al que le falta un tramo intermedio de \(holeLength) bytes")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para Opus con hueco: \(error)")
            }
            XCTAssertEqual(fileName, "01_Synth.opus")
        }

        // 4) Opus al que se le quita una página Ogg completa (secuencia no consecutiva con CRCs válidos) -> debe rechazarse.
        let pageRanges = oggPageRanges(in: originalOpusData)
        XCTAssertGreaterThan(pageRanges.count, 5)
        let missingPageFolder = tempRoot.appendingPathComponent("Opus Pagina Faltante", isDirectory: true)
        try FileManager.default.createDirectory(at: missingPageFolder, withIntermediateDirectories: true)
        let missingPageURL = missingPageFolder.appendingPathComponent("01_Synth.opus")
        var missingPageData = Data()
        for (idx, range) in pageRanges.enumerated() where idx != 3 {
            missingPageData.append(originalOpusData[range])
        }
        try missingPageData.write(to: missingPageURL)

        do {
            _ = try await importer.importSong(from: missingPageFolder)
            XCTFail("Debió rechazar un archivo Opus al que le falta una página Ogg completa (secuencia no consecutiva)")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(_, let detail) = error else {
                return XCTFail("Error inesperado para Opus sin página: \(error)")
            }
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("secuencia"))
        }

        // 5) Opus truncado en límite exacto de página (todas las páginas con CRC válido pero sin EOS) -> debe rechazarse.
        let noEOSFolder = tempRoot.appendingPathComponent("Opus Sin EOS", isDirectory: true)
        try FileManager.default.createDirectory(at: noEOSFolder, withIntermediateDirectories: true)
        let noEOSURL = noEOSFolder.appendingPathComponent("01_Synth.opus")
        var noEOSData = Data()
        for range in pageRanges.dropLast() {
            noEOSData.append(originalOpusData[range])
        }
        try noEOSData.write(to: noEOSURL)

        do {
            _ = try await importer.importSong(from: noEOSFolder)
            XCTFail("Debió rechazar un archivo Opus sin marca EOS en la última página")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(_, let detail) = error else {
                return XCTFail("Error inesperado para Opus sin EOS: \(error)")
            }
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("EOS"))
        }

        // 6) Opus con un byte dañado en el cuerpo (CRC inválido) -> debe rechazarse.
        let badCRCFolder = tempRoot.appendingPathComponent("Opus CRC Invalido", isDirectory: true)
        try FileManager.default.createDirectory(at: badCRCFolder, withIntermediateDirectories: true)
        let badCRCURL = badCRCFolder.appendingPathComponent("01_Synth.opus")
        var badCRCData = originalOpusData
        let flipOffset = pageRanges[2].upperBound - 1
        badCRCData[flipOffset] ^= 0xFF
        try badCRCData.write(to: badCRCURL)

        do {
            _ = try await importer.importSong(from: badCRCFolder)
            XCTFail("Debió rechazar un archivo Opus con CRC de página inválido")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(_, let detail) = error else {
                return XCTFail("Error inesperado para Opus con CRC inválido: \(error)")
            }
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("CRC"))
        }

        // Solo debe existir la canción sana en biblioteca.
        XCTAssertEqual(library.allSongs().count, 1)
    }

    // MARK: - Corrección 2: Punto 5 (M4A HE-AAC sano aceptado y truncado rechazado)

    func testHEAACM4AValidImportsAndTruncatedIsRejected() async throws {
        // 1) HE-AAC sano a 48 kHz y a 44.1 kHz (creados con `afconvert -f m4af -d aach`) -> deben aceptarse.
        let validFolder = tempRoot.appendingPathComponent("M4A HE-AAC Sanos", isDirectory: true)
        try FileManager.default.createDirectory(at: validFolder, withIntermediateDirectories: true)
        let he48URL = validFolder.appendingPathComponent("01_Pads_48k.m4a")
        let he441URL = validFolder.appendingPathComponent("02_Keys_441k.m4a")
        try TestAudioFixtures.writeHEAACM4A(to: he48URL, sampleRate: 48_000, channels: 2, frameCount: 144_000)
        try TestAudioFixtures.writeHEAACM4A(to: he441URL, sampleRate: 44_100, channels: 2, frameCount: 132_300)

        let song = try await importer.importSong(from: validFolder)
        XCTAssertEqual(song.tracks.count, 2)
        for track in song.tracks {
            XCTAssertEqual(track.originalFormat, .m4a)
            XCTAssertLessThanOrEqual(abs(track.originalFrameCountAt48k - 144_000), 128)
        }

        // 2) HE-AAC truncado a la mitad -> debe rechazarse.
        let truncatedFolder = tempRoot.appendingPathComponent("M4A HE-AAC Truncado", isDirectory: true)
        try FileManager.default.createDirectory(at: truncatedFolder, withIntermediateDirectories: true)
        let truncatedURL = truncatedFolder.appendingPathComponent("01_Pads_Truncado.m4a")
        try FileManager.default.copyItem(at: he48URL, to: truncatedURL)
        let fullSize = try Data(contentsOf: truncatedURL).count
        try TestAudioFixtures.truncateFile(at: truncatedURL, toByteCount: fullSize / 2)

        do {
            _ = try await importer.importSong(from: truncatedFolder)
            XCTFail("Debió rechazar un M4A HE-AAC truncado")
        } catch let error as SequenceCoreError {
            guard case .corruptOrUnreadableAudioFile(let fileName, _) = error else {
                return XCTFail("Error inesperado para HE-AAC truncado: \(error)")
            }
            XCTAssertEqual(fileName, "01_Pads_Truncado.m4a")
        }

        // Solo la canción sana quedó en biblioteca.
        XCTAssertEqual(library.allSongs().count, 1)
    }

    // MARK: - Utilidades privadas de prueba

    private func peakIndex(in samples: [Float], around center: Int, radius: Int) -> Int {
        let lo = max(0, center - radius)
        let hi = min(samples.count, center + radius)
        var bestIdx = lo
        var bestVal: Float = -1
        for i in lo..<hi {
            let v = abs(samples[i])
            if v > bestVal {
                bestVal = v
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func oggPageRanges(in data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var offset = 0
        while offset + 27 <= data.count {
            let segCount = Int(data[offset + 26])
            guard offset + 27 + segCount <= data.count else { break }
            var bodyLen = 0
            for i in 0..<segCount {
                bodyLen += Int(data[offset + 27 + i])
            }
            let end = offset + 27 + segCount + bodyLen
            guard end <= data.count else { break }
            ranges.append(offset..<end)
            offset = end
        }
        return ranges
    }
}
