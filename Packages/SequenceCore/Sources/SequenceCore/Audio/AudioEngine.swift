import CSequenceAudio
import Foundation

/// Motor de audio multipista en tiempo real y mezclador por buses (R3 y R4).
/// - Un solo callback de salida y un solo reloj en muestras compartidos por todas las pistas.
/// - Lectura de disco en un hilo dedicado con buffers circulares de doble banco sin bloqueo.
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

    private var activeDevice: AudioOutputDeviceInfo?
    private var currentProfile: DeviceRoutingProfile?
    private var currentRoutingValidation: RoutingValidationResult?
    private var requiresRoutingReview = false
    private var deviceConnectionState: DeviceConnectionState = .unselected
    private var lastAlertMessageES: String?
    private var liveModeActive = false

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

    // MARK: - Interfaces de audio y ruteo (R4)

    /// Lista todas las interfaces de salida detectadas por el backend actual.
    public func availableOutputDevices() -> [AudioOutputDeviceInfo] {
        backend.availableDevices()
    }

    /// Selecciona una interfaz de audio, valida 48 kHz, carga o crea su perfil por dispositivo,
    /// aplica las rutas al motor y devuelve un informe indicando si se debe revisar el ruteo (R4).
    @discardableResult
    public func selectOutputDevice(uid: String) throws -> DeviceSwitchReport {
        // Detener reproducción limpia antes de cambiar de dispositivo físico.
        stop(immediate: true)
        backend.stop()

        let selected = try backend.selectDevice(uid: uid)
        let report: DeviceSwitchReport
        if let routingStore {
            report = try routingStore.selectDevice(selected)
        } else {
            let previousUID = lock.withLock { activeDevice?.uid }
            let profile = DefaultRoutingFactory.makeDefaultProfile(for: selected)
            let validation = DefaultRoutingFactory.validate(profile: profile, availableChannels: selected.outputChannelCount)
            report = DeviceSwitchReport(
                previousDeviceUID: previousUID,
                device: selected,
                profile: profile,
                validation: validation,
                requiresRoutingReview: (previousUID != nil && previousUID != selected.uid) || !validation.isValid
            )
        }

        let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
            activeDevice = selected
            currentProfile = report.profile
            currentRoutingValidation = report.validation
            requiresRoutingReview = report.requiresRoutingReview
            deviceConnectionState = .connected(selected)
            if !report.validation.isValid {
                lastAlertMessageES = report.validation.warningsES.joined(separator: " ")
            } else {
                lastAlertMessageES = nil
            }
            applyRoutingProfileToEngineLocked(report.profile)
            return eventHandler
        }

        handler?(.deviceChanged(report))
        if !report.validation.isValid {
            handler?(.routingInvalidated(report.validation))
        }
        return report
    }

    /// Marca como revisada la ruta de salidas tras un cambio de interfaz.
    public func acknowledgeRoutingReview() {
        lock.withLock {
            if currentRoutingValidation?.isValid == true {
                requiresRoutingReview = false
            }
        }
    }

    /// Devuelve el perfil de mezcla/ruteo activo para la interfaz seleccionada.
    public func currentRoutingProfile() -> DeviceRoutingProfile? {
        lock.withLock { currentProfile }
    }

    /// Ajusta el volumen de un bus (con rampa suave anti-chasquido) y opcionalmente persiste el cambio por dispositivo.
    /// Pasar `persist: false` permite actualizar la ganancia en tiempo real durante un arrastre continuo
    /// sin escribir a disco en cada movimiento; el valor final debe persistirse aparte.
    public func setBusVolume(_ volume: Float, for busID: BusID, persist: Bool = true) throws {
        let clamped = MixerGainBounds.clamp(volume)
        let deviceSnapshot: (AudioOutputDeviceInfo?, DeviceRoutingProfile?) = lock.withLock {
            guard var profile = currentProfile else {
                return (activeDevice, nil)
            }
            var bus = profile.state(for: busID)
            bus.volume = clamped
            profile.setState(bus)
            currentProfile = profile
            seq_engine_set_bus_gain(enginePtr, busID.engineIndex, bus.effectiveGain)
            return (activeDevice, profile)
        }

        if persist, let routingStore, let device = deviceSnapshot.0 {
            _ = try routingStore.updateBus(
                deviceUID: device.uid,
                deviceName: device.name,
                outputChannelCount: device.outputChannelCount,
                busID: busID,
                volume: clamped
            )
        }
    }

    /// Activa o desactiva mute en un bus (con rampa anti-chasquido) y persiste por dispositivo.
    public func setBusMuted(_ isMuted: Bool, for busID: BusID) throws {
        let deviceSnapshot: AudioOutputDeviceInfo? = lock.withLock {
            guard var profile = currentProfile else {
                return activeDevice
            }
            var bus = profile.state(for: busID)
            bus.isMuted = isMuted
            profile.setState(bus)
            currentProfile = profile
            seq_engine_set_bus_gain(enginePtr, busID.engineIndex, bus.effectiveGain)
            return activeDevice
        }

        if let routingStore, let device = deviceSnapshot {
            _ = try routingStore.updateBus(
                deviceUID: device.uid,
                deviceName: device.name,
                outputChannelCount: device.outputChannelCount,
                busID: busID,
                isMuted: isMuted
            )
        }
    }

    /// Asigna una salida mono, estéreo o sin asignar a un bus (permitiendo cualquier canal de la interfaz)
    /// y devuelve el resultado de validación contra los canales actuales del dispositivo (R4).
    /// Si está sonando, el motor en C baja a silencio con la rampa corta, cambia la ruta y vuelve a subir.
    @discardableResult
    public func setBusOutput(
        _ assignment: OutputChannelAssignment,
        for busID: BusID
    ) throws -> RoutingValidationResult {
        for channel in assignment.referencedChannels where channel < 1 {
            let available = lock.withLock { activeDevice?.outputChannelCount ?? 0 }
            throw SequenceCoreError.invalidOutputChannel(channel: channel, availableChannels: available)
        }

        let (device, validation, handler): (AudioOutputDeviceInfo?, RoutingValidationResult, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
            guard let device = activeDevice else {
                let fallback = RoutingValidationResult(deviceUID: "", availableChannels: 0, invalidRoutes: [])
                return (nil, fallback, eventHandler)
            }
            var profile = currentProfile ?? DefaultRoutingFactory.makeDefaultProfile(for: device)
            var bus = profile.state(for: busID)
            bus.outputAssignment = assignment
            profile.setState(bus)
            currentProfile = profile

            let val = DefaultRoutingFactory.validate(profile: profile, availableChannels: device.outputChannelCount)
            currentRoutingValidation = val
            if !val.isValid {
                requiresRoutingReview = true
                lastAlertMessageES = val.warningsES.joined(separator: " ")
            } else {
                lastAlertMessageES = nil
            }
            applyBusRouteToEngineLocked(bus)
            return (device, val, eventHandler)
        }

        if let routingStore, let device {
            _ = try routingStore.updateBus(
                deviceUID: device.uid,
                deviceName: device.name,
                outputChannelCount: device.outputChannelCount,
                busID: busID,
                outputAssignment: assignment
            )
        }

        if !validation.isValid {
            handler?(.routingInvalidated(validation))
        }
        return validation
    }

    /// Restablece el ruteo de la interfaz activa a los valores predeterminados según su número de salidas.
    @discardableResult
    public func resetCurrentDeviceRoutingToDefaults() throws -> DeviceRoutingProfile {
        guard let device = lock.withLock({ activeDevice }) else {
            throw SequenceCoreError.audioDeviceNotFound("(ninguna)")
        }
        let defaults: DeviceRoutingProfile
        if let routingStore {
            defaults = try routingStore.resetProfileToDefaults(for: device)
        } else {
            defaults = DefaultRoutingFactory.makeDefaultProfile(for: device)
        }

        lock.withLock {
            currentProfile = defaults
            currentRoutingValidation = DefaultRoutingFactory.validate(profile: defaults, availableChannels: device.outputChannelCount)
            requiresRoutingReview = false
            lastAlertMessageES = nil
            applyRoutingProfileToEngineLocked(defaults)
        }
        return defaults
    }

    // MARK: - Carga de canción y precarga de la canción siguiente (R3)

    /// Carga una canción como canción activa en estado detenido, lista en `trimStartFrame`,
    /// abriendo los archivos de disco y precargando sus buffers circulares en el hilo lector.
    /// Valida y abre todas las pistas antes de soltar la canción actual; si suena otra canción,
    /// baja con la rampa corta antes de cambiar.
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

        let targetDeck: Int32 = lock.withLock {
            if let existing = activeDeckIndex {
                return existing
            }
            if preloadedDeckIndex == 0 {
                return 1
            }
            return 0
        }

        let rampTimeoutMs: UInt32 = backend.isRunning ? Self.songSwitchRampTimeoutMs : 0

        let result = loadSongIntoDeckRaw(
            song,
            deckIndex: targetDeck,
            audioURLResolver: audioURLResolver,
            transitionMode: transitionMode,
            activateImmediately: true,
            stopRampTimeoutMs: rampTimeoutMs,
            waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
        )

        if result.code != SEQ_ERR_OK.rawValue {
            // Si el deck activo quedó vaciado/desconectado en C (p. ej. fallo tras soltarlo),
            // reflejar inmediatamente el estado real de C para no dejar un estado falso.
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

        let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
            let snap = seq_engine_get_snapshot(enginePtr)
            activeDeckIndex = targetDeck
            activeSong = song
            songsByDeck[targetDeck] = song
            observedDeckReadErrorMask[targetDeck] = 0

            // Reconciliar la precarga y el resto de decks con el estado real en C:
            // - Si una precarga válida sigue intacta en otro deck, se conserva.
            // - Si otro deck pasó a activo y fue retirado/liberado por C, se limpia también en Swift.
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
            return eventHandler
        }

        pollEngineTransitions()
        handler?(.activeSongChanged(songID: song.id))
    }

    /// Precarga en disco (en el segundo deck del motor) el inicio de la siguiente canción del setlist (R3).
    /// Sincroniza primero con el estado real del motor en C para nunca cargar sobre el deck que está sonando.
    /// Si la precarga falla, deja la canción siguiente en `nil` y nunca permite activar un deck vacío.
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

        for attempt in 0..<2 {
            let targetDeck = chooseInactiveDeck()
            let result = loadSongIntoDeckRaw(
                song,
                deckIndex: targetDeck,
                audioURLResolver: audioURLResolver,
                transitionMode: transitionMode,
                activateImmediately: false,
                stopRampTimeoutMs: 0,
                waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
            )

            if result.code == SEQ_ERR_DECK_IS_ACTIVE.rawValue && attempt == 0 {
                // El callback avanzó automáticamente justo antes de precargar: sincronizar y reintentar en el otro deck.
                pollEngineTransitions()
                continue
            }

            if result.code != SEQ_ERR_OK.rawValue {
                // Una precarga fallida debe dejar la canción siguiente en nil y nunca activar un deck vacío.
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
                observedDeckReadErrorMask[targetDeck] = 0
            }
            pollEngineTransitions()
            return
        }
    }

    /// Actualiza el modo de transición al terminar la canción activa (`waitAtNext` o `continueToNext`).
    public func setActiveSongTransitionMode(_ mode: SongTransitionMode) {
        pollEngineTransitions()
        lock.withLock {
            guard let deck = activeDeckIndex else { return }
            seq_engine_set_deck_transition_mode(enginePtr, deck, Self.cTransitionMode(mode))
        }
    }

    /// Promueve inmediatamente la canción siguiente ya precargada a canción activa (detenida en su inicio).
    /// Si estaba sonando otra canción, baja con la rampa corta antes de cambiar.
    /// Si durante la espera de la rampa la canción siguiente ya pasó a ser la activa (por avance automático
    /// o fin de la canción anterior), finaliza dejándola activa y detenida en su inicio (`trimStartFrame`).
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
            case promoted(songID: UUID, oldDeckToUnload: Int32?, handler: (@Sendable (AudioEngineEvent) -> Void)?)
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
                if let oldDeck, oldDeck != nextDeck {
                    songsByDeck.removeValue(forKey: oldDeck)
                    observedDeckReadErrorMask[oldDeck] = 0
                    return .promoted(songID: nextSong.id, oldDeckToUnload: oldDeck, handler: eventHandler)
                }
                return .promoted(songID: nextSong.id, oldDeckToUnload: nil, handler: eventHandler)
            }

            // Si la canción siguiente ya pasó a ser la activa durante la espera de la rampa
            // (por avance automático o fin de la canción anterior), dejarla activa y detenida en su inicio.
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
        case .promoted(let promotedID, let oldDeckToUnload, let handler):
            if let oldDeckToUnload {
                _ = seq_engine_unload_inactive_deck(enginePtr, oldDeckToUnload)
            }
            handler?(.activeSongChanged(songID: promotedID))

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

    /// Inicia o reanuda la reproducción sincronizada de todas las pistas desde un único callback.
    /// Verifica conexión de interfaz y frecuencia exacta de 48 kHz antes de sonar.
    /// Si la última canción ya llegó al final (`trimEndFrame`), reinicia automáticamente desde `trimStartFrame`.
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

        // Verificar y solicitar 48 kHz antes de iniciar (nunca reproducir a otra velocidad o tono).
        let verifiedDevice: AudioOutputDeviceInfo
        do {
            verifiedDevice = try backend.ensureSampleRate(LibraryAudioFormat.sampleRate)
        } catch let error as SequenceCoreError {
            if case .sampleRateMismatch(let name, let actual, _) = error {
                let message = error.localizedDescription
                let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                    lastAlertMessageES = message
                    return eventHandler
                }
                handler?(.sampleRateError(deviceName: name, actualSampleRate: actual, messageES: message))
            }
            throw error
        }

        lock.withLock {
            activeDevice = verifiedDevice
            deviceConnectionState = .connected(verifiedDevice)
        }

        if !backend.isRunning {
            try backend.start(enginePointer: enginePtr)
        }

        // Si la canción estaba detenida o pausada al final (`trimEndFrame`), volver a `trimStartFrame`
        // y precargar el banco inicial antes de iniciar para evitar volver a emitir fin de canción.
        let latestSnap = seq_engine_get_snapshot(enginePtr)
        let state = Self.swiftTransportState(latestSnap.transport_state)
        if (state == .stopped || state == .paused)
            && latestSnap.current_frame >= latestSnap.trim_end_frame
            && latestSnap.trim_end_frame > latestSnap.trim_start_frame {
            seq_engine_seek(enginePtr, latestSnap.trim_start_frame)
            _ = seq_engine_wait_for_deck_prefill(enginePtr, activeDeck, 2_000)
        }

        // Desactivar tono de prueba y arrancar transporte con rampa anti-chasquido.
        seq_engine_stop_test_tone(enginePtr)
        seq_engine_play(enginePtr)
    }

    /// Pausa la reproducción con una rampa corta anti-chasquido manteniendo la posición actual.
    public func pause() {
        pollEngineTransitions()
        seq_engine_pause(enginePtr)
    }

    /// Detiene la reproducción (con rampa corta o inmediata) y vuelve al punto de inicio (`trimStartFrame`).
    /// Restaura el fade musical solo cuando el transporte ya llegó a silencio.
    public func stop(immediate: Bool = false) {
        pollEngineTransitions()
        seq_engine_stop(enginePtr, immediate)
        let startFrame: Int64? = lock.withLock { activeSong?.trimStartFrame }
        if let startFrame {
            seq_engine_seek(enginePtr, startFrame)
        }
        seq_engine_restore_musical_fade_after_silence(enginePtr)
    }

    /// Vuelve al punto de inicio de la canción (`trimStartFrame`).
    /// Si `keepPlaying == false` (predeterminado), detiene suavemente en el inicio; si `true`, salta y continúa.
    /// Restaura el fade musical solo después de que el transporte baja a silencio (para detener o para el salto).
    public func returnToStart(keepPlaying: Bool = false) {
        pollEngineTransitions()
        guard let startFrame = lock.withLock({ activeSong?.trimStartFrame }) else { return }
        if !keepPlaying {
            seq_engine_stop(enginePtr, false)
        }
        seq_engine_restore_musical_fade_after_silence(enginePtr)
        seq_engine_seek(enginePtr, startFrame)
    }

    /// Salta a una posición exacta en muestras (restringida a `[trimStartFrame, trimEndFrame]`).
    /// Opcionalmente espera a que el hilo lector rellene los buffers circulares del nuevo punto.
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

    /// Espera (en hilo no-RT) hasta que el deck activo termine de precargar desde disco.
    @discardableResult
    public func waitForActiveSongPrefill(timeoutMs: UInt32 = 2_000) -> Bool {
        pollEngineTransitions()
        guard let deck = lock.withLock({ activeDeckIndex }) else { return false }
        return seq_engine_wait_for_deck_prefill(enginePtr, deck, timeoutMs)
    }

    /// Espera (en hilo no-RT) hasta que la canción siguiente precargada termine de llenar sus buffers.
    @discardableResult
    public func waitForPreloadedNextSongPrefill(timeoutMs: UInt32 = 2_000) -> Bool {
        pollEngineTransitions()
        guard let deck = lock.withLock({ preloadedDeckIndex }) else { return false }
        return seq_engine_wait_for_deck_prefill(enginePtr, deck, timeoutMs)
    }

    /// Inicia un fade de salida suave para todas las pistas musicales mientras click y guía continúan (R3).
    public func triggerMusicalFadeOut(durationSeconds: TimeInterval? = nil) {
        let duration = max(0.01, durationSeconds ?? configuration.defaultMusicalFadeDurationSeconds)
        seq_engine_set_musical_fade(enginePtr, 0.0, duration)
    }

    /// Restaura las pistas musicales a su nivel normal tras un fade de salida.
    public func restoreMusicalFade(durationSeconds: TimeInterval = 0.05) {
        seq_engine_set_musical_fade(enginePtr, 1.0, max(0.005, durationSeconds))
    }

    // MARK: - Mezcla por pista en tiempo real (R4)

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

    public func setTrackBus(_ busID: BusID, trackID: UUID) {
        pollEngineTransitions()
        lock.withLock {
            guard var song = activeSong,
                  let deck = activeDeckIndex,
                  let idx = song.tracks.firstIndex(where: { $0.id == trackID }) else {
                return
            }
            song.tracks[idx].busID = busID
            activeSong = song
            songsByDeck[deck] = song
            let isCue = Self.isCueSignal(song.tracks[idx])
            seq_engine_set_track_bus(enginePtr, deck, UInt32(idx), busID.engineIndex, isCue)
        }
    }

    // MARK: - Tono de prueba por salida (R4)

    /// Envía un tono sinusoidal de bajo nivel a una única salida elegida (1-based).
    /// Bloqueado automáticamente durante la reproducción (R4).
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

        // Asegurar 48 kHz y callback activo para entregar el tono.
        _ = try backend.ensureSampleRate(LibraryAudioFormat.sampleRate)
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

    /// Detiene suavemente el tono de prueba activo.
    public func stopTestTone() {
        seq_engine_stop_test_tone(enginePtr)
    }

    // MARK: - Modo en vivo y prevención de reposo (R3)

    /// Activa o desactiva el modo en vivo; mientras esté activo, impide que la Mac entre en reposo (R3).
    public func setLiveMode(_ enabled: Bool) {
        lock.withLock {
            liveModeActive = enabled
        }
        sleepController.setPreventSleep(enabled, reason: "Setlist activo en modo en vivo")
    }

    // MARK: - Estado, transiciones y diagnóstico (R3)

    /// Procesa eventos de fin de canción, avance automático y errores de lectura publicados por el motor en C.
    public func pollEngineTransitions() {
        let cSnap = seq_engine_get_snapshot(enginePtr)
        let cDiag = seq_engine_get_diagnostics(enginePtr)

        var eventsToEmit: [AudioEngineEvent] = []
        var decksToUnload: [Int32] = []

        let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
            // 1) Procesar errores de lectura de disco publicados con atómicos por el hilo lector
            //    ANTES de retirar decks en una transición, para conservar siempre el nombre de la pista.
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

                lastObservedAutoAdvancedCount = cSnap.auto_advanced_count
                lastObservedSongFinishedCount = cSnap.song_finished_count

                if let finishedID {
                    eventsToEmit.append(.songFinished(songID: finishedID, nextSongID: newActive?.id, didAutoAdvance: true))
                }
                eventsToEmit.append(.activeSongChanged(songID: newActive?.id))
            } else if cSnap.song_finished_count > lastObservedSongFinishedCount {
                let finishedID = activeSong?.id
                lastObservedSongFinishedCount = cSnap.song_finished_count

                // En modo `waitAtNext`: detener y dejar lista (detenida) la canción siguiente ya precargada,
                // siempre verificando que su deck realmente esté cargado y no vacío.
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

    /// Devuelve una fotografía sincronizada del estado actual del motor.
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
                routingValidation: currentRoutingValidation,
                requiresRoutingReview: requiresRoutingReview
            )
        }
    }

    /// Devuelve métricas de diagnóstico en vivo (incluyendo underruns y errores de lectura) para el panel de diagnóstico (R3).
    public func diagnostics() -> AudioDiagnosticsSnapshot {
        pollEngineTransitions()
        let cDiag = seq_engine_get_diagnostics(enginePtr)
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

    /// Reinicia contadores acumulados de diagnóstico (underruns, errores de lectura, máximos, callbacks).
    public func resetDiagnostics() {
        seq_engine_reset_diagnostics(enginePtr)
        lock.withLock {
            observedDiskReadErrorCount = 0
            observedDeckReadErrorMask = [0: 0, 1: 0]
            recordedFailedTrackNames = []
            lastFailedTrackName = nil
        }
    }

    /// Devuelve la posición actual en muestras del reloj de cada pista del deck activo (útil para verificación A1).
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
            // R3: Detener inmediatamente y avisar; jamás pasar automáticamente a las bocinas de la Mac.
            let cSnap = seq_engine_get_snapshot(enginePtr)
            let wasPlaying = Self.swiftTransportState(cSnap.transport_state).isActivelyPlaying
            seq_engine_stop(enginePtr, true)
            backend.stop()

            let message = "Se desconectó la interfaz de audio «\(name)». Se detuvo la reproducción por seguridad y no se cambiará a las bocinas de la Mac. Al reconectarla deberás iniciar manualmente."

            let handler: (@Sendable (AudioEngineEvent) -> Void)? = lock.withLock {
                deviceConnectionState = .disconnected(deviceUID: uid, deviceName: name, wasPlaying: wasPlaying)
                activeDevice = nil
                lastAlertMessageES = message
                return eventHandler
            }

            handler?(.deviceDisconnected(deviceUID: uid, deviceName: name, wasPlaying: wasPlaying, messageES: message))

        case .deviceReconnected(let device):
            // R3: Al reconectar, NO reanudar sin orden explícita del operador.
            seq_engine_stop(enginePtr, true)
            let message = "Se reconectó la interfaz de audio «\(device.name)». La reproducción permanece detenida hasta que presiones Reproducir."

            let (validation, handler): (RoutingValidationResult?, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
                activeDevice = device
                deviceConnectionState = .reconnectedAwaitingOperator(device)
                lastAlertMessageES = message
                if let profile = currentProfile {
                    let val = DefaultRoutingFactory.validate(profile: profile, availableChannels: device.outputChannelCount)
                    currentRoutingValidation = val
                    if !val.isValid {
                        requiresRoutingReview = true
                    }
                    applyRoutingProfileToEngineLocked(profile)
                    return (val, eventHandler)
                }
                return (nil, eventHandler)
            }

            handler?(.deviceReconnectedAwaitingOperator(device: device, messageES: message))
            if let validation, !validation.isValid {
                handler?(.routingInvalidated(validation))
            }

        case .sampleRateChanged(_, let newSampleRate):
            guard abs(newSampleRate - LibraryAudioFormat.sampleRate) > 1.0 else { return }
            // Nunca reproducir a una frecuencia distinta de 48 kHz.
            seq_engine_stop(enginePtr, true)
            backend.stop()

            let (name, handler): (String, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
                let deviceName = activeDevice?.name ?? "interfaz de audio"
                if let existing = activeDevice {
                    activeDevice = AudioOutputDeviceInfo(
                        uid: existing.uid,
                        name: existing.name,
                        manufacturer: existing.manufacturer,
                        outputChannelCount: existing.outputChannelCount,
                        channelNames: existing.channelNames,
                        nominalSampleRate: newSampleRate,
                        supportedSampleRates: existing.supportedSampleRates,
                        isBuiltIn: existing.isBuiltIn
                    )
                }
                let msg = "La interfaz «\(deviceName)» cambió a \(Int(newSampleRate.rounded())) Hz. Se detuvo la reproducción para evitar reproducir a otra velocidad o tono."
                lastAlertMessageES = msg
                return (deviceName, eventHandler)
            }

            let message = "La interfaz «\(name)» cambió a \(Int(newSampleRate.rounded())) Hz. Se detuvo la reproducción para evitar reproducir a otra velocidad o tono."
            handler?(.sampleRateError(deviceName: name, actualSampleRate: newSampleRate, messageES: message))

        case .channelConfigurationChanged(let updatedDevice):
            let (validation, handler): (RoutingValidationResult?, (@Sendable (AudioEngineEvent) -> Void)?) = lock.withLock {
                activeDevice = updatedDevice
                if let profile = currentProfile {
                    let val = DefaultRoutingFactory.validate(profile: profile, availableChannels: updatedDevice.outputChannelCount)
                    currentRoutingValidation = val
                    if !val.isValid {
                        requiresRoutingReview = true
                        lastAlertMessageES = val.warningsES.joined(separator: " ")
                    }
                    return (val, eventHandler)
                }
                return (nil, eventHandler)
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
            specs.append(
                SeqTrackLoadSpec(
                    file_path: cPaths[idx],
                    track_name: cNames[idx],
                    channel_count: UInt32(track.channelCount),
                    bus_index: track.busID.engineIndex,
                    target_gain: effectiveGain,
                    is_cue_signal: Self.isCueSignal(track)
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

    private func applyRoutingProfileToEngineLocked(_ profile: DeviceRoutingProfile) {
        for busID in BusID.allCases {
            let state = profile.state(for: busID)
            seq_engine_set_bus_gain(enginePtr, busID.engineIndex, state.effectiveGain)
            applyBusRouteToEngineLocked(state)
        }
    }

    private func applyBusRouteToEngineLocked(_ state: BusMixState) {
        switch state.outputAssignment {
        case .unassigned:
            seq_engine_set_bus_route(enginePtr, state.busID.engineIndex, SEQ_ROUTE_UNASSIGNED, 255, 255)
        case .mono(let channel):
            let zeroBased: UInt8 = (channel >= 1 && channel <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(channel - 1) : 255
            seq_engine_set_bus_route(enginePtr, state.busID.engineIndex, SEQ_ROUTE_MONO, zeroBased, 255)
        case .stereo(let left, let right):
            let leftZero: UInt8 = (left >= 1 && left <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(left - 1) : 255
            let rightZero: UInt8 = (right >= 1 && right <= Int(SEQ_MAX_OUTPUT_CHANNELS)) ? UInt8(right - 1) : 255
            seq_engine_set_bus_route(enginePtr, state.busID.engineIndex, SEQ_ROUTE_STEREO, leftZero, rightZero)
        }
    }

    private static func effectiveTrackGain(track: Track, anySolo: Bool) -> Float {
        if track.isMuted {
            return 0.0
        }
        if anySolo && !track.isSolo {
            return 0.0
        }
        return MixerGainBounds.clamp(track.volume)
    }

    private static func isCueSignal(_ track: Track) -> Bool {
        track.category.isCueSignal || track.busID == .click || track.busID == .guide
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
