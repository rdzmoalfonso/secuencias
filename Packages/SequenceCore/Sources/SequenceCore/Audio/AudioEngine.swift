import CSequenceAudio
import Foundation

/// Motor de audio multipista en tiempo real y consola por pista (Entrega 3B).
/// - Un solo callback de salida y un solo reloj en muestras compartidos por todas las pistas.
/// - Cada pista se rutea directamente a su salida mono, par estéreo o «Sin salida», sin buses intermedios.
/// - Fader maestro por dispositivo y medidores post-fader publicados con atómicos sin bloqueos.
/// - El callback de audio vive completamente en C (`CSequenceAudio`): cero reservas de memoria,
///   cero bloqueos, cero lectura de disco, cero logs, cero Objective-C, cero Swift y cero ARC.
public final class AudioEngine: @unchecked Sendable {
    public let configuration: AudioEngineConfiguration
    public let backend: any AudioOutputBackend
    public let routingStore: RoutingStore?
    public let sleepController: any SleepPreventing

    private static let songSwitchRampTimeoutMs: UInt32 = 150

    private let lock = NSLock()
    private let enginePtr: OpaquePointer

    private var activeDeckIndex: Int32?
    private var preloadedDeckIndex: Int32?
    private var activeSong: Song?
    private var preloadedNextSong: Song?
    private var songsByDeck: [Int32: Song] = [:]
    private var loadedRoutesByDeck: [Int32: [UUID: OutputChannelAssignment]] = [:]

    private var activeDevice: AudioOutputDeviceInfo?
    private var outputSampleRateMode: OutputSampleRateMode = .native48kHz
    private var activeConfiguredOutputSampleRate: Double = LibraryAudioFormat.sampleRate
    private var currentDeviceConfig: DeviceAudioConfiguration?
    private var currentProfile: DeviceRoutingProfile?
    private var currentRoutingValidation: RoutingValidationResult?
    private var requiresRoutingReview = false
    private var deviceConnectionState: DeviceConnectionState = .unselected
    private var lastAlertMessageES: String?
    private var liveModeActive = false
    /// Mute del maestro: solo vive en esta sesión; el nivel del fader se conserva aparte.
    private var masterMuted = false
    private var requestedMasterGain: Float = MixerGainBounds.unity

    // Estado en memoria cuando AudioEngine se usa sin `routingStore` (p. ej. pruebas unitarias directas).
    private var inMemoryMasterVolumeByDeviceUID: [String: Float] = [:]
    private var inMemorySongRoutesByDeviceUID: [String: [UUID: [UUID: OutputChannelAssignment]]] = [:]
    private var inMemoryTemplatesByDeviceUID: [String: [TrackCategory: OutputChannelAssignment]] = [:]

    private var lastObservedSongFinishedCount: UInt64 = 0
    private var lastObservedAutoAdvancedCount: UInt64 = 0
    private var observedDiskReadErrorCount: UInt64 = 0
    private var observedDeckReadErrorMask: [Int32: UInt64] = [0: 0, 1: 0]
    private var recordedFailedTrackNames: [String] = []
    private var lastFailedTrackName: String?

    private var eventHandler: (@Sendable (AudioEngineEvent) -> Void)?

    public init(
        backend: any AudioOutputBackend,
        routingStore: RoutingStore? = nil,
        sleepController: any SleepPreventing = SystemSleepPreventionController(),
        configuration: AudioEngineConfiguration = AudioEngineConfiguration()
    ) {
        self.configuration = configuration
        self.backend = backend
        self.routingStore = routingStore
        self.sleepController = sleepController

        let cConfig = SeqEngineConfig(
            ring_buffer_frames: UInt32(configuration.ringBufferFrames),
            ramp_frames: UInt32(configuration.rampFrames),
            disk_chunk_frames: UInt32(configuration.diskChunkFrames)
        )
        guard let created = seq_engine_create(cConfig) else {
            fatalError("No se pudo inicializar el motor CSequenceAudio.")
        }
        self.enginePtr = created

        self.backend.onEvent = { [weak self] backendEvent in
            self?.handleBackendEvent(backendEvent)
        }
    }

    deinit {
        backend.onEvent = nil
        backend.stop()
        sleepController.setPreventSleep(false, reason: "Cierre de AudioEngine")
        seq_engine_destroy(enginePtr)
    }

    /// Suscripción a eventos operativos (cambio/desconexión/reconexión de interfaz, fin de canción, alertas).
    public var onEvent: (@Sendable (AudioEngineEvent) -> Void)? {
        get { lock.withLock { eventHandler } }
        set { lock.withLock { eventHandler = newValue } }
    }

    // MARK: - Interfaces de audio, ruteo por pista y fader maestro

    /// Lista todas las interfaces de salida detectadas por el backend actual.
    public func availableOutputDevices() -> [AudioOutputDeviceInfo] {
        backend.availableDevices()
    }

    /// Selecciona una interfaz de audio, valida 48 kHz, carga su fader maestro y rutas por canción/dispositivo,
    /// aplica las rutas de las pistas al motor y devuelve un informe indicando si se debe revisar el ruteo.
    @discardableResult
    public func selectOutputDevice(uid: String) throws -> DeviceSwitchReport {
        stop(immediate: true)
        backend.stop()

        let selected = try backend.selectDevice(uid: uid)
        let baseReport: DeviceSwitchReport
        if let routingStore {
            baseReport = try routingStore.selectDevice(selected)
        } else {
            let previousUID = lock.withLock { activeDevice?.uid }
            let masterVol = lock.withLock { inMemoryMasterVolumeByDeviceUID[selected.uid] ?? MixerGainBounds.unity }
            let template = lock.withLock { inMemoryTemplatesByDeviceUID[selected.uid] }
            let config = DeviceAudioConfiguration(
                deviceUID: selected.uid,
                deviceName: selected.name,
                lastKnownOutputChannelCount: selected.outputChannelCount,
                masterVolume: masterVol,
                templateByCategory: template
            )
            let profile = DefaultRoutingFactory.makeDefaultProfile(for: selected)
            let validation = RoutingValidationResult(deviceUID: selected.uid, availableChannels: selected.outputChannelCount)
            baseReport = DeviceSwitchReport(
                previousDeviceUID: previousUID,
                device: selected,
                deviceConfiguration: config,
                profile: profile,
                validation: validation,
                requiresRoutingReview: (previousUID != nil && previousUID != selected.uid)
            )
        }

        let (finalReport, sampleRateMode, handler): (
            DeviceSwitchReport,
            OutputSampleRateMode,
            (@Sendable (AudioEngineEvent) -> Void)?
        ) = lock.withLock {
            let sameDevice = (activeDevice?.uid == selected.uid)
            activeDevice = selected
            let mode = Self.resolveSampleRateMode(for: selected)
            outputSampleRateMode = mode
            currentDeviceConfig = baseReport.deviceConfiguration
            currentProfile = baseReport.profile
            deviceConnectionState = .connected(selected)

            let targetEngineRate: Double
            switch mode {
            case .convertingForRehearsal(let rate):
                targetEngineRate = rate
            case .native48kHz, .awaitingSwitchTo48kHz:
                targetEngineRate = LibraryAudioFormat.sampleRate
            }
            if targetEngineRate >= 8_000.0 && targetEngineRate <= 384_000.0 {
                _ = seq_engine_configure_output_sample_rate(enginePtr, UInt32(targetEngineRate.rounded()))
                activeConfiguredOutputSampleRate = targetEngineRate
            }

            let masterVol = MixerGainBounds.clamp(baseReport.deviceConfiguration.masterVolume)
            inMemoryMasterVolumeByDeviceUID[selected.uid] = masterVol
            requestedMasterGain = masterVol
            seq_engine_set_master_gain(enginePtr, masterMuted ? 0 : masterVol)

            // Si cambió de dispositivo, re-resolver rutas para la nueva interfaz.
            // Si es el mismo dispositivo (p. ej. reducción de canales), conservar rutas cargadas para no reenviar a otra salida (A8).
            if !sameDevice {
                applyAllLoadedDeckRoutesLocked(device: selected)
            }

            let validation = validateActiveSongRoutingLocked(device: selected)
            currentRoutingValidation = validation
            let reviewNeeded = baseReport.requiresRoutingReview || !validation.isValid
            requiresRoutingReview = reviewNeeded
            if !validation.isValid {
                lastAlertMessageES = validation.warningsES.joined(separator: " ")
            } else {
                lastAlertMessageES = nil
            }

            let report = DeviceSwitchReport(
                previousDeviceUID: baseReport.previousDeviceUID,
                device: selected,
                deviceConfiguration: baseReport.deviceConfiguration,
                profile: baseReport.profile,
                validation: validation,
                requiresRoutingReview: reviewNeeded
            )
            return (report, mode, eventHandler)
        }

        handler?(.deviceChanged(finalReport))
        if !finalReport.validation.isValid {
            handler?(.routingInvalidated(finalReport.validation))
        }
        switch sampleRateMode {
        case .native48kHz:
            break
        case .awaitingSwitchTo48kHz(let currentRate):
            let msg = Self.formatSampleRateSwitchMessageES(deviceName: selected.name, currentSampleRate: currentRate)
            handler?(.sampleRateSwitchRequired(deviceName: selected.name, currentSampleRate: currentRate, messageES: msg))
        case .convertingForRehearsal(let outputRate):
            let msg = Self.formatRehearsalConversionMessageES(
                deviceName: selected.name,
                outputSampleRate: outputRate,
                isBluetooth: selected.isBluetooth
            )
            handler?(.sampleRateConversionChanged(
                deviceName: selected.name,
                outputSampleRate: outputRate,
                isBluetooth: selected.isBluetooth,
                isActive: true,
                messageES: msg
            ))
        }
        return finalReport
    }

    /// Cambia explícitamente la frecuencia de la interfaz activa a 48 kHz bajo acción del usuario (B.1).
    /// Nunca se llama automáticamente sin que el operador pulse «Cambiar a 48 kHz».
    @discardableResult
    public func switchDeviceSampleRateTo48kHz() throws -> AudioOutputDeviceInfo {
        pollEngineTransitions()
        let cSnap = seq_engine_get_snapshot(enginePtr)
        let state = Self.swiftTransportState(cSnap.transport_state)
        guard !state.isActivelyPlaying else {
            throw SequenceCoreError.audioBackendFailed("Detén la reproducción antes de cambiar la frecuencia de la interfaz a 48 kHz.")
        }

        backend.stop()
        let updated = try backend.setSampleRate(LibraryAudioFormat.sampleRate)

        let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
            activeDevice = updated
            outputSampleRateMode = Self.resolveSampleRateMode(for: updated)
            deviceConnectionState = .connected(updated)
            _ = seq_engine_configure_output_sample_rate(enginePtr, UInt32(SEQ_SAMPLE_RATE))
            activeConfiguredOutputSampleRate = LibraryAudioFormat.sampleRate
            if currentRoutingValidation?.isValid != false {
                lastAlertMessageES = nil
            }
            return eventHandler
        }

        handler?(.sampleRateConversionChanged(
            deviceName: updated.name,
            outputSampleRate: updated.nominalSampleRate,
            isBluetooth: updated.isBluetooth,
            isActive: false,
            messageES: ""
        ))
        return updated
    }

    /// Indica si el convertidor de frecuencia en C está activo (falso a 48 kHz).
    public func isSampleRateConverterActive() -> Bool {
        seq_engine_is_resampling_active(enginePtr)
    }

    /// Frecuencia de salida configurada en el motor C en Hz.
    public func configuredOutputSampleRateHz() -> Double {
        Double(seq_engine_get_output_sample_rate(enginePtr))
    }

    /// Marca como revisada la ruta de salidas tras un cambio de interfaz.
    public func acknowledgeRoutingReview() {
        lock.withLock {
            if currentRoutingValidation?.isValid != false {
                requiresRoutingReview = false
            }
        }
    }

    /// Devuelve la configuración de dispositivo activa (plantilla y fader maestro).
    public func currentDeviceConfiguration() -> DeviceAudioConfiguration? {
        lock.withLock { currentDeviceConfig }
    }

    /// Devuelve el perfil heredado compatible para vistas auxiliares.
    public func currentRoutingProfile() -> DeviceRoutingProfile? {
        lock.withLock { currentProfile }
    }

    /// Devuelve el mapa de salidas resueltas (`trackID -> OutputChannelAssignment`) para la canción activa y el dispositivo actual.
    public func activeTrackRoutes() -> [UUID: OutputChannelAssignment] {
        pollEngineTransitions()
        return lock.withLock {
            guard let song = activeSong else { return [:] }
            if let deck = activeDeckIndex, let loaded = loadedRoutesByDeck[deck], !loaded.isEmpty {
                return loaded
            }
            return resolveRoutesLocked(for: song, device: activeDevice)
        }
    }

    /// Resuelve las rutas de una canción cualquiera en el dispositivo activo.
    public func resolvedTrackRoutes(for song: Song) -> [UUID: OutputChannelAssignment] {
        lock.withLock {
            resolveRoutesLocked(for: song, device: activeDevice)
        }
    }

    /// Asigna la misma salida a una o varias pistas de la canción actual (A1, A3, A6, A8, A9).
    /// Se aplica al motor en vivo con rampa anti-chasquido si está sonando y se guarda atómicamente por canción y dispositivo.
    @discardableResult
    public func setTrackOutputs(
        _ assignment: OutputChannelAssignment,
        forTrackIDs trackIDs: [UUID],
        persist: Bool = true
    ) throws -> RoutingValidationResult {
        pollEngineTransitions()
        for channel in assignment.referencedChannels where channel < 1 {
            let available = lock.withLock { activeDevice?.outputChannelCount ?? 0 }
            throw SequenceCoreError.invalidOutputChannel(channel: channel, availableChannels: available)
        }

        let (device, song, updatedRoutes, validation, handler): (
            AudioOutputDeviceInfo?,
            Song?,
            [UUID: OutputChannelAssignment],
            RoutingValidationResult,
            (@Sendable (AudioEngineEvent) -> Void)?
        ) = lock.withLock {
            guard let song = activeSong else {
                let fallback = RoutingValidationResult(
                    deviceUID: activeDevice?.uid ?? "",
                    availableChannels: activeDevice?.outputChannelCount ?? 0
                )
                return (activeDevice, nil, [:], fallback, eventHandler)
            }
            var routes = resolveRoutesLocked(for: song, device: activeDevice)
            var validIDs = Set(song.tracks.map(\.id))
            validIDs.insert(CueTrackSupport.trackID(forSongID: song.id))
            for tid in trackIDs where validIDs.contains(tid) {
                routes[tid] = assignment
            }
            if let device = activeDevice {
                var deviceMap = inMemorySongRoutesByDeviceUID[device.uid] ?? [:]
                deviceMap[song.id] = routes
                inMemorySongRoutesByDeviceUID[device.uid] = deviceMap
            }

            if let deck = activeDeckIndex {
                applyDeckTrackRoutesLocked(song: song, deckIndex: deck, routes: routes)
            }
            if let preDeck = preloadedDeckIndex, let preSong = preloadedNextSong, preSong.id == song.id {
                applyDeckTrackRoutesLocked(song: preSong, deckIndex: preDeck, routes: routes)
            }

            let val: RoutingValidationResult
            if let device = activeDevice {
                let trackVal = DefaultRoutingFactory.validateTrackRoutes(
                    tracks: song.tracks,
                    routes: routes,
                    deviceUID: device.uid,
                    availableChannels: device.outputChannelCount
                )
                val = RoutingValidationResult(
                    deviceUID: device.uid,
                    availableChannels: device.outputChannelCount,
                    invalidRoutes: [],
                    invalidTracks: trackVal.invalidTracks
                )
            } else {
                val = RoutingValidationResult(deviceUID: "", availableChannels: 0)
            }

            currentRoutingValidation = val
            if !val.isValid {
                requiresRoutingReview = true
                lastAlertMessageES = val.warningsES.joined(separator: " ")
            } else {
                lastAlertMessageES = nil
            }
            return (activeDevice, song, routes, val, eventHandler)
        }

        if persist, let routingStore, let device, let song {
            try routingStore.setSongRoutes(updatedRoutes, forSongID: song.id, device: device)
        }

        if !validation.isValid {
            handler?(.routingInvalidated(validation))
        }
        return validation
    }

    /// Aplica un mapa completo de salidas a la canción activa (p. ej. «Usar rutas recomendadas», C3).
    @discardableResult
    public func applySongTrackRoutes(
        _ routes: [UUID: OutputChannelAssignment],
        persist: Bool = true
    ) throws -> RoutingValidationResult {
        pollEngineTransitions()
        for assignment in routes.values {
            for channel in assignment.referencedChannels where channel < 1 {
                let available = lock.withLock { activeDevice?.outputChannelCount ?? 0 }
                throw SequenceCoreError.invalidOutputChannel(channel: channel, availableChannels: available)
            }
        }

        let (device, song, validation, handler): (
            AudioOutputDeviceInfo?,
            Song?,
            RoutingValidationResult,
            (@Sendable (AudioEngineEvent) -> Void)?
        ) = lock.withLock {
            guard let song = activeSong else {
                let fallback = RoutingValidationResult(
                    deviceUID: activeDevice?.uid ?? "",
                    availableChannels: activeDevice?.outputChannelCount ?? 0
                )
                return (activeDevice, nil, fallback, eventHandler)
            }
            if let device = activeDevice {
                var deviceMap = inMemorySongRoutesByDeviceUID[device.uid] ?? [:]
                deviceMap[song.id] = routes
                inMemorySongRoutesByDeviceUID[device.uid] = deviceMap
            }
            if let deck = activeDeckIndex {
                applyDeckTrackRoutesLocked(song: song, deckIndex: deck, routes: routes)
            }
            if let preDeck = preloadedDeckIndex, let preSong = preloadedNextSong, preSong.id == song.id {
                applyDeckTrackRoutesLocked(song: preSong, deckIndex: preDeck, routes: routes)
            }
            let val: RoutingValidationResult
            if let device = activeDevice {
                let trackVal = DefaultRoutingFactory.validateTrackRoutes(
                    tracks: song.tracks,
                    routes: routes,
                    deviceUID: device.uid,
                    availableChannels: device.outputChannelCount
                )
                val = RoutingValidationResult(
                    deviceUID: device.uid,
                    availableChannels: device.outputChannelCount,
                    invalidRoutes: [],
                    invalidTracks: trackVal.invalidTracks
                )
            } else {
                val = RoutingValidationResult(deviceUID: "", availableChannels: 0)
            }
            currentRoutingValidation = val
            if !val.isValid {
                requiresRoutingReview = true
                lastAlertMessageES = val.warningsES.joined(separator: " ")
            } else {
                lastAlertMessageES = nil
            }
            return (activeDevice, song, val, eventHandler)
        }

        if persist, let routingStore, let device, let song {
            try routingStore.setSongRoutes(routes, forSongID: song.id, device: device)
        }
        if !validation.isValid {
            handler?(.routingInvalidated(validation))
        }
        return validation
    }

    /// Detecta si Click o Guía comparten salida con pistas musicales en la canción activa (C3).
    public func currentCueMusicOverlap() -> CueMusicOverlapReport? {
        pollEngineTransitions()
        return lock.withLock {
            guard let song = activeSong, let device = activeDevice else { return nil }
            let routes: [UUID: OutputChannelAssignment]
            if let deck = activeDeckIndex, let loaded = loadedRoutesByDeck[deck], !loaded.isEmpty {
                routes = loaded
            } else {
                routes = resolveRoutesLocked(for: song, device: device)
            }
            return DefaultRoutingFactory.detectCueMusicOverlap(
                tracks: song.tracks,
                routes: routes,
                outputChannelCount: device.outputChannelCount
            )
        }
    }

    // MARK: - Fader maestro por dispositivo (E5, E7)

    public func currentMasterVolume() -> Float {
        lock.withLock {
            if let config = currentDeviceConfig {
                return config.masterVolume
            }
            return requestedMasterGain
        }
    }

    public func isMasterMuted() -> Bool {
        lock.withLock { masterMuted }
    }

    /// Silencia o restaura todas las salidas con la rampa suave del maestro, sin cambiar ni guardar el nivel del fader.
    public func setMasterMuted(_ muted: Bool) {
        lock.withLock {
            masterMuted = muted
            seq_engine_set_master_gain(enginePtr, muted ? 0 : requestedMasterGain)
        }
    }

    /// Ajusta el fader maestro (afecta todas las salidas, con rampa suave) y opcionalmente persiste por dispositivo.
    public func setMasterVolume(_ volume: Float, persist: Bool = true) throws {
        let clamped = MixerGainBounds.clamp(volume)
        let deviceSnapshot: AudioOutputDeviceInfo? = lock.withLock {
            requestedMasterGain = clamped
            seq_engine_set_master_gain(enginePtr, masterMuted ? 0 : clamped)
            if let device = activeDevice {
                inMemoryMasterVolumeByDeviceUID[device.uid] = clamped
                if var config = currentDeviceConfig {
                    config.masterVolume = clamped
                    currentDeviceConfig = config
                }
            }
            return activeDevice
        }

        if persist, let routingStore, let device = deviceSnapshot {
            let saved = try routingStore.setMasterVolume(
                clamped,
                deviceUID: device.uid,
                deviceName: device.name,
                outputChannelCount: device.outputChannelCount
            )
            lock.withLock {
                if activeDevice?.uid == device.uid {
                    currentDeviceConfig = saved
                }
            }
        }
    }

    // MARK: - Medidores atómicos sin bloqueos (E4)

    public func setMeteringEnabled(_ enabled: Bool) {
        seq_engine_set_metering_enabled(enginePtr, enabled)
    }

    public func isMeteringEnabled() -> Bool {
        seq_engine_is_metering_enabled(enginePtr)
    }

    /// Consume atómicamente los picos post-fader por pista y del maestro sin adquirir ningún bloqueo.
    public func consumeMeters() -> AudioMeterSnapshot {
        let raw = seq_engine_consume_meters(enginePtr)
        let count = Int(min(raw.track_count, UInt32(SEQ_MAX_TRACKS)))
        var peaks: [Float] = []
        var clips: [Bool] = []
        peaks.reserveCapacity(count)
        clips.reserveCapacity(count)

        withUnsafePointer(to: raw.track_peaks) { tuplePtr in
            tuplePtr.withMemoryRebound(to: Float.self, capacity: Int(SEQ_MAX_TRACKS)) { floatPtr in
                for i in 0..<count {
                    peaks.append(floatPtr[i])
                    clips.append((raw.track_clip_mask & (UInt64(1) << UInt64(i))) != 0)
                }
            }
        }

        return AudioMeterSnapshot(
            trackPeaks: peaks,
            trackClipped: clips,
            masterPeak: raw.master_peak,
            masterClipped: raw.master_clip
        )
    }

    public func clearTrackClip(trackIndex: Int) {
        guard trackIndex >= 0 && trackIndex < Int(SEQ_MAX_TRACKS) else { return }
        let deck = lock.withLock { activeDeckIndex }
        if let deck {
            seq_engine_clear_track_clip(enginePtr, deck, UInt32(trackIndex))
        }
    }

    public func clearMasterClip() {
        seq_engine_clear_master_clip(enginePtr)
    }

    public func clearAllClips() {
        seq_engine_clear_all_clips(enginePtr)
    }

    // MARK: - Carga de canción y precarga de la canción siguiente (R3 / A9)

    public func loadSong(
        _ song: Song,
        library: LibraryStore,
        transitionMode: SongTransitionMode = .waitAtNext,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) throws {
        try loadSong(
            song,
            audioURLResolver: { library.audioURL(for: $0) },
            transitionMode: transitionMode,
            waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
        )
    }

    public func loadSong(
        _ song: Song,
        audioURLResolver: (Track) -> URL,
        transitionMode: SongTransitionMode = .waitAtNext,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) throws {
        pollEngineTransitions()

        let (targetDeck, resolvedRoutes): (Int32, [UUID: OutputChannelAssignment]) = lock.withLock {
            let deck: Int32
            if let existing = activeDeckIndex {
                deck = existing
            } else if preloadedDeckIndex == 0 {
                deck = 1
            } else {
                deck = 0
            }
            let routes = resolveRoutesLocked(for: song, device: activeDevice)
            return (deck, routes)
        }

        let rampTimeoutMs: UInt32 = backend.isRunning ? Self.songSwitchRampTimeoutMs : 0

        let result = loadSongIntoDeckRaw(
            song,
            routes: resolvedRoutes,
            deckIndex: targetDeck,
            audioURLResolver: audioURLResolver,
            transitionMode: transitionMode,
            activateImmediately: true,
            stopRampTimeoutMs: rampTimeoutMs,
            waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
        )

        if result.code != SEQ_ERR_OK.rawValue {
            let cSnap = seq_engine_get_snapshot(enginePtr)
            let hasLoadedActiveDeck = cSnap.active_deck_index >= 0
                && seq_engine_is_deck_loaded(enginePtr, cSnap.active_deck_index)
            if hasLoadedActiveDeck {
                pollEngineTransitions()
            } else {
                lock.withLock {
                    activeDeckIndex = nil
                    activeSong = nil
                    if cSnap.preloaded_deck_index < 0
                        || !seq_engine_is_deck_loaded(enginePtr, cSnap.preloaded_deck_index) {
                        preloadedDeckIndex = nil
                        preloadedNextSong = nil
                    }
                    for deckInt in 0..<Int(SEQ_DECK_COUNT) {
                        let d = Int32(deckInt)
                        if !seq_engine_is_deck_loaded(enginePtr, d) {
                            songsByDeck.removeValue(forKey: d)
                            observedDeckReadErrorMask[d] = 0
                        }
                    }
                    lastObservedSongFinishedCount = cSnap.song_finished_count
                    lastObservedAutoAdvancedCount = cSnap.auto_advanced_count
                }
            }
            throw result.makeSwiftError()
        }

        let (validation, handler): (RoutingValidationResult?, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
            let snap = seq_engine_get_snapshot(enginePtr)
            activeDeckIndex = targetDeck
            activeSong = song
            songsByDeck[targetDeck] = song
            loadedRoutesByDeck[targetDeck] = resolvedRoutes
            observedDeckReadErrorMask[targetDeck] = 0

            let cPreload = snap.preloaded_deck_index
            if cPreload >= 0 && cPreload != targetDeck && seq_engine_is_deck_loaded(enginePtr, cPreload) {
                preloadedDeckIndex = cPreload
                if preloadedNextSong == nil {
                    preloadedNextSong = songsByDeck[cPreload]
                }
            } else {
                preloadedDeckIndex = nil
                preloadedNextSong = nil
            }

            for deckInt in 0..<Int(SEQ_DECK_COUNT) {
                let d = Int32(deckInt)
                if d != targetDeck && d != preloadedDeckIndex {
                    songsByDeck.removeValue(forKey: d)
                    observedDeckReadErrorMask[d] = 0
                }
            }

            lastObservedSongFinishedCount = snap.song_finished_count
            lastObservedAutoAdvancedCount = snap.auto_advanced_count

            let val: RoutingValidationResult?
            if let device = activeDevice {
                let v = validateActiveSongRoutingLocked(device: device)
                currentRoutingValidation = v
                if !v.isValid {
                    requiresRoutingReview = true
                    lastAlertMessageES = v.warningsES.joined(separator: " ")
                }
                val = v
            } else {
                val = nil
            }
            return (val, eventHandler)
        }

        pollEngineTransitions()
        handler?(.activeSongChanged(songID: song.id))
        if let validation, !validation.isValid {
            handler?(.routingInvalidated(validation))
        }
    }

    public func preloadNextSong(
        _ song: Song?,
        library: LibraryStore,
        transitionMode: SongTransitionMode = .waitAtNext,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) throws {
        try preloadNextSong(
            song,
            audioURLResolver: { library.audioURL(for: $0) },
            transitionMode: transitionMode,
            waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
        )
    }

    public func preloadNextSong(
        _ song: Song?,
        audioURLResolver: (Track) -> URL,
        transitionMode: SongTransitionMode = .waitAtNext,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) throws {
        pollEngineTransitions()

        func chooseInactiveDeck() -> Int32 {
            let cSnap = seq_engine_get_snapshot(enginePtr)
            if cSnap.active_deck_index >= 0 {
                return cSnap.active_deck_index == 0 ? 1 : 0
            }
            return lock.withLock {
                if let active = activeDeckIndex {
                    return active == 0 ? 1 : 0
                }
                return 1
            }
        }

        guard let song else {
            let targetDeck = chooseInactiveDeck()
            _ = seq_engine_unload_inactive_deck(enginePtr, targetDeck)
            lock.withLock {
                if preloadedDeckIndex == targetDeck || preloadedDeckIndex != activeDeckIndex {
                    if let oldPre = preloadedDeckIndex, oldPre != activeDeckIndex {
                        songsByDeck.removeValue(forKey: oldPre)
                        observedDeckReadErrorMask[oldPre] = 0
                    }
                    preloadedDeckIndex = nil
                    preloadedNextSong = nil
                }
            }
            return
        }

        // Resolver las rutas propias de la canción precargada para el dispositivo activo (A9).
        let preloadedRoutes = lock.withLock {
            resolveRoutesLocked(for: song, device: activeDevice)
        }

        for attempt in 0..<2 {
            let targetDeck = chooseInactiveDeck()
            let result = loadSongIntoDeckRaw(
                song,
                routes: preloadedRoutes,
                deckIndex: targetDeck,
                audioURLResolver: audioURLResolver,
                transitionMode: transitionMode,
                activateImmediately: false,
                stopRampTimeoutMs: 0,
                waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
            )

            if result.code == SEQ_ERR_DECK_IS_ACTIVE.rawValue && attempt == 0 {
                pollEngineTransitions()
                continue
            }

            if result.code != SEQ_ERR_OK.rawValue {
                _ = seq_engine_unload_inactive_deck(enginePtr, targetDeck)
                lock.withLock {
                    if let oldPre = preloadedDeckIndex, oldPre != activeDeckIndex {
                        songsByDeck.removeValue(forKey: oldPre)
                        observedDeckReadErrorMask[oldPre] = 0
                    }
                    if targetDeck != activeDeckIndex {
                        songsByDeck.removeValue(forKey: targetDeck)
                        observedDeckReadErrorMask[targetDeck] = 0
                    }
                    preloadedDeckIndex = nil
                    preloadedNextSong = nil
                }
                throw result.makeSwiftError()
            }

            lock.withLock {
                preloadedDeckIndex = targetDeck
                preloadedNextSong = song
                songsByDeck[targetDeck] = song
                loadedRoutesByDeck[targetDeck] = preloadedRoutes
                observedDeckReadErrorMask[targetDeck] = 0
            }
            pollEngineTransitions()
            return
        }
    }

    public func setActiveSongTransitionMode(_ mode: SongTransitionMode) {
        pollEngineTransitions()
        lock.withLock {
            guard let deck = activeDeckIndex else { return }
            seq_engine_set_deck_transition_mode(enginePtr, deck, Self.cTransitionMode(mode))
        }
    }

    public func activatePreloadedNextSong() throws {
        pollEngineTransitions()

        let intendedNext: (deck: Int32, song: Song)? = lock.withLock {
            guard let nextDeck = preloadedDeckIndex, let nextSong = preloadedNextSong else {
                return nil
            }
            if !seq_engine_is_deck_loaded(enginePtr, nextDeck) {
                if nextDeck != activeDeckIndex {
                    songsByDeck.removeValue(forKey: nextDeck)
                    observedDeckReadErrorMask[nextDeck] = 0
                }
                preloadedDeckIndex = nil
                preloadedNextSong = nil
                return nil
            }
            return (nextDeck, nextSong)
        }
        guard let intendedNext else {
            throw SequenceCoreError.noSongLoaded
        }

        let rampTimeoutMs: UInt32 = backend.isRunning ? Self.songSwitchRampTimeoutMs : 0
        _ = seq_engine_stop_and_wait_for_ramp(enginePtr, rampTimeoutMs)

        pollEngineTransitions()

        enum PromotionOutcome {
            case promoted(songID: UUID, oldDeckToUnload: Int32?, validation: RoutingValidationResult?, handler: (@Sendable (AudioEngineEvent) -> Void)?)
            case alreadyActive(deck: Int32, song: Song)
        }

        let outcome: PromotionOutcome = try lock.withLock {
            if let nextDeck = preloadedDeckIndex, let nextSong = preloadedNextSong {
                guard seq_engine_set_active_deck(enginePtr, nextDeck) else {
                    if nextDeck != activeDeckIndex {
                        songsByDeck.removeValue(forKey: nextDeck)
                        observedDeckReadErrorMask[nextDeck] = 0
                    }
                    preloadedDeckIndex = nil
                    preloadedNextSong = nil
                    throw SequenceCoreError.noSongLoaded
                }
                let oldDeck = activeDeckIndex
                activeDeckIndex = nextDeck
                activeSong = nextSong
                songsByDeck[nextDeck] = nextSong
                preloadedDeckIndex = nil
                preloadedNextSong = nil
                let snap = seq_engine_get_snapshot(enginePtr)
                lastObservedSongFinishedCount = snap.song_finished_count
                lastObservedAutoAdvancedCount = snap.auto_advanced_count

                let val: RoutingValidationResult? = activeDevice.map { validateActiveSongRoutingLocked(device: $0) }
                if let val {
                    currentRoutingValidation = val
                }

                if let oldDeck, oldDeck != nextDeck {
                    songsByDeck.removeValue(forKey: oldDeck)
                    observedDeckReadErrorMask[oldDeck] = 0
                    return .promoted(songID: nextSong.id, oldDeckToUnload: oldDeck, validation: val, handler: eventHandler)
                }
                return .promoted(songID: nextSong.id, oldDeckToUnload: nil, validation: val, handler: eventHandler)
            }

            let snap = seq_engine_get_snapshot(enginePtr)
            if activeDeckIndex == intendedNext.deck,
               activeSong?.id == intendedNext.song.id,
               snap.active_deck_index == intendedNext.deck,
               seq_engine_is_deck_loaded(enginePtr, intendedNext.deck) {
                return .alreadyActive(deck: intendedNext.deck, song: intendedNext.song)
            }

            throw SequenceCoreError.noSongLoaded
        }

        switch outcome {
        case .promoted(let promotedID, let oldDeckToUnload, let validation, let handler):
            if let oldDeckToUnload {
                _ = seq_engine_unload_inactive_deck(enginePtr, oldDeckToUnload)
            }
            handler?(.activeSongChanged(songID: promotedID))
            if let validation, !validation.isValid {
                handler?(.routingInvalidated(validation))
            }

        case .alreadyActive(let deck, let song):
            let snap = seq_engine_get_snapshot(enginePtr)
            if snap.transport_state != SEQ_TRANSPORT_STOPPED {
                seq_engine_stop(enginePtr, true)
            }
            if snap.current_frame != song.trimStartFrame || !seq_engine_is_deck_prefilled(enginePtr, deck) {
                seq_engine_seek(enginePtr, song.trimStartFrame)
                _ = seq_engine_wait_for_deck_prefill(enginePtr, deck, 2_000)
            }
        }
    }

    // MARK: - Transporte (R3)

    public func play() throws {
        pollEngineTransitions()

        let cSnap = seq_engine_get_snapshot(enginePtr)
        let (activeDeck, connState): (Int32?, DeviceConnectionState) = lock.withLock {
            let deckMatchesC = (activeDeckIndex != nil
                && activeSong != nil
                && cSnap.active_deck_index == activeDeckIndex
                && seq_engine_is_deck_loaded(enginePtr, cSnap.active_deck_index))
            if !deckMatchesC {
                if cSnap.active_deck_index < 0 || !seq_engine_is_deck_loaded(enginePtr, cSnap.active_deck_index) {
                    activeDeckIndex = nil
                    activeSong = nil
                }
                return (nil, deviceConnectionState)
            }
            return (activeDeckIndex, deviceConnectionState)
        }

        guard let activeDeck else {
            throw SequenceCoreError.noSongLoaded
        }

        switch connState {
        case .disconnected(_, let name, _):
            throw SequenceCoreError.audioDeviceDisconnected(deviceName: name)
        case .unselected:
            throw SequenceCoreError.audioDeviceNotFound("(ninguna seleccionada)")
        case .connected, .reconnectedAwaitingOperator:
            break
        }

        let liveDevice: AudioOutputDeviceInfo = try lock.withLock {
            if let refreshed = backend.refreshCurrentDevice() {
                return refreshed
            }
            guard let existing = activeDevice else {
                throw SequenceCoreError.audioDeviceNotFound("(ninguna seleccionada)")
            }
            return existing
        }

        let mode = Self.resolveSampleRateMode(for: liveDevice)
        switch mode {
        case .awaitingSwitchTo48kHz(let currentRate):
            let msg = Self.formatSampleRateSwitchMessageES(deviceName: liveDevice.name, currentSampleRate: currentRate)
            let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = mode
                lastAlertMessageES = msg
                return eventHandler
            }
            handler?(.sampleRateSwitchRequired(deviceName: liveDevice.name, currentSampleRate: currentRate, messageES: msg))
            throw SequenceCoreError.sampleRateSwitchRequired(
                deviceName: liveDevice.name,
                currentSampleRate: currentRate,
                targetSampleRate: LibraryAudioFormat.sampleRate
            )

        case .native48kHz:
            let needsReconfig = lock.withLock {
                abs(activeConfiguredOutputSampleRate - LibraryAudioFormat.sampleRate) > 1.0
                    || seq_engine_get_output_sample_rate(enginePtr) != UInt32(SEQ_SAMPLE_RATE)
            }
            if needsReconfig {
                if backend.isRunning {
                    backend.stop()
                }
                let rc = seq_engine_configure_output_sample_rate(enginePtr, UInt32(SEQ_SAMPLE_RATE))
                guard rc == SEQ_ERR_OK.rawValue else {
                    throw SequenceCoreError.audioBackendFailed("No se pudo configurar el motor de audio a 48 kHz.")
                }
            }
            lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = .native48kHz
                activeConfiguredOutputSampleRate = LibraryAudioFormat.sampleRate
                deviceConnectionState = .connected(liveDevice)
            }

        case .convertingForRehearsal(let outputRate):
            guard outputRate >= 8_000.0 && outputRate <= 384_000.0 else {
                let err = SequenceCoreError.sampleRateMismatch(
                    deviceName: liveDevice.name,
                    actualSampleRate: outputRate,
                    requiredSampleRate: LibraryAudioFormat.sampleRate
                )
                let msg = err.localizedDescription
                let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                    lastAlertMessageES = msg
                    return eventHandler
                }
                handler?(.sampleRateError(deviceName: liveDevice.name, actualSampleRate: outputRate, messageES: msg))
                throw err
            }
            let targetRateU32 = UInt32(outputRate.rounded())
            let needsReconfig = lock.withLock {
                abs(activeConfiguredOutputSampleRate - outputRate) > 1.0
                    || seq_engine_get_output_sample_rate(enginePtr) != targetRateU32
            }
            if needsReconfig {
                if backend.isRunning {
                    backend.stop()
                }
                let rc = seq_engine_configure_output_sample_rate(enginePtr, targetRateU32)
                guard rc == SEQ_ERR_OK.rawValue else {
                    throw SequenceCoreError.audioBackendFailed("No se pudo preparar el convertidor de frecuencia a \(targetRateU32) Hz.")
                }
            }
            lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = mode
                activeConfiguredOutputSampleRate = outputRate
                deviceConnectionState = .connected(liveDevice)
            }
        }

        if !backend.isRunning {
            try backend.start(enginePointer: enginePtr)
        }

        let latestSnap = seq_engine_get_snapshot(enginePtr)
        let state = Self.swiftTransportState(latestSnap.transport_state)
        if (state == .stopped || state == .paused)
            && latestSnap.current_frame >= latestSnap.trim_end_frame
            && latestSnap.trim_end_frame > latestSnap.trim_start_frame {
            seq_engine_seek(enginePtr, latestSnap.trim_start_frame)
            _ = seq_engine_wait_for_deck_prefill(enginePtr, activeDeck, 2_000)
        }

        seq_engine_stop_test_tone(enginePtr)
        seq_engine_play(enginePtr)
    }

    public func pause() {
        pollEngineTransitions()
        seq_engine_pause(enginePtr)
    }

    public func stop(immediate: Bool = false) {
        pollEngineTransitions()
        seq_engine_stop(enginePtr, immediate)
        let startFrame: Int64? = lock.withLock { activeSong?.trimStartFrame }
        if let startFrame {
            seq_engine_seek(enginePtr, startFrame)
        }
        seq_engine_restore_musical_fade_after_silence(enginePtr)
    }

    public func returnToStart(keepPlaying: Bool = false) {
        pollEngineTransitions()
        guard let startFrame = lock.withLock({ activeSong?.trimStartFrame }) else { return }
        if !keepPlaying {
            seq_engine_stop(enginePtr, false)
        }
        seq_engine_restore_musical_fade_after_silence(enginePtr)
        seq_engine_seek(enginePtr, startFrame)
    }

    @discardableResult
    public func seek(toFrame targetFrame: Int64, waitForPrefillTimeoutMs: UInt32 = 0) -> Bool {
        pollEngineTransitions()
        let deckIndex: Int32? = lock.withLock { activeDeckIndex }
        guard let deckIndex else { return false }
        seq_engine_seek(enginePtr, targetFrame)
        if waitForPrefillTimeoutMs > 0 {
            return seq_engine_wait_for_deck_prefill(enginePtr, deckIndex, waitForPrefillTimeoutMs)
        }
        return true
    }

    @discardableResult
    public func waitForActiveSongPrefill(timeoutMs: UInt32 = 2_000) -> Bool {
        pollEngineTransitions()
        guard let deck = lock.withLock({ activeDeckIndex }) else { return false }
        return seq_engine_wait_for_deck_prefill(enginePtr, deck, timeoutMs)
    }

    @discardableResult
    public func waitForPreloadedNextSongPrefill(timeoutMs: UInt32 = 2_000) -> Bool {
        pollEngineTransitions()
        guard let deck = lock.withLock({ preloadedDeckIndex }) else { return false }
        return seq_engine_wait_for_deck_prefill(enginePtr, deck, timeoutMs)
    }

    /// Inicia un fade de salida suave para todas las pistas musicales mientras click y guía continúan (salgan por donde salgan).
    public func triggerMusicalFadeOut(durationSeconds: TimeInterval? = nil) {
        let duration = max(0.01, durationSeconds ?? configuration.defaultMusicalFadeDurationSeconds)
        seq_engine_set_musical_fade(enginePtr, 0.0, duration)
    }

    public func restoreMusicalFade(durationSeconds: TimeInterval = 0.05) {
        seq_engine_set_musical_fade(enginePtr, 1.0, max(0.005, durationSeconds))
    }

    // MARK: - Mezcla por pista en tiempo real (fader, gain dB, M, S, categoría)

    public func activeTracks() -> [Track] {
        pollEngineTransitions()
        return lock.withLock { activeSong?.tracks ?? [] }
    }

    public func setTrackVolume(_ volume: Float, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].volume = MixerGainBounds.clamp(volume)
            activeSong = song
            songsByDeck[deck] = song
            syncTrackGainsLocked(song: song, deckIndex: deck)
        }
    }

    public func setTrackGainDB(_ gainDB: Float, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].gainDB = MixerGainBounds.clampGainDB(gainDB)
            activeSong = song
            songsByDeck[deck] = song
            syncTrackGainsLocked(song: song, deckIndex: deck)
        }
    }

    public func setTrackMuted(_ isMuted: Bool, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].isMuted = isMuted
            activeSong = song
            songsByDeck[deck] = song
            syncTrackGainsLocked(song: song, deckIndex: deck)
        }
    }

    public func setTrackSolo(_ isSolo: Bool, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].isSolo = isSolo
            activeSong = song
            songsByDeck[deck] = song
            syncTrackGainsLocked(song: song, deckIndex: deck)
        }
    }

    /// Actualiza el tipo de instrumento en vivo (solo afecta `isCueSignal` para el fade; nunca cambia la salida asignada, A4).
    public func setTrackCategory(_ category: TrackCategory, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].category = category
            activeSong = song
            songsByDeck[deck] = song
            seq_engine_set_track_cue_signal(enginePtr, deck, UInt32(idx), category.isCueSignal)
        }
    }

    // MARK: - Tono de prueba por salida

    public func startTestTone(
        channel: Int,
        frequencyHz: Float? = nil,
        amplitude: Float? = nil,
        durationSeconds: TimeInterval? = nil
    ) throws {
        let cSnap = seq_engine_get_snapshot(enginePtr)
        let state = Self.swiftTransportState(cSnap.transport_state)
        guard !state.isActivelyPlaying else {
            throw SequenceCoreError.testToneUnavailableDuringPlayback
        }

        let device: AudioOutputDeviceInfo = try lock.withLock {
            switch deviceConnectionState {
            case .disconnected(_, let name, _):
                throw SequenceCoreError.audioDeviceDisconnected(deviceName: name)
            case .unselected:
                throw SequenceCoreError.audioDeviceNotFound("(ninguna seleccionada)")
            case .connected(let d), .reconnectedAwaitingOperator(let d):
                return d
            }
        }

        guard channel >= 1 && channel <= device.outputChannelCount else {
            throw SequenceCoreError.invalidOutputChannel(
                channel: channel,
                availableChannels: device.outputChannelCount
            )
        }

        let liveDevice = backend.refreshCurrentDevice() ?? device
        let mode = Self.resolveSampleRateMode(for: liveDevice)
        switch mode {
        case .awaitingSwitchTo48kHz(let currentRate):
            let msg = Self.formatSampleRateSwitchMessageES(deviceName: liveDevice.name, currentSampleRate: currentRate)
            let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = mode
                lastAlertMessageES = msg
                return eventHandler
            }
            handler?(.sampleRateSwitchRequired(deviceName: liveDevice.name, currentSampleRate: currentRate, messageES: msg))
            throw SequenceCoreError.sampleRateSwitchRequired(
                deviceName: liveDevice.name,
                currentSampleRate: currentRate,
                targetSampleRate: LibraryAudioFormat.sampleRate
            )

        case .native48kHz:
            if seq_engine_get_output_sample_rate(enginePtr) != UInt32(SEQ_SAMPLE_RATE) {
                if backend.isRunning { backend.stop() }
                _ = seq_engine_configure_output_sample_rate(enginePtr, UInt32(SEQ_SAMPLE_RATE))
            }
            lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = .native48kHz
                activeConfiguredOutputSampleRate = LibraryAudioFormat.sampleRate
            }

        case .convertingForRehearsal(let outputRate):
            guard outputRate >= 8_000.0 && outputRate <= 384_000.0 else {
                throw SequenceCoreError.sampleRateMismatch(
                    deviceName: liveDevice.name,
                    actualSampleRate: outputRate,
                    requiredSampleRate: LibraryAudioFormat.sampleRate
                )
            }
            let targetRateU32 = UInt32(outputRate.rounded())
            if seq_engine_get_output_sample_rate(enginePtr) != targetRateU32 {
                if backend.isRunning { backend.stop() }
                _ = seq_engine_configure_output_sample_rate(enginePtr, targetRateU32)
            }
            lock.withLock {
                activeDevice = liveDevice
                outputSampleRateMode = mode
                activeConfiguredOutputSampleRate = outputRate
            }
        }

        if !backend.isRunning {
            try backend.start(enginePointer: enginePtr)
        }

        let freq = frequencyHz ?? configuration.defaultTestToneFrequencyHz
        let amp = min(0.25, max(0.005, amplitude ?? configuration.defaultTestToneAmplitude))
        let durationFrames: UInt64
        if let durationSeconds, durationSeconds > 0 {
            durationFrames = UInt64(durationSeconds * LibraryAudioFormat.sampleRate)
        } else {
            durationFrames = 0
        }

        let started = seq_engine_start_test_tone(
            enginePtr,
            UInt8(channel - 1),
            freq,
            amp,
            durationFrames
        )
        guard started else {
            throw SequenceCoreError.testToneUnavailableDuringPlayback
        }
    }

    public func stopTestTone() {
        seq_engine_stop_test_tone(enginePtr)
    }

    // MARK: - Modo en vivo y prevención de reposo (R3)

    public func setLiveMode(_ enabled: Bool) {
        lock.withLock {
            liveModeActive = enabled
        }
        sleepController.setPreventSleep(enabled, reason: "Setlist activo en modo en vivo")
    }

    // MARK: - Estado, transiciones y diagnóstico (R3)

    public func pollEngineTransitions() {
        let cSnap = seq_engine_get_snapshot(enginePtr)
        let cDiag = seq_engine_get_diagnostics(enginePtr)

        var eventsToEmit: [AudioEngineEvent] = []
        var decksToUnload: [Int32] = []

        let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
            // 1) Procesar errores de lectura de disco publicados con atómicos por el hilo lector.
            let masks: [UInt64] = [
                cDiag.deck_read_error_track_mask.0,
                cDiag.deck_read_error_track_mask.1
            ]
            var emittedDiskErrorInThisPass = false

            for deckInt in 0..<Int(SEQ_DECK_COUNT) {
                let d = Int32(deckInt)
                let mask = masks[deckInt]
                let prevMask = observedDeckReadErrorMask[d] ?? 0
                let newBits = mask & ~prevMask
                if newBits != 0 {
                    observedDeckReadErrorMask[d] = mask
                    for trackIdx in 0..<Int(SEQ_MAX_TRACKS) {
                        if (newBits & (UInt64(1) << UInt64(trackIdx))) != 0 {
                            var reason = SEQ_READ_ERROR_NONE
                            var errNo: Int32 = 0
                            seq_engine_get_track_read_error(enginePtr, d, UInt32(trackIdx), &reason, &errNo)
                            let song = resolveSongForDeckLocked(d)
                            let trackName = (song != nil && trackIdx < song!.tracks.count)
                                ? song!.tracks[trackIdx].name
                                : "Pista \(trackIdx + 1)"
                            let msg = Self.formatDiskReadErrorES(trackName: trackName, reason: reason, errNo: errNo)
                            if !recordedFailedTrackNames.contains(trackName) {
                                recordedFailedTrackNames.append(trackName)
                            }
                            lastFailedTrackName = trackName
                            lastAlertMessageES = msg
                            eventsToEmit.append(.diskReadError(trackName: trackName, songID: song?.id, messageES: msg))
                            emittedDiskErrorInThisPass = true
                        }
                    }
                }
            }

            if cDiag.disk_read_error_count > observedDiskReadErrorCount {
                if !emittedDiskErrorInThisPass {
                    let errDeck = cDiag.last_disk_read_error_deck
                    let errTrackIdx = Int(cDiag.last_disk_read_error_track_index)
                    let song = resolveSongForDeckLocked(errDeck)
                    let trackName: String
                    if let song, errTrackIdx >= 0, errTrackIdx < song.tracks.count {
                        trackName = song.tracks[errTrackIdx].name
                    } else if errTrackIdx >= 0 {
                        trackName = "Pista \(errTrackIdx + 1)"
                    } else {
                        trackName = "desconocida"
                    }
                    let msg = Self.formatDiskReadErrorES(
                        trackName: trackName,
                        reason: cDiag.last_disk_read_error_reason,
                        errNo: cDiag.last_disk_read_error_errno
                    )
                    if !recordedFailedTrackNames.contains(trackName) {
                        recordedFailedTrackNames.append(trackName)
                    }
                    lastFailedTrackName = trackName
                    lastAlertMessageES = msg
                    eventsToEmit.append(.diskReadError(trackName: trackName, songID: song?.id, messageES: msg))
                }
                observedDiskReadErrorCount = cDiag.disk_read_error_count
            }

            // 2) Sincronizar transiciones de fin de canción / avance automático.
            if cSnap.auto_advanced_count > lastObservedAutoAdvancedCount {
                let finishedID = activeSong?.id
                let newActive = preloadedNextSong
                let newDeck = cSnap.active_deck_index >= 0 ? cSnap.active_deck_index : preloadedDeckIndex
                let oldDeck = activeDeckIndex

                activeSong = newActive
                activeDeckIndex = newDeck
                if let newDeck, let newActive {
                    songsByDeck[newDeck] = newActive
                }
                preloadedNextSong = nil
                preloadedDeckIndex = nil

                if let oldDeck, oldDeck != newDeck {
                    songsByDeck.removeValue(forKey: oldDeck)
                    observedDeckReadErrorMask[oldDeck] = 0
                    decksToUnload.append(oldDeck)
                }

                if let device = activeDevice {
                    let val = validateActiveSongRoutingLocked(device: device)
                    currentRoutingValidation = val
                    if !val.isValid {
                        eventsToEmit.append(.routingInvalidated(val))
                    }
                }

                lastObservedAutoAdvancedCount = cSnap.auto_advanced_count
                lastObservedSongFinishedCount = cSnap.song_finished_count

                if let finishedID {
                    eventsToEmit.append(.songFinished(songID: finishedID, nextSongID: newActive?.id, didAutoAdvance: true))
                }
                eventsToEmit.append(.activeSongChanged(songID: newActive?.id))
            } else if cSnap.song_finished_count > lastObservedSongFinishedCount {
                let finishedID = activeSong?.id
                lastObservedSongFinishedCount = cSnap.song_finished_count

                if let nextDeck = preloadedDeckIndex,
                   let nextSong = preloadedNextSong,
                   seq_engine_set_active_deck(enginePtr, nextDeck) {
                    let oldDeck = activeDeckIndex
                    activeDeckIndex = nextDeck
                    activeSong = nextSong
                    songsByDeck[nextDeck] = nextSong
                    preloadedDeckIndex = nil
                    preloadedNextSong = nil
                    if let oldDeck, oldDeck != nextDeck {
                        songsByDeck.removeValue(forKey: oldDeck)
                        observedDeckReadErrorMask[oldDeck] = 0
                        decksToUnload.append(oldDeck)
                    }
                    if let device = activeDevice {
                        let val = validateActiveSongRoutingLocked(device: device)
                        currentRoutingValidation = val
                        if !val.isValid {
                            eventsToEmit.append(.routingInvalidated(val))
                        }
                    }
                    if let finishedID {
                        eventsToEmit.append(.songFinished(songID: finishedID, nextSongID: nextSong.id, didAutoAdvance: false))
                    }
                    eventsToEmit.append(.activeSongChanged(songID: nextSong.id))
                } else {
                    if let stalePre = preloadedDeckIndex, !seq_engine_is_deck_loaded(enginePtr, stalePre) {
                        preloadedDeckIndex = nil
                        preloadedNextSong = nil
                    }
                    if let finishedID {
                        eventsToEmit.append(.songFinished(songID: finishedID, nextSongID: nil, didAutoAdvance: false))
                    }
                }
            }

            // 3) Reconciliar cualquier discrepancia si un deck en C quedó vacío.
            if cSnap.active_deck_index < 0, let oldActive = activeDeckIndex {
                if !seq_engine_is_deck_loaded(enginePtr, oldActive) {
                    songsByDeck.removeValue(forKey: oldActive)
                    observedDeckReadErrorMask[oldActive] = 0
                }
                activeDeckIndex = nil
                activeSong = nil
            }
            if cSnap.preloaded_deck_index < 0, let oldPre = preloadedDeckIndex {
                if oldPre != activeDeckIndex && !seq_engine_is_deck_loaded(enginePtr, oldPre) {
                    songsByDeck.removeValue(forKey: oldPre)
                    observedDeckReadErrorMask[oldPre] = 0
                }
                preloadedDeckIndex = nil
                preloadedNextSong = nil
            }

            return eventHandler
        }

        for oldDeck in decksToUnload {
            _ = seq_engine_unload_inactive_deck(enginePtr, oldDeck)
        }

        for event in eventsToEmit {
            handler?(event)
        }
    }

    public func snapshot() -> AudioEngineSnapshot {
        pollEngineTransitions()
        let cSnap = seq_engine_get_snapshot(enginePtr)
        let transport = Self.swiftTransportState(cSnap.transport_state)
        let elapsedFrames = max(0, cSnap.current_frame - cSnap.trim_start_frame)
        let remainingFrames = max(0, cSnap.trim_end_frame - cSnap.current_frame)

        return lock.withLock {
            let nextPreloaded: Bool
            if let preDeck = preloadedDeckIndex {
                nextPreloaded = seq_engine_is_deck_prefilled(enginePtr, preDeck)
            } else {
                nextPreloaded = false
            }

            return AudioEngineSnapshot(
                transportState: transport,
                activeSongID: activeSong?.id,
                preloadedNextSongID: preloadedNextSong?.id,
                isNextSongPreloaded: nextPreloaded,
                currentFrame: cSnap.current_frame,
                trimStartFrame: cSnap.trim_start_frame,
                trimEndFrame: cSnap.trim_end_frame,
                elapsedSeconds: Double(elapsedFrames) / LibraryAudioFormat.sampleRate,
                remainingSeconds: Double(remainingFrames) / LibraryAudioFormat.sampleRate,
                musicalFadeGain: cSnap.musical_fade_gain,
                isMusicalFadeActive: cSnap.is_musical_fade_active,
                isTestToneActive: cSnap.is_test_tone_active,
                canPlayTestTone: !transport.isActivelyPlaying && deviceConnectionState.isConnected,
                isLiveModeActive: liveModeActive,
                isPreventingSleep: sleepController.isPreventingSleep,
                deviceConnectionState: deviceConnectionState,
                activeDevice: activeDevice,
                outputSampleRateMode: outputSampleRateMode,
                routingValidation: currentRoutingValidation,
                requiresRoutingReview: requiresRoutingReview
            )
        }
    }

    public func diagnostics() -> AudioDiagnosticsSnapshot {
        pollEngineTransitions()
        let cDiag = seq_engine_get_diagnostics(enginePtr)
        let isConverting = seq_engine_is_resampling_active(enginePtr)
        return lock.withLock {
            AudioDiagnosticsSnapshot(
                underrunCount: cDiag.underrun_count,
                underrunFrames: cDiag.underrun_frames,
                totalCallbacks: cDiag.total_callbacks,
                totalFramesRendered: cDiag.total_frames_rendered,
                minimumBufferFillFrames: Int(cDiag.min_buffer_fill_frames),
                bufferCapacityFrames: Int(cDiag.buffer_capacity_frames),
                lastCallbackDurationMicroseconds: cDiag.last_callback_duration_us,
                maxCallbackDurationMicroseconds: cDiag.max_callback_duration_us,
                sampleRate: activeDevice?.nominalSampleRate ?? LibraryAudioFormat.sampleRate,
                internalSampleRate: LibraryAudioFormat.sampleRate,
                isSampleRateConverting: isConverting,
                outputSampleRateMode: outputSampleRateMode,
                outputChannelCount: activeDevice?.outputChannelCount ?? 0,
                deviceName: activeDevice?.name,
                deviceConnectionState: deviceConnectionState,
                lastAlertMessageES: lastAlertMessageES,
                diskReadErrorCount: cDiag.disk_read_error_count,
                failedTrackNames: recordedFailedTrackNames,
                lastFailedTrackName: lastFailedTrackName
            )
        }
    }

    public func resetDiagnostics() {
        seq_engine_reset_diagnostics(enginePtr)
        lock.withLock {
            observedDiskReadErrorCount = 0
            observedDeckReadErrorMask = [0: 0, 1: 0]
            recordedFailedTrackNames = []
            lastFailedTrackName = nil
        }
    }

    public func activeTrackTimelineFrames() -> [Int64] {
        pollEngineTransitions()
        return lock.withLock {
            guard let deck = activeDeckIndex, let song = activeSong else { return [] }
            return song.tracks.indices.map { idx in
                seq_engine_get_track_timeline_frame(enginePtr, deck, UInt32(idx))
            }
        }
    }

    internal struct DebugDeckSyncState: Equatable {
        let swiftActiveDeckIndex: Int32?
        let swiftPreloadedDeckIndex: Int32?
        let swiftActiveSongID: UUID?
        let swiftPreloadedNextSongID: UUID?
        let swiftSongsByDeckIDs: [Int32: UUID]
        let swiftObservedDeckReadErrorMask: [Int32: UInt64]
        let swiftObservedSongFinishedCount: UInt64
        let swiftObservedAutoAdvancedCount: UInt64
        let cActiveDeckIndex: Int32
        let cPreloadedDeckIndex: Int32
        let cDeckLoaded: [Bool]
        let cDeckHasAllocatedBuffers: [Bool]
        let cDeckReadErrorMask: [UInt64]
        let cSongFinishedCount: UInt64
        let cAutoAdvancedCount: UInt64
    }

    internal func debugDeckSyncState() -> DebugDeckSyncState {
        lock.withLock {
            let cSnap = seq_engine_get_snapshot(enginePtr)
            let cDiag = seq_engine_get_diagnostics(enginePtr)
            let cLoaded = (0..<Int(SEQ_DECK_COUNT)).map { seq_engine_is_deck_loaded(enginePtr, Int32($0)) }
            let cBuffers = (0..<Int(SEQ_DECK_COUNT)).map { seq_engine_deck_has_allocated_buffers(enginePtr, Int32($0)) }
            let cMasks: [UInt64] = [cDiag.deck_read_error_track_mask.0, cDiag.deck_read_error_track_mask.1]
            let songIDsByDeck = songsByDeck.mapValues(\.id)
            return DebugDeckSyncState(
                swiftActiveDeckIndex: activeDeckIndex,
                swiftPreloadedDeckIndex: preloadedDeckIndex,
                swiftActiveSongID: activeSong?.id,
                swiftPreloadedNextSongID: preloadedNextSong?.id,
                swiftSongsByDeckIDs: songIDsByDeck,
                swiftObservedDeckReadErrorMask: observedDeckReadErrorMask,
                swiftObservedSongFinishedCount: lastObservedSongFinishedCount,
                swiftObservedAutoAdvancedCount: lastObservedAutoAdvancedCount,
                cActiveDeckIndex: cSnap.active_deck_index,
                cPreloadedDeckIndex: cSnap.preloaded_deck_index,
                cDeckLoaded: cLoaded,
                cDeckHasAllocatedBuffers: cBuffers,
                cDeckReadErrorMask: cMasks,
                cSongFinishedCount: cSnap.song_finished_count,
                cAutoAdvancedCount: cSnap.auto_advanced_count
            )
        }
    }

    // MARK: - Manejo de eventos del backend de salida (R3 / R4)

    private func handleBackendEvent(_ event: AudioBackendEvent) {
        switch event {
        case .deviceListChanged:
            break

        case .deviceDisconnected(let uid, let name):
            let cSnap = seq_engine_get_snapshot(enginePtr)
            let wasPlaying = Self.swiftTransportState(cSnap.transport_state).isActivelyPlaying
            seq_engine_stop(enginePtr, true)
            backend.stop()

            let message = "Se desconectó la interfaz de audio «\(name)». Se detuvo la reproducción por seguridad y no se cambiará a las bocinas de la Mac. Al reconectarla deberás iniciar manualmente."

            let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                deviceConnectionState = .disconnected(deviceUID: uid, deviceName: name, wasPlaying: wasPlaying)
                activeDevice = nil
                outputSampleRateMode = .native48kHz
                lastAlertMessageES = message
                return eventHandler
            }

            handler?(.deviceDisconnected(deviceUID: uid, deviceName: name, wasPlaying: wasPlaying, messageES: message))

        case .deviceReconnected(let device):
            seq_engine_stop(enginePtr, true)
            let message = "Se reconectó la interfaz de audio «\(device.name)». La reproducción permanece detenida hasta que presiones Reproducir."

            let (validation, mode, handler): (
                RoutingValidationResult?,
                OutputSampleRateMode,
                (@Sendable (AudioEngineEvent) -> Void)?
            ) = lock.withLock {
                activeDevice = device
                let resolvedMode = Self.resolveSampleRateMode(for: device)
                outputSampleRateMode = resolvedMode
                let targetRate: Double
                switch resolvedMode {
                case .convertingForRehearsal(let r): targetRate = r
                case .native48kHz, .awaitingSwitchTo48kHz: targetRate = LibraryAudioFormat.sampleRate
                }
                if targetRate >= 8_000.0 && targetRate <= 384_000.0 {
                    _ = seq_engine_configure_output_sample_rate(enginePtr, UInt32(targetRate.rounded()))
                    activeConfiguredOutputSampleRate = targetRate
                }
                deviceConnectionState = .reconnectedAwaitingOperator(device)
                lastAlertMessageES = message
                let val = validateActiveSongRoutingLocked(device: device)
                currentRoutingValidation = val
                if !val.isValid {
                    requiresRoutingReview = true
                }
                return (val, resolvedMode, eventHandler)
            }

            handler?(.deviceReconnectedAwaitingOperator(device: device, messageES: message))
            if let validation, !validation.isValid {
                handler?(.routingInvalidated(validation))
            }
            switch mode {
            case .native48kHz:
                break
            case .awaitingSwitchTo48kHz(let rate):
                let msg = Self.formatSampleRateSwitchMessageES(deviceName: device.name, currentSampleRate: rate)
                handler?(.sampleRateSwitchRequired(deviceName: device.name, currentSampleRate: rate, messageES: msg))
            case .convertingForRehearsal(let rate):
                let msg = Self.formatRehearsalConversionMessageES(deviceName: device.name, outputSampleRate: rate, isBluetooth: device.isBluetooth)
                handler?(.sampleRateConversionChanged(deviceName: device.name, outputSampleRate: rate, isBluetooth: device.isBluetooth, isActive: true, messageES: msg))
            }

        case .sampleRateChanged(_, let newSampleRate):
            let cSnap = seq_engine_get_snapshot(enginePtr)
            let wasPlaying = Self.swiftTransportState(cSnap.transport_state).isActivelyPlaying
            let wasRunning = backend.isRunning
            let configuredRate = lock.withLock { activeConfiguredOutputSampleRate }
            let changedWhileActive = (wasPlaying || wasRunning) && abs(newSampleRate - configuredRate) > 1.0

            if changedWhileActive {
                seq_engine_stop(enginePtr, true)
                backend.stop()
            }

            let refreshedFromBackend = backend.refreshCurrentDevice()
            let (updatedDevice, newMode, handler): (
                AudioOutputDeviceInfo?,
                OutputSampleRateMode,
                (@Sendable (AudioEngineEvent) -> Void)?
            ) = lock.withLock {
                let updated: AudioOutputDeviceInfo?
                if let refreshed = refreshedFromBackend, abs(refreshed.nominalSampleRate - newSampleRate) <= 1.0 {
                    updated = refreshed
                } else if let existing = activeDevice {
                    updated = AudioOutputDeviceInfo(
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
                } else {
                    updated = refreshedFromBackend
                }
                activeDevice = updated
                let mode = updated.map { Self.resolveSampleRateMode(for: $0) } ?? .native48kHz
                outputSampleRateMode = mode

                if !backend.isRunning {
                    let targetRate: Double
                    switch mode {
                    case .convertingForRehearsal(let r): targetRate = r
                    case .native48kHz, .awaitingSwitchTo48kHz: targetRate = LibraryAudioFormat.sampleRate
                    }
                    if targetRate >= 8_000.0 && targetRate <= 384_000.0 {
                        _ = seq_engine_configure_output_sample_rate(enginePtr, UInt32(targetRate.rounded()))
                        activeConfiguredOutputSampleRate = targetRate
                    }
                }

                let deviceName = updated?.name ?? "interfaz de audio"
                if changedWhileActive {
                    let msg = "La interfaz «\(deviceName)» cambió a \(Int(newSampleRate.rounded())) Hz durante la reproducción. Se detuvo por seguridad para evitar alterar velocidad o tono."
                    lastAlertMessageES = msg
                } else if case .awaitingSwitchTo48kHz(let rate) = mode {
                    lastAlertMessageES = Self.formatSampleRateSwitchMessageES(deviceName: deviceName, currentSampleRate: rate)
                } else if case .native48kHz = mode, currentRoutingValidation?.isValid != false {
                    lastAlertMessageES = nil
                }
                return (updated, mode, eventHandler)
            }

            let deviceName = updatedDevice?.name ?? "interfaz de audio"
            if changedWhileActive {
                let message = "La interfaz «\(deviceName)» cambió a \(Int(newSampleRate.rounded())) Hz durante la reproducción. Se detuvo por seguridad para evitar alterar velocidad o tono."
                handler?(.sampleRateError(deviceName: deviceName, actualSampleRate: newSampleRate, messageES: message))
            }

            switch newMode {
            case .native48kHz:
                handler?(.sampleRateConversionChanged(
                    deviceName: deviceName,
                    outputSampleRate: newSampleRate,
                    isBluetooth: updatedDevice?.isBluetooth ?? false,
                    isActive: false,
                    messageES: ""
                ))
            case .awaitingSwitchTo48kHz(let rate):
                let switchMsg = Self.formatSampleRateSwitchMessageES(deviceName: deviceName, currentSampleRate: rate)
                if !changedWhileActive {
                    handler?(.sampleRateSwitchRequired(deviceName: deviceName, currentSampleRate: rate, messageES: switchMsg))
                }
            case .convertingForRehearsal(let rate):
                let convMsg = Self.formatRehearsalConversionMessageES(
                    deviceName: deviceName,
                    outputSampleRate: rate,
                    isBluetooth: updatedDevice?.isBluetooth ?? false
                )
                handler?(.sampleRateConversionChanged(
                    deviceName: deviceName,
                    outputSampleRate: rate,
                    isBluetooth: updatedDevice?.isBluetooth ?? false,
                    isActive: true,
                    messageES: convMsg
                ))
            }

        case .channelConfigurationChanged(let updatedDevice):
            // A8: si cambian los canales del dispositivo activo (p. ej. 10 -> 2), nunca reenviar pistas
            // ya cargadas a otra salida; validar las rutas activas para dejar en silencio y avisar las inexistentes.
            let (validation, handler): (RoutingValidationResult?, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
                activeDevice = updatedDevice
                let val = validateActiveSongRoutingLocked(device: updatedDevice)
                currentRoutingValidation = val
                if !val.isValid {
                    requiresRoutingReview = true
                    lastAlertMessageES = val.warningsES.joined(separator: " ")
                }
                return (val, eventHandler)
            }
            if let validation, !validation.isValid {
                handler?(.routingInvalidated(validation))
            }
        }
    }

    // MARK: - Helpers internos

    private struct DeckLoadRawResult {
        let code: Int32
        let failedTrackName: String
        let detail: String

        func makeSwiftError() -> SequenceCoreError {
            if code == SEQ_ERR_QUIESCENCE_TIMEOUT.rawValue || code == SEQ_ERR_TOO_MANY_TRACKS.rawValue {
                return .audioBackendFailed(detail)
            }
            return .trackAudioFileInvalid(trackName: failedTrackName, detail: detail)
        }
    }

    private func loadSongIntoDeckRaw(
        _ song: Song,
        routes: [UUID: OutputChannelAssignment],
        deckIndex: Int32,
        audioURLResolver: (Track) -> URL,
        transitionMode: SongTransitionMode,
        activateImmediately: Bool,
        stopRampTimeoutMs: UInt32,
        waitForPrefillTimeoutMs: UInt32
    ) -> DeckLoadRawResult {
        guard song.tracks.count <= Int(SEQ_MAX_TRACKS) else {
            return DeckLoadRawResult(
                code: SEQ_ERR_TOO_MANY_TRACKS.rawValue,
                failedTrackName: song.title,
                detail: "La canción «\(song.title)» tiene \(song.tracks.count) pistas y el máximo soportado es \(SEQ_MAX_TRACKS)."
            )
        }

        let anySolo = song.tracks.contains { $0.isSolo }
        var paths: [String] = []
        paths.reserveCapacity(song.tracks.count)
        var trackNames: [String] = []
        trackNames.reserveCapacity(song.tracks.count)
        for track in song.tracks {
            paths.append(audioURLResolver(track).path)
            trackNames.append(track.name)
        }

        let cPaths = paths.map { strdup($0) }
        let cNames = trackNames.map { strdup($0) }
        defer {
            for ptr in cPaths { free(ptr) }
            for ptr in cNames { free(ptr) }
        }

        var specs: [SeqTrackLoadSpec] = []
        specs.reserveCapacity(song.tracks.count)
        for (idx, track) in song.tracks.enumerated() {
            let effectiveGain = Self.effectiveTrackGain(track: track, anySolo: anySolo)
            let assignment = routes[track.id] ?? .unassigned
            let cRoute = Self.cRouteComponents(assignment)
            specs.append(
                SeqTrackLoadSpec(
                    file_path: cPaths[idx],
                    track_name: cNames[idx],
                    channel_count: UInt32(track.channelCount),
                    route_mode: cRoute.mode,
                    route_left_channel_zero_based: cRoute.left,
                    route_right_channel_zero_based: cRoute.right,
                    target_gain: effectiveGain,
                    is_cue_signal: track.category.isCueSignal
                )
            )
        }

        var failedTrackIndex: Int32 = -1
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc: Int32 = specs.withUnsafeBufferPointer { specsPtr in
            seq_engine_load_deck(
                enginePtr,
                deckIndex,
                specsPtr.baseAddress,
                UInt32(specs.count),
                song.trimStartFrame,
                song.trimEndFrame,
                Self.cTransitionMode(transitionMode),
                activateImmediately,
                stopRampTimeoutMs,
                &failedTrackIndex,
                &errorBuffer,
                errorBuffer.count
            )
        }

        if rc != SEQ_ERR_OK.rawValue {
            let detail = errorBuffer.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "Error desconocido (código \(rc))." }
                return String(cString: base)
            }
            let failedName: String
            if failedTrackIndex >= 0 && Int(failedTrackIndex) < song.tracks.count {
                failedName = song.tracks[Int(failedTrackIndex)].name
            } else {
                failedName = song.title
            }
            return DeckLoadRawResult(code: rc, failedTrackName: failedName, detail: detail)
        }

        if waitForPrefillTimeoutMs > 0 {
            _ = seq_engine_wait_for_deck_prefill(enginePtr, deckIndex, waitForPrefillTimeoutMs)
        }
        return DeckLoadRawResult(code: SEQ_ERR_OK.rawValue, failedTrackName: "", detail: "")
    }

    private func resolveRoutesLocked(
        for song: Song,
        device: AudioOutputDeviceInfo?
    ) -> [UUID: OutputChannelAssignment] {
        guard let device else {
            var fallback: [UUID: OutputChannelAssignment] = [:]
            for track in song.tracks {
                fallback[track.id] = DefaultRoutingFactory.defaultAssignment(for: track.category, outputChannelCount: 10)
            }
            return fallback
        }

        if let routingStore {
            return routingStore.resolvedRoutes(for: song, device: device)
        }

        let explicitMap = inMemorySongRoutesByDeviceUID[device.uid]?[song.id]
        let template = inMemoryTemplatesByDeviceUID[device.uid]
        let cueTrackID = CueTrackSupport.trackID(forSongID: song.id)
        var result: [UUID: OutputChannelAssignment] = [:]
        result.reserveCapacity(song.tracks.count)
        for track in song.tracks where track.id != cueTrackID {
            if let explicit = explicitMap?[track.id] {
                result[track.id] = explicit
            } else if let fromTemplate = template?[track.category] {
                result[track.id] = fromTemplate
            } else {
                result[track.id] = DefaultRoutingFactory.defaultAssignment(
                    for: track.category,
                    outputChannelCount: device.outputChannelCount
                )
            }
        }
        if song.tracks.contains(where: { $0.id == cueTrackID }) {
            if let explicit = explicitMap?[cueTrackID] {
                result[cueTrackID] = explicit
            } else if let importedGuide = song.tracks.first(where: { $0.id != cueTrackID && $0.category == .guide }),
                      let guideRoute = result[importedGuide.id] {
                result[cueTrackID] = guideRoute
            } else if let fromTemplate = template?[.guide] {
                result[cueTrackID] = fromTemplate
            } else {
                result[cueTrackID] = DefaultRoutingFactory.defaultAssignment(
                    for: TrackCategory.guide,
                    outputChannelCount: device.outputChannelCount
                )
            }
        }
        return result
    }

    private func applyAllLoadedDeckRoutesLocked(device: AudioOutputDeviceInfo) {
        if let deck = activeDeckIndex, let song = activeSong {
            let routes = resolveRoutesLocked(for: song, device: device)
            applyDeckTrackRoutesLocked(song: song, deckIndex: deck, routes: routes)
        }
        if let preDeck = preloadedDeckIndex, let preSong = preloadedNextSong {
            let routes = resolveRoutesLocked(for: preSong, device: device)
            applyDeckTrackRoutesLocked(song: preSong, deckIndex: preDeck, routes: routes)
        }
    }

    private func applyDeckTrackRoutesLocked(
        song: Song,
        deckIndex: Int32,
        routes: [UUID: OutputChannelAssignment]
    ) {
        loadedRoutesByDeck[deckIndex] = routes
        for (idx, track) in song.tracks.enumerated() {
            let assignment = routes[track.id] ?? .unassigned
            let cRoute = Self.cRouteComponents(assignment)
            seq_engine_set_track_route(
                enginePtr,
                deckIndex,
                UInt32(idx),
                cRoute.mode,
                cRoute.left,
                cRoute.right
            )
            seq_engine_set_track_cue_signal(enginePtr, deckIndex, UInt32(idx), track.category.isCueSignal)
        }
    }

    private func validateActiveSongRoutingLocked(device: AudioOutputDeviceInfo) -> RoutingValidationResult {
        guard let song = activeSong else {
            return RoutingValidationResult(deviceUID: device.uid, availableChannels: device.outputChannelCount)
        }
        let routes: [UUID: OutputChannelAssignment]
        if let deck = activeDeckIndex, let loaded = loadedRoutesByDeck[deck], !loaded.isEmpty {
            routes = loaded
        } else {
            routes = resolveRoutesLocked(for: song, device: device)
        }
        let trackVal = DefaultRoutingFactory.validateTrackRoutes(
            tracks: song.tracks,
            routes: routes,
            deviceUID: device.uid,
            availableChannels: device.outputChannelCount
        )
        return RoutingValidationResult(
            deviceUID: device.uid,
            availableChannels: device.outputChannelCount,
            invalidRoutes: [],
            invalidTracks: trackVal.invalidTracks
        )
    }

    private func resolveSongForDeckLocked(_ deckIndex: Int32) -> Song? {
        if let song = songsByDeck[deckIndex] {
            return song
        }
        if activeDeckIndex == deckIndex {
            return activeSong
        }
        if preloadedDeckIndex == deckIndex {
            return preloadedNextSong
        }
        return nil
    }

    private static func resolveSampleRateMode(for device: AudioOutputDeviceInfo) -> OutputSampleRateMode {
        if device.isOperatingAt48kHz {
            return .native48kHz
        }
        if device.supports48kHz {
            return .awaitingSwitchTo48kHz(currentSampleRate: device.nominalSampleRate)
        }
        return .convertingForRehearsal(outputSampleRate: device.nominalSampleRate)
    }

    private static func formatRateKHz(_ rate: Double) -> String {
        let khz = rate / 1_000.0
        if abs(khz - khz.rounded()) < 0.05 {
            return String(format: "%.0f kHz", khz)
        }
        return String(format: "%.1f kHz", khz)
    }

    private static func formatSampleRateSwitchMessageES(deviceName: String, currentSampleRate: Double) -> String {
        let rateLabel = formatRateKHz(currentSampleRate)
        return "La interfaz «\(deviceName)» está en \(rateLabel) y admite 48 kHz. Pulsa «Cambiar a 48 kHz» para ajustarla antes de reproducir (afecta a otras apps que usan este dispositivo)."
    }

    private static func formatRehearsalConversionMessageES(
        deviceName: String,
        outputSampleRate: Double,
        isBluetooth: Bool
    ) -> String {
        let rateLabel = formatRateKHz(outputSampleRate)
        if isBluetooth {
            return "«\(deviceName)» no admite 48 kHz. Convirtiendo de 48 kHz a \(rateLabel) solo para ensayo. Al ser Bluetooth suena con retraso; no usar en vivo."
        }
        return "«\(deviceName)» no admite 48 kHz. Convirtiendo de 48 kHz a \(rateLabel) al final de la mezcla (solo para ensayo)."
    }

    private static func formatDiskReadErrorES(
        trackName: String,
        reason: SeqDiskReadErrorReason,
        errNo: Int32
    ) -> String {
        switch reason {
        case SEQ_READ_ERROR_UNEXPECTED_EOF:
            return "Error de lectura en la pista «\(trackName)»: el archivo terminó antes de lo esperado (posible archivo truncado). La pista quedó en silencio y las demás pistas continúan alineadas."
        case SEQ_READ_ERROR_IO:
            let errDetail = errNo != 0 ? String(cString: strerror(errNo)) : "error de entrada/salida"
            return "Error de lectura en la pista «\(trackName)» (\(errDetail)): la pista quedó en silencio y las demás pistas continúan alineadas."
        default:
            return "Error de lectura en la pista «\(trackName)»: la pista quedó en silencio y las demás pistas continúan alineadas."
        }
    }

    private func syncTrackGainsLocked(song: Song, deckIndex: Int32) {
        let anySolo = song.tracks.contains { $0.isSolo }
        for (idx, track) in song.tracks.enumerated() {
            let gain = Self.effectiveTrackGain(track: track, anySolo: anySolo)
            seq_engine_set_track_gain(enginePtr, deckIndex, UInt32(idx), gain)
        }
    }

    private static func cRouteComponents(_ assignment: OutputChannelAssignment) -> (mode: SeqRouteMode, left: UInt8, right: UInt8) {
        switch assignment {
        case .unassigned:
            return (SEQ_ROUTE_UNASSIGNED, 255, 255)
        case .mono(let channel):
            let zeroBased: UInt8 = (channel >= 1 && channel <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(channel - 1) : 255
            return (SEQ_ROUTE_MONO, zeroBased, 255)
        case .stereo(let left, let right):
            let leftZero: UInt8 = (left >= 1 && left <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(left - 1) : 255
            let rightZero: UInt8 = (right >= 1 && right <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(right - 1) : 255
            return (SEQ_ROUTE_STEREO, leftZero, rightZero)
        }
    }

    private static func effectiveTrackGain(track: Track, anySolo: Bool) -> Float {
        if track.isMuted {
            return 0.0
        }
        if anySolo && !track.isSolo {
            return 0.0
        }
        return track.combinedLinearGain
    }

    private static func cTransitionMode(_ mode: SongTransitionMode) -> SeqTransitionMode {
        switch mode {
        case .waitAtNext:
            return SEQ_TRANSITION_WAIT_AT_NEXT
        case .continueToNext:
            return SEQ_TRANSITION_CONTINUE_TO_NEXT
        }
    }

    private static func swiftTransportState(_ state: SeqTransportState) -> AudioTransportState {
        switch state {
        case SEQ_TRANSPORT_STOPPED: return .stopped
        case SEQ_TRANSPORT_PLAYING: return .playing
        case SEQ_TRANSPORT_PAUSED: return .paused
        case SEQ_TRANSPORT_PAUSING: return .pausing
        case SEQ_TRANSPORT_STOPPING: return .stopping
        default: return .stopped
        }
    }
}
