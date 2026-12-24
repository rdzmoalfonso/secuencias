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
}
