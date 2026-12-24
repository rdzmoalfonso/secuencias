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

        // Validar integridad estructural y duración declarada antes de decodificar (sin cargar el archivo en RAM).
        let expectation = try AudioFileIntegrityValidator.inspectBeforeDecode(
            url: sourceURL,
            format: sourceFormat
        )

        var extFileRef: ExtAudioFileRef?
        var wrappedAudioFileID: AudioFileID?
        var patchedReader: PatchedStreamingFileReader?

        let openStatus = ExtAudioFileOpenURL(sourceURL as CFURL, &extFileRef)
        if openStatus != noErr || extFileRef == nil {
            // Si Core Audio no abre directamente una variante WAV válida (p. ej. BW64 o WAV streaming con tamaño 0),
            // abrirla en streaming con parches de cabecera únicamente en memoria (sin modificar jamás el archivo original).
            if sourceFormat == .wav, !expectation.compatibilityPatches.isEmpty, expectation.fileSize > 0 {
                let reader = try PatchedStreamingFileReader(
                    url: sourceURL,
                    fileSize: expectation.fileSize,
                    patches: expectation.compatibilityPatches
                )
                let clientData = Unmanaged.passUnretained(reader).toOpaque()
                var audioFileID: AudioFileID?
                let callbackStatus = AudioFileOpenWithCallbacks(
                    clientData,
                    patchedAudioFileReadProc,
                    nil,
                    patchedAudioFileGetSizeProc,
                    nil,
                    kAudioFileWAVEType,
                    &audioFileID
                )
                if callbackStatus == noErr, let openedAudioFile = audioFileID {
                    var wrappedExtFile: ExtAudioFileRef?
                    let wrapStatus = ExtAudioFileWrapAudioFileID(openedAudioFile, false, &wrappedExtFile)
                    if wrapStatus == noErr, let ext = wrappedExtFile {
                        patchedReader = reader
                        wrappedAudioFileID = openedAudioFile
                        extFileRef = ext
                    } else {
                        AudioFileClose(openedAudioFile)
                    }
                }
            }
        }

        guard let extFile = extFileRef else {
            throw mapReadError(
                fileName: fileName,
                format: sourceFormat,
                status: openStatus,
                context: "al abrir el archivo"
            )
        }
        defer {
            ExtAudioFileDispose(extFile)
            if let audioFileID = wrappedAudioFileID {
                AudioFileClose(audioFileID)
            }
            _ = patchedReader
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

        // Rechazar archivos con más de 2 canales para no perder información en silencio (solo mono o estéreo).
        let sourceChannels = Int(fileASBD.mChannelsPerFrame)
        if sourceChannels > 2 {
            throw SequenceCoreError.unsupportedChannelCount(
                fileName: fileName,
                channelCount: sourceChannels
            )
        }

        // Consultar duración en muestras declarada por Core Audio (útil para M4A/FLAC cuando el contenedor la conoce).
        var coreAudioFileLengthFrames: Int64 = 0
        var lengthPropSize = UInt32(MemoryLayout<Int64>.size)
        let lengthStatus = ExtAudioFileGetProperty(
            extFile,
            kExtAudioFileProperty_FileLengthFrames,
            &lengthPropSize,
            &coreAudioFileLengthFrames
        )
        let declaredCoreAudioFrames: Int64? = (lengthStatus == noErr && coreAudioFileLengthFrames > 0)
            ? coreAudioFileLengthFrames
            : nil

        let outputChannels = sourceChannels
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

        // Verificar que no falte audio respecto a la duración declarada por la cabecera o el contenedor.
        try validateDecodedLength(
            decodedFramesAt48k: totalFrames,
            fileName: fileName,
            sourceFormat: sourceFormat,
            fileSampleRate: fileASBD.mSampleRate,
            expectation: expectation,
            coreAudioFileLengthFrames: declaredCoreAudioFrames
        )

        try writer.finalize()
        return DecodedTrackResult(channelCount: outputChannels, frameCount: totalFrames)
    }

    private func validateDecodedLength(
        decodedFramesAt48k: Int64,
        fileName: String,
        sourceFormat: AudioFileFormat,
        fileSampleRate: Double,
        expectation: PreDecodeAudioExpectation,
        coreAudioFileLengthFrames: Int64?
    ) throws {
        guard !expectation.isStreamingUnknownLength else {
            return
        }

        if let expectedSourceFrames = expectation.expectedSourceFrames, expectedSourceFrames > 0 {
            let sourceRate = expectation.expectedSourceSampleRate ?? fileSampleRate
            if sourceRate > 0 {
                let expectedAt48k = Int64((Double(expectedSourceFrames) * LibraryAudioFormat.sampleRate / sourceRate).rounded())
                if expectedAt48k - decodedFramesAt48k > expectation.frameToleranceAt48k {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo está dañado o incompleto: se esperaban aproximadamente \(expectedAt48k) muestras a 48 kHz pero solo se decodificaron \(decodedFramesAt48k)"
                    )
                }
            }
        }

        if let expectedDurationSeconds = expectation.expectedDurationSeconds, expectedDurationSeconds > 0 {
            let expectedAt48k = Int64((expectedDurationSeconds * LibraryAudioFormat.sampleRate).rounded())
            if expectedAt48k - decodedFramesAt48k > expectation.frameToleranceAt48k {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo está dañado o incompleto: su duración declarada equivale a aproximadamente \(expectedAt48k) muestras a 48 kHz pero solo se decodificaron \(decodedFramesAt48k)"
                )
            }
        }

        if (sourceFormat == .m4a || sourceFormat == .flac),
           let declaredFrames = coreAudioFileLengthFrames,
           declaredFrames > 0,
           fileSampleRate > 0 {
            let expectedAt48k = Int64((Double(declaredFrames) * LibraryAudioFormat.sampleRate / fileSampleRate).rounded())
            let tolerance: Int64 = (sourceFormat == .m4a) ? 2_560 : 1_024
            if expectedAt48k - decodedFramesAt48k > tolerance {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo está dañado o incompleto: se esperaban aproximadamente \(expectedAt48k) muestras a 48 kHz pero solo se decodificaron \(decodedFramesAt48k)"
                )
            }
        }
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

/// Lector en streaming que aplica parches mínimos de cabecera en memoria sin modificar jamás el archivo original en disco.
private final class PatchedStreamingFileReader {
    private let handle: FileHandle
    let fileSize: Int64
    private let patches: [HeaderBytePatch]

    init(url: URL, fileSize: UInt64, patches: [HeaderBytePatch]) throws {
        self.handle = try FileHandle(forReadingFrom: url)
        self.fileSize = Int64(fileSize)
        self.patches = patches
    }

    deinit {
        try? handle.close()
    }

    func read(at position: Int64, requestCount: UInt32, into buffer: UnsafeMutableRawPointer) -> (OSStatus, UInt32) {
        guard position >= 0 else { return (kAudioFilePositionError, 0) }
        if position >= fileSize || requestCount == 0 {
            return (noErr, 0)
        }
        let maxReadable = min(Int64(requestCount), fileSize - position)
        do {
            try handle.seek(toOffset: UInt64(position))
            guard let data = try handle.read(upToCount: Int(maxReadable)), !data.isEmpty else {
                return (noErr, 0)
            }
            let count = data.count
            data.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(buffer, src, count)
                }
            }
            let outBytes = buffer.assumingMemoryBound(to: UInt8.self)
            let readEnd = position + Int64(count)
            for patch in patches {
                let patchStart = patch.offset
                let patchEnd = patchStart + Int64(patch.bytes.count)
                let overlapStart = max(position, patchStart)
                let overlapEnd = min(readEnd, patchEnd)
                if overlapStart < overlapEnd {
                    for pos in overlapStart..<overlapEnd {
                        outBytes[Int(pos - position)] = patch.bytes[Int(pos - patchStart)]
                    }
                }
            }
            return (noErr, UInt32(count))
        } catch {
            return (kAudioFileUnspecifiedError, 0)
        }
    }
}

private func patchedAudioFileReadProc(
    _ inClientData: UnsafeMutableRawPointer,
    _ inPosition: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeMutableRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let reader = Unmanaged<PatchedStreamingFileReader>.fromOpaque(inClientData).takeUnretainedValue()
    let (status, readCount) = reader.read(at: inPosition, requestCount: requestCount, into: buffer)
    actualCount.pointee = readCount
    return status
}

private func patchedAudioFileGetSizeProc(_ inClientData: UnsafeMutableRawPointer) -> Int64 {
    let reader = Unmanaged<PatchedStreamingFileReader>.fromOpaque(inClientData).takeUnretainedValue()
    return reader.fileSize
}
