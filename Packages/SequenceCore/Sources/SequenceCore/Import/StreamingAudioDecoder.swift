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

        // Consultar qué priming y remainder reconoce realmente Core Audio en `AudioFilePacketTableInfo`.
        // Esto permite saber si Core Audio ya recorta el retardo/relleno LAME en MP3 (para no recortar dos veces)
        // y conocer el priming/remainder real en M4A HE-AAC (expresado en la frecuencia base a la mitad).
        let packetTableInfo = queryPacketTableInfo(extFile: extFile)

        // Calcular recorte adicional necesario para MP3 con etiqueta LAME/Lavc:
        // Core Audio siempre descuenta internamente las 529 muestras del decodificador MP3 y, cuando
        // reconoce la etiqueta LAME, puebla `PacketTableInfo` y recorta `mPrimingFrames` / `mRemainderFrames`.
        // Cuando no la reconoce (p. ej. mono con Lavc, Lavf o ciertas banderas Xing/Info), `PacketTableInfo`
        // no trae esos valores y la pista quedaría `encoderDelay` muestras tarde. Solo recortamos la diferencia
        // que falte; si el MP3 no tiene etiqueta LAME/Lavc, no se inventa ningún recorte.
        var leadingTrimFramesAt48k: Int64 = 0
        var trailingTrimFramesAt48k: Int64 = 0
        if sourceFormat == .mp3,
           let declaredDelay = expectation.mp3DeclaredEncoderDelay,
           let declaredPadding = expectation.mp3DeclaredEncoderPadding {
            let sourceRate = expectation.expectedSourceSampleRate ?? fileASBD.mSampleRate
            if sourceRate > 0 {
                let coreAudioPriming = max(0, Int(packetTableInfo?.mPrimingFrames ?? 0))
                let coreAudioRemainder = max(0, Int(packetTableInfo?.mRemainderFrames ?? 0))
                let extraLeadingSource = max(0, declaredDelay - coreAudioPriming)
                let extraTrailingSource = max(0, declaredPadding - coreAudioRemainder)
                let ratio = LibraryAudioFormat.sampleRate / sourceRate
                leadingTrimFramesAt48k = Int64((Double(extraLeadingSource) * ratio).rounded())
                trailingTrimFramesAt48k = Int64((Double(extraTrailingSource) * ratio).rounded())
            }
        }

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
        var remainingLeadingTrim = leadingTrimFramesAt48k

        // Buffer circular pequeño en streaming para retener únicamente las `trailingTrimFramesAt48k`
        // muestras finales de relleno MP3 y descartarlas al llegar a EOF sin cargar el archivo en RAM.
        let holdbackCapacityFrames = Int(max(0, trailingTrimFramesAt48k))
        var holdbackSamples = [Float](repeating: 0, count: holdbackCapacityFrames * outputChannels)
        var holdbackHeadFrame = 0
        var holdbackCountFrames = 0

        func emitFrames(from pointer: UnsafePointer<Float>, count frameCount: Int) throws {
            guard frameCount > 0 else { return }
            if holdbackCapacityFrames == 0 {
                let slice = UnsafeBufferPointer(start: pointer, count: frameCount * outputChannels)
                try writer.write(samples: slice, frameCount: frameCount)
                totalFrames += Int64(frameCount)
                return
            }

            let totalAvailable = holdbackCountFrames + frameCount
            if totalAvailable <= holdbackCapacityFrames {
                // Todo el bloque cabe en la cola de retención final.
                appendToHoldback(from: pointer, frameCount: frameCount)
                return
            }

            let framesToFlush = totalAvailable - holdbackCapacityFrames
            let flushFromHoldback = min(framesToFlush, holdbackCountFrames)
            if flushFromHoldback > 0 {
                try flushHoldback(frameCount: flushFromHoldback)
            }

            let flushFromIncoming = framesToFlush - flushFromHoldback
            if flushFromIncoming > 0 {
                let slice = UnsafeBufferPointer(start: pointer, count: flushFromIncoming * outputChannels)
                try writer.write(samples: slice, frameCount: flushFromIncoming)
                totalFrames += Int64(flushFromIncoming)
            }

            let keepFromIncoming = frameCount - flushFromIncoming
            if keepFromIncoming > 0 {
                let tailPtr = pointer.advanced(by: flushFromIncoming * outputChannels)
                appendToHoldback(from: tailPtr, frameCount: keepFromIncoming)
            }
        }

        func appendToHoldback(from pointer: UnsafePointer<Float>, frameCount: Int) {
            var srcOffsetFrames = 0
            var remainingFrames = frameCount
            while remainingFrames > 0 {
                let tailFrame = (holdbackHeadFrame + holdbackCountFrames) % holdbackCapacityFrames
                let contiguousSpace = holdbackCapacityFrames - tailFrame
                let copyFrames = min(remainingFrames, contiguousSpace)
                holdbackSamples.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    let dstPtr = dstBase.advanced(by: tailFrame * outputChannels)
                    let srcPtr = pointer.advanced(by: srcOffsetFrames * outputChannels)
                    dstPtr.update(from: srcPtr, count: copyFrames * outputChannels)
                }
                holdbackCountFrames += copyFrames
                srcOffsetFrames += copyFrames
                remainingFrames -= copyFrames
            }
        }

        func flushHoldback(frameCount: Int) throws {
            var remainingFrames = frameCount
            while remainingFrames > 0 {
                let contiguousFrames = min(remainingFrames, holdbackCapacityFrames - holdbackHeadFrame)
                try holdbackSamples.withUnsafeBufferPointer { src in
                    guard let srcBase = src.baseAddress else { return }
                    let slice = UnsafeBufferPointer(
                        start: srcBase.advanced(by: holdbackHeadFrame * outputChannels),
                        count: contiguousFrames * outputChannels
                    )
                    try writer.write(samples: slice, frameCount: contiguousFrames)
                }
                totalFrames += Int64(contiguousFrames)
                holdbackHeadFrame = (holdbackHeadFrame + contiguousFrames) % holdbackCapacityFrames
                holdbackCountFrames -= contiguousFrames
                remainingFrames -= contiguousFrames
            }
        }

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
            if remainingLeadingTrim >= Int64(framesRead) {
                remainingLeadingTrim -= Int64(framesRead)
                continue
            }

            let skipFrames = Int(remainingLeadingTrim)
            remainingLeadingTrim = 0
            let effectiveFrames = framesRead - skipFrames
            let startPtr = UnsafePointer(buffer).advanced(by: skipFrames * outputChannels)
            try emitFrames(from: startPtr, count: effectiveFrames)
        }

        guard totalFrames > 0 else {
            throw SequenceCoreError.emptyAudioTrack(fileName: fileName)
        }

        // Verificar que no falte audio respecto a la duración declarada por la cabecera o el contenedor.
        try validateDecodedLength(
            decodedFramesAt48k: totalFrames,
            fileName: fileName,
            sourceFormat: sourceFormat,
            fileASBD: fileASBD,
            expectation: expectation,
            coreAudioFileLengthFrames: declaredCoreAudioFrames,
            packetTableInfo: packetTableInfo
        )

        try writer.finalize()
        return DecodedTrackResult(channelCount: outputChannels, frameCount: totalFrames)
    }

    private func queryPacketTableInfo(extFile: ExtAudioFileRef) -> AudioFilePacketTableInfo? {
        var audioFileID: AudioFileID?
        var audioFileIDSize = UInt32(MemoryLayout<AudioFileID?>.size)
        let idStatus = ExtAudioFileGetProperty(
            extFile,
            kExtAudioFileProperty_AudioFile,
            &audioFileIDSize,
            &audioFileID
        )
        guard idStatus == noErr, let audioFileID else {
            return nil
        }

        var packetTableInfo = AudioFilePacketTableInfo()
        var infoSize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        let infoStatus = AudioFileGetProperty(
            audioFileID,
            kAudioFilePropertyPacketTableInfo,
            &infoSize,
            &packetTableInfo
        )
        guard infoStatus == noErr else {
            return nil
        }
        return packetTableInfo
    }

    private func validateDecodedLength(
        decodedFramesAt48k: Int64,
        fileName: String,
        sourceFormat: AudioFileFormat,
        fileASBD: AudioStreamBasicDescription,
        expectation: PreDecodeAudioExpectation,
        coreAudioFileLengthFrames: Int64?,
        packetTableInfo: AudioFilePacketTableInfo?
    ) throws {
        guard !expectation.isStreamingUnknownLength else {
            return
        }

        let fileSampleRate = fileASBD.mSampleRate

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
            let durationTolerance = effectiveDurationToleranceAt48k(
                sourceFormat: sourceFormat,
                fileASBD: fileASBD,
                expectation: expectation,
                packetTableInfo: packetTableInfo
            )
            if expectedAt48k - decodedFramesAt48k > durationTolerance {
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

    /// Calcula la tolerancia exacta para comparar `mvhd` contra las muestras decodificadas en M4A.
    /// En HE-AAC (`aach` / `aacp`), el núcleo AAC y el reloj del contenedor (`mvhd` y `PacketTableInfo`)
    /// operan a la mitad de la frecuencia real de salida (p. ej. 24 kHz para 48 kHz o 22.05 kHz para 44.1 kHz),
    /// por lo que el `priming` + `remainder` incluido en `mvhd` equivale al doble de tiempo (hasta ~160–220 ms).
    /// Acotamos la tolerancia exactamente a ese priming+remainder (tope de seguridad de 8192 muestras núcleo)
    /// para aceptar HE-AAC sanos sin debilitar la detección de M4A truncados o dañados.
    private func effectiveDurationToleranceAt48k(
        sourceFormat: AudioFileFormat,
        fileASBD: AudioStreamBasicDescription,
        expectation: PreDecodeAudioExpectation,
        packetTableInfo: AudioFilePacketTableInfo?
    ) -> Int64 {
        let baseTolerance = expectation.frameToleranceAt48k
        guard sourceFormat == .m4a, fileASBD.mSampleRate > 0 else {
            return baseTolerance
        }

        let halfRateMVHD: Bool
        if let ts = expectation.m4aContainerTimescale, ts > 0 {
            let ratio = fileASBD.mSampleRate / Double(ts)
            halfRateMVHD = abs(ratio - 2.0) < 0.05
        } else {
            halfRateMVHD = false
        }

        let isHEAAC = (fileASBD.mFormatID == kAudioFormatMPEG4AAC_HE)
            || (fileASBD.mFormatID == kAudioFormatMPEG4AAC_HE_V2)
            || (fileASBD.mFramesPerPacket == 2_048)
            || halfRateMVHD

        guard isHEAAC else {
            return baseTolerance
        }

        let coreSampleRate: Double
        if halfRateMVHD, let ts = expectation.m4aContainerTimescale, ts > 0 {
            coreSampleRate = Double(ts)
        } else {
            coreSampleRate = fileASBD.mSampleRate / 2.0
        }
        guard coreSampleRate > 0 else {
            return baseTolerance
        }

        if let pti = packetTableInfo {
            let priming = max(0, Int64(pti.mPrimingFrames))
            let remainder = max(0, Int64(pti.mRemainderFrames))
            let declaredOverheadCore = min(priming + remainder, 8_192)
            let overheadAt48k = Int64(ceil(Double(declaredOverheadCore) * LibraryAudioFormat.sampleRate / coreSampleRate))
            return max(baseTolerance, overheadAt48k + 1_024)
        }

        // Si un HE-AAC válido no trae `PacketTableInfo`, contemplar hasta 4096 muestras núcleo de priming+remainder.
        let fallbackOverheadAt48k = Int64(ceil(4_096.0 * LibraryAudioFormat.sampleRate / coreSampleRate))
        return max(baseTolerance, fallbackOverheadAt48k + 1_024)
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
