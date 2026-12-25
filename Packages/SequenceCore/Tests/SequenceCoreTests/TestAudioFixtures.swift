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

    // MARK: - Corrección 2: Generadores sintéticos para MP3 con LAME/Lavc, Opus (Core Audio) y M4A HE-AAC

    enum SyntheticMP3TagMode {
        case none
        case infoTag(vendor: String, encoderDelay: Int, encoderPadding: Int)
    }

    /// Construye a mano en Swift puro un MP3 MPEG-1 Layer III mono (128 kbps, 44.1 o 48 kHz) con ráfagas
    /// audibles deterministas en tramas concretas y etiqueta Info/LAME/Lavc opcional.
    /// Nota: macOS no incluye codificador MP3 de sistema, por lo que las tramas y la cabecera Info/LAME/Lavc
    /// se construyen manualmente según ISO/IEC 11172-3 para probar el recorte real frente a Core Audio.
    static func writeSyntheticImpulseMP3(
        to url: URL,
        sampleRate: Int = 48_000,
        audioFrameCount: Int = 60,
        impulseFrameIndices: Set<Int> = [10, 30, 50],
        tagMode: SyntheticMP3TagMode = .none,
        prependID3v2WithZeroPadding: Int? = nil
    ) throws {
        precondition(sampleRate == 48_000 || sampleRate == 44_100, "Solo 44.1 kHz o 48 kHz")

        func makeMonoFrame(active: Bool) -> Data {
            let srBits: UInt8 = (sampleRate == 48_000) ? 0x04 : 0x00
            let frameSize = (144 * 128_000) / sampleRate
            var bytes = [UInt8](repeating: 0, count: frameSize)
            bytes[0] = 0xFF
            bytes[1] = 0xFB
            bytes[2] = 0x90 | srBits // 128 kbps, 48k o 44.1k, padding=0
            bytes[3] = 0xC0          // mono (channelMode = 3)

            if active {
                var bitPos = 32
                func writeBits(_ value: UInt32, count: Int) {
                    for i in stride(from: count - 1, through: 0, by: -1) {
                        if ((value >> i) & 1) != 0 {
                            bytes[bitPos / 8] |= UInt8(1 << (7 - (bitPos % 8)))
                        }
                        bitPos += 1
                    }
                }
                // Side info mono (17 bytes = 136 bits): main_data_begin(9)=0, private(5)=0, scfsi(4)=0
                writeBits(0, count: 9)
                writeBits(0, count: 5)
                writeBits(0, count: 4)
                // Granule 0 (59 bits): part2_3_length=16, big_values=0, global_gain=200, scalefac_compress=0,
                // window_switching=0, table_select=0, region0/1=0, preflag=0, scalefac_scale=0, count1table_select=1
                writeBits(16, count: 12)
                writeBits(0, count: 9)
                writeBits(200, count: 8)
                writeBits(0, count: 4)
                writeBits(0, count: 1)
                writeBits(0, count: 15)
                writeBits(0, count: 4)
                writeBits(0, count: 3)
                writeBits(0, count: 1)
                writeBits(0, count: 1)
                writeBits(1, count: 1)
                // Granule 1 (59 bits): silencio
                writeBits(0, count: 59)
                // Main data en byte 21: 16 bits a cero producen 2 cuádruplas (+1,+1,+1,+1) en tabla B.
            }
            return Data(bytes)
        }

        var output = Data()
        if let zeroPad = prependID3v2WithZeroPadding {
            // Cabecera ID3v2.3 mínima válida (10 bytes + 16 bytes de payload = 26 bytes).
            let payloadSize = 16
            output.append(contentsOf: "ID3".utf8)
            output.append(contentsOf: [0x03, 0x00, 0x00]) // v2.3, sin flags
            output.append(contentsOf: [
                UInt8((payloadSize >> 21) & 0x7F),
                UInt8((payloadSize >> 14) & 0x7F),
                UInt8((payloadSize >> 7) & 0x7F),
                UInt8(payloadSize & 0x7F)
            ])
            output.append(Data(count: payloadSize))
            if zeroPad > 0 {
                output.append(Data(count: zeroPad))
            }
        }

        if case .infoTag(let vendor, let delay, let padding) = tagMode {
            var infoFrame = makeMonoFrame(active: false)
            let xingOffset = 4 + 17 // MPEG-1 mono side info = 17 bytes
            infoFrame.replaceSubrange(xingOffset..<(xingOffset + 4), with: "Info".utf8)
            var flags = UInt32(0x0F).bigEndian
            withUnsafeBytes(of: &flags) { infoFrame.replaceSubrange((xingOffset + 4)..<(xingOffset + 8), with: $0) }
            var framesBE = UInt32(audioFrameCount).bigEndian
            withUnsafeBytes(of: &framesBE) { infoFrame.replaceSubrange((xingOffset + 8)..<(xingOffset + 12), with: $0) }
            var bytesBE = UInt32(infoFrame.count * (audioFrameCount + 1)).bigEndian
            withUnsafeBytes(of: &bytesBE) { infoFrame.replaceSubrange((xingOffset + 12)..<(xingOffset + 16), with: $0) }
            let lameOffset = xingOffset + 120
            let vendorBytes = Array(vendor.utf8.prefix(9))
            infoFrame.replaceSubrange(lameOffset..<(lameOffset + vendorBytes.count), with: vendorBytes)
            infoFrame[lameOffset + 21] = UInt8((delay >> 4) & 0xFF)
            infoFrame[lameOffset + 22] = UInt8(((delay & 0x0F) << 4) | ((padding >> 8) & 0x0F))
            infoFrame[lameOffset + 23] = UInt8(padding & 0xFF)
            output.append(infoFrame)
        }

        for idx in 0..<audioFrameCount {
            output.append(makeMonoFrame(active: impulseFrameIndices.contains(idx)))
        }
        try output.write(to: url)
    }

    /// Genera un archivo WAV mono con impulsos en muestras exactas para comparar alineación contra MP3.
    static func writeImpulseWAV(
        to url: URL,
        sampleRate: Double = 48_000,
        channels: Int = 1,
        frameCount: Int,
        impulseFrames: [Int],
        amplitude: Float = 0.8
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
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for ch in 0..<channels {
            guard let ptr = buffer.floatChannelData?[ch] else { continue }
            for i in 0..<frameCount { ptr[i] = 0 }
            for idx in impulseFrames where idx >= 0 && idx < frameCount {
                ptr[idx] = amplitude
            }
        }
        try file.write(from: buffer)
    }

    /// Genera un archivo M4A HE-AAC (`aach`) real usando `afconvert` del sistema (Core Audio).
    static func writeHEAACM4A(
        to url: URL,
        sampleRate: Double = 48_000,
        channels: Int = 2,
        frameCount: Int = 144_000,
        frequency: Double = 440.0
    ) throws {
        let tempWAV = url.deletingLastPathComponent().appendingPathComponent("src-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWAV) }
        try writeWAV(to: tempWAV, sampleRate: sampleRate, channels: channels, frameCount: frameCount, frequency: frequency)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", "m4af", "-d", "aach", tempWAV.path, url.path]
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errText = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "TestAudioFixtures", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "afconvert HE-AAC falló: \(errText)"
            ])
        }
    }

    /// Genera un archivo Ogg Opus (`.opus`, RFC 7845) real codificando los paquetes Opus con Core Audio (`afconvert -f caff -d opus`)
    /// y empaquetándolos en páginas Ogg válidas con CRC-32, secuencia consecutiva y marca EOS.
    static func writeValidOpus(
        to url: URL,
        channels: Int = 2,
        frameCount: Int = 240_000, // 5 s a 48 kHz
        frequency: Double = 440.0,
        packetsPerPage: Int = 4
    ) throws {
        let workDir = url.deletingLastPathComponent()
        let tempWAV = workDir.appendingPathComponent("opus-src-\(UUID().uuidString).wav")
        let tempCAF = workDir.appendingPathComponent("opus-src-\(UUID().uuidString).caf")
        defer {
            try? FileManager.default.removeItem(at: tempWAV)
            try? FileManager.default.removeItem(at: tempCAF)
        }

        try writeWAV(to: tempWAV, sampleRate: 48_000, channels: channels, frameCount: frameCount, frequency: frequency, amplitude: 0.35)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", "caff", "-d", "opus", "-b", "96000", tempWAV.path, tempCAF.path]
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errText = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "TestAudioFixtures", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "afconvert CAF Opus falló: \(errText)"
            ])
        }

        var audioFileID: AudioFileID?
        let openStatus = AudioFileOpenURL(tempCAF as CFURL, .readPermission, 0, &audioFileID)
        guard openStatus == noErr, let audioFileID else {
            throw NSError(domain: "TestAudioFixtures", code: Int(openStatus), userInfo: [
                NSLocalizedDescriptionKey: "No se pudo abrir CAF Opus temporal (\(openStatus))"
            ])
        }
        defer { AudioFileClose(audioFileID) }

        var packetTableInfo = AudioFilePacketTableInfo()
        var ptiSize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        _ = AudioFileGetProperty(audioFileID, kAudioFilePropertyPacketTableInfo, &ptiSize, &packetTableInfo)

        var totalPackets: UInt64 = 0
        var countSize = UInt32(MemoryLayout<UInt64>.size)
        _ = AudioFileGetProperty(audioFileID, kAudioFilePropertyAudioDataPacketCount, &countSize, &totalPackets)

        var maxPacketSize: UInt32 = 4_096
        var maxSizeProp = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioFileGetProperty(audioFileID, kAudioFilePropertyMaximumPacketSize, &maxSizeProp, &maxPacketSize)

        let batchSize = 32
        let readBuf = UnsafeMutableRawPointer.allocate(byteCount: Int(maxPacketSize) * batchSize, alignment: 8)
        defer { readBuf.deallocate() }

        var opusPackets: [Data] = []
        opusPackets.reserveCapacity(Int(totalPackets))
        var packetIndex: Int64 = 0
        while packetIndex < Int64(totalPackets) {
            var ioBytes = maxPacketSize * UInt32(batchSize)
            var ioPackets = UInt32(batchSize)
            var descs = Array(repeating: AudioStreamPacketDescription(), count: batchSize)
            let readStatus = AudioFileReadPacketData(audioFileID, false, &ioBytes, &descs, packetIndex, &ioPackets, readBuf)
            if readStatus != noErr || ioPackets == 0 {
                break
            }
            for i in 0..<Int(ioPackets) {
                let d = descs[i]
                let ptr = readBuf.advanced(by: Int(d.mStartOffset))
                opusPackets.append(Data(bytes: ptr, count: Int(d.mDataByteSize)))
            }
            packetIndex += Int64(ioPackets)
        }

        // Construir páginas Ogg Opus válidas (RFC 3533 / RFC 7845).
        let crcTable: [UInt32] = {
            var t = [UInt32](repeating: 0, count: 256)
            for i in 0..<256 {
                var r = UInt32(i) << 24
                for _ in 0..<8 {
                    r = (r & 0x8000_0000) != 0 ? ((r << 1) ^ 0x04C1_1DB7) : (r << 1)
                }
                t[i] = r
            }
            return t
        }()

        func makeOggPage(headerType: UInt8, granule: UInt64, serial: UInt32, seq: UInt32, packets: [Data]) -> Data {
            var segTable: [UInt8] = []
            var body = Data()
            for pkt in packets {
                var rem = pkt.count
                while rem >= 255 {
                    segTable.append(255)
                    rem -= 255
                }
                segTable.append(UInt8(rem))
                body.append(pkt)
            }
            var page = Data()
            page.append(contentsOf: "OggS".utf8)
            page.append(0)
            page.append(headerType)
            appendLE(&page, granule)
            appendLE(&page, serial)
            appendLE(&page, seq)
            page.append(contentsOf: [0, 0, 0, 0])
            page.append(UInt8(segTable.count))
            page.append(contentsOf: segTable)
            page.append(body)
            var crc: UInt32 = 0
            for byte in page {
                crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)]
            }
            var crcLE = crc.littleEndian
            withUnsafeBytes(of: &crcLE) { page.replaceSubrange(22..<26, with: $0) }
            return page
        }

        let serial: UInt32 = 0x5EC0_0001
        let preSkip = UInt16(max(0, packetTableInfo.mPrimingFrames))

        var opusHead = Data("OpusHead".utf8)
        opusHead.append(1) // versión
        opusHead.append(UInt8(channels))
        appendLE(&opusHead, preSkip)
        appendLE(&opusHead, UInt32(48_000))
        appendLE(&opusHead, UInt16(0)) // output gain
        opusHead.append(0)             // channel mapping family 0

        var opusTags = Data("OpusTags".utf8)
        let vendor = Data("SecuenciasCoreAudioTest".utf8)
        appendLE(&opusTags, UInt32(vendor.count))
        opusTags.append(vendor)
        appendLE(&opusTags, UInt32(0)) // sin comentarios

        var ogg = Data()
        ogg.append(makeOggPage(headerType: 0x02, granule: 0, serial: serial, seq: 0, packets: [opusHead]))
        ogg.append(makeOggPage(headerType: 0x00, granule: 0, serial: serial, seq: 1, packets: [opusTags]))

        let finalGranule = UInt64(max(0, packetTableInfo.mNumberValidFrames) + Int64(preSkip))
        var seq: UInt32 = 2
        var granule: UInt64 = 0
        var cursor = 0
        let safePerPage = max(1, packetsPerPage)
        while cursor < opusPackets.count {
            let end = min(cursor + safePerPage, opusPackets.count)
            let slice = Array(opusPackets[cursor..<end])
            let isLast = (end == opusPackets.count)
            granule += UInt64(slice.count * 960) // 20 ms a 48 kHz
            let pageGranule = isLast ? finalGranule : granule
            ogg.append(
                makeOggPage(
                    headerType: isLast ? 0x04 : 0x00,
                    granule: pageGranule,
                    serial: serial,
                    seq: seq,
                    packets: slice
                )
            )
            seq += 1
            cursor = end
        }

        try ogg.write(to: url)
    }

    /// Genera bytes pseudoaleatorios deterministas a partir de una semilla fija (SplitMix64).
    static func deterministicRandomBytes(count: Int, seed: UInt64) -> [UInt8] {
        var state = seed
        var bytes = [UInt8](repeating: 0, count: count)
        var i = 0
        while i < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z = z ^ (z >> 31)
            for shift in stride(from: 0, to: 64, by: 8) where i < count {
                bytes[i] = UInt8((z >> shift) & 0xFF)
                i += 1
            }
        }
        return bytes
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
