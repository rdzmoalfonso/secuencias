import Foundation

/// Progreso reportado durante la importación de una canción.
public struct ImportProgress: Equatable, Sendable {
    public let songTitle: String
    public let currentFileName: String
    public let completedTracks: Int
    public let totalTracks: Int
    public let phase: Phase

    public enum Phase: String, Equatable, Sendable {
        case converting
        case paddingSilence
        case saving
    }

    public init(
        songTitle: String,
        currentFileName: String,
        completedTracks: Int,
        totalTracks: Int,
        phase: Phase
    ) {
        self.songTitle = songTitle
        self.currentFileName = currentFileName
        self.completedTracks = completedTracks
        self.totalTracks = totalTracks
        self.phase = phase
    }
}

/// Resultado individual al importar un lote de carpetas de canciones (A6).
public enum BatchSongImportOutcome: Sendable {
    case success(folderURL: URL, song: Song)
    case failure(folderURL: URL, error: SequenceCoreError)
}

/// Importa carpetas de pistas a la biblioteca local convirtiendo en streaming a PCM de 48 kHz (R1).
/// Nunca modifica los archivos originales y garantiza que una canción con errores no quede incompleta.
public final class SongImporter: Sendable {
    private let library: LibraryStore
    private let classifier: TrackClassifier
    private let decoder: StreamingAudioDecoder

    private static let ignoredFileNames: Set<String> = [
        ".ds_store",
        "thumbs.db",
        "desktop.ini"
    ]

    public init(
        library: LibraryStore,
        classifier: TrackClassifier = TrackClassifier(),
        chunkFrameCapacity: Int = 16_384
    ) {
        self.library = library
        self.classifier = classifier
        self.decoder = StreamingAudioDecoder(chunkFrameCapacity: chunkFrameCapacity)
    }

    /// Importa una carpeta donde cada archivo es una pista de la canción.
    /// - Parameters:
    ///   - folderURL: Carpeta con las pistas de audio originales (nunca se modifica).
    ///   - title: Título opcional de la canción; por defecto usa el nombre de la carpeta.
    ///   - onProgress: Callback opcional de progreso por pista.
    /// - Returns: La canción importada y persistida en la biblioteca local.
    @discardableResult
    public func importSong(
        from folderURL: URL,
        title: String? = nil,
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async throws -> Song {
        try await Task.detached(priority: .userInitiated) { [library, classifier, decoder] in
            try Self.performImport(
                from: folderURL,
                title: title,
                library: library,
                classifier: classifier,
                decoder: decoder,
                onProgress: onProgress
            )
        }.value
    }

    /// Importa varias carpetas de canciones de forma independiente.
    /// Un archivo dañado o no compatible en una carpeta se informa en su resultado y no afecta a las demás canciones (A6).
    public func importSongs(
        from folderURLs: [URL],
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async -> [BatchSongImportOutcome] {
        var outcomes: [BatchSongImportOutcome] = []
        outcomes.reserveCapacity(folderURLs.count)

        for folderURL in folderURLs {
            do {
                let song = try await importSong(from: folderURL, onProgress: onProgress)
                outcomes.append(.success(folderURL: folderURL, song: song))
            } catch let error as SequenceCoreError {
                outcomes.append(.failure(folderURL: folderURL, error: error))
            } catch {
                outcomes.append(
                    .failure(
                        folderURL: folderURL,
                        error: .persistenceFailed(error.localizedDescription)
                    )
                )
            }
        }

        return outcomes
    }

    // MARK: - Implementación síncrona de importación en hilo de trabajo

    private static func performImport(
        from folderURL: URL,
        title: String?,
        library: LibraryStore,
        classifier: TrackClassifier,
        decoder: StreamingAudioDecoder,
        onProgress: (@Sendable (ImportProgress) -> Void)?
    ) throws -> Song {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folderURL.path, isDirectory: &isDirectory) else {
            throw SequenceCoreError.folderNotFound(folderURL.path)
        }
        guard isDirectory.boolValue else {
            throw SequenceCoreError.notADirectory(folderURL.path)
        }

        let folderName = folderURL.lastPathComponent
        let resolvedTitle = (title ?? folderName).trimmingCharacters(in: .whitespacesAndNewlines)
        let songTitle = resolvedTitle.isEmpty ? folderName : resolvedTitle

        // Descubrir archivos regulares en la carpeta (ignorando archivos ocultos/metadatos del SO y subcarpetas).
        let rawContents: [URL]
        do {
            rawContents = try fileManager.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SequenceCoreError.persistenceFailed("No se pudo leer la carpeta «\(folderName)»: \(error.localizedDescription)")
        }

        let candidateFiles = rawContents
            .filter { url in
                let name = url.lastPathComponent
                if name.hasPrefix(".") || Self.ignoredFileNames.contains(name.lowercased()) {
                    return false
                }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    return false
                }
                return values?.isRegularFile ?? true
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }

        guard !candidateFiles.isEmpty else {
            throw SequenceCoreError.emptySongFolder(folderName)
        }

        // Verificar que todos los archivos tengan un formato candidato antes de iniciar conversión.
        // Nunca importar una canción incompleta en silencio (R1 / A6).
        var validatedInputs: [(url: URL, format: AudioFileFormat)] = []
        validatedInputs.reserveCapacity(candidateFiles.count)

        for fileURL in candidateFiles {
            let ext = fileURL.pathExtension
            guard let format = AudioFileFormat.from(fileExtension: ext) else {
                throw SequenceCoreError.unsupportedFileFormat(
                    fileName: fileURL.lastPathComponent,
                    fileExtension: ext
                )
            }
            validatedInputs.append((url: fileURL, format: format))
        }

        // Preparar carpeta temporal (staging) dentro de la biblioteca para compromiso atómico.
        let songID = UUID()
        let stagingDirectory = library.stagingRootURL.appendingPathComponent(songID.uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            throw SequenceCoreError.persistenceFailed("No se pudo crear directorio temporal de importación: \(error.localizedDescription)")
        }

        var committedToFinalLocation = false
        let finalSongDirectory = library.songDirectoryURL(for: songID)

        defer {
            if !committedToFinalLocation {
                try? fileManager.removeItem(at: stagingDirectory)
            }
        }

        struct StagedTrack {
            let id: UUID
            let name: String
            let originalFileName: String
            let originalFormat: AudioFileFormat
            let category: TrackCategory
            let stagedURL: URL
            let channelCount: Int
            let originalFrameCountAt48k: Int64
        }

        var stagedTracks: [StagedTrack] = []
        stagedTracks.reserveCapacity(validatedInputs.count)

        // Fase 1: Conversión en streaming a PCM de 48 kHz por archivo.
        for (index, input) in validatedInputs.enumerated() {
            try Task.checkCancellation()

            let fileName = input.url.lastPathComponent
            onProgress?(
                ImportProgress(
                    songTitle: songTitle,
                    currentFileName: fileName,
                    completedTracks: index,
                    totalTracks: validatedInputs.count,
                    phase: .converting
                )
            )

            let trackID = UUID()
            let outputFileName = "\(trackID.uuidString).\(LibraryAudioFormat.convertedFileExtension)"
            let stagedTrackURL = stagingDirectory.appendingPathComponent(outputFileName)

            let decoded = try decoder.convertToPCM48k(
                sourceURL: input.url,
                sourceFormat: input.format,
                destinationURL: stagedTrackURL,
                checkCancellation: { try Task.checkCancellation() }
            )

            let trackName = input.url.deletingPathExtension().lastPathComponent
            let category = classifier.classify(fileName: fileName)

            stagedTracks.append(
                StagedTrack(
                    id: trackID,
                    name: trackName,
                    originalFileName: fileName,
                    originalFormat: input.format,
                    category: category,
                    stagedURL: stagedTrackURL,
                    channelCount: decoded.channelCount,
                    originalFrameCountAt48k: decoded.frameCount
                )
            )
        }

        // Fase 2: Alinear al inicio y rellenar con silencio al final las pistas más cortas (R1).
        guard let maxFrameCount = stagedTracks.map(\.originalFrameCountAt48k).max(), maxFrameCount > 0 else {
            throw SequenceCoreError.emptySongFolder(folderName)
        }

        for (index, staged) in stagedTracks.enumerated() {
            try Task.checkCancellation()
            let missingFrames = maxFrameCount - staged.originalFrameCountAt48k
            if missingFrames > 0 {
                onProgress?(
                    ImportProgress(
                        songTitle: songTitle,
                        currentFileName: staged.originalFileName,
                        completedTracks: index,
                        totalTracks: stagedTracks.count,
                        phase: .paddingSilence
                    )
                )
                try PCM48kWAVWriter.appendSilence(
                    to: staged.stagedURL,
                    existingFrameCount: staged.originalFrameCountAt48k,
                    additionalFrames: missingFrames,
                    channelCount: staged.channelCount
                )
            }
        }

        // Fase 3: Mover carpeta convertida a su ubicación definitiva y registrar atómicamente en biblioteca.
        onProgress?(
            ImportProgress(
                songTitle: songTitle,
                currentFileName: "",
                completedTracks: stagedTracks.count,
                totalTracks: stagedTracks.count,
                phase: .saving
            )
        )

        do {
            try fileManager.createDirectory(at: library.songsRootURL, withIntermediateDirectories: true)
            try fileManager.moveItem(at: stagingDirectory, to: finalSongDirectory)
            committedToFinalLocation = true
        } catch {
            throw SequenceCoreError.persistenceFailed("No se pudo mover la canción importada a la biblioteca: \(error.localizedDescription)")
        }

        let tracks: [Track] = stagedTracks.map { staged in
            let relativePath = "Songs/\(songID.uuidString)/\(staged.id.uuidString).\(LibraryAudioFormat.convertedFileExtension)"
            return Track(
                id: staged.id,
                name: staged.name,
                originalFileName: staged.originalFileName,
                originalFormat: staged.originalFormat,
                relativeAudioPath: relativePath,
                category: staged.category,
                busID: staged.category.defaultBusID,
                channelCount: staged.channelCount,
                sampleRate: LibraryAudioFormat.sampleRate,
                frameCount: maxFrameCount,
                originalFrameCountAt48k: staged.originalFrameCountAt48k
            )
        }

        let now = Date()
        let song = Song(
            id: songID,
            title: songTitle,
            sourceFolderName: folderName,
            tempoBPM: nil,
            timeSignature: .common,
            musicalKey: nil,
            sampleRate: LibraryAudioFormat.sampleRate,
            durationFrames: maxFrameCount,
            trimStartFrame: 0,
            trimEndFrame: maxFrameCount,
            tracks: tracks,
            createdAt: now,
            updatedAt: now
        )

        do {
            try library.addSong(song)
        } catch {
            // Si falló persistir el índice, eliminar los archivos recién movidos para no dejar huérfanos.
            try? fileManager.removeItem(at: finalSongDirectory)
            throw error
        }

        return song
    }
}
