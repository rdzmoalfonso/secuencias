import AudioToolbox
import AVFoundation
import CryptoKit
import Foundation
import XCTest

/// Utilidades para generar audio sintético en pruebas automáticas (sin usar material externo).
enum TestAudioFixtures {
    static func makeTemporaryDirectory(prefix: String = "SequenceCoreTests") throws -> URL {
        let rootTemp: URL
        if let envTmp = ProcessInfo.processInfo.environment["TMPDIR"], !envTmp.isEmpty {
            rootTemp = URL(fileURLWithPath: envTmp, isDirectory: true)
        } else {
            rootTemp = FileManager.default.temporaryDirectory
        }
        let base = rootTemp.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Genera un archivo WAV PCM lineal Float32 con tono sinusoidal o impulso en la muestra inicial.
    static func writeWAV(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 440.0,
        amplitude: Float = 0.25
    ) throws {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = makeSineBuffer(
            format: format,
            frameCount: frameCount,
            frequency: frequency,
            amplitude: amplitude
        )
        try file.write(from: buffer)
    }

    /// Genera un archivo AIFF PCM de 16 bits.
    static func writeAIFF(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 523.25
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: true,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = makeSineBuffer(format: processingFormat, frameCount: frameCount, frequency: frequency, amplitude: 0.2)
        try file.write(from: buffer)
    }

    /// Genera un archivo M4A (AAC) usando Core Audio / AVFoundation.
    static func writeM4A(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 330.0
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000
        ]
        let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = makeSineBuffer(format: processingFormat, frameCount: frameCount, frequency: frequency, amplitude: 0.2)
        try file.write(from: buffer)
    }

    /// Genera un archivo FLAC usando Core Audio / AVFoundation.
    static func writeFLAC(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 660.0
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels
        ]
        let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = makeSineBuffer(format: processingFormat, frameCount: frameCount, frequency: frequency, amplitude: 0.2)
        try file.write(from: buffer)
    }

    /// Genera un archivo WAV PCM lineal de 16 bits con opción de añadir bloques extra después de `data`,
    /// usar `WAVE_FORMAT_EXTENSIBLE`, usar contenedor `RF64`/`BW64` o tamaños de streaming (`0` o `0xFFFFFFFF`).
    static func writeCustomPCM16WAV(
        to url: URL,
        sampleRate: Int = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 440.0,
        useExtensibleFormat: Bool = false,
        containerMagic: String = "RIFF",
        streamingDataSizeOverride: UInt32? = nil,
        appendExtraChunksAfterData: Bool = false
    ) throws {
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = 2
        let blockAlign = UInt16(channels * bytesPerSample)
        let byteRate = UInt32(sampleRate) * UInt32(blockAlign)
        let pcmDataSize = frameCount * Int(blockAlign)

        var pcmBytes = Data(count: pcmDataSize)
        let twoPiF = 2.0 * Double.pi * frequency
        pcmBytes.withUnsafeMutableBytes { raw in
            guard let samples = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for frame in 0..<frameCount {
                let sample = Int16(sin(twoPiF * Double(frame) / Double(sampleRate)) * 8_000.0).littleEndian
                for ch in 0..<channels {
                    samples[frame * channels + ch] = sample
                }
            }
        }

        // Construir chunk `fmt `
        var fmtChunk = Data()
        fmtChunk.append(contentsOf: "fmt ".utf8)
        if useExtensibleFormat {
            appendLE(&fmtChunk, UInt32(40))
            appendLE(&fmtChunk, UInt16(0xFFFE)) // WAVE_FORMAT_EXTENSIBLE
            appendLE(&fmtChunk, UInt16(channels))
            appendLE(&fmtChunk, UInt32(sampleRate))
            appendLE(&fmtChunk, byteRate)
            appendLE(&fmtChunk, blockAlign)
            appendLE(&fmtChunk, bitsPerSample)
            appendLE(&fmtChunk, UInt16(22)) // cbSize
            appendLE(&fmtChunk, bitsPerSample) // wValidBitsPerSample
            let channelMask: UInt32 = (channels == 1) ? 0x0000_0004 : 0x0000_0003
            appendLE(&fmtChunk, channelMask)
            // KSDATAFORMAT_SUBTYPE_PCM
            fmtChunk.append(contentsOf: [
                0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
                0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71
            ])
        } else {
            appendLE(&fmtChunk, UInt32(16))
            appendLE(&fmtChunk, UInt16(1)) // WAVE_FORMAT_PCM
            appendLE(&fmtChunk, UInt16(channels))
            appendLE(&fmtChunk, UInt32(sampleRate))
            appendLE(&fmtChunk, byteRate)
            appendLE(&fmtChunk, blockAlign)
            appendLE(&fmtChunk, bitsPerSample)
        }

        var extraTail = Data()
        if appendExtraChunksAfterData {
            // Bloque LIST/INFO y bloque JUNK después de `data`.
            let infoPayload = Data("INFOINAM\u{08}\u{00}\u{00}\u{00}Prueba\u{00}\u{00}".utf8)
            extraTail.append(contentsOf: "LIST".utf8)
            appendLE(&extraTail, UInt32(infoPayload.count))
            extraTail.append(infoPayload)
            extraTail.append(contentsOf: "JUNK".utf8)
            appendLE(&extraTail, UInt32(16))
            extraTail.append(Data(count: 16))
        }

        let isRF64 = (containerMagic == "RF64" || containerMagic == "BW64")
        var body = Data()
        body.append(contentsOf: "WAVE".utf8)

        if isRF64 {
            // Bloque ds64 (8 + 28 = 36 bytes)
            let totalRiff64 = UInt64(4 + 36 + fmtChunk.count + 8 + pcmBytes.count + extraTail.count)
            body.append(contentsOf: "ds64".utf8)
            appendLE(&body, UInt32(28))
            appendLE(&body, totalRiff64)
            appendLE(&body, UInt64(pcmBytes.count))
            appendLE(&body, UInt64(frameCount))
            appendLE(&body, UInt32(0)) // tableLength
        }

        body.append(fmtChunk)
        body.append(contentsOf: "data".utf8)
        if isRF64 {
            appendLE(&body, UInt32(0xFFFF_FFFF))
        } else if let overrideSize = streamingDataSizeOverride {
            appendLE(&body, overrideSize)
        } else {
            appendLE(&body, UInt32(pcmBytes.count))
        }
        body.append(pcmBytes)
        body.append(extraTail)

        var fileData = Data()
        fileData.append(contentsOf: containerMagic.utf8)
        if isRF64 {
            appendLE(&fileData, UInt32(0xFFFF_FFFF))
        } else if let overrideSize = streamingDataSizeOverride {
            appendLE(&fileData, overrideSize)
        } else {
            appendLE(&fileData, UInt32(body.count))
        }
        fileData.append(body)

        try fileData.write(to: url)
    }

    /// Genera un archivo WAV multicanal (p. ej. 4 canales) con señal exclusivamente en un canal específico.
    static func writeMultichannelWAVWithSignalOnSingleChannel(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 4,
        activeChannelIndex: Int = 3,
        frameCount: Int = 22_050,
        frequency: Double = 440.0
    ) throws {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let twoPiF = 2.0 * Double.pi * frequency
        for ch in 0..<channels {
            guard let ptr = buffer.floatChannelData?[ch] else { continue }
            for frame in 0..<frameCount {
                if ch == activeChannelIndex {
                    ptr[frame] = Float(sin(twoPiF * Double(frame) / sampleRate)) * 0.5
                } else {
                    ptr[frame] = 0.0
                }
            }
        }
        try file.write(from: buffer)
    }

    /// Genera un archivo MP3 válido (MPEG-1 Layer III, 44.1 kHz, 128 kbps, estéreo) en Swift puro.
    /// Cada trama MPEG-1 Layer III contiene 1152 muestras a 44.1 kHz (~26.1 ms) y mide 417 bytes.
    static func writeValidMP3(
        to url: URL,
        mp3FrameCount: Int = 12,
        includeInfoHeader: Bool = false
    ) throws {
        let frameSize = 417
        var frame = Data(count: frameSize)
        // Cabecera MPEG-1 Layer III, sin CRC, 128 kbps, 44100 Hz, padding=0, estéreo.
        frame[0] = 0xFF
        frame[1] = 0xFB
        frame[2] = 0x90
        frame[3] = 0x00

        var data = Data(capacity: frameSize * (mp3FrameCount + (includeInfoHeader ? 1 : 0)))
        if includeInfoHeader {
            var infoFrame = frame
            let xingOffset = 4 + 32 // MPEG-1 stereo side info = 32 bytes
            infoFrame.replaceSubrange(xingOffset..<(xingOffset + 4), with: "Info".utf8)
            var flags = UInt32(0x03).bigEndian // frames + bytes
            withUnsafeBytes(of: &flags) { infoFrame.replaceSubrange((xingOffset + 4)..<(xingOffset + 8), with: $0) }
            var framesBE = UInt32(mp3FrameCount).bigEndian
            withUnsafeBytes(of: &framesBE) { infoFrame.replaceSubrange((xingOffset + 8)..<(xingOffset + 12), with: $0) }
            var bytesBE = UInt32(frameSize * (mp3FrameCount + 1)).bigEndian
            withUnsafeBytes(of: &bytesBE) { infoFrame.replaceSubrange((xingOffset + 12)..<(xingOffset + 16), with: $0) }
            data.append(infoFrame)
        }

        for _ in 0..<mp3FrameCount {
            data.append(frame)
        }
        try data.write(to: url)
    }

    /// Genera un archivo MP3 VBR válido (MPEG-1 Layer III, 44.1 kHz, estéreo) alternando bitrates entre tramas.
    static func writeValidVBRMP3(
        to url: URL,
        mp3FrameCount: Int = 60,
        includeXingHeader: Bool = false
    ) throws {
        // Índices de bitrate MPEG-1 Layer III: 64(5), 96(7), 128(9), 192(11), 256(13), 320(14) kbps
        let bitrateSpecs: [(index: UInt8, kbps: Int)] = [
            (5, 64), (7, 96), (9, 128), (11, 192), (13, 256), (14, 320)
        ]

        var audioFramesData = Data()
        for i in 0..<mp3FrameCount {
            let spec = bitrateSpecs[i % bitrateSpecs.count]
            let frameSize = (144 * spec.kbps * 1_000) / 44_100
            var frame = Data(count: frameSize)
            frame[0] = 0xFF
            frame[1] = 0xFB
            frame[2] = (spec.index << 4) // 44.1 kHz, padding=0
            frame[3] = 0x00
            audioFramesData.append(frame)
        }

        var output = Data()
        if includeXingHeader {
            let xingFrameSize = 417 // 128 kbps
            var xingFrame = Data(count: xingFrameSize)
            xingFrame[0] = 0xFF
            xingFrame[1] = 0xFB
            xingFrame[2] = 0x90
            xingFrame[3] = 0x00
            let xingOffset = 4 + 32
            xingFrame.replaceSubrange(xingOffset..<(xingOffset + 4), with: "Xing".utf8)
            var flags = UInt32(0x03).bigEndian
            withUnsafeBytes(of: &flags) { xingFrame.replaceSubrange((xingOffset + 4)..<(xingOffset + 8), with: $0) }
            var framesBE = UInt32(mp3FrameCount).bigEndian
            withUnsafeBytes(of: &framesBE) { xingFrame.replaceSubrange((xingOffset + 8)..<(xingOffset + 12), with: $0) }
            var bytesBE = UInt32(xingFrameSize + audioFramesData.count).bigEndian
            withUnsafeBytes(of: &bytesBE) { xingFrame.replaceSubrange((xingOffset + 12)..<(xingOffset + 16), with: $0) }
            output.append(xingFrame)
        }
        output.append(audioFramesData)
        try output.write(to: url)
    }

    /// Trunca un archivo existente a un tamaño exacto en bytes (simula una copia USB interrumpida).
    static func truncateFile(at url: URL, toByteCount byteCount: Int) throws {
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, byteCount, "El archivo original debe ser mayor que el tamaño de truncado")
        try data.prefix(byteCount).write(to: url)
    }

    /// Sobrescribe un rango de bytes con ceros (simula daño físico o bloques corruptos en medio de un archivo).
    static func zeroBytes(in url: URL, offset: Int, length: Int) throws {
        var data = try Data(contentsOf: url)
        XCTAssertLessThanOrEqual(offset + length, data.count, "El rango a sobrescribir excede el tamaño del archivo")
        data.replaceSubrange(offset..<(offset + length), with: Data(count: length))
        try data.write(to: url)
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    /// Escribe bytes arbitrarios (para simular archivos dañados, vacíos o no compatibles).
    static func writeRawBytes(_ bytes: [UInt8], to url: URL) throws {
        try Data(bytes).write(to: url)
    }

    /// Lee un archivo WAV PCM de la biblioteca mediante `AVAudioFile` para validar formato y muestras.
    static func readConvertedAudio(from url: URL) throws -> (sampleRate: Double, channels: Int, frameCount: Int64, channel0: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = Int(file.length)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        try file.read(into: buffer)
        let readFrames = Int(buffer.frameLength)
        let ch0Pointer = buffer.floatChannelData![0]
        let samples = Array(UnsafeBufferPointer(start: ch0Pointer, count: readFrames))
        return (
            sampleRate: file.fileFormat.sampleRate,
            channels: Int(file.fileFormat.channelCount),
            frameCount: file.length,
            channel0: samples
        )
    }

    /// Calcula SHA-256 de un archivo para verificar que los originales jamás se modifican.
    static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeSineBuffer(
        format: AVAudioFormat,
        frameCount: Int,
        frequency: Double,
        amplitude: Float
    ) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let sampleRate = format.sampleRate
        let channels = Int(format.channelCount)
        let twoPiF = 2.0 * Double.pi * frequency

        for ch in 0..<channels {
            guard let ptr = buffer.floatChannelData?[ch] else { continue }
            for frame in 0..<frameCount {
                let t = Double(frame) / sampleRate
                ptr[frame] = Float(sin(twoPiF * t)) * amplitude
            }
        }
        return buffer
    }
}
