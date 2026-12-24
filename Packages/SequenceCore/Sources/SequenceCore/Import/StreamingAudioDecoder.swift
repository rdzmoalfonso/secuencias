import AudioToolbox
import Foundation

/// Resultado de convertir una pista en streaming a PCM de 48 kHz.
struct DecodedTrackResult: Sendable {
    let channelCount: Int
    let frameCount: Int64
}

/// Decodifica cualquier formato legible por Core Audio y lo escribe en streaming a PCM Float32 de 48 kHz.
/// Nunca carga pistas completas en RAM: usa un único bloque reutilizable de tamaño fijo.
struct StreamingAudioDecoder: Sendable {
    /// Cantidad de muestras (frames) procesadas por ciclo de lectura/escritura (~128 KB en estéreo).
    let chunkFrameCapacity: Int

    init(chunkFrameCapacity: Int = 16_384) {
        self.chunkFrameCapacity = chunkFrameCapacity
    }

    func convertToPCM48k(
        sourceURL: URL,
        sourceFormat: AudioFileFormat,
        destinationURL: URL,
        checkCancellation: (() throws -> Void)? = nil
    ) throws -> DecodedTrackResult {
        let fileName = sourceURL.lastPathComponent

        var extFileRef: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(sourceURL as CFURL, &extFileRef)
        guard openStatus == noErr, let extFile = extFileRef else {
            throw mapReadError(
                fileName: fileName,
                format: sourceFormat,
                status: openStatus,
                context: "al abrir el archivo"
            )
        }
        defer {
            ExtAudioFileDispose(extFile)
        }

        // Leer formato original del archivo para conocer su conteo de canales.
        var fileASBD = AudioStreamBasicDescription()
        var fileASBDSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = ExtAudioFileGetProperty(
            extFile,
            kExtAudioFileProperty_FileDataFormat,
            &fileASBDSize,
            &fileASBD
        )
        guard formatStatus == noErr, fileASBD.mChannelsPerFrame > 0, fileASBD.mSampleRate > 0 else {
            throw mapReadError(
                fileName: fileName,
                format: sourceFormat,
                status: formatStatus,
                context: "al inspeccionar el formato de audio"
            )
        }

        // Preservar mono (1 canal) o estéreo (2 canales); pistas multicanal > 2 se reducen a estéreo para buses R4.
        let outputChannels = Int(min(max(fileASBD.mChannelsPerFrame, 1), 2))
        let bytesPerFrame = UInt32(outputChannels * MemoryLayout<Float>.size)

        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: LibraryAudioFormat.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(outputChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let setClientStatus = ExtAudioFileSetProperty(
            extFile,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard setClientStatus == noErr else {
            throw mapReadError(
                fileName: fileName,
                format: sourceFormat,
                status: setClientStatus,
                context: "al configurar la conversión a PCM de 48 kHz"
            )
        }

        let writer = try PCM48kWAVWriter(url: destinationURL, channelCount: outputChannels)
        let sampleCapacity = chunkFrameCapacity * outputChannels
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: sampleCapacity)
        defer { buffer.deallocate() }

        let bufferByteSize = UInt32(sampleCapacity * MemoryLayout<Float>.size)
        var totalFrames: Int64 = 0

        while true {
            try checkCancellation?()

            var ioFrames = UInt32(chunkFrameCapacity)
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(outputChannels),
                    mDataByteSize: bufferByteSize,
                    mData: UnsafeMutableRawPointer(buffer)
                )
            )

            let readStatus = ExtAudioFileRead(extFile, &ioFrames, &bufferList)
            if readStatus != noErr {
                throw mapReadError(
                    fileName: fileName,
                    format: sourceFormat,
                    status: readStatus,
                    context: "al decodificar audio"
                )
            }

            if ioFrames == 0 {
                break
            }

            let framesRead = Int(ioFrames)
            let sampleSlice = UnsafeBufferPointer(start: buffer, count: framesRead * outputChannels)
            try writer.write(samples: sampleSlice, frameCount: framesRead)
            totalFrames += Int64(framesRead)
        }

        guard totalFrames > 0 else {
            throw SequenceCoreError.emptyAudioTrack(fileName: fileName)
        }

        try writer.finalize()
        return DecodedTrackResult(channelCount: outputChannels, frameCount: totalFrames)
    }

    private func mapReadError(
        fileName: String,
        format: AudioFileFormat,
        status: OSStatus,
        context: String
    ) -> SequenceCoreError {
        let codeDescription = formatOSStatus(status)
        if format == .opus {
            return .unsupportedOpusFile(fileName: fileName, detail: "\(context): \(codeDescription)")
        }
        return .corruptOrUnreadableAudioFile(fileName: fileName, detail: "\(context): \(codeDescription)")
    }

    private func formatOSStatus(_ status: OSStatus) -> String {
        let bigEndian = UInt32(bitPattern: status).bigEndian
        let bytes = withUnsafeBytes(of: bigEndian) { Array($0) }
        let isPrintableASCII = bytes.allSatisfy { $0 >= 32 && $0 <= 126 }
        if isPrintableASCII, let fourCC = String(bytes: bytes, encoding: .ascii) {
            return "código Core Audio '\(fourCC)' (\(status))"
        }
        return "código Core Audio \(status)"
    }
}
