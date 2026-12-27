import Foundation
import SequenceCore

/// Resumen compacto de picos de forma de onda por canción (unos pocos KB en memoria y disco).
/// Se genera leyendo los archivos PCM 48 kHz por bloques pequeños, sin cargar canciones completas en RAM.
public struct SongWaveformData: Codable, Equatable, Sendable {
    public let songID: UUID
    public let durationFrames: Int64
    public let binCount: Int
    /// Picos normalizados (`0.0...1.0`) de las pistas musicales (sin click ni guía).
    public let musicalPeaks: [Float]
    /// Picos normalizados (`0.0...1.0`) de señales de dirección (click y guía).
    public let cuePeaks: [Float]

    public init(
        songID: UUID,
        durationFrames: Int64,
        musicalPeaks: [Float],
        cuePeaks: [Float]
    ) {
        self.songID = songID
        self.durationFrames = durationFrames
        self.binCount = max(musicalPeaks.count, cuePeaks.count)
        self.musicalPeaks = musicalPeaks
        self.cuePeaks = cuePeaks
    }
}

/// Generador y caché en disco de formas de onda compuestas con lectura en streaming de bajo consumo de RAM.
public final class WaveformGenerator: Sendable {
    /// Resolución objetivo de la forma de onda de detalle (~20 ms por barra) al hacer zoom en modo edición.
    public static let detailBinDurationSeconds: TimeInterval = 0.020
    /// Tope superior de barras para la forma de onda de detalle.
    public static let maxDetailBinCount: Int = 60_000

    private let cacheDirectoryURL: URL
    private let defaultBinCount: Int
    private let chunkFrameCapacity: Int

    public init(
        workspaceRootURL: URL,
        binCount: Int = 420,
        chunkFrameCapacity: Int = 16_384
    ) {
        self.cacheDirectoryURL = workspaceRootURL.appendingPathComponent("Waveforms", isDirectory: true)
        self.defaultBinCount = max(64, min(2_048, binCount))
        self.chunkFrameCapacity = max(1_024, chunkFrameCapacity)
    }

    /// Caché estándar de 420 barras (formato y nombre compatibles con versiones anteriores).
    public func cacheFileURL(for songID: UUID) -> URL {
        cacheDirectoryURL.appendingPathComponent("\(songID.uuidString).json")
    }

    /// Caché separada de picos de detalle (~20 ms por barra, usada solo con zoom).
    public func detailCacheFileURL(for songID: UUID) -> URL {
        cacheDirectoryURL.appendingPathComponent("\(songID.uuidString).detail.json")
    }

    /// Cantidad de barras de detalle (~20 ms por barra, acotada entre el resumen estándar y 60 000 barras).
    public func detailBinCount(for song: Song) -> Int {
        Self.detailBinCount(
            durationFrames: song.durationFrames,
            sampleRate: song.sampleRate,
            minimumBins: defaultBinCount
        )
    }

    /// Calcula la cantidad de barras de detalle (~20 ms por barra, máximo 60 000 barras).
    public static func detailBinCount(
        durationFrames: Int64,
        sampleRate: Double,
        minimumBins: Int = 420
    ) -> Int {
        let safeMin = max(1, min(maxDetailBinCount, minimumBins))
        guard durationFrames > 0, sampleRate.isFinite, sampleRate > 0 else {
            return safeMin
        }
        let durationSeconds = Double(durationFrames) / sampleRate
        let target = Int((durationSeconds / detailBinDurationSeconds).rounded(.up))
        return max(safeMin, min(maxDetailBinCount, target))
    }

    /// Carga la forma de onda desde caché si coincide con la canción, o la calcula en streaming fuera del hilo principal.
    public func loadOrGenerate(
        for song: Song,
        library: LibraryStore
    ) async -> SongWaveformData {
        await Task.detached(priority: .utility) { [cacheDirectoryURL, defaultBinCount, chunkFrameCapacity] in
            let cacheURL = cacheDirectoryURL.appendingPathComponent("\(song.id.uuidString).json")
            if let data = try? Data(contentsOf: cacheURL),
               let cached = try? JSONDecoder().decode(SongWaveformData.self, from: data),
               cached.songID == song.id,
               cached.durationFrames == song.durationFrames,
               cached.binCount == defaultBinCount {
                return cached
            }

            let computed = Self.computeStreaming(
                song: song,
                audioURLResolver: { library.audioURL(for: $0) },
                binCount: defaultBinCount,
                chunkFrameCapacity: chunkFrameCapacity
            )

            try? FileManager.default.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(computed) {
                let tempURL = cacheDirectoryURL.appendingPathComponent(".\(song.id.uuidString).tmp")
                if (try? encoded.write(to: tempURL)) != nil {
                    _ = try? FileManager.default.replaceItemAt(cacheURL, withItemAt: tempURL)
                }
            }

            return computed
        }.value
    }

    /// Carga o genera picos de detalle (~20 ms por barra, hasta 60 000 barras) en caché separada (`<id>.detail.json`).
    /// Reutiliza `computeStreaming`, comprueba cancelación en cada bloque y nunca guarda resultados parciales.
    public func loadOrGenerateDetail(
        for song: Song,
        library: LibraryStore,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) async -> SongWaveformData? {
        let targetBins = detailBinCount(for: song)
        let cacheURL = detailCacheFileURL(for: song.id)
        let cacheDir = cacheDirectoryURL
        let chunkCapacity = chunkFrameCapacity

        let worker = Task.detached(priority: .utility) { () -> SongWaveformData? in
            let isCancelled: () -> Bool = {
                Task.isCancelled || (shouldCancel?() ?? false)
            }
            guard !isCancelled() else { return nil }

            if let data = try? Data(contentsOf: cacheURL),
               let cached = try? JSONDecoder().decode(SongWaveformData.self, from: data),
               cached.songID == song.id,
               cached.durationFrames == song.durationFrames,
               cached.binCount == targetBins {
                return isCancelled() ? nil : cached
            }

            guard !isCancelled() else { return nil }

            guard let computed = Self.computeStreamingCancellable(
                song: song,
                audioURLResolver: { library.audioURL(for: $0) },
                binCount: targetBins,
                chunkFrameCapacity: chunkCapacity,
                shouldCancel: isCancelled
            ) else {
                return nil
            }

            guard !isCancelled() else { return nil }

            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(computed) {
                guard !isCancelled() else { return nil }
                let tempURL = cacheDir.appendingPathComponent(".\(song.id.uuidString).detail.\(UUID().uuidString).tmp")
                if (try? encoded.write(to: tempURL)) != nil {
                    if isCancelled() {
                        try? FileManager.default.removeItem(at: tempURL)
                        return nil
                    }
                    _ = try? FileManager.default.replaceItemAt(cacheURL, withItemAt: tempURL)
                    if FileManager.default.fileExists(atPath: tempURL.path) {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                }
            }

            return isCancelled() ? nil : computed
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Elimina la caché de forma de onda (resumen de 420 barras y caché separada de detalle) de una canción borrada.
    public func removeCache(for songID: UUID) {
        try? FileManager.default.removeItem(at: cacheFileURL(for: songID))
        try? FileManager.default.removeItem(at: detailCacheFileURL(for: songID))
    }

    /// Calcula picos por bloques sin cargar ninguna pista completa en memoria.
    public static func computeStreaming(
        song: Song,
        audioURLResolver: (Track) -> URL,
        binCount: Int = 420,
        chunkFrameCapacity: Int = 16_384
    ) -> SongWaveformData {
        let bins = max(1, binCount)
        return computeStreamingCancellable(
            song: song,
            audioURLResolver: audioURLResolver,
            binCount: bins,
            chunkFrameCapacity: chunkFrameCapacity,
            shouldCancel: { false }
        ) ?? SongWaveformData(
            songID: song.id,
            durationFrames: song.durationFrames,
            musicalPeaks: Array(repeating: 0, count: bins),
            cuePeaks: Array(repeating: 0, count: bins)
        )
    }

    /// Calcula picos por bloques comprobando `shouldCancel` (y `Task.isCancelled`) en cada pista y bloque.
    /// Si se cancela, devuelve `nil` de inmediato sin devolver datos parciales.
    public static func computeStreamingCancellable(
        song: Song,
        audioURLResolver: (Track) -> URL,
        binCount: Int = 420,
        chunkFrameCapacity: Int = 16_384,
        shouldCancel: () -> Bool
    ) -> SongWaveformData? {
        if shouldCancel() || Task.isCancelled {
            return nil
        }

        let bins = max(1, binCount)
        guard song.durationFrames > 0, !song.tracks.isEmpty else {
            return SongWaveformData(
                songID: song.id,
                durationFrames: song.durationFrames,
                musicalPeaks: Array(repeating: 0, count: bins),
                cuePeaks: Array(repeating: 0, count: bins)
            )
        }

        var musicalBins = Array(repeating: Float(0), count: bins)
        var cueBins = Array(repeating: Float(0), count: bins)
        let totalFrames = Double(song.durationFrames)
        let framesPerBin = totalFrames / Double(bins)
        let sampleStride = framesPerBin >= 16.0 ? 4 : 1

        for track in song.tracks {
            if shouldCancel() || Task.isCancelled {
                return nil
            }

            let isCue = track.category.isCueSignal || track.busID == .click || track.busID == .guide
            let fileURL = audioURLResolver(track)
            guard let wavInfo = Self.parseFloat32WAVHeader(at: fileURL) else {
                continue
            }

            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                continue
            }
            defer { try? handle.close() }

            do {
                try handle.seek(toOffset: UInt64(wavInfo.dataOffset))
            } catch {
                continue
            }

            let channels = max(1, wavInfo.channelCount)
            let bytesPerFrame = channels * MemoryLayout<Float>.size
            let trackTotalFrames = min(song.durationFrames, Int64(wavInfo.dataByteSize / bytesPerFrame))
            var frameCursor: Int64 = 0

            while frameCursor < trackTotalFrames {
                if shouldCancel() || Task.isCancelled {
                    return nil
                }

                let remaining = Int(trackTotalFrames - frameCursor)
                let framesToRead = min(chunkFrameCapacity, remaining)
                let byteCount = framesToRead * bytesPerFrame

                guard let chunkData = try? handle.read(upToCount: byteCount), !chunkData.isEmpty else {
                    break
                }

                if shouldCancel() || Task.isCancelled {
                    return nil
                }

                let actualFrames = chunkData.count / bytesPerFrame
                guard actualFrames > 0 else { break }

                chunkData.withUnsafeBytes { rawBuffer in
                    let floats = rawBuffer.bindMemory(to: Float.self)
                    // Submuestrear dentro de cada bin para máxima velocidad manteniendo picos fieles.
                    var localFrame = 0
                    while localFrame < actualFrames {
                        let globalFrame = frameCursor + Int64(localFrame)
                        let binIndex = min(bins - 1, max(0, Int((Double(globalFrame) / totalFrames) * Double(bins))))

                        var peak: Float = 0
                        let baseSample = localFrame * channels
                        for ch in 0..<channels {
                            let idx = baseSample + ch
                            if idx < floats.count {
                                let v = abs(floats[idx])
                                if v.isFinite && v > peak {
                                    peak = v
                                }
                            }
                        }

                        if isCue {
                            if peak > cueBins[binIndex] {
                                cueBins[binIndex] = peak
                            }
                        } else {
                            if peak > musicalBins[binIndex] {
                                musicalBins[binIndex] = peak
                            }
                        }

                        // Avanzar de 4 en 4 muestras (~0.08 ms a 48 kHz): ultra rápido y visualmente idéntico.
                        localFrame += sampleStride
                    }
                }

                frameCursor += Int64(actualFrames)
            }
        }

        if shouldCancel() || Task.isCancelled {
            return nil
        }

        // Normalización suave para que canciones más tranquilas sigan siendo legibles.
        let maxMusical = musicalBins.max() ?? 0
        if maxMusical > 0.001 {
            let scale = 1.0 / max(maxMusical, 0.25)
            for i in musicalBins.indices {
                musicalBins[i] = min(1.0, musicalBins[i] * scale)
            }
        }

        let maxCue = cueBins.max() ?? 0
        if maxCue > 0.001 {
            let scale = 1.0 / max(maxCue, 0.25)
            for i in cueBins.indices {
                cueBins[i] = min(1.0, cueBins[i] * scale)
            }
        }

        return SongWaveformData(
            songID: song.id,
            durationFrames: song.durationFrames,
            musicalPeaks: musicalBins,
            cuePeaks: cueBins
        )
    }

    // MARK: - Parser ligero de cabecera WAV IEEE Float32 (sin cargar el archivo completo)

    private struct WAVHeaderInfo {
        let channelCount: Int
        let dataOffset: Int
        let dataByteSize: Int
    }

    private static func parseFloat32WAVHeader(at url: URL) -> WAVHeaderInfo? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: 4_096), header.count >= 44 else {
            return nil
        }

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(header[offset]) | (UInt16(header[offset + 1]) << 8)
        }

        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(header[offset])
                | (UInt32(header[offset + 1]) << 8)
                | (UInt32(header[offset + 2]) << 16)
                | (UInt32(header[offset + 3]) << 24)
        }

        func fourCC(_ offset: Int) -> String {
            String(decoding: header[offset..<(offset + 4)], as: UTF8.self)
        }

        guard fourCC(0) == "RIFF", fourCC(8) == "WAVE" else { return nil }

        var offset = 12
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var bitsPerSample: UInt16 = 0
        var dataOffset: Int?
        var dataSize: Int?

        while offset + 8 <= header.count {
            let chunkID = fourCC(offset)
            let chunkSize = Int(readUInt32LE(offset + 4))
            let payloadStart = offset + 8

            if chunkID == "fmt " && payloadStart + 16 <= header.count {
                audioFormat = readUInt16LE(payloadStart)
                channels = readUInt16LE(payloadStart + 2)
                bitsPerSample = readUInt16LE(payloadStart + 14)
            } else if chunkID == "data" {
                dataOffset = payloadStart
                dataSize = chunkSize
                break
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            offset = payloadStart + paddedSize
            if paddedSize < 0 { break }
        }

        // 3 = IEEE Float PCM de 32 bits (formato interno de SequenceCore).
        guard audioFormat == 3, bitsPerSample == 32, channels >= 1,
              let resolvedDataOffset = dataOffset, let resolvedDataSize = dataSize else {
            return nil
        }

        return WAVHeaderInfo(
            channelCount: Int(channels),
            dataOffset: resolvedDataOffset,
            dataByteSize: resolvedDataSize
        )
    }
}
