import CSequenceAudio
import Foundation

#if os(macOS)
import CoreAudio

/// Backend de salida multicanal directa sobre Core Audio HAL en macOS (R3, R4, Entrega 3B Parte 3).
/// - Registra directamente `seq_hal_io_proc` (C puro) como `AudioDeviceIOProc`: cero Swift/ARC en el hilo de audio.
/// - Funciona con cualquier interfaz reconocida por macOS y expone todos sus canales sin asumir que son analógicos.
/// - Jamás cambia la frecuencia del dispositivo por su cuenta: solo la cambia cuando el usuario solicita `setSampleRate`.
/// - Detecta desconexión y reconexión; jamás cambia automáticamente a las bocinas de la Mac.
public final class CoreAudioHALOutputBackend: AudioOutputBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.secuencias.coreaudio.listeners", qos: .userInitiated)

    private var activeDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var activeDeviceInfo: AudioOutputDeviceInfo?
    private var watchedDeviceUID: String?
    private var watchedDeviceName: String?
    private var wasDisconnected = false
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false
    private var eventHandler: (@Sendable (AudioBackendEvent) -> Void)?

    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var isAliveListenerBlock: AudioObjectPropertyListenerBlock?
    private var sampleRateListenerBlock: AudioObjectPropertyListenerBlock?
    private var streamConfigListenerBlock: AudioObjectPropertyListenerBlock?

    public init() {
        installSystemDevicesListener()
    }

    deinit {
        stop()
        removeDeviceListenersLocked()
        removeSystemDevicesListener()
    }

    public var currentDevice: AudioOutputDeviceInfo? {
        lock.withLock { activeDeviceInfo }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    public var onEvent: (@Sendable (AudioBackendEvent) -> Void)? {
        get { lock.withLock { eventHandler } }
        set { lock.withLock { eventHandler = newValue } }
    }

    public func availableDevices() -> [AudioOutputDeviceInfo] {
        Self.enumerateOutputDevices().map(\.info)
    }

    @discardableResult
    public func selectDevice(uid: String) throws -> AudioOutputDeviceInfo {
        let found = Self.enumerateOutputDevices().first { $0.info.uid == uid }
        guard let match = found else {
            throw SequenceCoreError.audioDeviceNotFound(uid)
        }

        stop()

        lock.withLock {
            removeDeviceListenersLocked()
            activeDeviceID = match.deviceID
            activeDeviceInfo = match.info
            watchedDeviceUID = match.info.uid
            watchedDeviceName = match.info.name
            wasDisconnected = false
            installDeviceListenersLocked(for: match.deviceID)
        }

        return match.info
    }

    public func refreshCurrentDevice() -> AudioOutputDeviceInfo? {
        let deviceID: AudioDeviceID = lock.withLock { activeDeviceID }
        guard deviceID != kAudioObjectUnknown else {
            return lock.withLock { activeDeviceInfo }
        }
        guard let refreshed = Self.queryDeviceInfo(deviceID: deviceID) else {
            return lock.withLock { activeDeviceInfo }
        }
        lock.withLock {
            if activeDeviceID == deviceID {
                activeDeviceInfo = refreshed
            }
        }
        return refreshed
    }

    @discardableResult
    public func setSampleRate(_ targetSampleRate: Double) throws -> AudioOutputDeviceInfo {
        let (deviceID, currentInfo): (AudioDeviceID, AudioOutputDeviceInfo) = try lock.withLock {
            guard activeDeviceID != kAudioObjectUnknown, let info = activeDeviceInfo else {
                throw SequenceCoreError.audioDeviceNotFound(watchedDeviceUID ?? "(ninguna)")
            }
            return (activeDeviceID, info)
        }

        let liveRate = Self.queryNominalSampleRate(deviceID: deviceID) ?? currentInfo.nominalSampleRate
        if abs(liveRate - targetSampleRate) <= 1.0 {
            let refreshed = Self.queryDeviceInfo(deviceID: deviceID) ?? currentInfo
            lock.withLock { activeDeviceInfo = refreshed }
            return refreshed
        }

        let supportedRanges = Self.queryAvailableNominalSampleRateRanges(deviceID: deviceID)
        let supportsTarget = supportedRanges.contains { range in
            targetSampleRate >= (range.mMinimum - 1.0) && targetSampleRate <= (range.mMaximum + 1.0)
        }

        guard supportsTarget else {
            throw SequenceCoreError.sampleRateMismatch(
                deviceName: currentInfo.name,
                actualSampleRate: liveRate,
                requiredSampleRate: targetSampleRate
            )
        }

        var requestedRate = Float64(targetSampleRate)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float64>.size),
            &requestedRate
        )
        guard status == noErr else {
            throw SequenceCoreError.sampleRateMismatch(
                deviceName: currentInfo.name,
                actualSampleRate: liveRate,
                requiredSampleRate: targetSampleRate
            )
        }

        // Esperar confirmación real del reloj del dispositivo (hasta 500 ms en interfaces USB).
        var verifiedRate = Self.queryNominalSampleRate(deviceID: deviceID) ?? liveRate
        for _ in 0..<50 {
            if abs(verifiedRate - targetSampleRate) <= 1.0 {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
            verifiedRate = Self.queryNominalSampleRate(deviceID: deviceID) ?? verifiedRate
        }

        guard abs(verifiedRate - targetSampleRate) <= 1.0 else {
            throw SequenceCoreError.sampleRateMismatch(
                deviceName: currentInfo.name,
                actualSampleRate: verifiedRate,
                requiredSampleRate: targetSampleRate
            )
        }

        let refreshed = Self.queryDeviceInfo(deviceID: deviceID) ?? currentInfo
        lock.withLock { activeDeviceInfo = refreshed }
        return refreshed
    }

    public func start(enginePointer: OpaquePointer) throws {
        // Consultar el estado real sin cambiar jamás la frecuencia del dispositivo por nuestra cuenta.
        guard let verifiedInfo = refreshCurrentDevice() else {
            throw SequenceCoreError.audioDeviceNotFound(watchedDeviceUID ?? "(ninguna)")
        }
        guard verifiedInfo.outputChannelCount > 0 else {
            throw SequenceCoreError.audioBackendFailed("La interfaz «\(verifiedInfo.name)» no expone canales de salida.")
        }

        let currentDeviceID: AudioDeviceID = try lock.withLock {
            guard activeDeviceID != kAudioObjectUnknown else {
                throw SequenceCoreError.audioDeviceNotFound(watchedDeviceUID ?? "(ninguna)")
            }
            return activeDeviceID
        }

        // Verificar que todos los streams de salida expongan formato virtual PCM Float32 para `seq_hal_io_proc`.
        let streams = Self.queryOutputStreams(deviceID: currentDeviceID)
        for streamID in streams {
            if let asbd = Self.queryStreamVirtualFormat(streamID: streamID) {
                let isFloat32PCM = (asbd.mFormatID == kAudioFormatLinearPCM)
                    && ((asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0)
                    && (asbd.mBitsPerChannel == 32)
                guard isFloat32PCM else {
                    throw SequenceCoreError.audioBackendFailed(
                        "El formato virtual del stream de salida en «\(verifiedInfo.name)» no es PCM Float de 32 bits."
                    )
                }
            }
        }

        try lock.withLock {
            guard activeDeviceID != kAudioObjectUnknown else {
                throw SequenceCoreError.audioDeviceNotFound(watchedDeviceUID ?? "(ninguna)")
            }
            if running {
                return
            }

            // Registrar directamente el callback en C puro (`seq_hal_io_proc`) sin pasar por Swift ni ARC.
            var newIOProcID: AudioDeviceIOProcID?
            let createStatus = AudioDeviceCreateIOProcID(
                activeDeviceID,
                seq_hal_io_proc,
                UnsafeMutableRawPointer(enginePointer),
                &newIOProcID
            )
            guard createStatus == noErr, let validProcID = newIOProcID else {
                throw SequenceCoreError.audioBackendFailed(
                    "No se pudo registrar el callback de salida en «\(verifiedInfo.name)» (OSStatus \(createStatus))."
                )
            }

            let startStatus = AudioDeviceStart(activeDeviceID, validProcID)
            guard startStatus == noErr else {
                AudioDeviceDestroyIOProcID(activeDeviceID, validProcID)
                throw SequenceCoreError.audioBackendFailed(
                    "No se pudo iniciar la salida de audio en «\(verifiedInfo.name)» (OSStatus \(startStatus))."
                )
            }

            ioProcID = validProcID
            running = true
        }
    }

    public func stop() {
        let (deviceID, procID): (AudioDeviceID, AudioDeviceIOProcID?) = lock.withLock {
            let d = activeDeviceID
            let p = ioProcID
            ioProcID = nil
            running = false
            return (d, p)
        }

        if deviceID != kAudioObjectUnknown, let procID {
            _ = AudioDeviceStop(deviceID, procID)
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
        }
    }

    // MARK: - Core Audio Property Listeners (non-RT)

    private func installSystemDevicesListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleSystemDevicesChanged()
        }
        devicesListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
    }

    private func removeSystemDevicesListener() {
        guard let block = devicesListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        devicesListenerBlock = nil
    }

    private func installDeviceListenersLocked(for deviceID: AudioDeviceID) {
        guard deviceID != kAudioObjectUnknown else { return }

        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let aliveBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceAliveChanged(deviceID: deviceID)
        }
        isAliveListenerBlock = aliveBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &aliveAddr, listenerQueue, aliveBlock)

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let rateBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceSampleRateChanged(deviceID: deviceID)
        }
        sampleRateListenerBlock = rateBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, listenerQueue, rateBlock)

        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let streamBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceStreamConfigChanged(deviceID: deviceID)
        }
        streamConfigListenerBlock = streamBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &streamAddr, listenerQueue, streamBlock)
    }

    private func removeDeviceListenersLocked() {
        guard activeDeviceID != kAudioObjectUnknown else { return }
        let deviceID = activeDeviceID

        if let block = isAliveListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            isAliveListenerBlock = nil
        }

        if let block = sampleRateListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            sampleRateListenerBlock = nil
        }

        if let block = streamConfigListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            streamConfigListenerBlock = nil
        }
    }

    private func handleSystemDevicesChanged() {
        let enumerated = Self.enumerateOutputDevices()
        let infos = enumerated.map(\.info)

        enum Transition {
            case none
            case disconnected(uid: String, name: String)
            case reconnected(AudioOutputDeviceInfo)
        }

        var cleanupToRun: (AudioDeviceID, AudioDeviceIOProcID)?

        let (transition, handler): (Transition, (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard let watchedUID = watchedDeviceUID else {
                return (.none, eventHandler)
            }

            if let match = enumerated.first(where: { $0.info.uid == watchedUID }) {
                if wasDisconnected {
                    removeDeviceListenersLocked()
                    activeDeviceID = match.deviceID
                    activeDeviceInfo = match.info
                    watchedDeviceName = match.info.name
                    wasDisconnected = false
                    installDeviceListenersLocked(for: match.deviceID)
                    return (.reconnected(match.info), eventHandler)
                }
                return (.none, eventHandler)
            } else {
                if !wasDisconnected {
                    let name = watchedDeviceName ?? activeDeviceInfo?.name ?? watchedUID
                    wasDisconnected = true
                    removeDeviceListenersLocked()
                    let oldDevice = activeDeviceID
                    let oldProc = ioProcID
                    ioProcID = nil
                    running = false
                    activeDeviceID = kAudioObjectUnknown
                    activeDeviceInfo = nil
                    if oldDevice != kAudioObjectUnknown, let oldProc {
                        cleanupToRun = (oldDevice, oldProc)
                    }
                    return (.disconnected(uid: watchedUID, name: name), eventHandler)
                }
                return (.none, eventHandler)
            }
        }

        if let (oldDevice, oldProc) = cleanupToRun {
            _ = AudioDeviceStop(oldDevice, oldProc)
            _ = AudioDeviceDestroyIOProcID(oldDevice, oldProc)
        }

        handler?(.deviceListChanged(infos))
        switch transition {
        case .none:
            break
        case .disconnected(let uid, let name):
            handler?(.deviceDisconnected(deviceUID: uid, deviceName: name))
        case .reconnected(let info):
            handler?(.deviceReconnected(info))
        }
    }

    private func handleDeviceAliveChanged(deviceID: AudioDeviceID) {
        var isAlive: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &isAlive)
        if status != noErr || isAlive == 0 {
            handleSystemDevicesChanged()
        }
    }

    private func handleDeviceSampleRateChanged(deviceID: AudioDeviceID) {
        guard let rate = Self.queryNominalSampleRate(deviceID: deviceID) else { return }
        let (uid, handler): (String?, (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard deviceID == activeDeviceID, let uid = watchedDeviceUID else {
                return (nil, eventHandler)
            }
            if let refreshed = Self.queryDeviceInfo(deviceID: deviceID) {
                activeDeviceInfo = refreshed
            }
            return (uid, eventHandler)
        }
        if let uid {
            handler?(.sampleRateChanged(deviceUID: uid, newSampleRate: rate))
        }
    }

    private func handleDeviceStreamConfigChanged(deviceID: AudioDeviceID) {
        guard let refreshed = Self.queryDeviceInfo(deviceID: deviceID) else { return }
        let handler: (@Sendable (AudioBackendEvent) -> Void)? = lock.withLock {
            guard deviceID == activeDeviceID else { return nil }
            activeDeviceInfo = refreshed
            return eventHandler
        }
        handler?(.channelConfigurationChanged(refreshed))
    }

    // MARK: - Core Audio Queries

    private struct EnumeratedDevice {
        let deviceID: AudioDeviceID
        let info: AudioOutputDeviceInfo
    }

    private static func enumerateOutputDevices() -> [EnumeratedDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [EnumeratedDevice] = []
        for deviceID in deviceIDs {
            if let info = queryDeviceInfo(deviceID: deviceID), info.outputChannelCount > 0 {
                result.append(EnumeratedDevice(deviceID: deviceID, info: info))
            }
        }
        return result.sorted { $0.info.name.localizedCaseInsensitiveCompare($1.info.name) == .orderedAscending }
    }

    private static func queryDeviceInfo(deviceID: AudioDeviceID) -> AudioOutputDeviceInfo? {
        let outputChannels = queryOutputChannelCount(deviceID: deviceID)
        guard outputChannels > 0 else { return nil }

        guard let uid = queryCFStringProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDeviceUID
        ), !uid.isEmpty else {
            return nil
        }

        let name = queryCFStringProperty(
            deviceID: deviceID,
            selector: kAudioObjectPropertyName
        ) ?? uid

        let manufacturer = queryCFStringProperty(
            deviceID: deviceID,
            selector: kAudioObjectPropertyManufacturer
        ) ?? ""

        let nominalRate = queryNominalSampleRate(deviceID: deviceID) ?? LibraryAudioFormat.sampleRate
        let supportedRates = querySupportedSampleRates(deviceID: deviceID, fallbackRate: nominalRate)
        let transportType = queryTransportType(deviceID: deviceID)
        let isBuiltIn = (transportType == kAudioDeviceTransportTypeBuiltIn)
        let isBluetooth = (transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE)
        let channelNames = queryOutputChannelNames(deviceID: deviceID, channelCount: outputChannels)

        return AudioOutputDeviceInfo(
            uid: uid,
            name: name,
            manufacturer: manufacturer,
            outputChannelCount: outputChannels,
            channelNames: channelNames,
            nominalSampleRate: nominalRate,
            supportedSampleRates: supportedRates,
            isBuiltIn: isBuiltIn,
            isBluetooth: isBluetooth
        )
    }

    private static func queryOutputChannelCount(deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }

        let bufferListPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func queryOutputChannelNames(deviceID: AudioDeviceID, channelCount: Int) -> [String] {
        guard channelCount > 0 else { return [] }
        return (1...channelCount).map { ch in
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyElementName,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: AudioObjectPropertyElement(ch)
            )
            if AudioObjectHasProperty(deviceID, &addr),
               let name = queryCFStringProperty(deviceID: deviceID, address: &addr),
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            return "Salida \(ch)"
        }
    }

    private static func queryNominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return nil
        }
        return Double(rate)
    }

    private static func queryAvailableNominalSampleRateRanges(deviceID: AudioDeviceID) -> [AudioValueRange] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = Array(repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &ranges) == noErr else {
            return []
        }
        return ranges
    }

    private static func querySupportedSampleRates(deviceID: AudioDeviceID, fallbackRate: Double) -> [Double] {
        let ranges = queryAvailableNominalSampleRateRanges(deviceID: deviceID)
        var rates = Set<Double>()
        let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
        for range in ranges {
            if abs(range.mMinimum - range.mMaximum) <= 1.0 {
                rates.insert(range.mMinimum)
            } else {
                for std in standardRates where std >= (range.mMinimum - 1.0) && std <= (range.mMaximum + 1.0) {
                    rates.insert(std)
                }
            }
        }
        if rates.isEmpty {
            rates.insert(fallbackRate)
        }
        return rates.sorted()
    }

    private static func queryTransportType(deviceID: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transportType) == noErr else {
            return nil
        }
        return transportType
    }

    private static func queryOutputStreams(deviceID: AudioDeviceID) -> [AudioStreamID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = Array(repeating: AudioStreamID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &streams) == noErr else {
            return []
        }
        return streams
    }

    private static func queryStreamVirtualFormat(streamID: AudioStreamID) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(streamID, &addr, 0, nil, &size, &asbd) == noErr else {
            return nil
        }
        return asbd
    }

    private static func queryCFStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return queryCFStringProperty(deviceID: deviceID, address: &addr)
    }

    private static func queryCFStringProperty(
        deviceID: AudioDeviceID,
        address: inout AudioObjectPropertyAddress
    ) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let unwrapped = cfStr else {
            return nil
        }
        return unwrapped.takeRetainedValue() as String
    }
}
#endif
