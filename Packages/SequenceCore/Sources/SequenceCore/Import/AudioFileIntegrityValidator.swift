import Foundation

/// Parche mínimo en memoria (sin tocar el archivo en disco) para ayudar a Core Audio con variantes válidas como BW64 o WAV streaming con tamaño 0.
struct HeaderBytePatch: Sendable {
    let offset: Int64
    let bytes: [UInt8]
}

/// Expectativa de integridad y duración extraída de la cabecera/contenedor del archivo sin cargarlo completo en RAM.
struct PreDecodeAudioExpectation: Sendable {
    /// Cantidad esperada de muestras (frames) en la frecuencia de muestreo original, cuando el contenedor la declara.
    let expectedSourceFrames: Int64?
    /// Frecuencia de muestreo declarada por la cabecera (si se obtuvo al inspeccionar el contenedor).
    let expectedSourceSampleRate: Double?
    /// Duración declarada en segundos (por ejemplo, `mvhd` en M4A), cuando está disponible.
    let expectedDurationSeconds: Double?
    /// Escala de tiempo (`timescale`) de `mvhd` en M4A, para detectar contenedores HE-AAC con frecuencia base a la mitad.
    let m4aContainerTimescale: UInt32?
    /// Retardo de codificador declarado en etiqueta LAME/Lavc de MP3 (en muestras de la frecuencia original).
    /// Es `nil` cuando el MP3 no incluye etiqueta LAME/Lavc, para nunca inventar un recorte.
    let mp3DeclaredEncoderDelay: Int?
    /// Relleno final declarado en etiqueta LAME/Lavc de MP3 (en muestras de la frecuencia original).
    let mp3DeclaredEncoderPadding: Int?
    /// Tolerancia máxima permitida de audio faltante al comparar con lo decodificado (en muestras a 48 kHz).
    let frameToleranceAt48k: Int64
    /// Indica si la cabecera usa marcadores de tamaño desconocido propios de grabación en streaming (0 o 0xFFFFFFFF).
    let isStreamingUnknownLength: Bool
    /// Tamaño total del archivo en bytes (usado si hace falta abrir con callbacks de compatibilidad).
    let fileSize: UInt64
    /// Parches opcionales en memoria aplicados solo si `ExtAudioFileOpenURL` no reconoce directamente la variante válida (p. ej. BW64 o WAV streaming con tamaño 0).
    let compatibilityPatches: [HeaderBytePatch]

    init(
        expectedSourceFrames: Int64? = nil,
        expectedSourceSampleRate: Double? = nil,
        expectedDurationSeconds: Double? = nil,
        m4aContainerTimescale: UInt32? = nil,
        mp3DeclaredEncoderDelay: Int? = nil,
        mp3DeclaredEncoderPadding: Int? = nil,
        frameToleranceAt48k: Int64 = 1_024,
        isStreamingUnknownLength: Bool = false,
        fileSize: UInt64 = 0,
        compatibilityPatches: [HeaderBytePatch] = []
    ) {
        self.expectedSourceFrames = expectedSourceFrames
        self.expectedSourceSampleRate = expectedSourceSampleRate
        self.expectedDurationSeconds = expectedDurationSeconds
        self.m4aContainerTimescale = m4aContainerTimescale
        self.mp3DeclaredEncoderDelay = mp3DeclaredEncoderDelay
        self.mp3DeclaredEncoderPadding = mp3DeclaredEncoderPadding
        self.frameToleranceAt48k = frameToleranceAt48k
        self.isStreamingUnknownLength = isStreamingUnknownLength
        self.fileSize = fileSize
        self.compatibilityPatches = compatibilityPatches
    }

    static let none = PreDecodeAudioExpectation()
}

/// Validador ligero en streaming de cabeceras y estructura para WAV/RF64/BW64, AIFF/AIFC, MP3, M4A y FLAC.
/// Nunca carga archivos completos en RAM: lee únicamente bloques pequeños y metadatos mediante `FileHandle`.
enum AudioFileIntegrityValidator {
    /// Inspecciona la estructura binaria del archivo antes de decodificarlo con Core Audio.
    static func inspectBeforeDecode(
        url: URL,
        format: AudioFileFormat
    ) throws -> PreDecodeAudioExpectation {
        let fileName = url.lastPathComponent
        switch format {
        case .wav:
            return try inspectWAV(url: url, fileName: fileName)
        case .aiff:
            return try inspectAIFF(url: url, fileName: fileName)
        case .mp3:
            return try inspectMP3(url: url, fileName: fileName)
        case .m4a:
            return try inspectM4A(url: url, fileName: fileName)
        case .flac:
            return try inspectFLAC(url: url, fileName: fileName)
        case .opus:
            return try inspectOpus(url: url, fileName: fileName)
        }
    }

    // MARK: - WAV / RIFF / RF64 / BW64 / WAVE_FORMAT_EXTENSIBLE

    private static let ksSubtypePCM: [UInt8] = [
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71
    ]

    private static let ksSubtypeIEEEFloat: [UInt8] = [
        0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71
    ]

    private static func inspectWAV(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        guard fileSize >= 12, let header = try readExact(handle, at: 0, count: 12) else {
            // Dejar que Core Audio rechace archivos diminutos/no válidos con un mensaje claro.
            return .none
        }

        let containerID = ascii(header, 0, 4)
        let formType = ascii(header, 8, 4)

        // Si un archivo con extensión .wav en realidad es un AIFF, validarlo como AIFF.
        if containerID == "FORM" && (formType == "AIFF" || formType == "AIFC") {
            return try inspectAIFF(url: url, fileName: fileName)
        }

        guard containerID == "RIFF" || containerID == "RF64" || containerID == "BW64" || containerID == "RIFX" else {
            return .none
        }

        guard formType == "WAVE" else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "la cabecera WAV es inválida (tipo de contenedor «\(formType)»)"
            )
        }

        let isBigEndian = (containerID == "RIFX")
        let isRF64 = (containerID == "RF64" || containerID == "BW64")
        let rawRiffSize = isBigEndian ? readUInt32BE(header, 4) : readUInt32LE(header, 4)

        var compatibilityPatches: [HeaderBytePatch] = []
        if containerID == "BW64" {
            // BW64 comparte el formato binario RF64/ds64; si Core Audio no reconoce 'BW64', se mapea en memoria a 'RF64'.
            compatibilityPatches.append(HeaderBytePatch(offset: 0, bytes: Array("RF64".utf8)))
        }
        if !isRF64 && !isBigEndian && rawRiffSize == 0 && fileSize > 8 {
            let inferredRiff = UInt32(min(fileSize - 8, UInt64(UInt32.max)))
            compatibilityPatches.append(HeaderBytePatch(offset: 4, bytes: encodeUInt32LE(inferredRiff)))
        }

        var ds64DataSize: UInt64?
        var ds64ChunkSizes: [String: UInt64] = [:]
        var isUncompressedPCM = false
        var fmtBlockAlign: UInt16?
        var fmtSampleRate: UInt32?

        var offset: UInt64 = 12

        while offset + 8 <= fileSize {
            guard let chunkHeader = try readExact(handle, at: offset, count: 8) else {
                break
            }
            let chunkID = ascii(chunkHeader, 0, 4)
            let rawSize = isBigEndian ? readUInt32BE(chunkHeader, 4) : readUInt32LE(chunkHeader, 4)
            let payloadStart = offset + 8
            let remainingInFile = fileSize - payloadStart

            // Leer bloque ds64 en archivos RF64/BW64 para tamaños reales de 64 bits.
            if isRF64 && chunkID == "ds64" {
                guard remainingInFile >= 28,
                      let ds64Head = try readExact(handle, at: payloadStart, count: 28) else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo \(containerID) está truncado dentro del bloque 'ds64'"
                    )
                }
                ds64DataSize = readUInt64LE(ds64Head, 8)
                let tableLength = readUInt32LE(ds64Head, 24)
                if tableLength > 0 {
                    let declaredChunkBytes = UInt64(rawSize)
                    let maxEntriesByChunk = declaredChunkBytes > 28 ? (declaredChunkBytes - 28) / 12 : 0
                    let maxEntriesByFile = (remainingInFile - 28) / 12
                    let entriesToRead = min(UInt64(tableLength), min(maxEntriesByChunk, min(maxEntriesByFile, 1_024)))
                    for i in 0..<entriesToRead {
                        let entryOffset = payloadStart + 28 + i * 12
                        if let entry = try readExact(handle, at: entryOffset, count: 12) {
                            let entryID = ascii(entry, 0, 4)
                            let entrySize = readUInt64LE(entry, 4)
                            ds64ChunkSizes[entryID] = entrySize
                        }
                    }
                }
            }

            let effectiveSize: UInt64
            if isRF64 && rawSize == 0xFFFF_FFFF {
                if chunkID == "data" {
                    effectiveSize = ds64DataSize ?? UInt64(rawSize)
                } else if let tableSize = ds64ChunkSizes[chunkID] {
                    effectiveSize = tableSize
                } else {
                    effectiveSize = UInt64(rawSize)
                }
            } else {
                effectiveSize = UInt64(rawSize)
            }

            if chunkID == "fmt " {
                if effectiveSize >= 16 && remainingInFile >= 16,
                   let fmtBase = try readExact(handle, at: payloadStart, count: 16) {
                    let formatTag = isBigEndian ? readUInt16BE(fmtBase, 0) : readUInt16LE(fmtBase, 0)
                    let sampleRate = isBigEndian ? readUInt32BE(fmtBase, 4) : readUInt32LE(fmtBase, 4)
                    let blockAlign = isBigEndian ? readUInt16BE(fmtBase, 12) : readUInt16LE(fmtBase, 12)
                    fmtSampleRate = sampleRate
                    fmtBlockAlign = blockAlign

                    if formatTag == 1 || formatTag == 3 {
                        isUncompressedPCM = true
                    } else if formatTag == 0xFFFE && effectiveSize >= 40 && remainingInFile >= 40,
                              let fmtExt = try readExact(handle, at: payloadStart, count: 40) {
                        let subformatBytes = Array(fmtExt[(fmtExt.startIndex + 24)..<(fmtExt.startIndex + 40)])
                        if subformatBytes == ksSubtypePCM || subformatBytes == ksSubtypeIEEEFloat {
                            isUncompressedPCM = true
                        }
                    }
                }
            }

            if chunkID == "data" {
                let isStreamingPlaceholder: Bool
                if isRF64 {
                    isStreamingPlaceholder = (rawSize == 0)
                        || (rawSize == 0xFFFF_FFFF && (ds64DataSize == nil || ds64DataSize == 0 || ds64DataSize == UInt64.max))
                } else {
                    isStreamingPlaceholder = (rawSize == 0 || rawSize == 0xFFFF_FFFF)
                }

                if isStreamingPlaceholder {
                    if !isRF64 && !isBigEndian && rawSize == 0 && remainingInFile > 0 {
                        let inferredDataSize = UInt32(min(remainingInFile, UInt64(UInt32.max)))
                        compatibilityPatches.append(
                            HeaderBytePatch(offset: Int64(offset + 4), bytes: encodeUInt32LE(inferredDataSize))
                        )
                    }
                    return PreDecodeAudioExpectation(
                        expectedSourceFrames: nil,
                        expectedSourceSampleRate: fmtSampleRate.map(Double.init),
                        expectedDurationSeconds: nil,
                        frameToleranceAt48k: 1_024,
                        isStreamingUnknownLength: true,
                        fileSize: fileSize,
                        compatibilityPatches: compatibilityPatches
                    )
                }

                if remainingInFile < effectiveSize {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo WAV está truncado: la cabecera declara \(effectiveSize) bytes de audio en el bloque 'data', pero solo existen \(remainingInFile) bytes disponibles"
                    )
                }

                var expectedFrames: Int64?
                if isUncompressedPCM, let blockAlign = fmtBlockAlign, blockAlign > 0 {
                    let frames = effectiveSize / UInt64(blockAlign)
                    if frames <= UInt64(Int64.max) {
                        expectedFrames = Int64(frames)
                    }
                }

                // Aceptar bloques extra posteriores a `data` sin exigir que `data` termine exactamente en EOF.
                return PreDecodeAudioExpectation(
                    expectedSourceFrames: expectedFrames,
                    expectedSourceSampleRate: fmtSampleRate.map(Double.init),
                    expectedDurationSeconds: nil,
                    frameToleranceAt48k: 1_024,
                    isStreamingUnknownLength: false,
                    fileSize: fileSize,
                    compatibilityPatches: compatibilityPatches
                )
            }

            // Si un bloque anterior a `data` se extiende más allá del archivo, el archivo está truncado antes de llegar al audio.
            if effectiveSize > remainingInFile {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo WAV está truncado en el bloque '\(chunkID)' (declara \(effectiveSize) bytes pero solo quedan \(remainingInFile) bytes)"
                )
            }

            let pad: UInt64 = effectiveSize & 1
            let (step, ov1) = effectiveSize.addingReportingOverflow(pad)
            let (nextOffset, ov2) = payloadStart.addingReportingOverflow(step)
            if ov1 || ov2 {
                break
            }
            offset = nextOffset
        }

        throw SequenceCoreError.corruptOrUnreadableAudioFile(
            fileName: fileName,
            detail: "el archivo WAV está incompleto o truncado: no contiene el bloque de audio 'data'"
        )
    }

    // MARK: - AIFF / AIFC

    private static let uncompressedAIFCCompressions: Set<String> = [
        "NONE", "sowt", "twos", "fl32", "FL32", "fl64", "FL64", "raw "
    ]

    private static func inspectAIFF(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        guard fileSize >= 12, let header = try readExact(handle, at: 0, count: 12) else {
            return .none
        }

        let containerID = ascii(header, 0, 4)
        let formType = ascii(header, 8, 4)
        guard containerID == "FORM", (formType == "AIFF" || formType == "AIFC") else {
            return .none
        }

        var commChannels: UInt16?
        var commNumSampleFrames: UInt32?
        var commSampleSize: UInt16?
        var commCompression: String?

        var foundSSND = false
        var ssndIsStreamingPlaceholder = false
        var ssndDeclaredAudioBytes: UInt64?

        var offset: UInt64 = 12
        while offset + 8 <= fileSize {
            guard let chunkHeader = try readExact(handle, at: offset, count: 8) else {
                break
            }
            let chunkID = ascii(chunkHeader, 0, 4)
            let rawSize = readUInt32BE(chunkHeader, 4)
            let chunkSize = UInt64(rawSize)
            let payloadStart = offset + 8
            let remainingInFile = fileSize - payloadStart

            if chunkID == "COMM" {
                guard chunkSize >= 18, remainingInFile >= 18,
                      let commData = try readExact(handle, at: payloadStart, count: 18) else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo AIFF está truncado en el bloque 'COMM'"
                    )
                }
                commChannels = readUInt16BE(commData, 0)
                commNumSampleFrames = readUInt32BE(commData, 2)
                commSampleSize = readUInt16BE(commData, 6)

                if formType == "AIFC" && chunkSize >= 22 && remainingInFile >= 22,
                   let compData = try readExact(handle, at: payloadStart + 18, count: 4) {
                    commCompression = ascii(compData, 0, 4)
                }
            } else if chunkID == "SSND" {
                foundSSND = true
                if rawSize == 0 || rawSize == 0xFFFF_FFFF {
                    ssndIsStreamingPlaceholder = true
                } else {
                    guard chunkSize >= 8 else {
                        throw SequenceCoreError.corruptOrUnreadableAudioFile(
                            fileName: fileName,
                            detail: "el bloque 'SSND' del archivo AIFF tiene un tamaño inválido (\(chunkSize) bytes)"
                        )
                    }
                    if remainingInFile < chunkSize {
                        throw SequenceCoreError.corruptOrUnreadableAudioFile(
                            fileName: fileName,
                            detail: "el archivo AIFF está truncado: declara \(chunkSize) bytes en el bloque 'SSND', pero solo existen \(remainingInFile) bytes disponibles"
                        )
                    }
                    guard let ssndPrefix = try readExact(handle, at: payloadStart, count: 8) else {
                        throw SequenceCoreError.corruptOrUnreadableAudioFile(
                            fileName: fileName,
                            detail: "el archivo AIFF está truncado al inicio del bloque 'SSND'"
                        )
                    }
                    let ssndOffset = UInt64(readUInt32BE(ssndPrefix, 0))
                    let headerAndOffset = 8 + ssndOffset
                    guard chunkSize >= headerAndOffset else {
                        throw SequenceCoreError.corruptOrUnreadableAudioFile(
                            fileName: fileName,
                            detail: "el bloque 'SSND' del archivo AIFF es menor que su desplazamiento declarado"
                        )
                    }
                    ssndDeclaredAudioBytes = chunkSize - headerAndOffset
                }
            }

            if chunkSize > remainingInFile {
                if !foundSSND {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo AIFF está truncado en el bloque '\(chunkID)' (declara \(chunkSize) bytes pero solo quedan \(remainingInFile) bytes)"
                    )
                }
                break
            }

            let pad: UInt64 = chunkSize & 1
            let (step, ov1) = chunkSize.addingReportingOverflow(pad)
            let (nextOffset, ov2) = payloadStart.addingReportingOverflow(step)
            if ov1 || ov2 {
                break
            }
            offset = nextOffset
        }

        if !foundSSND {
            if commNumSampleFrames == 0 {
                return .none
            }
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo AIFF está incompleto o truncado: falta el bloque de audio 'SSND'"
            )
        }

        if ssndIsStreamingPlaceholder {
            return PreDecodeAudioExpectation(
                expectedSourceFrames: nil,
                expectedSourceSampleRate: nil,
                expectedDurationSeconds: nil,
                frameToleranceAt48k: 1_024,
                isStreamingUnknownLength: true
            )
        }

        let isUncompressed = (formType == "AIFF")
            || (commCompression.map { uncompressedAIFCCompressions.contains($0) } ?? false)

        if isUncompressed,
           let channels = commChannels, channels > 0,
           let frames = commNumSampleFrames, frames > 0,
           let sampleSize = commSampleSize, sampleSize > 0 {
            let bytesPerSample = UInt64((Int(sampleSize) + 7) / 8)
            let expectedAudioBytes = UInt64(frames) * UInt64(channels) * bytesPerSample
            if let declared = ssndDeclaredAudioBytes, declared < expectedAudioBytes {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo AIFF está truncado: la cabecera 'COMM' declara \(frames) muestras (\(expectedAudioBytes) bytes), pero el bloque 'SSND' solo contiene \(declared) bytes"
                )
            }
            return PreDecodeAudioExpectation(
                expectedSourceFrames: Int64(frames),
                expectedSourceSampleRate: nil,
                expectedDurationSeconds: nil,
                frameToleranceAt48k: 1_024,
                isStreamingUnknownLength: false
            )
        }

        return .none
    }

    // MARK: - MP3 (CBR, VBR, con o sin cabecera Xing/Info/VBRI)

    private struct MPEGFrameHeader {
        let versionBits: UInt8 // 0 = MPEG 2.5, 2 = MPEG 2, 3 = MPEG 1
        let layerBits: UInt8   // 1 = Layer III, 2 = Layer II, 3 = Layer I
        let hasCRC: Bool
        let bitrateBps: Int
        let sampleRate: Int
        let padding: Int
        let channelMode: UInt8 // 3 = mono
        let frameSize: Int
        let samplesPerFrame: Int

        var isMPEG1: Bool { versionBits == 3 }
        var isLayer3: Bool { layerBits == 1 }
        var isMono: Bool { channelMode == 3 }

        func matchesStream(_ other: MPEGFrameHeader) -> Bool {
            versionBits == other.versionBits
                && layerBits == other.layerBits
                && sampleRate == other.sampleRate
        }

        static func parse(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> MPEGFrameHeader? {
            guard b0 == 0xFF, (b1 & 0xE0) == 0xE0 else { return nil }

            let versionBits = (b1 >> 3) & 0x03
            guard versionBits != 1 else { return nil } // reservado

            let layerBits = (b1 >> 1) & 0x03
            guard layerBits != 0 else { return nil } // reservado

            let hasCRC = (b1 & 0x01) == 0
            let bitrateIndex = Int((b2 >> 4) & 0x0F)
            let sampleRateIndex = Int((b2 >> 2) & 0x03)
            let padding = Int((b2 >> 1) & 0x01)
            let channelMode = (b3 >> 6) & 0x03

            guard bitrateIndex > 0 && bitrateIndex < 15 else { return nil }
            guard sampleRateIndex < 3 else { return nil }

            let sampleRate: Int
            switch versionBits {
            case 3: sampleRate = [44_100, 48_000, 32_000][sampleRateIndex]
            case 2: sampleRate = [22_050, 24_000, 16_000][sampleRateIndex]
            default: sampleRate = [11_025, 12_000, 8_000][sampleRateIndex]
            }

            let bitrateKbps: Int
            if versionBits == 3 {
                switch layerBits {
                case 3: // Layer I
                    bitrateKbps = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448][bitrateIndex]
                case 2: // Layer II
                    bitrateKbps = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384][bitrateIndex]
                default: // Layer III
                    bitrateKbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320][bitrateIndex]
                }
            } else {
                if layerBits == 3 {
                    bitrateKbps = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256][bitrateIndex]
                } else {
                    bitrateKbps = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160][bitrateIndex]
                }
            }

            let bitrateBps = bitrateKbps * 1_000
            let frameSize: Int
            let samplesPerFrame: Int

            switch layerBits {
            case 3: // Layer I
                frameSize = ((12 * bitrateBps / sampleRate) + padding) * 4
                samplesPerFrame = 384
            case 2: // Layer II
                frameSize = (144 * bitrateBps / sampleRate) + padding
                samplesPerFrame = 1_152
            default: // Layer III
                if versionBits == 3 {
                    frameSize = (144 * bitrateBps / sampleRate) + padding
                    samplesPerFrame = 1_152
                } else {
                    frameSize = (72 * bitrateBps / sampleRate) + padding
                    samplesPerFrame = 576
                }
            }

            guard frameSize >= 4 else { return nil }
            return MPEGFrameHeader(
                versionBits: versionBits,
                layerBits: layerBits,
                hasCRC: hasCRC,
                bitrateBps: bitrateBps,
                sampleRate: sampleRate,
                padding: padding,
                channelMode: channelMode,
                frameSize: frameSize,
                samplesPerFrame: samplesPerFrame
            )
        }
    }

    private struct MP3MetadataHeader {
        let declaredFrameCount: UInt32?
        /// Presente únicamente cuando existe etiqueta LAME/Lavc/Lavf/GOGO explícita.
        let encoderDelay: Int?
        /// Presente únicamente cuando existe etiqueta LAME/Lavc/Lavf/GOGO explícita.
        let encoderPadding: Int?
    }

    private static func inspectMP3(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        guard fileSize >= 4 else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 es demasiado pequeño (\(fileSize) bytes) y no contiene tramas de audio válidas"
            )
        }

        // 1. Saltar etiquetas ID3v2 al inicio (puede haber más de una).
        var audioStart: UInt64 = 0
        while audioStart + 10 <= fileSize,
              let id3 = try readExact(handle, at: audioStart, count: 10),
              ascii(id3, 0, 3) == "ID3" {
            let b3 = id3[id3.startIndex + 3]
            let b4 = id3[id3.startIndex + 4]
            let flags = id3[id3.startIndex + 5]
            let b6 = id3[id3.startIndex + 6]
            let b7 = id3[id3.startIndex + 7]
            let b8 = id3[id3.startIndex + 8]
            let b9 = id3[id3.startIndex + 9]

            guard b3 < 0xFF, b4 < 0xFF,
                  (b6 & 0x80) == 0, (b7 & 0x80) == 0, (b8 & 0x80) == 0, (b9 & 0x80) == 0 else {
                break
            }

            let tagSize = (UInt64(b6) << 21) | (UInt64(b7) << 14) | (UInt64(b8) << 7) | UInt64(b9)
            let footerSize: UInt64 = (flags & 0x10) != 0 ? 10 : 0
            let nextStart = audioStart + 10 + tagSize + footerSize
            guard nextStart <= fileSize else {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "la etiqueta ID3v2 del archivo MP3 está truncada"
                )
            }
            audioStart = nextStart
        }

        let hadLeadingID3v2 = (audioStart > 0)

        // 2. Descontar etiquetas de metadatos al final (ID3v1, Enhanced ID3v1, APEv2, Lyrics3v2).
        var audioEnd = fileSize
        audioEnd = try stripTrailingMP3Tags(handle: handle, audioStart: audioStart, audioEnd: audioEnd)

        guard audioEnd > audioStart else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 no contiene datos de audio fuera de sus etiquetas de metadatos"
            )
        }

        let reader = BufferedFileReader(handle: handle, fileSize: audioEnd, chunkSize: 65_536)

        // 3. Localizar la primera trama MPEG válida (confirmada por la siguiente trama o EOF).
        // Si no se encuentra ninguna trama confirmada, rechazar siempre en lugar de delegar basura a Core Audio.
        guard let (firstFrameOffset, streamHeader) = try findConfirmedMPEGFrame(
            reader: reader,
            from: audioStart,
            limit: audioEnd,
            matching: nil
        ) else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "no se encontró ninguna trama de audio MPEG confirmada en el archivo MP3"
            )
        }

        // Decisión de seguridad: solo se tolera relleno inicial de hasta 4096 bytes a cero (0x00)
        // inmediatamente después de una etiqueta ID3v2 real. Cualquier otro byte previo (basura al inicio
        // o ceros sin ID3v2) podría corresponder a tramas iniciales perdidas y adelantaría la pista en vivo.
        let leadingSkipped = firstFrameOffset - audioStart
        if leadingSkipped > 0 {
            let isHarmlessID3Padding: Bool
            if hadLeadingID3v2 && leadingSkipped <= 4_096 {
                isHarmlessID3Padding = try isAllZeroBytes(reader: reader, from: audioStart, count: leadingSkipped)
            } else {
                isHarmlessID3Padding = false
            }
            if !isHarmlessID3Padding {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el inicio del archivo MP3 está dañado: existen \(leadingSkipped) bytes inválidos antes de la primera trama de audio, lo que dejaría la pista adelantada fuera de tiempo"
                )
            }
        }

        // 4. Inspeccionar la primera trama en busca de cabecera Xing / Info / VBRI (+ retardo LAME si existe).
        var pos = firstFrameOffset
        var metadataHeader: MP3MetadataHeader?
        var metadataFrameBytes: UInt64 = 0
        if let firstFrameBytes = try reader.readBytes(at: firstFrameOffset, count: streamHeader.frameSize) {
            metadataHeader = parseXingInfoOrVBRI(frameData: firstFrameBytes, header: streamHeader)
            if metadataHeader != nil {
                metadataFrameBytes = UInt64(streamHeader.frameSize)
                pos += metadataFrameBytes
            }
        }

        // 5. Recorrer en streaming todas las tramas MPEG del archivo sin cargar el audio en RAM.
        var validAudioFrames: Int64 = 0
        var validAudioFrameBytes: UInt64 = 0
        var corruptGapBytes: UInt64 = 0
        var corruptGapCount = 0
        var truncatedTailBytes: UInt64 = 0
        var trailingUncoveredBytes: UInt64 = 0

        while pos < audioEnd {
            if pos + 4 <= audioEnd,
               let hBytes = try reader.peek4(at: pos),
               let header = MPEGFrameHeader.parse(hBytes.0, hBytes.1, hBytes.2, hBytes.3),
               header.matchesStream(streamHeader) {
                let frameLen = UInt64(header.frameSize)
                if pos + frameLen <= audioEnd {
                    validAudioFrames += 1
                    validAudioFrameBytes += frameLen
                    pos += frameLen
                    continue
                } else {
                    truncatedTailBytes = audioEnd - pos
                    break
                }
            }

            // Sincronización perdida: buscar la siguiente trama MPEG confirmada.
            if let (resyncPos, _) = try findConfirmedMPEGFrame(
                reader: reader,
                from: pos + 1,
                limit: audioEnd,
                matching: streamHeader
            ) {
                corruptGapBytes += (resyncPos - pos)
                corruptGapCount += 1
                pos = resyncPos
            } else {
                trailingUncoveredBytes = audioEnd - pos
                if trailingUncoveredBytes > 128 {
                    corruptGapBytes += trailingUncoveredBytes
                    corruptGapCount += 1
                }
                break
            }
        }

        // 6. Evaluar integridad estructural del MP3.
        if corruptGapBytes >= 128 {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 está dañado: contiene \(corruptGapBytes) bytes inválidos o a cero entre tramas de audio (\(corruptGapCount) interrupción(es)), lo que dejaría la pista fuera de tiempo"
            )
        }

        if truncatedTailBytes > 0 {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 está truncado: la última trama de audio quedó incompleta (\(truncatedTailBytes) bytes)"
            )
        }

        guard validAudioFrames > 0 else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 no contiene tramas de audio válidas"
            )
        }

        // Exigir que las tramas MPEG válidas cubran prácticamente todo el cuerpo de audio del archivo
        // (descontando ID3v2, relleno a cero tras ID3v2, Xing/Info/VBRI y etiquetas finales ID3v1/APE/Lyrics).
        // Se tolera como máximo 128 bytes residuales al final y >= 98 % de cobertura para aceptar rellenos
        // finales diminutos de codificadores reales sin aceptar archivos de basura con falsos positivos.
        let expectedStreamBytes = audioEnd - audioStart - leadingSkipped - metadataFrameBytes
        let uncoveredBytes = expectedStreamBytes > validAudioFrameBytes ? (expectedStreamBytes - validAudioFrameBytes) : 0
        let coverageRatio = expectedStreamBytes > 0 ? (Double(validAudioFrameBytes) / Double(expectedStreamBytes)) : 0.0
        if expectedStreamBytes == 0 || uncoveredBytes > 128 || coverageRatio < 0.98 {
            let coveragePercent = Int((coverageRatio * 100.0).rounded())
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo MP3 es inválido o está dañado: las tramas MPEG válidas solo cubren el \(coveragePercent)% del archivo (\(validAudioFrameBytes) de \(expectedStreamBytes) bytes)"
            )
        }

        if let declaredFrames = metadataHeader?.declaredFrameCount, declaredFrames > 0 {
            // Algunas herramientas cuentan la propia trama Xing/Info dentro de `declaredFrames` (+1).
            if Int64(declaredFrames) > validAudioFrames + 3 {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo MP3 está incompleto o dañado: su cabecera declara \(declaredFrames) tramas de audio, pero solo contiene \(validAudioFrames) tramas válidas"
                )
            }
        }

        let declaredCount = metadataHeader?.declaredFrameCount.map(Int64.init) ?? 0
        let expectedFrameCount = max(validAudioFrames, declaredCount)
        let rawExpectedSamples = expectedFrameCount * Int64(streamHeader.samplesPerFrame)
        let trimSamples = Int64((metadataHeader?.encoderDelay ?? 0) + (metadataHeader?.encoderPadding ?? 0))
        let expectedSamples = max(0, rawExpectedSamples - trimSamples)

        // Tolerancia justificada para MP3: hasta 3 tramas MPEG (retardo de codificador/decodificador + relleno + posible trama Xing) + margen del remuestreador.
        let ratio = LibraryAudioFormat.sampleRate / Double(streamHeader.sampleRate)
        let toleranceAt48k = max(Int64(ceil(Double(streamHeader.samplesPerFrame) * 3.0 * ratio)) + 512, 2_400)

        return PreDecodeAudioExpectation(
            expectedSourceFrames: expectedSamples,
            expectedSourceSampleRate: Double(streamHeader.sampleRate),
            expectedDurationSeconds: nil,
            mp3DeclaredEncoderDelay: metadataHeader?.encoderDelay,
            mp3DeclaredEncoderPadding: metadataHeader?.encoderPadding,
            frameToleranceAt48k: toleranceAt48k,
            isStreamingUnknownLength: false
        )
    }

    private static func isAllZeroBytes(
        reader: BufferedFileReader,
        from start: UInt64,
        count: UInt64
    ) throws -> Bool {
        var remaining = count
        var offset = start
        while remaining > 0 {
            let chunkCount = Int(min(remaining, 4_096))
            guard let chunk = try reader.readBytes(at: offset, count: chunkCount) else {
                return false
            }
            if chunk.contains(where: { $0 != 0 }) {
                return false
            }
            offset += UInt64(chunkCount)
            remaining -= UInt64(chunkCount)
        }
        return true
    }

    private static func stripTrailingMP3Tags(
        handle: FileHandle,
        audioStart: UInt64,
        audioEnd initialEnd: UInt64
    ) throws -> UInt64 {
        var end = initialEnd
        var changed = true
        while changed && end > audioStart {
            changed = false

            // ID3v1 (128 bytes: "TAG")
            if end >= audioStart + 128,
               let tag = try readExact(handle, at: end - 128, count: 3),
               ascii(tag, 0, 3) == "TAG" {
                end -= 128
                changed = true

                // Enhanced ID3v1 (227 bytes inmediatamente antes de ID3v1: "TAG+")
                if end >= audioStart + 227,
                   let extTag = try readExact(handle, at: end - 227, count: 4),
                   ascii(extTag, 0, 4) == "TAG+" {
                    end -= 227
                }
                continue
            }

            // APEv2 footer (32 bytes: "APETAGEX")
            if end >= audioStart + 32,
               let footer = try readExact(handle, at: end - 32, count: 32),
               ascii(footer, 0, 8) == "APETAGEX" {
                let tagSize = UInt64(readUInt32LE(footer, 12))
                let flags = readUInt32LE(footer, 20)
                let hasHeader = (flags & 0x8000_0000) != 0
                let totalTagSize = tagSize + (hasHeader ? 32 : 0)
                if totalTagSize >= 32 && totalTagSize <= end - audioStart {
                    end -= totalTagSize
                    changed = true
                    continue
                }
            }

            // Lyrics3v2 ("LYRICS200" al final con 6 dígitos ASCII previos)
            if end >= audioStart + 15,
               let tail = try readExact(handle, at: end - 15, count: 15),
               ascii(tail, 6, 9) == "LYRICS200",
               let lenString = String(data: tail[tail.startIndex..<(tail.startIndex + 6)], encoding: .ascii),
               let bodyLen = UInt64(lenString) {
                let totalLen = bodyLen + 15
                if totalLen <= end - audioStart,
                   let begin = try readExact(handle, at: end - totalLen, count: 11),
                   ascii(begin, 0, 11) == "LYRICSBEGIN" {
                    end -= totalLen
                    changed = true
                    continue
                }
            }
        }
        return end
    }

    private static func findConfirmedMPEGFrame(
        reader: BufferedFileReader,
        from start: UInt64,
        limit: UInt64,
        matching expected: MPEGFrameHeader?
    ) throws -> (UInt64, MPEGFrameHeader)? {
        var cursor = start
        while cursor + 4 <= limit {
            guard let b = try reader.peek4(at: cursor) else { break }
            if b.0 == 0xFF, (b.1 & 0xE0) == 0xE0,
               let candidate = MPEGFrameHeader.parse(b.0, b.1, b.2, b.3) {
                if let expected, !candidate.matchesStream(expected) {
                    cursor += 1
                    continue
                }
                let nextPos = cursor + UInt64(candidate.frameSize)
                if nextPos == limit {
                    return (cursor, candidate)
                }
                if nextPos + 4 <= limit,
                   let nextB = try reader.peek4(at: nextPos),
                   let nextHeader = MPEGFrameHeader.parse(nextB.0, nextB.1, nextB.2, nextB.3),
                   nextHeader.matchesStream(candidate) {
                    return (cursor, candidate)
                }
            }
            cursor += 1
        }
        return nil
    }

    private static func parseXingInfoOrVBRI(frameData: Data, header: MPEGFrameHeader) -> MP3MetadataHeader? {
        guard header.isLayer3 else { return nil }

        let sideInfoSize: Int
        if header.isMPEG1 {
            sideInfoSize = header.isMono ? 17 : 32
        } else {
            sideInfoSize = header.isMono ? 9 : 17
        }

        let candidateOffsets = header.hasCRC ? [4 + 2 + sideInfoSize, 4 + sideInfoSize] : [4 + sideInfoSize]
        for xingOffset in candidateOffsets {
            guard xingOffset + 8 <= frameData.count else { continue }
            let tag = ascii(frameData, xingOffset, 4)
            if tag == "Xing" || tag == "Info" {
                let flags = readUInt32BE(frameData, xingOffset + 4)
                var cursor = xingOffset + 8
                var declaredFrames: UInt32?

                if (flags & 0x01) != 0 {
                    guard cursor + 4 <= frameData.count else { return nil }
                    declaredFrames = readUInt32BE(frameData, cursor)
                    cursor += 4
                }
                if (flags & 0x02) != 0 {
                    cursor += 4 // bytes
                }
                if (flags & 0x04) != 0 {
                    cursor += 100 // TOC
                }
                if (flags & 0x08) != 0 {
                    cursor += 4 // quality
                }

                // Leer retardo/relleno LAME/Lavc opcional (3 bytes en offset +21 desde el inicio de la etiqueta LAME).
                // Se comprueba tanto el desplazamiento exacto tras los campos presentes (`cursor`) como el
                // desplazamiento estándar fijo `xingOffset + 120` usado por algunos codificadores.
                var encoderDelay: Int?
                var encoderPadding: Int?
                let lameCandidates = (xingOffset + 120 == cursor) ? [cursor] : [cursor, xingOffset + 120]
                for lameOffset in lameCandidates where lameOffset + 24 <= frameData.count {
                    let vendor = ascii(frameData, lameOffset, 4)
                    if vendor == "LAME" || vendor == "Lavc" || vendor == "Lavf" || vendor == "GOGO" {
                        let d0 = Int(frameData[frameData.startIndex + lameOffset + 21])
                        let d1 = Int(frameData[frameData.startIndex + lameOffset + 22])
                        let d2 = Int(frameData[frameData.startIndex + lameOffset + 23])
                        encoderDelay = (d0 << 4) | (d1 >> 4)
                        encoderPadding = ((d1 & 0x0F) << 8) | d2
                        break
                    }
                }

                return MP3MetadataHeader(
                    declaredFrameCount: declaredFrames,
                    encoderDelay: encoderDelay,
                    encoderPadding: encoderPadding
                )
            }
        }

        // Comprobar cabecera VBRI (Fraunhofer) en desplazamiento fijo 36.
        let vbriOffset = 4 + 32
        if vbriOffset + 18 <= frameData.count && ascii(frameData, vbriOffset, 4) == "VBRI" {
            let declaredFrames = readUInt32BE(frameData, vbriOffset + 14)
            return MP3MetadataHeader(
                declaredFrameCount: declaredFrames,
                encoderDelay: nil,
                encoderPadding: nil
            )
        }

        return nil
    }

    // MARK: - M4A (ISO BMFF / QuickTime)

    private static func inspectM4A(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        guard fileSize >= 8 else {
            return .none
        }

        var offset: UInt64 = 0
        var sawFtypOrMoov = false
        var mvhdDurationSeconds: Double?
        var mvhdTimescale: UInt32?

        while offset < fileSize {
            guard offset + 8 <= fileSize,
                  let boxHeader = try readExact(handle, at: offset, count: 8) else {
                if sawFtypOrMoov {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo M4A está truncado al final del contenedor"
                    )
                }
                return .none
            }

            let size32 = readUInt32BE(boxHeader, 0)
            let boxType = ascii(boxHeader, 4, 4)
            let boxSize: UInt64
            let headerSize: UInt64

            if size32 == 0 {
                boxSize = fileSize - offset
                headerSize = 8
            } else if size32 == 1 {
                guard offset + 16 <= fileSize,
                      let extSizeData = try readExact(handle, at: offset + 8, count: 8) else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo M4A está truncado en la cabecera del bloque '\(boxType)'"
                    )
                }
                let size64 = readUInt64BE(extSizeData, 0)
                guard size64 >= 16 else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el bloque '\(boxType)' del archivo M4A tiene un tamaño inválido"
                    )
                }
                boxSize = size64
                headerSize = 16
            } else {
                guard size32 >= 8 else {
                    if sawFtypOrMoov {
                        throw SequenceCoreError.corruptOrUnreadableAudioFile(
                            fileName: fileName,
                            detail: "el bloque '\(boxType)' del archivo M4A tiene un tamaño inválido (\(size32) bytes)"
                        )
                    }
                    return .none
                }
                boxSize = UInt64(size32)
                headerSize = 8
            }

            if boxType == "ftyp" || boxType == "moov" || boxType == "mdat" {
                sawFtypOrMoov = true
            }

            let remaining = fileSize - offset
            if boxSize > remaining {
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo M4A está truncado: el bloque '\(boxType)' declara \(boxSize) bytes pero solo existen \(remaining) bytes disponibles"
                )
            }

            if boxType == "moov" {
                if let mvhdInfo = try parseMoovDurationInfo(
                    handle: handle,
                    start: offset + headerSize,
                    end: offset + boxSize
                ) {
                    mvhdDurationSeconds = mvhdInfo.durationSeconds
                    mvhdTimescale = mvhdInfo.timescale
                }
            }

            offset += boxSize
        }

        // Tolerancia base de 100 ms (4800 muestras a 48 kHz) para priming/padding LC-AAC respecto a `mvhd`.
        // Para HE-AAC (donde `mvhd` usa la frecuencia base a la mitad y el priming/padding equivale al doble
        // en tiempo real), `StreamingAudioDecoder` ajusta la tolerancia de `mvhd` usando la escala base y
        // `AudioFilePacketTableInfo` sin relajar la detección de cajas truncadas ni de audio faltante.
        return PreDecodeAudioExpectation(
            expectedSourceFrames: nil,
            expectedSourceSampleRate: nil,
            expectedDurationSeconds: mvhdDurationSeconds,
            m4aContainerTimescale: mvhdTimescale,
            frameToleranceAt48k: 4_800,
            isStreamingUnknownLength: false
        )
    }

    private static func parseMoovDurationInfo(
        handle: FileHandle,
        start: UInt64,
        end: UInt64
    ) throws -> (durationSeconds: Double, timescale: UInt32)? {
        var offset = start
        while offset + 8 <= end {
            guard let header = try readExact(handle, at: offset, count: 8) else { break }
            let size32 = readUInt32BE(header, 0)
            let boxType = ascii(header, 4, 4)

            let boxSize: UInt64
            let headerSize: UInt64
            if size32 == 0 {
                boxSize = end - offset
                headerSize = 8
            } else if size32 == 1 {
                guard offset + 16 <= end,
                      let ext = try readExact(handle, at: offset + 8, count: 8) else { break }
                let s64 = readUInt64BE(ext, 0)
                guard s64 >= 16 else { break }
                boxSize = s64
                headerSize = 16
            } else {
                guard size32 >= 8 else { break }
                boxSize = UInt64(size32)
                headerSize = 8
            }

            guard offset + boxSize <= end else { break }

            if boxType == "mvhd" {
                let bodyStart = offset + headerSize
                let bodySize = boxSize - headerSize
                if bodySize >= 20, let body = try readExact(handle, at: bodyStart, count: Int(min(bodySize, 32))) {
                    let version = body[body.startIndex]
                    if version == 0 && body.count >= 20 {
                        let timescale = readUInt32BE(body, 12)
                        let duration = readUInt32BE(body, 16)
                        if timescale > 0 && duration > 0 && duration != 0xFFFF_FFFF {
                            return (Double(duration) / Double(timescale), timescale)
                        }
                    } else if version == 1 && body.count >= 32 {
                        let timescale = readUInt32BE(body, 20)
                        let duration = readUInt64BE(body, 24)
                        if timescale > 0 && duration > 0 && duration != UInt64.max {
                            return (Double(duration) / Double(timescale), timescale)
                        }
                    }
                }
            }

            offset += boxSize
        }
        return nil
    }

    // MARK: - Ogg Opus (RFC 3533 / RFC 7845, recorrido en streaming por páginas)

    /// Tabla CRC-32 directa (MSB-first, polinomio 0x04C11DB7, sin inversión ni XOR final) usada por páginas Ogg.
    private static let oggCRCTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var r = UInt32(i) << 24
            for _ in 0..<8 {
                if (r & 0x8000_0000) != 0 {
                    r = (r << 1) ^ 0x04C1_1DB7
                } else {
                    r <<= 1
                }
            }
            table[i] = r
        }
        return table
    }()

    private static func updateOggCRC(_ crc: UInt32, bytes: Data) -> UInt32 {
        var value = crc
        for byte in bytes {
            let idx = Int(((value >> 24) ^ UInt32(byte)) & 0xFF)
            value = (value << 8) ^ oggCRCTable[idx]
        }
        return value
    }

    private static func inspectOpus(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        // Un contenedor Ogg Opus válido requiere al menos una cabecera de página de 27 bytes + OpusHead.
        // Si el archivo ni siquiera comienza como página Ogg válida, informar como Opus no legible/incompatible.
        guard fileSize >= 27 else {
            throw SequenceCoreError.unsupportedOpusFile(
                fileName: fileName,
                detail: "el archivo es demasiado pequeño (\(fileSize) bytes) para contener un flujo Ogg Opus válido"
            )
        }

        var offset: UInt64 = 0
        var pageIndex: UInt64 = 0
        var sawOpusHead = false
        var activeExpectedSeqBySerial: [UInt32: UInt32] = [:]
        var closedSerials: Set<UInt32> = []
        var lastPageHadEOS = false
        var primarySerial: UInt32?
        var primaryPreSkip: UInt16 = 0
        var primaryFinalGranule: UInt64?
        var streamCount = 0

        while offset < fileSize {
            let remaining = fileSize - offset
            guard remaining >= 27, let header = try readExact(handle, at: offset, count: 27) else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "cabecera Ogg incompleta al inicio del archivo"
                    )
                }
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus está truncado: la página Ogg #\(pageIndex) quedó incompleta (solo quedan \(remaining) bytes)"
                )
            }

            // 1. Verificar firma mágica `OggS` y versión de estructura (0).
            guard ascii(header, 0, 4) == "OggS" else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "no comienza con una cabecera Ogg válida ('OggS')"
                    )
                }
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus está dañado o tiene un hueco en el byte \(offset): se esperaba firma de página 'OggS'"
                )
            }

            let structureVersion = header[header.startIndex + 4]
            guard structureVersion == 0 else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "versión de estructura Ogg no soportada (\(structureVersion))"
                    )
                }
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus tiene una versión de página Ogg inválida (\(structureVersion)) en la página #\(pageIndex)"
                )
            }

            let headerType = header[header.startIndex + 5]
            let isContinuation = (headerType & 0x01) != 0
            let isBOS = (headerType & 0x02) != 0
            let isEOS = (headerType & 0x04) != 0
            let granulePosition = readUInt64LE(header, 6)
            let serialNumber = readUInt32LE(header, 14)
            let pageSequenceNumber = readUInt32LE(header, 18)
            let storedCRC = readUInt32LE(header, 22)
            let segmentCount = Int(header[header.startIndex + 26])

            // 2. Leer tabla de segmentos y cuerpo de la página (máx. ~65 KB por página, siempre en streaming).
            let segTableOffset = offset + 27
            guard segTableOffset + UInt64(segmentCount) <= fileSize,
                  let segmentTable = try readExact(handle, at: segTableOffset, count: segmentCount) else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "la tabla de segmentos Ogg inicial está truncada"
                    )
                }
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus está truncado en la tabla de segmentos de la página Ogg #\(pageIndex)"
                )
            }

            var bodyLength: Int = 0
            for segLen in segmentTable {
                bodyLength += Int(segLen)
            }

            let bodyOffset = segTableOffset + UInt64(segmentCount)
            guard bodyOffset + UInt64(bodyLength) <= fileSize,
                  let body = try readExact(handle, at: bodyOffset, count: bodyLength) else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "la página inicial Ogg está truncada"
                    )
                }
                let availableBody = fileSize > bodyOffset ? (fileSize - bodyOffset) : 0
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus está truncado en la página Ogg #\(pageIndex): declara \(bodyLength) bytes pero solo quedan \(availableBody) bytes"
                )
            }

            // 3. Verificar CRC-32 de la página (con los 4 bytes del campo CRC a cero).
            var headerForCRC = header
            headerForCRC[headerForCRC.startIndex + 22] = 0
            headerForCRC[headerForCRC.startIndex + 23] = 0
            headerForCRC[headerForCRC.startIndex + 24] = 0
            headerForCRC[headerForCRC.startIndex + 25] = 0
            var computedCRC: UInt32 = 0
            computedCRC = updateOggCRC(computedCRC, bytes: headerForCRC)
            computedCRC = updateOggCRC(computedCRC, bytes: segmentTable)
            computedCRC = updateOggCRC(computedCRC, bytes: body)

            guard computedCRC == storedCRC else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "CRC de página Ogg inválido en la cabecera inicial"
                    )
                }
                throw SequenceCoreError.corruptOrUnreadableAudioFile(
                    fileName: fileName,
                    detail: "el archivo Opus está dañado: error de comprobación CRC en la página Ogg #\(pageIndex)"
                )
            }

            // 4. Verificar BOS/EOS y secuencia consecutiva de páginas por flujo lógico.
            if isBOS {
                guard !isContinuation, pageSequenceNumber == 0 else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "la página de inicio (BOS) del archivo Opus tiene secuencia inválida (\(pageSequenceNumber))"
                    )
                }
                guard activeExpectedSeqBySerial[serialNumber] == nil else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo Opus contiene una página BOS duplicada para el flujo \(serialNumber)"
                    )
                }
                // Si el flujo anterior terminó con EOS, permitir encadenamiento válido si trae otra cabecera OpusHead.
                if body.count >= 19 && ascii(body, 0, 8) == "OpusHead" {
                    sawOpusHead = true
                    streamCount += 1
                    if primarySerial == nil {
                        primarySerial = serialNumber
                        primaryPreSkip = readUInt16LE(body, 10)
                    }
                } else if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "el flujo Ogg no contiene una cabecera 'OpusHead' válida"
                    )
                }
                activeExpectedSeqBySerial[serialNumber] = 1
            } else {
                if !sawOpusHead {
                    throw SequenceCoreError.unsupportedOpusFile(
                        fileName: fileName,
                        detail: "la primera página Ogg no tiene marca de inicio de flujo (BOS)"
                    )
                }
                guard let expectedSeq = activeExpectedSeqBySerial[serialNumber] else {
                    let detail = closedSerials.contains(serialNumber)
                        ? "el archivo Opus contiene datos inesperados después de la marca de fin de flujo (EOS)"
                        : "el archivo Opus contiene una página Ogg (#\(pageIndex)) perteneciente a un flujo no iniciado"
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: detail
                    )
                }
                guard pageSequenceNumber == expectedSeq else {
                    throw SequenceCoreError.corruptOrUnreadableAudioFile(
                        fileName: fileName,
                        detail: "el archivo Opus está incompleto o tiene páginas faltantes: se esperaba secuencia Ogg #\(expectedSeq) pero llegó #\(pageSequenceNumber)"
                    )
                }
                activeExpectedSeqBySerial[serialNumber] = expectedSeq &+ 1
            }

            if serialNumber == primarySerial && granulePosition != UInt64.max && granulePosition > 0 {
                primaryFinalGranule = granulePosition
            }

            if isEOS {
                activeExpectedSeqBySerial.removeValue(forKey: serialNumber)
                closedSerials.insert(serialNumber)
            }

            lastPageHadEOS = isEOS
            offset = bodyOffset + UInt64(bodyLength)
            pageIndex += 1
        }

        guard sawOpusHead else {
            throw SequenceCoreError.unsupportedOpusFile(
                fileName: fileName,
                detail: "no se encontró una cabecera 'OpusHead' válida"
            )
        }

        // 5. Exigir marca de fin de flujo (EOS) en la última página y ningún flujo lógico sin cerrar.
        guard lastPageHadEOS && activeExpectedSeqBySerial.isEmpty else {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "el archivo Opus está incompleto o truncado: falta la marca de fin de flujo (EOS) en la última página Ogg"
            )
        }

        // Para un flujo único estándar, el `granule_position` final menos `pre_skip` declara las muestras a 48 kHz.
        var expectedSamplesAt48k: Int64?
        if streamCount == 1, let finalGranule = primaryFinalGranule {
            let skip = UInt64(primaryPreSkip)
            if finalGranule > skip {
                let valid = finalGranule - skip
                if valid <= UInt64(Int64.max) {
                    expectedSamplesAt48k = Int64(valid)
                }
            }
        }

        return PreDecodeAudioExpectation(
            expectedSourceFrames: expectedSamplesAt48k,
            expectedSourceSampleRate: LibraryAudioFormat.sampleRate,
            expectedDurationSeconds: nil,
            frameToleranceAt48k: 2_400,
            isStreamingUnknownLength: false
        )
    }

    // MARK: - FLAC (STREAMINFO)

    private static func inspectFLAC(url: URL, fileName: String) throws -> PreDecodeAudioExpectation {
        let (handle, fileSize) = try openHandle(url: url, fileName: fileName)
        defer { try? handle.close() }

        guard fileSize >= 42, let header = try readExact(handle, at: 0, count: 42) else {
            return .none
        }

        guard ascii(header, 0, 4) == "fLaC" else {
            return .none
        }

        let blockType = header[header.startIndex + 4] & 0x7F
        let blockLength = (Int(header[header.startIndex + 5]) << 16)
            | (Int(header[header.startIndex + 6]) << 8)
            | Int(header[header.startIndex + 7])

        guard blockType == 0, blockLength >= 34 else {
            return .none
        }

        // En STREAMINFO (bytes 8..41 del archivo), el campo empaquetado de 64 bits está en bytes 18..25:
        // 20 bits sampleRate | 3 bits (channels-1) | 5 bits (bps-1) | 36 bits totalSamples
        let packed = readUInt64BE(header, 18)
        let sampleRate = Int((packed >> 44) & 0xF_FFFF)
        let totalSamples = Int64(packed & 0xF_FFFF_FFFF)

        guard sampleRate > 0 else {
            return .none
        }

        if totalSamples == 0 {
            return PreDecodeAudioExpectation(
                expectedSourceFrames: nil,
                expectedSourceSampleRate: Double(sampleRate),
                expectedDurationSeconds: nil,
                frameToleranceAt48k: 1_024,
                isStreamingUnknownLength: true
            )
        }

        return PreDecodeAudioExpectation(
            expectedSourceFrames: totalSamples,
            expectedSourceSampleRate: Double(sampleRate),
            expectedDurationSeconds: nil,
            frameToleranceAt48k: 1_024,
            isStreamingUnknownLength: false
        )
    }

    // MARK: - Utilidades de lectura en streaming

    private final class BufferedFileReader {
        private let handle: FileHandle
        private let fileSize: UInt64
        private let chunkSize: Int
        private var bufferStart: UInt64 = 0
        private var buffer = Data()

        init(handle: FileHandle, fileSize: UInt64, chunkSize: Int) {
            self.handle = handle
            self.fileSize = fileSize
            self.chunkSize = chunkSize
        }

        func peek4(at offset: UInt64) throws -> (UInt8, UInt8, UInt8, UInt8)? {
            guard offset + 4 <= fileSize else { return nil }
            try ensureLoaded(offset: offset, length: 4)
            let rel = Int(offset - bufferStart)
            guard rel >= 0 && rel + 4 <= buffer.count else { return nil }
            let base = buffer.startIndex + rel
            return (buffer[base], buffer[base + 1], buffer[base + 2], buffer[base + 3])
        }

        func readBytes(at offset: UInt64, count: Int) throws -> Data? {
            guard count >= 0, offset + UInt64(count) <= fileSize else { return nil }
            if count <= chunkSize {
                try ensureLoaded(offset: offset, length: count)
                let rel = Int(offset - bufferStart)
                guard rel >= 0 && rel + count <= buffer.count else { return nil }
                let start = buffer.startIndex + rel
                return Data(buffer[start..<(start + count)])
            }
            return try AudioFileIntegrityValidator.readExact(handle, at: offset, count: count)
        }

        private func ensureLoaded(offset: UInt64, length: Int) throws {
            let neededEnd = offset + UInt64(length)
            let loadedEnd = bufferStart + UInt64(buffer.count)
            if offset >= bufferStart && neededEnd <= loadedEnd {
                return
            }
            try handle.seek(toOffset: offset)
            let toRead = Int(min(UInt64(max(chunkSize, length)), fileSize - offset))
            bufferStart = offset
            buffer = (try handle.read(upToCount: toRead)) ?? Data()
        }
    }

    private static func openHandle(url: URL, fileName: String) throws -> (FileHandle, UInt64) {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "no se pudieron leer los atributos del archivo: \(error.localizedDescription)"
            )
        }
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        do {
            let handle = try FileHandle(forReadingFrom: url)
            return (handle, fileSize)
        } catch {
            throw SequenceCoreError.corruptOrUnreadableAudioFile(
                fileName: fileName,
                detail: "no se pudo abrir el archivo para lectura: \(error.localizedDescription)"
            )
        }
    }

    private static func readExact(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data? {
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            return nil
        }
        return data
    }

    private static func ascii(_ data: Data, _ offset: Int, _ length: Int) -> String {
        let start = data.startIndex + offset
        let end = start + length
        return String(bytes: data[start..<end], encoding: .isoLatin1) ?? ""
    }

    private static func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readUInt16BE(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    private static func readUInt64LE(_ data: Data, _ offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, offset))
        let hi = UInt64(readUInt32LE(data, offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt64BE(_ data: Data, _ offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, offset))
        let lo = UInt64(readUInt32BE(data, offset + 4))
        return (hi << 32) | lo
    }

    private static func encodeUInt32LE(_ value: UInt32) -> [UInt8] {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Array($0) }
    }
}
