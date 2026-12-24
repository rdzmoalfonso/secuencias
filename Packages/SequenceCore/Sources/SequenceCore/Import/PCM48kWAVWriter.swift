import Darwin
import Foundation

/// Escritor incremental (streaming) de archivos WAV PCM lineal IEEE Float de 32 bits a 48 kHz.
/// Escribe por bloques pequeños sin cargar pistas completas en memoria RAM y permite añadir silencio al final.
final class PCM48kWAVWriter {
    static let headerSize = 58
    private static let sampleRate: UInt32 = UInt32(LibraryAudioFormat.sampleRateInt)
    private static let bitsPerSample: UInt16 = 32
    private static let bytesPerSample: Int = 4
    private static let maxWAVDataBytes: UInt64 = UInt64(UInt32.max) - 64

    let url: URL
    let channelCount: Int
    private var fileHandle: FileHandle?
    private(set) var framesWritten: Int64 = 0

    init(url: URL, channelCount: Int) throws {
        guard channelCount >= 1 && channelCount <= 2 else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "Número de canales no soportado (\(channelCount))."
            )
        }
        self.url = url
        self.channelCount = channelCount

        let created = FileManager.default.createFile(atPath: url.path, contents: nil)
        guard created else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "No se pudo crear el archivo de salida en la biblioteca."
            )
        }

        let handle = try FileHandle(forUpdating: url)
        self.fileHandle = handle

        let initialHeader = Self.makeHeader(channelCount: channelCount, frameCount: 0)
        try handle.write(contentsOf: initialHeader)
    }

    deinit {
        try? fileHandle?.close()
    }

    /// Escribe un bloque de muestras intercaladas Float32 (little-endian).
    func write(samples: UnsafeBufferPointer<Float>, frameCount: Int) throws {
        guard frameCount > 0 else { return }
        guard let handle = fileHandle else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "El archivo de salida ya fue cerrado."
            )
        }

        let sampleCount = frameCount * channelCount
        guard samples.count >= sampleCount else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "Tamaño de buffer insuficiente al escribir muestras PCM."
            )
        }

        let newTotalFrames = framesWritten + Int64(frameCount)
        let newDataBytes = UInt64(newTotalFrames) * UInt64(channelCount * Self.bytesPerSample)
        guard newDataBytes <= Self.maxWAVDataBytes else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "La pista excede el tamaño máximo permitido para un archivo WAV PCM de 32 bits."
            )
        }

        let byteCount = sampleCount * Self.bytesPerSample
        if let baseAddress = samples.baseAddress {
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress), count: byteCount, deallocator: .none)
            try handle.write(contentsOf: data)
        }
        framesWritten = newTotalFrames
    }

    /// Actualiza la cabecera con el tamaño definitivo, sincroniza en disco y cierra el archivo.
    func finalize() throws {
        guard let handle = fileHandle else { return }
        defer {
            try? handle.close()
            self.fileHandle = nil
        }

        let header = Self.makeHeader(channelCount: channelCount, frameCount: framesWritten)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        fsync(handle.fileDescriptor)
    }

    /// Rellena con silencio al final de un archivo WAV PCM 48 kHz ya escrito, en bloques sin cargar la pista en RAM.
    static func appendSilence(
        to url: URL,
        existingFrameCount: Int64,
        additionalFrames: Int64,
        channelCount: Int,
        chunkFrames: Int = 16_384
    ) throws {
        guard additionalFrames > 0 else { return }

        let totalFrames = existingFrameCount + additionalFrames
        let totalDataBytes = UInt64(totalFrames) * UInt64(channelCount * Self.bytesPerSample)
        guard totalDataBytes <= Self.maxWAVDataBytes else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "La pista rellenada excede el tamaño máximo permitido para un archivo WAV."
            )
        }

        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        try handle.seekToEnd()

        let bytesPerFrame = channelCount * Self.bytesPerSample
        let zeroChunk = Data(count: chunkFrames * bytesPerFrame)
        var remaining = additionalFrames
        while remaining > 0 {
            let framesToWrite = Int(min(remaining, Int64(chunkFrames)))
            if framesToWrite == chunkFrames {
                try handle.write(contentsOf: zeroChunk)
            } else {
                try handle.write(contentsOf: zeroChunk.prefix(framesToWrite * bytesPerFrame))
            }
            remaining -= Int64(framesToWrite)
        }

        let updatedHeader = Self.makeHeader(channelCount: channelCount, frameCount: totalFrames)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: updatedHeader)
        fsync(handle.fileDescriptor)
    }

    // MARK: - Cabecera WAV IEEE Float (formato 3) con chunk `fact`

    private static func makeHeader(channelCount: Int, frameCount: Int64) -> Data {
        let channels = UInt16(channelCount)
        let blockAlign = UInt16(channelCount * Self.bytesPerSample)
        let byteRate = Self.sampleRate * UInt32(blockAlign)
        let clampedFrames = max(0, frameCount)
        let dataSize = UInt32(clampedFrames * Int64(blockAlign))
        let riffSize = UInt32(50) + dataSize // 4 ("WAVE") + 26 (fmt) + 12 (fact) + 8 (data header) + dataSize
        let sampleLength = UInt32(clampedFrames)

        var data = Data()
        data.reserveCapacity(Self.headerSize)

        // RIFF header (12 bytes)
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(&data, riffSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        // fmt chunk (26 bytes: 8 header + 18 body, cbSize = 0)
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(&data, UInt32(18))
        appendLE(&data, UInt16(3)) // WAVE_FORMAT_IEEE_FLOAT
        appendLE(&data, channels)
        appendLE(&data, Self.sampleRate)
        appendLE(&data, byteRate)
        appendLE(&data, blockAlign)
        appendLE(&data, Self.bitsPerSample)
        appendLE(&data, UInt16(0)) // cbSize

        // fact chunk (12 bytes: 8 header + 4 body)
        data.append(contentsOf: [0x66, 0x61, 0x63, 0x74]) // "fact"
        appendLE(&data, UInt32(4))
        appendLE(&data, sampleLength)

        // data chunk header (8 bytes)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(&data, dataSize)

        return data
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
