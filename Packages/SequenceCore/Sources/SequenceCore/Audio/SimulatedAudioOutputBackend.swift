import CSequenceAudio
import Foundation

/// Salida de audio multicanal simulada (sin hardware ni sonido real) para pruebas deterministas (A1, A2, R3, R4).
/// Invoca exactamente el mismo callback de render C (`seq_engine_render`) que usa Core Audio HAL en producción.
public final class SimulatedAudioOutputBackend: AudioOutputBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var devicesByUID: [String: AudioOutputDeviceInfo]
    private var deviceOrder: [String]
    private var selectedUID: String?
    private var disconnectedSnapshot: AudioOutputDeviceInfo?
    private var enginePointer: OpaquePointer?
    private var running = false
    private var eventHandler: (@Sendable (AudioBackendEvent) -> Void)?

    public init(devices: [AudioOutputDeviceInfo]) {
        var map: [String: AudioOutputDeviceInfo] = [:]
        var order: [String] = []
        for device in devices {
            map[device.uid] = device
            order.append(device.uid)
        }
        self.devicesByUID = map
        self.deviceOrder = order
    }

    /// Constructor de conveniencia con una única interfaz simulada de `outputChannelCount` salidas a 48 kHz.
    public convenience init(
        uid: String = "sim-interface-10ch",
        name: String = "Interfaz Simulada",
        outputChannelCount: Int = 10,
        channelNames: [String]? = nil,
        nominalSampleRate: Double = LibraryAudioFormat.sampleRate,
        supportedSampleRates: [Double] = [LibraryAudioFormat.sampleRate],
        isBuiltIn: Bool = false,
        isBluetooth: Bool = false
    ) {
        let device = AudioOutputDeviceInfo(
            uid: uid,
            name: name,
            manufacturer: "Simulación",
            outputChannelCount: outputChannelCount,
            channelNames: channelNames,
            nominalSampleRate: nominalSampleRate,
            supportedSampleRates: supportedSampleRates,
            isBuiltIn: isBuiltIn,
            isBluetooth: isBluetooth
        )
        self.init(devices: [device])
    }

    public var currentDevice: AudioOutputDeviceInfo? {
        lock.withLock {
            guard let uid = selectedUID else { return nil }
            return devicesByUID[uid]
        }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    public var onEvent: (@Sendable (AudioBackendEvent) -> Void)? {
        get { lock.withLock { eventHandler } }
        set { lock.withLock { eventHandler = newValue } }
    }

    public func availableDevices() -> [AudioOutputDeviceInfo] {
        lock.withLock {
            deviceOrder.compactMap { devicesByUID[$0] }
        }
    }

    @discardableResult
    public func selectDevice(uid: String) throws -> AudioOutputDeviceInfo {
        try lock.withLock {
            guard let device = devicesByUID[uid] else {
                throw SequenceCoreError.audioDeviceNotFound(uid)
            }
            selectedUID = uid
            disconnectedSnapshot = nil
            return device
        }
    }

    public func refreshCurrentDevice() -> AudioOutputDeviceInfo? {
        currentDevice
    }

    @discardableResult
    public func setSampleRate(_ targetSampleRate: Double) throws -> AudioOutputDeviceInfo {
        try lock.withLock {
            guard let uid = selectedUID, let device = devicesByUID[uid] else {
                throw SequenceCoreError.audioDeviceNotFound(selectedUID ?? "(ninguna)")
            }
            if abs(device.nominalSampleRate - targetSampleRate) <= 1.0 {
                return device
            }
            guard device.supportedSampleRates.contains(where: { abs($0 - targetSampleRate) <= 1.0 }) else {
                throw SequenceCoreError.sampleRateMismatch(
                    deviceName: device.name,
                    actualSampleRate: device.nominalSampleRate,
                    requiredSampleRate: targetSampleRate
                )
            }

            let updated = AudioOutputDeviceInfo(
                uid: device.uid,
                name: device.name,
                manufacturer: device.manufacturer,
                outputChannelCount: device.outputChannelCount,
                channelNames: device.channelNames,
                nominalSampleRate: targetSampleRate,
                supportedSampleRates: device.supportedSampleRates,
                isBuiltIn: device.isBuiltIn,
                isBluetooth: device.isBluetooth
            )
            devicesByUID[uid] = updated
            return updated
        }
    }

    public func start(enginePointer: OpaquePointer) throws {
        try lock.withLock {
            guard let uid = selectedUID, let device = devicesByUID[uid] else {
                throw SequenceCoreError.audioDeviceNotFound(selectedUID ?? "(ninguna)")
            }
            guard device.nominalSampleRate >= 8_000.0 && device.nominalSampleRate <= 384_000.0 else {
                throw SequenceCoreError.sampleRateMismatch(
                    deviceName: device.name,
                    actualSampleRate: device.nominalSampleRate,
                    requiredSampleRate: LibraryAudioFormat.sampleRate
                )
            }
            self.enginePointer = enginePointer
            self.running = true
        }
    }

    public func stop() {
        lock.withLock {
            running = false
        }
    }

    // MARK: - Extracción determinista de muestras (pull mode sin hardware)

    /// Ejecuta un único callback real (`seq_engine_render`) de `frameCount` muestras y devuelve
    /// un arreglo `[canal][muestra]` con la señal exacta entregada a cada salida discreta.
    public func renderNextBlock(frameCount: Int) -> [[Float]] {
        let (ptr, channelCount, isActive): (OpaquePointer?, Int, Bool) = lock.withLock {
            let count = selectedUID.flatMap { devicesByUID[$0]?.outputChannelCount } ?? 0
            return (enginePointer, count, running)
        }

        guard channelCount > 0, frameCount > 0 else {
            return []
        }

        var output = Array(repeating: Array(repeating: Float(0.0), count: frameCount), count: channelCount)
        guard isActive, let ptr else {
            return output
        }

        let flatCount = channelCount * frameCount
        var flatBuffer = Array(repeating: Float(0.0), count: flatCount)
        flatBuffer.withUnsafeMutableBufferPointer { flatPtr in
            var views = [SeqChannelBuffer]()
            views.reserveCapacity(channelCount)
            for ch in 0..<channelCount {
                views.append(SeqChannelBuffer(data: flatPtr.baseAddress!.advanced(by: ch * frameCount), stride: 1))
            }
            views.withUnsafeBufferPointer { viewsPtr in
                seq_engine_render(ptr, viewsPtr.baseAddress, UInt32(channelCount), UInt32(frameCount))
            }
        }

        for ch in 0..<channelCount {
            let start = ch * frameCount
            output[ch] = Array(flatBuffer[start..<(start + frameCount)])
        }
        return output
    }

    /// Renderiza `totalFrames` divididos en callbacks consecutivos de tamaño `blockSize` (p. ej. 256 muestras).
    public func renderTotalFrames(_ totalFrames: Int, blockSize: Int = 256) -> [[Float]] {
        let channelCount = lock.withLock {
            selectedUID.flatMap { devicesByUID[$0]?.outputChannelCount } ?? 0
        }
        guard channelCount > 0, totalFrames > 0 else {
            return []
        }

        var accumulated = Array(repeating: [Float](), count: channelCount)
        for ch in 0..<channelCount {
            accumulated[ch].reserveCapacity(totalFrames)
        }

        var remaining = totalFrames
        let chunk = max(1, blockSize)
        while remaining > 0 {
            let n = min(remaining, chunk)
            let block = renderNextBlock(frameCount: n)
            guard block.count == channelCount else { break }
            for ch in 0..<channelCount {
                accumulated[ch].append(contentsOf: block[ch])
            }
            remaining -= n
        }
        return accumulated
    }

    // MARK: - Simulación de eventos de hardware (R3 / R4)

    /// Agrega o actualiza un dispositivo disponible en la simulación.
    public func addOrUpdateDevice(_ device: AudioOutputDeviceInfo) {
        let (list, handler): ([AudioOutputDeviceInfo], (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            if devicesByUID[device.uid] == nil {
                deviceOrder.append(device.uid)
            }
            devicesByUID[device.uid] = device
            return (deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
        }
        handler?(.deviceListChanged(list))
    }

    /// Simula la desconexión física de la interfaz actualmente seleccionada (o de un `uid` dado).
    public func simulateDisconnect(deviceUID: String? = nil) {
        let (disconnected, list, handler): (AudioOutputDeviceInfo?, [AudioOutputDeviceInfo], (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            let targetUID = deviceUID ?? selectedUID
            guard let targetUID, let removed = devicesByUID.removeValue(forKey: targetUID) else {
                return (nil, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
            }
            if targetUID == selectedUID {
                disconnectedSnapshot = removed
                running = false
            }
            return (removed, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
        }

        if let disconnected {
            handler?(.deviceDisconnected(deviceUID: disconnected.uid, deviceName: disconnected.name))
            handler?(.deviceListChanged(list))
        }
    }

    /// Simula la reconexión de la interfaz desconectada previamente (o de una versión actualizada).
    public func simulateReconnect(_ updatedDevice: AudioOutputDeviceInfo? = nil) {
        let (reconnected, list, handler): (AudioOutputDeviceInfo?, [AudioOutputDeviceInfo], (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard let target = updatedDevice ?? disconnectedSnapshot else {
                return (nil, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
            }
            if !deviceOrder.contains(target.uid) {
                deviceOrder.append(target.uid)
            }
            devicesByUID[target.uid] = target
            disconnectedSnapshot = nil
            return (target, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
        }

        if let reconnected {
            handler?(.deviceListChanged(list))
            handler?(.deviceReconnected(reconnected))
        }
    }

    /// Simula un cambio externo de frecuencia de muestreo en el dispositivo activo (p. ej. 44.1 kHz desde otra app).
    public func simulateExternalSampleRateChange(to newSampleRate: Double) {
        let (uid, handler): (String?, (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard let uid = selectedUID, let existing = devicesByUID[uid] else {
                return (nil, eventHandler)
            }
            let updated = AudioOutputDeviceInfo(
                uid: existing.uid,
                name: existing.name,
                manufacturer: existing.manufacturer,
                outputChannelCount: existing.outputChannelCount,
                channelNames: existing.channelNames,
                nominalSampleRate: newSampleRate,
                supportedSampleRates: existing.supportedSampleRates,
                isBuiltIn: existing.isBuiltIn,
                isBluetooth: existing.isBluetooth
            )
            devicesByUID[uid] = updated
            return (uid, eventHandler)
        }
        if let uid {
            handler?(.sampleRateChanged(deviceUID: uid, newSampleRate: newSampleRate))
        }
    }

    /// Cambia las frecuencias soportadas y la frecuencia activa del dispositivo simulado (para probar solo 44.1 kHz o 48 kHz sin activar).
    public func simulateSampleRateCapabilities(
        nominalSampleRate: Double,
        supportedSampleRates: [Double],
        isBluetooth: Bool? = nil
    ) {
        let (uid, list, handler): (String?, [AudioOutputDeviceInfo], (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard let uid = selectedUID, let existing = devicesByUID[uid] else {
                return (nil, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
            }
            let updated = AudioOutputDeviceInfo(
                uid: existing.uid,
                name: existing.name,
                manufacturer: existing.manufacturer,
                outputChannelCount: existing.outputChannelCount,
                channelNames: existing.channelNames,
                nominalSampleRate: nominalSampleRate,
                supportedSampleRates: supportedSampleRates,
                isBuiltIn: existing.isBuiltIn,
                isBluetooth: isBluetooth ?? existing.isBluetooth
            )
            devicesByUID[uid] = updated
            return (uid, deviceOrder.compactMap { devicesByUID[$0] }, eventHandler)
        }
        handler?(.deviceListChanged(list))
        if let uid {
            handler?(.sampleRateChanged(deviceUID: uid, newSampleRate: nominalSampleRate))
        }
    }

    /// Simula un cambio en el número de canales expuestos por la interfaz activa (p. ej. cambio de modo ADAT).
    public func simulateChannelCountChange(to newChannelCount: Int, channelNames: [String]? = nil) {
        let (updated, handler): (AudioOutputDeviceInfo?, (@Sendable (AudioBackendEvent) -> Void)?) = lock.withLock {
            guard let uid = selectedUID, let existing = devicesByUID[uid] else {
                return (nil, eventHandler)
            }
            let next = AudioOutputDeviceInfo(
                uid: existing.uid,
                name: existing.name,
                manufacturer: existing.manufacturer,
                outputChannelCount: newChannelCount,
                channelNames: channelNames,
                nominalSampleRate: existing.nominalSampleRate,
                supportedSampleRates: existing.supportedSampleRates,
                isBuiltIn: existing.isBuiltIn,
                isBluetooth: existing.isBluetooth
            )
            devicesByUID[uid] = next
            return (next, eventHandler)
        }
        if let updated {
            handler?(.channelConfigurationChanged(updated))
        }
    }
}
