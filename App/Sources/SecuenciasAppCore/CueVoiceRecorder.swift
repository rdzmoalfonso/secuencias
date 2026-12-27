import AVFoundation
import CoreAudio
import Darwin
import Foundation
import SequenceCore

/// Dispositivo de entrada de audio (micrófono) disponible en macOS (C6).
public struct AudioInputDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let channelCount: Int

    public init(uid: String, name: String, sampleRate: Double, channelCount: Int) {
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

// MARK: - Almacenamiento y callbacks no aislados al hilo principal (Swift 6 real-time safe)

/// Almacén seguro entre hilos: guarda cada entrada de la interfaz por separado, a la frecuencia del dispositivo.
/// Vive fuera de `@MainActor` para que el bloque de `installTap` jamás herede aislamiento al hilo principal.
public final class CueVoiceCaptureStorage: @unchecked Sendable {
    /// Una indicación dura segundos; el tope evita llenar la memoria si se olvida detener la grabación.
    public static let maxSeconds: Double = 120

    private let lock = NSLock()
    private var channels: [[Float]] = []
    /// Mayor energía media en un bloque, por entrada: distingue una voz de un ruido constante o un golpe aislado.
    private var loudestBlockEnergy: [Float] = []
    private var peakSinceLastRead: [Float] = []

    public init() {}

    public func reset() {
        lock.withLock {
            channels = []
            loudestBlockEnergy = []
            peakSinceLastRead = []
        }
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.stride
        guard count > 0, channelCount > 0 else { return }
        let maxFrames = Int(Self.maxSeconds * buffer.format.sampleRate)

        lock.withLock {
            if channels.count != channelCount {
                channels = Array(repeating: [], count: channelCount)
                loudestBlockEnergy = Array(repeating: 0, count: channelCount)
                peakSinceLastRead = Array(repeating: 0, count: channelCount)
            }
            guard channels[0].count < maxFrames else { return }
            for ch in 0..<channelCount {
                let source = data[ch]
                var energy: Float = 0
                var peak: Float = 0
                channels[ch].reserveCapacity(channels[ch].count + count)
                for i in 0..<count {
                    let raw = source[i * stride]
                    let value = raw.isFinite ? raw : 0
                    channels[ch].append(value)
                    energy += value * value
                    peak = max(peak, abs(value))
                }
                loudestBlockEnergy[ch] = max(loudestBlockEnergy[ch], energy / Float(count))
                peakSinceLastRead[ch] = max(peakSinceLastRead[ch], peak)
            }
        }
    }

    /// Pico desde la última lectura (para el medidor). Sin entrada fija, el de la entrada con más señal.
    public func consumeLevel(channel: Int?) -> Float {
        lock.withLock {
            let level: Float
            if let channel {
                level = peakSinceLastRead.indices.contains(channel) ? peakSinceLastRead[channel] : 0
            } else {
                level = peakSinceLastRead.max() ?? 0
            }
            for i in peakSinceLastRead.indices { peakSinceLastRead[i] = 0 }
            return level
        }
    }

    /// Entrega la entrada pedida o, si es `nil`, la que tuvo más señal, y vacía el almacén.
    public func drain(channel: Int?) -> (samples: [Float], channel: Int)? {
        lock.withLock {
            defer {
                channels = []
                loudestBlockEnergy = []
                peakSinceLastRead = []
            }
            guard !channels.isEmpty else { return nil }
            let loudest = loudestBlockEnergy.indices.max { loudestBlockEnergy[$0] < loudestBlockEnergy[$1] } ?? 0
            let chosen = channel ?? loudest
            guard channels.indices.contains(chosen) else { return nil }
            return (channels[chosen], chosen)
        }
    }
}

/// Toma terminada: voz en mono 48 kHz y de dónde salió, para poder explicarlo en pantalla.
public struct CueVoiceTake: Sendable {
    public let samples: [Float]
    public let deviceName: String
    /// Entrada de la interfaz contando desde 1.
    public let inputNumber: Int
    public let inputCount: Int

    public var sourceLabelES: String {
        inputCount > 1 ? "«\(deviceName)», entrada \(inputNumber)" : "«\(deviceName)»"
    }
}

/// Estado inmutable de escucha previa para el callback de Core Audio (`AURenderCallback`).
/// - Vive fuera de `@MainActor`.
/// - Cero reservas de memoria, cero cierres Swift aislados y cero `Task` dentro del callback de audio.
/// - Marca el fin con una bandera atómica solo después de que el último bloque ya sonó (tras emitir
///   `requiredSilentBlocksAfterEnd` bloques de silencio posteriores a la última muestra).
public final class CueVoicePreviewRenderState: @unchecked Sendable {
    private let samplesBuffer: UnsafeMutableBufferPointer<Float>
    private let targetChannelsBuffer: UnsafeMutableBufferPointer<Int>
    private let finishedFlagPtr: UnsafeMutablePointer<Int32>
    public let requiredSilentBlocksAfterEnd: Int

    private var cursor: Int = 0
    private var silentBlocksAfterEnd: Int = 0

    public init(
        samples: [Float],
        targetChannelsZeroBased: [Int],
        requiredSilentBlocksAfterEnd: Int = 2
    ) {
        let sBuf = UnsafeMutableBufferPointer<Float>.allocate(capacity: samples.count)
        if !samples.isEmpty {
            _ = sBuf.initialize(from: samples)
        }
        self.samplesBuffer = sBuf

        let chBuf = UnsafeMutableBufferPointer<Int>.allocate(capacity: targetChannelsZeroBased.count)
        if !targetChannelsZeroBased.isEmpty {
            _ = chBuf.initialize(from: targetChannelsZeroBased)
        }
        self.targetChannelsBuffer = chBuf

        let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flag.initialize(to: 0)
        self.finishedFlagPtr = flag
        self.requiredSilentBlocksAfterEnd = max(1, requiredSilentBlocksAfterEnd)
    }

    deinit {
        samplesBuffer.deallocate()
        targetChannelsBuffer.deallocate()
        finishedFlagPtr.deinitialize(count: 1)
        finishedFlagPtr.deallocate()
    }

    /// Bandera atómica consultada desde el hilo principal para detener la unidad una vez que sonó el último bloque.
    public var isFinished: Bool {
        OSAtomicAdd32Barrier(0, finishedFlagPtr) != 0
    }

    /// Posición actual en muestras (solo para pruebas/diagnóstico).
    public var currentCursor: Int { cursor }

    /// Cantidad total de muestras cargadas.
    public var totalSamples: Int { samplesBuffer.count }

    /// Escribe un bloque de audio en `ioData` sin reservar memoria ni bloquear el hilo de audio.
    internal func renderBlock(
        frameCount: Int,
        ioData: UnsafeMutablePointer<AudioBufferList>
    ) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)

        for buf in abl {
            if let data = buf.mData {
                memset(data, 0, Int(buf.mDataByteSize))
            }
        }

        let total = samplesBuffer.count
        let start = cursor

        if start < total {
            let toCopy = min(frameCount, total - start)
            let channelEntryCount = targetChannelsBuffer.count
            for idx in 0..<channelEntryCount {
                let ch = targetChannelsBuffer[idx]
                guard ch >= 0 && ch < abl.count,
                      let rawData = abl[ch].mData else {
                    continue
                }
                let maxFrames = Int(abl[ch].mDataByteSize) / MemoryLayout<Float>.size
                let safeCopy = min(toCopy, maxFrames)
                let ptr = rawData.assumingMemoryBound(to: Float.self)
                for i in 0..<safeCopy {
                    ptr[i] = samplesBuffer[start + i]
                }
            }
            cursor = start + toCopy
            // No marcar como terminado en este bloque: acaba de copiarse a `ioData` y todavía debe sonar en la salida.
            return
        }

        // Todos los bloques de audio ya se copiaron; esperar bloques silenciosos posteriores antes de marcar el fin.
        silentBlocksAfterEnd += 1
        if silentBlocksAfterEnd >= requiredSilentBlocksAfterEnd {
            _ = OSAtomicCompareAndSwap32Barrier(0, 1, finishedFlagPtr)
        }
    }
}

/// Fábrica y definiciones `nonisolated` de los callbacks de audio de grabación y escucha previa.
/// Están declaradas fuera de `@MainActor` para que el compilador Swift 6 no inserte jamás
/// `swift_task_isCurrentExecutor` en el hilo de audio.
public enum CueVoiceAudioCallbacks {
    /// Crea el bloque que se entrega directamente a `AVAudioInputNode.installTap`.
    /// No captura `self` ni ningún valor aislado al actor principal. Guarda todas las entradas sin mezclarlas:
    /// `AVAudioConverter` descarta el sonido al pasar de más de 2 canales a mono.
    public static func makeCaptureTapBlock(storage: CueVoiceCaptureStorage) -> AVAudioNodeTapBlock {
        { inputBuffer, _ in storage.append(inputBuffer) }
    }

    /// Convierte una toma mono completa a 48 kHz.
    public static func convertToLibraryRate(_ samples: [Float], from sampleRate: Double) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0, sampleRate != LibraryAudioFormat.sampleRate else { return samples }
        guard let source = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: LibraryAudioFormat.sampleRate, channels: 1),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(
                  pcmFormat: target,
                  frameCapacity: AVAudioFrameCount(Double(samples.count) * LibraryAudioFormat.sampleRate / sampleRate) + 4_096
              ) else {
            return []
        }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }

        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let feed = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return feed
        }
        guard status != .error, let data = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }

    /// Callback de Core Audio (`@convention(c)`) para la escucha previa, completamente libre de aislamiento `@MainActor`.
    public static let previewRenderCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let renderState = Unmanaged<CueVoicePreviewRenderState>.fromOpaque(inRefCon).takeUnretainedValue()
        renderState.renderBlock(frameCount: Int(inNumberFrames), ioData: ioData)
        return noErr
    }
}

/// Grabador de voz para indicaciones personalizadas y reemplazos universales (C3, C5, C6).
/// - Pide permiso de micrófono únicamente al pulsar Grabar.
/// - Permite elegir la entrada de audio.
/// - Nunca cambia la frecuencia de muestreo del dispositivo de entrada: convierte al vuelo a mono 48 kHz Float32.
/// - Reproduce escuchas previas únicamente por la salida asignada al canal «Indicaciones» (nunca por las bocinas de la Mac por su cuenta).
@MainActor
public final class CueVoiceRecorder {
    private var captureEngine: AVAudioEngine?
    private let captureStorage = CueVoiceCaptureStorage()
    private var isRecordingActive = false
    private var captureSampleRate: Double = LibraryAudioFormat.sampleRate
    private var captureDeviceName = ""
    private var captureInputCount = 0
    private var captureChannel: Int?

    private var previewAudioUnit: AudioUnit?
    private var previewState: CueVoicePreviewRenderState?
    private var previewMonitorTask: Task<Void, Never>?

    public init() {}

    public var isRecording: Bool { isRecordingActive }

    // MARK: - Lista de entradas de audio en macOS (sin activar el micrófono)

    public static func availableInputDevices() -> [AudioInputDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var result: [AudioInputDeviceInfo] = []
        for devID in deviceIDs {
            let inputChannels = inputChannelCount(for: devID)
            guard inputChannels > 0 else { continue }
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: devID) ?? "\(devID)"
            let name = stringProperty(kAudioObjectPropertyName, for: devID) ?? "Entrada \(devID)"
            let rate = nominalSampleRate(for: devID)
            result.append(AudioInputDeviceInfo(uid: uid, name: name, sampleRate: rate, channelCount: inputChannels))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Entrada predeterminada de macOS, o `nil` si no hay ninguna conectada.
    public static func defaultInputDeviceUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID)
    }

    // MARK: - Permiso de micrófono (solo al pulsar Grabar, C6)

    public static func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Grabación sin cambiar frecuencia del dispositivo (C6)

    /// - Parameters:
    ///   - inputDeviceUID: interfaz elegida; `nil` usa la predeterminada de la Mac.
    ///   - inputChannel: entrada de la interfaz contando desde 0; `nil` elige la que tenga más señal.
    public func startRecording(inputDeviceUID: String?, inputChannel: Int? = nil) throws {
        stopPreview()
        guard !isRecordingActive else { return }

        guard let effectiveUID = inputDeviceUID ?? Self.defaultInputDeviceUID(),
              let deviceInfo = Self.availableInputDevices().first(where: { $0.uid == effectiveUID }) else {
            throw SequenceCoreError.audioBackendFailed("No hay ningún micrófono o interfaz con entradas conectado a la Mac.")
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // Seleccionar dispositivo de entrada específico si el usuario eligió uno (sin cambiar su frecuencia).
        if let uid = inputDeviceUID,
           let deviceID = Self.audioDeviceID(forUID: uid),
           let audioUnit = inputNode.audioUnit {
            var mutableID = deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw SequenceCoreError.audioBackendFailed("No se pudo seleccionar la entrada de micrófono elegida (código \(status)).")
            }
        }

        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw SequenceCoreError.audioBackendFailed("La entrada de audio seleccionada no tiene formato válido.")
        }

        captureStorage.reset()
        captureSampleRate = hardwareFormat.sampleRate
        captureDeviceName = deviceInfo.name
        captureInputCount = Int(hardwareFormat.channelCount)
        captureChannel = inputChannel.flatMap { $0 >= 0 && $0 < Int(hardwareFormat.channelCount) ? $0 : nil }

        let tapBlock = CueVoiceAudioCallbacks.makeCaptureTapBlock(storage: captureStorage)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hardwareFormat, block: tapBlock)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw error
        }
        self.captureEngine = engine
        self.isRecordingActive = true
    }

    /// Nivel de la voz mientras se graba (0 a 1), para el medidor.
    public func consumeInputLevel() -> Float {
        isRecordingActive ? captureStorage.consumeLevel(channel: captureChannel) : 0
    }

    /// Detiene la grabación y devuelve la voz convertida a mono 48 kHz Float32; `nil` si no llegó audio.
    @discardableResult
    public func stopRecording() -> CueVoiceTake? {
        guard isRecordingActive else { return nil }
        captureEngine?.inputNode.removeTap(onBus: 0)
        captureEngine?.stop()
        captureEngine = nil
        isRecordingActive = false
        guard let take = captureStorage.drain(channel: captureChannel) else { return nil }
        return CueVoiceTake(
            samples: CueVoiceAudioCallbacks.convertToLibraryRate(take.samples, from: captureSampleRate),
            deviceName: captureDeviceName,
            inputNumber: take.channel + 1,
            inputCount: captureInputCount
        )
    }

    // MARK: - Escucha previa únicamente por la salida de Indicaciones (C6)

    /// Reproduce muestras mono 48 kHz únicamente por la interfaz activa y la salida asignada al canal «Indicaciones».
    /// Nunca redirige a las bocinas integradas de la Mac por su cuenta (C6).
    public func playPreview(
        samples48kMono: [Float],
        device: AudioOutputDeviceInfo,
        assignment: OutputChannelAssignment,
        isSimulatedAudio: Bool,
        onFinished: (@MainActor @Sendable () -> Void)? = nil
    ) throws {
        stopPreview()

        guard !samples48kMono.isEmpty else { return }
        let targetChannels = assignment.referencedChannels.filter { $0 >= 1 && $0 <= device.outputChannelCount }
        guard !targetChannels.isEmpty else {
            throw SequenceCoreError.audioBackendFailed(
                "El canal «Indicaciones» no tiene una salida válida asignada en «\(device.name)». Asigna una salida antes de escuchar la grabación."
            )
        }

        // En modo simulado nunca reproducir por hardware real.
        if isSimulatedAudio {
            let durationSec = Double(samples48kMono.count) / LibraryAudioFormat.sampleRate
            previewMonitorTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(min(400, max(50, Int(durationSec * 1000)))))
                guard !Task.isCancelled else { return }
                self?.previewMonitorTask = nil
                onFinished?()
            }
            return
        }

        guard let deviceID = Self.audioDeviceID(forUID: device.uid) else {
            throw SequenceCoreError.audioDeviceNotFound(device.name)
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw SequenceCoreError.audioBackendFailed("No se pudo crear la unidad de salida HAL para la escucha previa.")
        }

        var unitOpt: AudioUnit?
        var status = AudioComponentInstanceNew(component, &unitOpt)
        guard status == noErr, let unit = unitOpt else {
            throw SequenceCoreError.audioBackendFailed("Error al abrir la salida HAL (código \(status)).")
        }

        var mutableDevID = deviceID
        status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDevID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            throw SequenceCoreError.audioBackendFailed("No se pudo enlazar la escucha previa con «\(device.name)» (código \(status)).")
        }

        // Configurar formato no-intercalado Float32 de `device.outputChannelCount` canales a la tasa actual del dispositivo
        // (sin modificar la frecuencia del hardware, convirtiendo en software si hiciera falta).
        let deviceRate = Self.nominalSampleRate(for: deviceID)
        let playbackSamples: [Float]
        if abs(deviceRate - LibraryAudioFormat.sampleRate) <= 1.0 || deviceRate <= 0 {
            playbackSamples = samples48kMono
        } else {
            playbackSamples = Self.resampleLinear(samples48kMono, fromRate: LibraryAudioFormat.sampleRate, toRate: deviceRate)
        }

        let effectiveRate = deviceRate > 0 ? deviceRate : LibraryAudioFormat.sampleRate
        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: effectiveRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(max(1, device.outputChannelCount)),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            throw SequenceCoreError.audioBackendFailed("No se pudo configurar la salida de indicaciones para escucha previa (código \(status)).")
        }

        let state = CueVoicePreviewRenderState(
            samples: playbackSamples,
            targetChannelsZeroBased: targetChannels.map { $0 - 1 }
        )

        var callbackStruct = AURenderCallbackStruct(
            inputProc: CueVoiceAudioCallbacks.previewRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(state).toOpaque()
        )

        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            throw SequenceCoreError.audioBackendFailed("No se pudo iniciar la reproducción de escucha previa.")
        }

        status = AudioUnitInitialize(unit)
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            throw SequenceCoreError.audioBackendFailed("Error al inicializar la salida de escucha previa (código \(status)).")
        }

        status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            throw SequenceCoreError.audioBackendFailed("Error al arrancar la salida de escucha previa (código \(status)).")
        }

        self.previewState = state
        self.previewAudioUnit = unit

        // Consultar la bandera atómica desde el hilo principal y detener la unidad cuando el último bloque ya sonó.
        self.previewMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if state.isFinished {
                    self?.stopPreview()
                    onFinished?()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    public func stopPreview() {
        previewMonitorTask?.cancel()
        previewMonitorTask = nil
        if let unit = previewAudioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            previewAudioUnit = nil
        }
        previewState = nil
    }

    // MARK: - Helpers Core Audio

    private static func resampleLinear(_ samples: [Float], fromRate: Double, toRate: Double) -> [Float] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0 else { return samples }
        let ratio = toRate / fromRate
        let outCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        var out = [Float](repeating: 0, count: outCount)
        let invRatio = fromRate / toRate
        for i in 0..<outCount {
            let srcPos = Double(i) * invRatio
            let lo = min(samples.count - 1, Int(floor(srcPos)))
            let hi = min(samples.count - 1, lo + 1)
            let frac = Float(srcPos - Double(lo))
            out[i] = samples[lo] * (1.0 - frac) + samples[hi] * frac
        }
        return out
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return 0
        }
        let ablPtr = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return ablPtr.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr else {
            return LibraryAudioFormat.sampleRate
        }
        return rate
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let unmanaged = cfStr else {
            return nil
        }
        return unmanaged.takeRetainedValue() as String
    }

    private static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return nil
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return nil
        }
        for id in deviceIDs {
            if stringProperty(kAudioDevicePropertyDeviceUID, for: id) == uid {
                return id
            }
        }
        return nil
    }
}
