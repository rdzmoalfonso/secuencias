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

    /// Genera un archivo MP3 válido (MPEG-1 Layer III, 44.1 kHz, 128 kbps, estéreo) en Swift puro.
    /// Cada trama MPEG-1 Layer III contiene 1152 muestras a 44.1 kHz (~26.1 ms) y mide 417 bytes.
    static func writeValidMP3(to url: URL, mp3FrameCount: Int = 12) throws {
        let frameSize = 417
        var frame = Data(count: frameSize)
        // Cabecera MPEG-1 Layer III, sin CRC, 128 kbps, 44100 Hz, padding=0, estéreo.
        frame[0] = 0xFF
        frame[1] = 0xFB
        frame[2] = 0x90
        frame[3] = 0x00

        var data = Data(capacity: frameSize * mp3FrameCount)
        for _ in 0..<mp3FrameCount {
            data.append(frame)
        }
        try data.write(to: url)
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
