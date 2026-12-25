import Foundation

private struct RoutingSchemaProbe: Decodable {
    let schemaVersion: Int
}

/// Documentos persistentes compartidos entre `RoutingStore` y `WorkspaceMigrator`.
internal struct LegacyRoutingDocumentV1: Codable {
    var schemaVersion: Int
    var lastSelectedDeviceUID: String?
    var profilesByDeviceUID: [String: DeviceRoutingProfile]
}

internal struct RoutingDocumentV2: Codable {
    var schemaVersion: Int
    var lastSelectedDeviceUID: String?
    var devicesByUID: [String: DeviceAudioConfiguration]
    /// `deviceUID -> (songID.uuidString -> [trackID.uuidString: OutputChannelAssignment])`
    var songRoutesByDeviceUID: [String: [String: [String: OutputChannelAssignment]]]

    static let currentSchemaVersion = 2
}

/// Almacén persistente de salidas por canción y dispositivo, plantillas de dispositivo y fader maestro (v2).
/// Cada cambio se guarda de forma automática y atómica (`write` + `fsync` + `rename`).
public final class RoutingStore: @unchecked Sendable {
    public let rootURL: URL
    public let storageURL: URL

    /// Aviso no vacío si `routing.json` estaba dañado al abrir (se conservó intacto en disco).
    public let loadWarningES: String?

    private let lock = NSLock()
    private var lastSelectedDeviceUID: String?
    private var devicesByUID: [String: DeviceAudioConfiguration]
    private var songRoutesByDeviceUID: [String: [String: [String: OutputChannelAssignment]]]
    private var hasPreservedDamagedFile: Bool

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.storageURL = rootURL.appendingPathComponent("routing.json")

        let fm = FileManager.default
        if fm.fileExists(atPath: storageURL.path) {
            if let rawProbe = try? Data(contentsOf: storageURL),
               let probe = try? AtomicFileStore.makeDecoder().decode(RoutingSchemaProbe.self, from: rawProbe),
               probe.schemaVersion > RoutingDocumentV2.currentSchemaVersion {
                throw SequenceCoreError.unsupportedFutureSchemaVersion(
                    fileName: "routing.json",
                    foundVersion: probe.schemaVersion,
                    maxSupportedVersion: RoutingDocumentV2.currentSchemaVersion
                )
            }
        }

        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        if fm.fileExists(atPath: storageURL.path) {
            do {
                let raw = try Data(contentsOf: storageURL)
                let decoder = AtomicFileStore.makeDecoder()
                if let docV2 = try? decoder.decode(RoutingDocumentV2.self, from: raw),
                   docV2.schemaVersion == RoutingDocumentV2.currentSchemaVersion {
                    self.lastSelectedDeviceUID = docV2.lastSelectedDeviceUID
                    self.devicesByUID = docV2.devicesByUID
                    self.songRoutesByDeviceUID = docV2.songRoutesByDeviceUID
                    self.loadWarningES = nil
                    self.hasPreservedDamagedFile = false
                } else if let docV1 = try? decoder.decode(LegacyRoutingDocumentV1.self, from: raw) {
                    // Lectura de respaldo en memoria si se abrió RoutingStore sin WorkspaceMigrator.
                    self.lastSelectedDeviceUID = docV1.lastSelectedDeviceUID
                    var mappedDevices: [String: DeviceAudioConfiguration] = [:]
                    for (uid, profile) in docV1.profilesByDeviceUID {
                        var template: [TrackCategory: OutputChannelAssignment] = [:]
                        for category in TrackCategory.allCases {
                            template[category] = profile.state(for: category.defaultBusID).outputAssignment
                        }
                        mappedDevices[uid] = DeviceAudioConfiguration(
                            deviceUID: profile.deviceUID,
                            deviceName: profile.deviceName,
                            lastKnownOutputChannelCount: profile.lastKnownOutputChannelCount,
                            masterVolume: MixerGainBounds.unity,
                            templateByCategory: template,
                            updatedAt: profile.updatedAt
                        )
                    }
                    self.devicesByUID = mappedDevices
                    self.songRoutesByDeviceUID = [:]
                    self.loadWarningES = nil
                    self.hasPreservedDamagedFile = false
                } else {
                    // Archivo dañado: avisar y conservar sin sobrescribir ni borrar (A7).
                    self.lastSelectedDeviceUID = nil
                    self.devicesByUID = [:]
                    self.songRoutesByDeviceUID = [:]
                    self.loadWarningES = "El archivo de salidas «routing.json» está dañado y se conservó sin cambios. Se usarán salidas predeterminadas hasta que guardes una configuración nueva."
                    self.hasPreservedDamagedFile = true
                }
            } catch {
                self.lastSelectedDeviceUID = nil
                self.devicesByUID = [:]
                self.songRoutesByDeviceUID = [:]
                self.loadWarningES = "No se pudo leer «routing.json» (\(error.localizedDescription)). El archivo original se conservó sin cambios."
                self.hasPreservedDamagedFile = true
            }
        } else {
            self.lastSelectedDeviceUID = nil
            self.devicesByUID = [:]
            self.songRoutesByDeviceUID = [:]
            self.loadWarningES = nil
            self.hasPreservedDamagedFile = false
        }
    }

    // MARK: - Consultas de dispositivo, plantilla y maestro

    public func selectedDeviceUID() -> String? {
        lock.withLock { lastSelectedDeviceUID }
    }

    public func deviceConfiguration(forDeviceUID deviceUID: String) -> DeviceAudioConfiguration? {
        lock.withLock { devicesByUID[deviceUID] }
    }

    public func allDeviceConfigurations() -> [DeviceAudioConfiguration] {
        lock.withLock {
            Array(devicesByUID.values).sorted {
                $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending
            }
        }
    }

    /// Fader maestro del dispositivo (0 dB = 1.0 por defecto).
    public func masterVolume(forDeviceUID deviceUID: String) -> Float {
        lock.withLock {
            devicesByUID[deviceUID]?.masterVolume ?? MixerGainBounds.unity
        }
    }

    /// Guarda el fader maestro del dispositivo de forma atómica (E5).
    @discardableResult
    public func setMasterVolume(
        _ volume: Float,
        deviceUID: String,
        deviceName: String? = nil,
        outputChannelCount: Int? = nil
    ) throws -> DeviceAudioConfiguration {
        let clamped = MixerGainBounds.clamp(volume)
        return try lock.withLock {
            var config = devicesByUID[deviceUID] ?? DeviceAudioConfiguration(
                deviceUID: deviceUID,
                deviceName: deviceName ?? deviceUID,
                lastKnownOutputChannelCount: max(0, outputChannelCount ?? 2),
                masterVolume: clamped
            )
            if let deviceName { config.deviceName = deviceName }
            if let outputChannelCount { config.lastKnownOutputChannelCount = max(0, outputChannelCount) }
            config.masterVolume = clamped
            config.updatedAt = Date()

            var updatedDevices = devicesByUID
            updatedDevices[deviceUID] = config
            try persistLocked(
                devices: updatedDevices,
                songRoutes: songRoutesByDeviceUID,
                selectedDeviceUID: lastSelectedDeviceUID
            )
            devicesByUID = updatedDevices
            return config
        }
    }

    /// Selecciona una interfaz de audio, carga o crea su configuración por dispositivo y persiste la selección.
    @discardableResult
    public func selectDevice(_ device: AudioOutputDeviceInfo) throws -> DeviceSwitchReport {
        try lock.withLock {
            let previousUID = lastSelectedDeviceUID
            let switchedDevice = (previousUID != nil && previousUID != device.uid)

            var config: DeviceAudioConfiguration
            var createdNewDevice = false
            if var existing = devicesByUID[device.uid] {
                existing.deviceName = device.name
                existing.lastKnownOutputChannelCount = device.outputChannelCount
                existing.updatedAt = Date()
                config = existing
            } else {
                config = DeviceAudioConfiguration(
                    deviceUID: device.uid,
                    deviceName: device.name,
                    lastKnownOutputChannelCount: device.outputChannelCount,
                    masterVolume: MixerGainBounds.unity,
                    templateByCategory: nil
                )
                createdNewDevice = true
            }

            let legacyProfile = Self.makeCompatProfile(from: config, outputChannelCount: device.outputChannelCount)
            let validation = RoutingValidationResult(
                deviceUID: device.uid,
                availableChannels: device.outputChannelCount,
                invalidRoutes: [],
                invalidTracks: []
            )

            var updatedDevices = devicesByUID
            updatedDevices[device.uid] = config

            // Si había un archivo dañado preservado, no sobrescribirlo solo por seleccionar dispositivo
            // a menos que el usuario guarde explícitamente rutas o plantilla.
            if !hasPreservedDamagedFile {
                try persistLocked(
                    devices: updatedDevices,
                    songRoutes: songRoutesByDeviceUID,
                    selectedDeviceUID: device.uid
                )
            }
            devicesByUID = updatedDevices
            lastSelectedDeviceUID = device.uid

            let requiresReview = switchedDevice || createdNewDevice
            return DeviceSwitchReport(
                previousDeviceUID: previousUID,
                device: device,
                deviceConfiguration: config,
                profile: legacyProfile,
                validation: validation,
                requiresRoutingReview: requiresReview
            )
        }
    }

    // MARK: - Rutas por canción y por dispositivo (A6)

    /// Indica si la canción tiene rutas explícitas guardadas para ese dispositivo.
    public func hasSavedRoutes(forSongID songID: UUID, deviceUID: String) -> Bool {
        lock.withLock {
            guard let tracksMap = songRoutesByDeviceUID[deviceUID]?[songID.uuidString] else {
                return false
            }
            return !tracksMap.isEmpty
        }
    }

    /// Resuelve las rutas de todas las pistas de `song` en `device`:
    /// 1) Ruta guardada explícitamente para esa canción y ese dispositivo.
    /// 2) Plantilla del dispositivo para el tipo de instrumento (`TrackCategory`) si existe.
    /// 3) Ruta predeterminada de `DefaultRoutingFactory` según el número de canales (C1).
    public func resolvedRoutes(
        for song: Song,
        device: AudioOutputDeviceInfo
    ) -> [UUID: OutputChannelAssignment] {
        resolvedRoutes(
            for: song,
            deviceUID: device.uid,
            outputChannelCount: device.outputChannelCount
        )
    }

    public func resolvedRoutes(
        for song: Song,
        deviceUID: String,
        outputChannelCount: Int
    ) -> [UUID: OutputChannelAssignment] {
        lock.withLock {
            resolvedRoutesLocked(
                for: song,
                deviceUID: deviceUID,
                outputChannelCount: outputChannelCount
            )
        }
    }

    /// Asigna una salida a una o varias pistas de una canción en el dispositivo activo y persiste atómicamente (A3, A6).
    @discardableResult
    public func setTrackOutputs(
        _ assignment: OutputChannelAssignment,
        forTrackIDs trackIDs: [UUID],
        in song: Song,
        device: AudioOutputDeviceInfo
    ) throws -> [UUID: OutputChannelAssignment] {
        for ch in assignment.referencedChannels where ch < 1 {
            throw SequenceCoreError.invalidOutputChannel(channel: ch, availableChannels: device.outputChannelCount)
        }

        return try lock.withLock {
            var resolved = resolvedRoutesLocked(
                for: song,
                deviceUID: device.uid,
                outputChannelCount: device.outputChannelCount
            )
            var validTrackIDs = Set(song.tracks.map(\.id))
            validTrackIDs.insert(CueTrackSupport.trackID(forSongID: song.id))
            for trackID in trackIDs where validTrackIDs.contains(trackID) {
                resolved[trackID] = assignment
            }

            try saveSongRoutesLocked(resolved, forSongID: song.id, device: device)
            return resolved
        }
    }

    /// Guarda un mapa completo de rutas por pista para una canción y un dispositivo de forma atómica.
    public func setSongRoutes(
        _ routes: [UUID: OutputChannelAssignment],
        forSongID songID: UUID,
        device: AudioOutputDeviceInfo
    ) throws {
        for assignment in routes.values {
            for ch in assignment.referencedChannels where ch < 1 {
                throw SequenceCoreError.invalidOutputChannel(channel: ch, availableChannels: device.outputChannelCount)
            }
        }
        try lock.withLock {
            try saveSongRoutesLocked(routes, forSongID: songID, device: device)
        }
    }

    /// Aplica y guarda las rutas recomendadas de `DefaultRoutingFactory` a todas las pistas de `song` (C3).
    @discardableResult
    public func applyRecommendedDefaults(
        for song: Song,
        device: AudioOutputDeviceInfo
    ) throws -> [UUID: OutputChannelAssignment] {
        var recommended: [UUID: OutputChannelAssignment] = [:]
        for track in song.tracks {
            recommended[track.id] = DefaultRoutingFactory.defaultAssignment(
                for: track.category,
                outputChannelCount: device.outputChannelCount
            )
        }
        try setSongRoutes(recommended, forSongID: song.id, device: device)
        return recommended
    }

    /// Detecta si un mismo tipo de instrumento tiene pistas con salidas distintas en `song` antes de guardar plantilla (A6).
    public func analyzeTemplateConflicts(
        for song: Song,
        device: AudioOutputDeviceInfo
    ) -> [CategoryTemplateConflict] {
        let resolved = resolvedRoutes(for: song, device: device)
        var byCategory: [TrackCategory: [Track]] = [:]
        for track in song.tracks {
            byCategory[track.category, default: []].append(track)
        }

        var conflicts: [CategoryTemplateConflict] = []
        for category in TrackCategory.allCases {
            guard let tracks = byCategory[category], tracks.count > 1 else { continue }
            var order: [OutputChannelAssignment] = []
            var namesByAssignment: [OutputChannelAssignment: [String]] = [:]
            for track in tracks {
                let assignment = resolved[track.id] ?? DefaultRoutingFactory.defaultAssignment(
                    for: category,
                    outputChannelCount: device.outputChannelCount
                )
                if namesByAssignment[assignment] == nil {
                    order.append(assignment)
                }
                namesByAssignment[assignment, default: []].append(track.name)
            }
            if order.count > 1 {
                let options = order.map { assignment in
                    CategoryTemplateConflictOption(
                        assignment: assignment,
                        trackNames: namesByAssignment[assignment] ?? []
                    )
                }
                conflicts.append(CategoryTemplateConflict(category: category, options: options))
            }
        }
        return conflicts
    }

    /// Guarda la plantilla de salidas del dispositivo a partir de la canción actual («Usar estas salidas para canciones nuevas», A6).
    /// No modifica las rutas ya guardadas de ninguna canción existente.
    @discardableResult
    public func saveDeviceTemplate(
        from song: Song,
        device: AudioOutputDeviceInfo,
        resolvedConflicts: [TrackCategory: OutputChannelAssignment] = [:]
    ) throws -> DeviceAudioConfiguration {
        try lock.withLock {
            let resolved = resolvedRoutesLocked(
                for: song,
                deviceUID: device.uid,
                outputChannelCount: device.outputChannelCount
            )

            var config = devicesByUID[device.uid] ?? DeviceAudioConfiguration(
                deviceUID: device.uid,
                deviceName: device.name,
                lastKnownOutputChannelCount: device.outputChannelCount,
                masterVolume: MixerGainBounds.unity,
                templateByCategory: nil
            )
            config.deviceName = device.name
            config.lastKnownOutputChannelCount = device.outputChannelCount

            var template = config.templateByCategory ?? [:]
            var seenCategories = Set<TrackCategory>()
            for track in song.tracks {
                let category = track.category
                if let explicitChoice = resolvedConflicts[category] {
                    template[category] = explicitChoice
                    seenCategories.insert(category)
                } else if !seenCategories.contains(category),
                          let assignment = resolved[track.id] {
                    template[category] = assignment
                    seenCategories.insert(category)
                }
            }

            config.templateByCategory = template
            config.updatedAt = Date()

            var updatedDevices = devicesByUID
            updatedDevices[device.uid] = config

            // Preservar rutas explícitas de la canción actual y de todas las demás canciones existentes sin alterarlas.
            var updatedSongRoutes = songRoutesByDeviceUID
            var deviceSongs = updatedSongRoutes[device.uid] ?? [:]
            if deviceSongs[song.id.uuidString] == nil {
                var serialized: [String: OutputChannelAssignment] = [:]
                for (tid, assignment) in resolved {
                    serialized[tid.uuidString] = assignment
                }
                deviceSongs[song.id.uuidString] = serialized
                updatedSongRoutes[device.uid] = deviceSongs
            }

            try persistLocked(
                devices: updatedDevices,
                songRoutes: updatedSongRoutes,
                selectedDeviceUID: lastSelectedDeviceUID
            )
            devicesByUID = updatedDevices
            songRoutesByDeviceUID = updatedSongRoutes
            return config
        }
    }

    /// Elimina las rutas guardadas de una canción borrada de la biblioteca en todos los dispositivos.
    public func removeSongRoutes(forSongID songID: UUID) throws {
        try lock.withLock {
            let key = songID.uuidString
            var changed = false
            var updated = songRoutesByDeviceUID
            for (deviceUID, var songsMap) in updated {
                if songsMap.removeValue(forKey: key) != nil {
                    updated[deviceUID] = songsMap
                    changed = true
                }
            }
            guard changed else { return }
            try persistLocked(
                devices: devicesByUID,
                songRoutes: updated,
                selectedDeviceUID: lastSelectedDeviceUID
            )
            songRoutesByDeviceUID = updated
        }
    }

    /// Valida las rutas de todas las pistas de una canción en el dispositivo dado (A8).
    public func validateSongRouting(
        for song: Song,
        device: AudioOutputDeviceInfo
    ) -> TrackRoutingValidationResult {
        let routes = resolvedRoutes(for: song, device: device)
        return DefaultRoutingFactory.validateTrackRoutes(
            tracks: song.tracks,
            routes: routes,
            deviceUID: device.uid,
            availableChannels: device.outputChannelCount
        )
    }

    // MARK: - Helpers de compatibilidad heredada (solo lectura)

    public func profile(forDeviceUID deviceUID: String) -> DeviceRoutingProfile? {
        lock.withLock {
            guard let config = devicesByUID[deviceUID] else { return nil }
            return Self.makeCompatProfile(from: config, outputChannelCount: config.lastKnownOutputChannelCount)
        }
    }

    // MARK: - Internos

    /// Resuelve la salida efectiva del canal «Indicaciones» de una canción en `device` (D4):
    /// 1) Salida propia guardada explícitamente para «Indicaciones» en esta canción y dispositivo.
    /// 2) Si no tiene salida propia, hereda la salida de la pista de Guía de esa canción si existe.
    /// 3) Si tampoco hay pista de Guía, usa la salida predeterminada de Guía (plantilla o `DefaultRoutingFactory`).
    public func resolvedCueTrackRoute(
        for song: Song,
        device: AudioOutputDeviceInfo
    ) -> OutputChannelAssignment {
        lock.withLock {
            resolvedCueTrackRouteLocked(
                for: song,
                deviceUID: device.uid,
                outputChannelCount: device.outputChannelCount
            )
        }
    }

    private func resolvedRoutesLocked(
        for song: Song,
        deviceUID: String,
        outputChannelCount: Int
    ) -> [UUID: OutputChannelAssignment] {
        let savedByTrackID = songRoutesByDeviceUID[deviceUID]?[song.id.uuidString]
        let template = devicesByUID[deviceUID]?.templateByCategory
        let cueTrackID = CueTrackSupport.trackID(forSongID: song.id)
        var result: [UUID: OutputChannelAssignment] = [:]
        result.reserveCapacity(song.tracks.count)

        // Primera pasada: resolver todas las pistas importadas.
        for track in song.tracks where track.id != cueTrackID {
            if let explicit = savedByTrackID?[track.id.uuidString] {
                result[track.id] = explicit
            } else if let fromTemplate = template?[track.category] {
                result[track.id] = fromTemplate
            } else {
                result[track.id] = DefaultRoutingFactory.defaultAssignment(
                    for: track.category,
                    outputChannelCount: outputChannelCount
                )
            }
        }

        // Segunda pasada: resolver el canal «Indicaciones» si está presente en `song.tracks` (D4).
        if song.tracks.contains(where: { $0.id == cueTrackID }) {
            if let explicit = savedByTrackID?[cueTrackID.uuidString] {
                result[cueTrackID] = explicit
            } else if let importedGuide = song.tracks.first(where: { $0.id != cueTrackID && $0.category == .guide }),
                      let guideRoute = result[importedGuide.id] {
                result[cueTrackID] = guideRoute
            } else if let fromTemplate = template?[.guide] {
                result[cueTrackID] = fromTemplate
            } else {
                result[cueTrackID] = DefaultRoutingFactory.defaultAssignment(
                    for: TrackCategory.guide,
                    outputChannelCount: outputChannelCount
                )
            }
        }
        return result
    }

    private func resolvedCueTrackRouteLocked(
        for song: Song,
        deviceUID: String,
        outputChannelCount: Int
    ) -> OutputChannelAssignment {
        let savedByTrackID = songRoutesByDeviceUID[deviceUID]?[song.id.uuidString]
        let template = devicesByUID[deviceUID]?.templateByCategory
        let cueTrackID = CueTrackSupport.trackID(forSongID: song.id)

        if let explicit = savedByTrackID?[cueTrackID.uuidString] {
            return explicit
        }
        if let importedGuide = song.tracks.first(where: { $0.id != cueTrackID && $0.category == .guide }) {
            if let explicitGuide = savedByTrackID?[importedGuide.id.uuidString] {
                return explicitGuide
            }
            if let fromTemplate = template?[.guide] {
                return fromTemplate
            }
            return DefaultRoutingFactory.defaultAssignment(
                for: TrackCategory.guide,
                outputChannelCount: outputChannelCount
            )
        }
        if let fromTemplate = template?[.guide] {
            return fromTemplate
        }
        return DefaultRoutingFactory.defaultAssignment(
            for: TrackCategory.guide,
            outputChannelCount: outputChannelCount
        )
    }

    private func saveSongRoutesLocked(
        _ routes: [UUID: OutputChannelAssignment],
        forSongID songID: UUID,
        device: AudioOutputDeviceInfo
    ) throws {
        var updatedDevices = devicesByUID
        if var existing = updatedDevices[device.uid] {
            existing.deviceName = device.name
            existing.lastKnownOutputChannelCount = device.outputChannelCount
            existing.updatedAt = Date()
            updatedDevices[device.uid] = existing
        } else {
            updatedDevices[device.uid] = DeviceAudioConfiguration(
                deviceUID: device.uid,
                deviceName: device.name,
                lastKnownOutputChannelCount: device.outputChannelCount,
                masterVolume: MixerGainBounds.unity,
                templateByCategory: nil
            )
        }

        var updatedSongRoutes = songRoutesByDeviceUID
        var deviceSongs = updatedSongRoutes[device.uid] ?? [:]
        var serialized: [String: OutputChannelAssignment] = [:]
        serialized.reserveCapacity(routes.count)
        for (trackID, assignment) in routes {
            serialized[trackID.uuidString] = assignment
        }
        deviceSongs[songID.uuidString] = serialized
        updatedSongRoutes[device.uid] = deviceSongs

        try persistLocked(
            devices: updatedDevices,
            songRoutes: updatedSongRoutes,
            selectedDeviceUID: lastSelectedDeviceUID
        )
        devicesByUID = updatedDevices
        songRoutesByDeviceUID = updatedSongRoutes
    }

    private func persistLocked(
        devices: [String: DeviceAudioConfiguration],
        songRoutes: [String: [String: [String: OutputChannelAssignment]]],
        selectedDeviceUID: String?
    ) throws {
        // Si `routing.json` estaba dañado al abrir, respaldarlo antes de escribir uno sano nuevo para no perder el original.
        if hasPreservedDamagedFile, FileManager.default.fileExists(atPath: storageURL.path) {
            let backupDir = rootURL.appendingPathComponent("migration-backups", isDirectory: true)
            let damagedCopy = backupDir.appendingPathComponent("damaged-routing.json")
            if !FileManager.default.fileExists(atPath: damagedCopy.path),
               let raw = try? Data(contentsOf: storageURL) {
                try? AtomicFileStore.writeData(raw, to: damagedCopy)
            }
            hasPreservedDamagedFile = false
        }

        let document = RoutingDocumentV2(
            schemaVersion: RoutingDocumentV2.currentSchemaVersion,
            lastSelectedDeviceUID: selectedDeviceUID,
            devicesByUID: devices,
            songRoutesByDeviceUID: songRoutes
        )
        try AtomicFileStore.writeJSON(document, to: storageURL)
    }

    private static func makeCompatProfile(
        from config: DeviceAudioConfiguration,
        outputChannelCount: Int
    ) -> DeviceRoutingProfile {
        let buses = BusID.allCases.map { busID in
            let sampleCat: TrackCategory
            switch busID {
            case .click: sampleCat = .click
            case .guide: sampleCat = .guide
            case .drumsAndPercussion: sampleCat = .drums
            case .bassAndLoops: sampleCat = .bass
            case .keysPadsAndGuitars: sampleCat = .keys
            case .vocalsEffectsAndOther: sampleCat = .vocals
            }
            return BusMixState(
                busID: busID,
                volume: MixerGainBounds.unity,
                isMuted: false,
                outputAssignment: config.defaultAssignment(for: sampleCat, availableChannels: outputChannelCount)
            )
        }
        return DeviceRoutingProfile(
            deviceUID: config.deviceUID,
            deviceName: config.deviceName,
            lastKnownOutputChannelCount: outputChannelCount,
            buses: buses,
            updatedAt: config.updatedAt
        )
    }
}
