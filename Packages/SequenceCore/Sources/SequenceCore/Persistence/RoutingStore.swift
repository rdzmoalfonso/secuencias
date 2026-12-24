import Foundation

private struct RoutingDocument: Codable {
    var schemaVersion: Int
    var lastSelectedDeviceUID: String?
    var profilesByDeviceUID: [String: DeviceRoutingProfile]

    static let currentSchemaVersion = 1
}

/// Almacén persistente de rutas y mezcla de buses por interfaz de audio (R4 / A5).
/// Cada cambio se guarda de forma automática y atómica por dispositivo.
public final class RoutingStore: @unchecked Sendable {
    public let rootURL: URL
    public let storageURL: URL

    private let lock = NSLock()
    private var lastSelectedDeviceUID: String?
    private var profilesByDeviceUID: [String: DeviceRoutingProfile]

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.storageURL = rootURL.appendingPathComponent("routing.json")

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        if let document = try AtomicFileStore.readJSON(RoutingDocument.self, from: storageURL) {
            self.lastSelectedDeviceUID = document.lastSelectedDeviceUID
            self.profilesByDeviceUID = document.profilesByDeviceUID
        } else {
            self.lastSelectedDeviceUID = nil
            self.profilesByDeviceUID = [:]
        }
    }

    /// Identificador de la última interfaz de audio seleccionada por el operador.
    public func selectedDeviceUID() -> String? {
        lock.withLock { lastSelectedDeviceUID }
    }

    /// Devuelve todos los perfiles de ruteo guardados por dispositivo.
    public func allProfiles() -> [DeviceRoutingProfile] {
        lock.withLock {
            Array(profilesByDeviceUID.values).sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        }
    }

    /// Obtiene el perfil guardado para un `deviceUID`, si existe.
    public func profile(forDeviceUID deviceUID: String) -> DeviceRoutingProfile? {
        lock.withLock {
            profilesByDeviceUID[deviceUID]
        }
    }

    /// Selecciona una interfaz de audio, carga o crea su perfil por dispositivo,
    /// valida que todas las salidas existan y devuelve un informe indicando si requiere revisión (R4).
    @discardableResult
    public func selectDevice(_ device: AudioOutputDeviceInfo) throws -> DeviceSwitchReport {
        try lock.withLock {
            let previousUID = lastSelectedDeviceUID
            let switchedDevice = (previousUID != nil && previousUID != device.uid)

            var profile: DeviceRoutingProfile
            var createdNewProfile = false
            if var existing = profilesByDeviceUID[device.uid] {
                existing.deviceName = device.name
                existing.lastKnownOutputChannelCount = device.outputChannelCount
                profile = existing
            } else {
                profile = DefaultRoutingFactory.makeDefaultProfile(for: device)
                createdNewProfile = true
            }

            let validation = DefaultRoutingFactory.validate(
                profile: profile,
                availableChannels: device.outputChannelCount
            )

            var updatedProfiles = profilesByDeviceUID
            updatedProfiles[device.uid] = profile
            try persistLocked(
                profiles: updatedProfiles,
                selectedDeviceUID: device.uid
            )
            profilesByDeviceUID = updatedProfiles
            lastSelectedDeviceUID = device.uid

            let requiresReview = switchedDevice || createdNewProfile || !validation.isValid
            return DeviceSwitchReport(
                previousDeviceUID: previousUID,
                device: device,
                profile: profile,
                validation: validation,
                requiresRoutingReview: requiresReview
            )
        }
    }

    /// Guarda o reemplaza el perfil completo de un dispositivo de forma atómica.
    @discardableResult
    public func saveProfile(_ profile: DeviceRoutingProfile) throws -> DeviceRoutingProfile {
        try lock.withLock {
            var updated = profilesByDeviceUID
            var stamped = profile
            stamped.updatedAt = Date()
            updated[profile.deviceUID] = stamped
            try persistLocked(profiles: updated, selectedDeviceUID: lastSelectedDeviceUID)
            profilesByDeviceUID = updated
            return stamped
        }
    }

    /// Actualiza volumen, mute o asignación de salida de un bus para una interfaz dada y persiste atómicamente.
    @discardableResult
    public func updateBus(
        deviceUID: String,
        deviceName: String? = nil,
        outputChannelCount: Int? = nil,
        busID: BusID,
        volume: Float? = nil,
        isMuted: Bool? = nil,
        outputAssignment: OutputChannelAssignment? = nil
    ) throws -> DeviceRoutingProfile {
        if let assignment = outputAssignment {
            for channel in assignment.referencedChannels where channel < 1 {
                throw SequenceCoreError.invalidOutputChannel(
                    channel: channel,
                    availableChannels: outputChannelCount ?? 0
                )
            }
        }

        return try lock.withLock {
            var profile: DeviceRoutingProfile
            if let existing = profilesByDeviceUID[deviceUID] {
                profile = existing
                if let deviceName {
                    profile.deviceName = deviceName
                }
                if let outputChannelCount {
                    profile.lastKnownOutputChannelCount = max(0, outputChannelCount)
                }
            } else {
                let count = max(0, outputChannelCount ?? 2)
                let placeholder = AudioOutputDeviceInfo(
                    uid: deviceUID,
                    name: deviceName ?? deviceUID,
                    outputChannelCount: count
                )
                profile = DefaultRoutingFactory.makeDefaultProfile(for: placeholder)
            }

            var busState = profile.state(for: busID)
            if let volume {
                busState.volume = MixerGainBounds.clamp(volume)
            }
            if let isMuted {
                busState.isMuted = isMuted
            }
            if let outputAssignment {
                busState.outputAssignment = outputAssignment
            }
            profile.setState(busState)

            var updated = profilesByDeviceUID
            updated[deviceUID] = profile
            try persistLocked(profiles: updated, selectedDeviceUID: lastSelectedDeviceUID)
            profilesByDeviceUID = updated
            return profile
        }
    }

    /// Restablece el ruteo de una interfaz a los valores predeterminados según su cantidad de salidas.
    @discardableResult
    public func resetProfileToDefaults(for device: AudioOutputDeviceInfo) throws -> DeviceRoutingProfile {
        let defaults = DefaultRoutingFactory.makeDefaultProfile(for: device)
        return try saveProfile(defaults)
    }

    /// Valida el perfil actual de una interfaz contra los canales reportados actualmente por el dispositivo.
    public func validateRouting(for device: AudioOutputDeviceInfo) -> RoutingValidationResult {
        lock.withLock {
            let profile = profilesByDeviceUID[device.uid] ?? DefaultRoutingFactory.makeDefaultProfile(for: device)
            return DefaultRoutingFactory.validate(
                profile: profile,
                availableChannels: device.outputChannelCount
            )
        }
    }

    // MARK: - Persistencia

    private func persistLocked(
        profiles: [String: DeviceRoutingProfile],
        selectedDeviceUID: String?
    ) throws {
        let document = RoutingDocument(
            schemaVersion: RoutingDocument.currentSchemaVersion,
            lastSelectedDeviceUID: selectedDeviceUID,
            profilesByDeviceUID: profiles
        )
        try AtomicFileStore.writeJSON(document, to: storageURL)
    }
}
