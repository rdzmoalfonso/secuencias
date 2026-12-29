import AudioToolbox
import CryptoKit
import Darwin
import Foundation

/// Lectura, escritura atómica, recorte de silencio, cálculo de `golpe_ms` y nivelación
/// de audios de indicaciones en mono a 48 kHz Float32 (C1, C3, C5, D1, D2).
public enum CueAudioIO {
    /// Metadatos básicos de un archivo WAV inspeccionado sin cargarlo completo en RAM.
    public struct WAVMetadata: Equatable, Sendable {
        public let audioFormat: UInt16 // 1 = PCM int, 3 = IEEE float
        public let channelCount: Int
        public let sampleRate: Double
        public let bitsPerSample: Int
        public let dataOffset: Int
        public let dataByteSize: Int
        public let frameCount: Int64
    }

    /// Inspecciona la cabecera de un archivo WAV sin cargar los datos de audio en RAM.
    public static func inspectWAVHeader(at url: URL) throws -> WAVMetadata {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 4_096), header.count >= 44 else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: url.lastPathComponent,
                detail: "Archivo WAV demasiado corto o incompleto."
            )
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

        guard fourCC(0) == "RIFF", fourCC(8) == "WAVE" else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: url.lastPathComponent,
                detail: "Cabecera RIFF/WAVE inválida."
            )
        }

        var offset = 12
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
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
                sampleRate = readUInt32LE(payloadStart + 4)
                bitsPerSample = readUInt16LE(payloadStart + 14)
            } else if chunkID == "data" {
                dataOffset = payloadStart
                dataSize = chunkSize
                break
            }
            let padded = chunkSize + (chunkSize & 1)
            if padded < 0 { break }
            offset = payloadStart + padded
        }

        guard let resolvedOffset = dataOffset,
              let resolvedSize = dataSize,
              channels >= 1,
              sampleRate > 0,
              bitsPerSample > 0 else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: url.lastPathComponent,
                detail: "Cabecera WAV incompleta o sin bloque de datos."
            )
        }

        let bytesPerFrame = Int(channels) * max(1, Int(bitsPerSample) / 8)
        let frameCount = Int64(resolvedSize / max(1, bytesPerFrame))

        return WAVMetadata(
            audioFormat: audioFormat,
            channelCount: Int(channels),
            sampleRate: Double(sampleRate),
            bitsPerSample: Int(bitsPerSample),
            dataOffset: resolvedOffset,
            dataByteSize: resolvedSize,
            frameCount: frameCount
        )
    }

    /// Lee cualquier archivo de audio compatible con Core Audio y lo devuelve en mono Float32 a 48 kHz.
    /// Para WAV PCM 16-bit mono 48 kHz (universales) y Float32 mono 48 kHz lee directamente sin sobrecarga.
    public static func readMonoFloat48k(from url: URL) throws -> [Float] {
        if let meta = try? inspectWAVHeader(at: url),
           meta.channelCount == 1,
           abs(meta.sampleRate - LibraryAudioFormat.sampleRate) <= 1.0,
           (meta.audioFormat == 1 && meta.bitsPerSample == 16)
            || (meta.audioFormat == 3 && meta.bitsPerSample == 32) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(meta.dataOffset))
            guard let raw = try handle.read(upToCount: meta.dataByteSize) else {
                return []
            }
            if meta.audioFormat == 1 && meta.bitsPerSample == 16 {
                let sampleCount = raw.count / 2
                var samples = [Float](repeating: 0, count: sampleCount)
                raw.withUnsafeBytes { buf in
                    let int16Ptr = buf.bindMemory(to: Int16.self)
                    let scale: Float = 1.0 / 32768.0
                    for i in 0..<sampleCount {
                        samples[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
                    }
                }
                return samples
            } else {
                let sampleCount = raw.count / 4
                var samples = [Float](repeating: 0, count: sampleCount)
                raw.withUnsafeBytes { buf in
                    let floatPtr = buf.bindMemory(to: Float.self)
                    for i in 0..<sampleCount {
                        let v = floatPtr[i]
                        samples[i] = v.isFinite ? v : 0
                    }
                }
                return samples
            }
        }

        return try readMonoFloat48kViaCoreAudio(from: url)
    }

    private static func readMonoFloat48kViaCoreAudio(from url: URL) throws -> [Float] {
        var extFileRef: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(url as CFURL, &extFileRef)
        guard openStatus == noErr, let extFile = extFileRef else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: url.lastPathComponent,
                detail: "No se pudo abrir el archivo de audio (código \(openStatus))."
            )
        }
        defer { ExtAudioFileDispose(extFile) }

        var fileASBD = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = ExtAudioFileGetProperty(
            extFile,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        )
        guard fmtStatus == noErr, fileASBD.mChannelsPerFrame > 0 else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: url.lastPathComponent,
                detail: "No se pudo inspeccionar el formato de audio."
            )
        }

        let channels = Int(min(2, max(1, fileASBD.mChannelsPerFrame)))
        let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: LibraryAudioFormat.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setStatus = ExtAudioFileSetProperty(
            extFile,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard setStatus == noErr else {
            throw SequenceCoreError.audioConversionFailed(
                fileName: url.lastPathComponent,
                detail: "No se pudo convertir a 48 kHz Float32 (código \(setStatus))."
            )
        }

        let chunkFrames = 16_384
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: chunkFrames * channels)
        defer { buffer.deallocate() }
        let bufferByteSize = UInt32(chunkFrames * channels * MemoryLayout<Float>.size)

        var output: [Float] = []
        while true {
            var ioFrames = UInt32(chunkFrames)
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: bufferByteSize,
                    mData: UnsafeMutableRawPointer(buffer)
                )
            )
            let status = ExtAudioFileRead(extFile, &ioFrames, &abl)
            guard status == noErr else {
                throw SequenceCoreError.audioConversionFailed(
                    fileName: url.lastPathComponent,
                    detail: "Error al leer muestras (código \(status))."
                )
            }
            if ioFrames == 0 { break }

            let frames = Int(ioFrames)
            output.reserveCapacity(output.count + frames)
            if channels == 1 {
                for i in 0..<frames {
                    let s = buffer[i]
                    output.append(s.isFinite ? s : 0)
                }
            } else {
                for i in 0..<frames {
                    let l = buffer[i * 2]
                    let r = buffer[i * 2 + 1]
                    let mono = 0.5 * ((l.isFinite ? l : 0) + (r.isFinite ? r : 0))
                    output.append(mono)
                }
            }
        }
        return output
    }

    /// Escribe un archivo WAV mono PCM Float32 de 48 kHz de forma estrictamente atómica (`temp` + `fsync` + `rename`).
    public static func writeMonoFloat48kAtomic(samples: [Float], to destinationURL: URL) throws {
        let fm = FileManager.default
        let dirURL = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let tempURL = dirURL.appendingPathComponent(".atomic-wav-\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        var renamed = false
        defer {
            if !renamed {
                try? fm.removeItem(at: tempURL)
            }
        }

        let writer = try PCM48kWAVWriter(url: tempURL, channelCount: 1)
        try samples.withUnsafeBufferPointer { buf in
            let chunkSize = 16_384
            var offset = 0
            while offset < buf.count {
                let count = min(chunkSize, buf.count - offset)
                let slice = UnsafeBufferPointer(start: buf.baseAddress?.advanced(by: offset), count: count)
                try writer.write(samples: slice, frameCount: count)
                offset += count
            }
        }
        try writer.finalize()

        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let msg = String(cString: strerror(errno))
            throw SequenceCoreError.persistenceFailed("No se pudo reemplazar «\(destinationURL.lastPathComponent)»: \(msg)")
        }
        renamed = true

        let dirFD = open(dirURL.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    /// Calcula el SHA-256 en hexadecimal de un archivo en streaming.
    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Calcula `golpe_ms`: tiempo desde el inicio del archivo hasta donde empieza la primera vocal, que es
    /// lo que el oído toma como el momento en que se dice la palabra («Dos» se oye en la «o», no en la «d»).
    public static func detectGolpeMs(samples: [Float], sampleRate: Double = LibraryAudioFormat.sampleRate) -> Double {
        let hop = Int((sampleRate / 1_000).rounded()) // 1 ms
        guard hop > 0, samples.count > hop else { return 0 }

        // Banda de las vocales (300–2500 Hz): deja casi fuera «s», «f» y los soplidos.
        var band = samples.map(Double.init)
        for _ in 0..<2 {
            secondOrderFilter(&band, cutoffHz: 300, isHighPass: true, sampleRate: sampleRate)
            secondOrderFilter(&band, cutoffHz: 2_500, isHighPass: false, sampleRate: sampleRate)
        }
        let energy = stride(from: 0, to: band.count, by: hop).map { start in
            band[start..<min(band.count, start + hop)].reduce(0) { $0 + $1 * $1 } / Double(hop)
        }
        let half = 14
        let window = (-half...half).map { 0.5 + 0.5 * cos(Double.pi * Double($0) / Double(half + 1)) }
        let windowSum = window.reduce(0, +)
        let envelope = energy.indices.map { i -> Double in
            var sum = 0.0
            for k in max(-half, -i)...min(half, energy.count - 1 - i) { sum += energy[i + k] * window[k + half] }
            return (sum / windowSum).squareRoot()
        }
        guard let peak = envelope.max(), peak > 1e-4 else { return 0 }

        // Primera sílaba: primer máximo local que llega al 20 % del pico. Su vocal empieza donde sube a la mitad.
        guard let nucleus = envelope.indices.first(where: { i in
            envelope[i] >= 0.2 * peak
                && envelope[i] >= (envelope[max(0, i - 40)...min(envelope.count - 1, i + 40)].max() ?? 0)
        }) else { return 0 }
        var onset = nucleus
        while onset > 0, envelope[onset - 1] > 0.5 * envelope[nucleus] { onset -= 1 }
        return Double(onset)
    }

    private static func secondOrderFilter(
        _ x: inout [Double], cutoffHz: Double, isHighPass: Bool, sampleRate: Double
    ) {
        let w = 2 * Double.pi * cutoffHz / sampleRate
        let alpha = sin(w) / 2.0.squareRoot()
        let c = cos(w)
        let a0 = 1 + alpha
        let b0 = (isHighPass ? 1 + c : 1 - c) / 2 / a0
        let b1 = (isHighPass ? -(1 + c) : 1 - c) / a0
        let a1 = -2 * c / a0
        let a2 = (1 - alpha) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let v = x[i]
            let y = b0 * v + b1 * x1 + b0 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v; y2 = y1; y1 = y
            x[i] = y
        }
    }

    /// Cálculo anterior (30 % del pico). Solo sirve para reconocer los valores automáticos ya guardados y recalcularlos.
    static func legacyGolpeMs(samples: [Float], sampleRate: Double = LibraryAudioFormat.sampleRate) -> Double {
        guard !samples.isEmpty, sampleRate > 0 else { return 0.0 }
        let windowFrames = max(1, Int((0.005 * sampleRate).rounded())) // 5 ms
        let hopFrames = max(1, Int((0.001 * sampleRate).rounded())) // 1 ms

        var rmsValues: [(centerFrame: Int, rms: Float)] = []
        var maxRMS: Float = 0

        var pos = 0
        while pos < samples.count {
            let end = min(samples.count, pos + windowFrames)
            var sumSq: Float = 0
            for i in pos..<end {
                let s = samples[i]
                sumSq += s * s
            }
            let rms = sqrtf(sumSq / Float(max(1, end - pos)))
            if rms > maxRMS { maxRMS = rms }
            rmsValues.append((pos, rms))
            pos += hopFrames
        }

        guard maxRMS > 1e-4 else { return 0.0 }

        // Umbral del 30% del pico de energía vocal: salta respiraciones suaves o «s» inicial muy baja
        // y cae al arranque de la sílaba acentuada.
        let threshold = max(maxRMS * 0.30, 0.01)
        for entry in rmsValues {
            if entry.rms >= threshold {
                let ms = (Double(entry.centerFrame) / sampleRate) * 1000.0
                return (ms * 10.0).rounded() / 10.0
            }
        }
        return 0.0
    }

    /// Recorta silencio inicial y final de una grabación propia antes de guardar (C3).
    public static func trimSilence(
        samples: [Float],
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        thresholdDB: Float = -42.0,
        padMs: Double = 12.0
    ) -> (samples: [Float], trimmedLeadingMs: Double) {
        guard !samples.isEmpty else { return ([], 0) }
        let threshold = powf(10.0, thresholdDB / 20.0)
        var firstActive: Int?
        var lastActive: Int?

        for i in samples.indices {
            if abs(samples[i]) >= threshold {
                firstActive = i
                break
            }
        }
        guard let startIdx = firstActive else {
            return (samples, 0)
        }
        for i in samples.indices.reversed() {
            if abs(samples[i]) >= threshold {
                lastActive = i
                break
            }
        }
        let endIdx = lastActive ?? (samples.count - 1)
        let padFrames = max(0, Int((padMs * sampleRate / 1000.0).rounded()))
        let trimmedStart = max(0, startIdx - padFrames)
        let trimmedEnd = min(samples.count - 1, endIdx + padFrames)
        let slice = Array(samples[trimmedStart...trimmedEnd])
        let trimmedMs = (Double(trimmedStart) / sampleRate) * 1000.0
        return (slice, trimmedMs)
    }

    /// Calcula el nivel RMS activo de una voz (ignorando silencios) para igualar niveles entre voces (C5).
    public static func activeSpeechRMS(samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        for s in samples {
            let a = abs(s)
            if a > peak { peak = a }
        }
        guard peak > 1e-5 else { return 0 }
        let gate = peak * 0.05 // ~ -26 dB respecto al pico
        var sumSq: Double = 0
        var activeCount = 0
        for s in samples {
            if abs(s) >= gate {
                sumSq += Double(s) * Double(s)
                activeCount += 1
            }
        }
        guard activeCount > 0 else { return 0 }
        return Float(sqrt(sumSq / Double(activeCount)))
    }

    /// Calcula una ganancia escalar para igualar voces entre sí sin saturar (C5).
    public static func normalizationGain(
        for samples: [Float],
        targetRMSDB: Float = -16.0,
        maxPeakDB: Float = -1.5,
        maxBoostDB: Float = 15.0
    ) -> Float {
        let rms = activeSpeechRMS(samples: samples)
        guard rms > 1e-5 else { return 1.0 }
        var peak: Float = 0
        for s in samples {
            let a = abs(s)
            if a > peak { peak = a }
        }
        guard peak > 1e-5 else { return 1.0 }

        let targetRMS = powf(10.0, targetRMSDB / 20.0)
        let maxPeak = powf(10.0, maxPeakDB / 20.0)
        let maxBoost = powf(10.0, maxBoostDB / 20.0)

        let desiredGain = min(maxBoost, targetRMS / rms)
        let safePeakGain = maxPeak / peak
        return min(desiredGain, safePeakGain)
    }

    /// Limitador suave sin retardo (solo actúa por encima de 0.90; nunca desplaza muestras en el tiempo).
    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        let threshold: Float = 0.90
        let ceiling: Float = 0.98
        let absVal = abs(sample)
        if absVal <= threshold {
            return sample
        }
        let excess = absVal - threshold
        let range = ceiling - threshold
        let compressed = threshold + range * tanhf(excess / range)
        return sample >= 0 ? compressed : -compressed
    }
}
