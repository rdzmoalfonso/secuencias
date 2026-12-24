import Foundation
import Observation
import SequenceCore

/// Alerta operativa visible en la parte superior de la pantalla en vivo.
public struct OperationalAlert: Identifiable, Equatable, Sendable {
    public enum Severity: Equatable, Sendable {
        case info
        case warning
        case critical
    }

    public enum Kind: String, Equatable, Sendable {
        case deviceUnselected
        case deviceDisconnected
        case deviceReconnected
        case sampleRateError
        case routingReview
        case routingInvalid
        case diskReadError
        case loadSongError
        case importError
        case generalError
    }

    public let id: String
    public let kind: Kind
    public let severity: Severity
    public let title: String
    public let message: String
    public let isDismissible: Bool

    public init(
        kind: Kind,
        severity: Severity,
        title: String,
        message: String,
        isDismissible: Bool
    ) {
        self.id = kind.rawValue
        self.kind = kind
        self.severity = severity
        self.title = title
        self.message = message
        self.isDismissible = isDismissible
    }
}

/// Resultado explícito de intentar iniciar la reproducción en el motor de audio.
public enum PlaybackStartResult: Equatable, Sendable {
    case started
    case alreadyPlaying
    case rejected(messageES: String)
}

/// Confirmación de segunda pulsación para cambiar de canción mientras suena otra (R5).
public struct PendingSongSwitch: Equatable, Sendable {
    public let targetItemID: UUID
    public let songTitle: String
    public let expiresAt: Date

    public init(targetItemID: UUID, songTitle: String, expiresAt: Date) {
        self.targetItemID = targetItemID
        self.songTitle = songTitle
        self.expiresAt = expiresAt
    }
}

/// Resumen de una importación por lotes de carpetas (R1 / A6).
public struct BatchImportSummary: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let importedSongs: [Song]
    public let failures: [(folderName: String, message: String)]

    public static func == (lhs: BatchImportSummary, rhs: BatchImportSummary) -> Bool {
        lhs.id == rhs.id
            && lhs.importedSongs == rhs.importedSongs
            && lhs.failures.count == rhs.failures.count
    }
}

/// Estado principal observable de la aplicación macOS, conectado a `SequenceWorkspace` y `AudioEngine`.
@MainActor
@Observable
public final class AppSessionStore {
    // Dependencias del núcleo
    public let launchConfiguration: AppLaunchConfiguration
    public let workspace: SequenceWorkspace
    public let engineController: AudioEngineController
    public let waveformGenerator: WaveformGenerator
    public let simulatedBackend: SimulatedAudioOutputBackend?
    private let simulatedClockDriver: SimulatedAudioClockDriver?

    // Catálogo y setlists (R1 / R2)
    public private(set) var songs: [Song] = []
    public private(set) var setlists: [Setlist] = []
    public private(set) var activeSetlistID: UUID?
    public private(set) var currentSetlistItemID: UUID?

    // Estado del motor de audio en tiempo real (R3 / R4)
    public private(set) var snapshot: AudioEngineSnapshot
    public private(set) var diagnostics: AudioDiagnosticsSnapshot
    public private(set) var availableDevices: [AudioOutputDeviceInfo] = []
    public private(set) var routingProfile: DeviceRoutingProfile?
    public private(set) var activeTracks: [Track] = []
    public private(set) var activeTestToneChannel: Int?

    // Forma de onda de la canción activa (R5)
    public private(set) var activeWaveform: SongWaveformData?
    public private(set) var isLoadingWaveform = false
    public private(set) var isBusyLoadingSong = false

    // Estado operativo en vivo (R5)
    public private(set) var isLiveModeActive = false
    public private(set) var pendingSongSwitch: PendingSongSwitch?
    public private(set) var alerts: [OperationalAlert] = []
    public private(set) var failedTrackNames: Set<String> = []

    // Progreso y resultados de importación (R1 / A6)
    public private(set) var importProgress: ImportProgress?
    public private(set) var isImporting = false
    public var lastBatchImportSummary: BatchImportSummary?

    // Paneles / hojas modales
    public var isRoutingSheetPresented = false
    public var isDiagnosticsSheetPresented = false
    public var isRemoteControlSheetPresented = false
    public var editingMetadataSong: Song?
    public var pendingSetlistDeletion: SetlistDeleteConfirmation?
    public var pendingSongDeletion: Song?

    // Control remoto en red local (R6 — apagado de forma predeterminada)
    public private(set) var remoteStatus: RemoteServerStatusSnapshot = .stopped
    public private(set) var isStartingOrStoppingRemote = false
    private var remoteServer: LocalRemoteServer?
    private var remoteBridge: AppRemoteControlBridge?
    private var remotePendingSongSwitches: [UUID: RemotePendingSongSwitch] = [:]
    private var remoteStateSequence: UInt64 = 0
    private var pendingPlaybackStart = false

    // Tareas internas de polling, debouncing, sincronización en vivo y expiración
    private struct DesiredTrackVolume {
        let songID: UUID
        let volume: Float
    }

    private struct DesiredTrackFlag {
        let songID: UUID
        let value: Bool
    }

    private var pollingTask: Task<Void, Never>?
    private var pendingSwitchExpiryTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?

    // Sincronización continua y persistencia aparte para faders de bus y pista (Puntos 1 y 2)
    private var busVolumeEditRevision: [BusID: UInt64] = [:]
    private var busVolumeAppliedRevision: [BusID: UInt64] = [:]
    private var desiredBusVolumes: [BusID: Float] = [:]
    private var dirtyBusVolumes: [BusID: Float] = [:]
    private var busLiveSyncTasks: [BusID: Task<Void, Never>] = [:]
    private var busVolumePersistTasks: [BusID: Task<Void, Never>] = [:]

    private var busMuteEditRevision: [BusID: UInt64] = [:]
    private var busMuteAppliedRevision: [BusID: UInt64] = [:]
    private var desiredBusMutes: [BusID: Bool] = [:]

    private var trackVolumeEditRevision: [UUID: UInt64] = [:]
    private var trackVolumeAppliedRevision: [UUID: UInt64] = [:]
    private var desiredTrackVolumes: [UUID: DesiredTrackVolume] = [:]
    private var dirtyTrackVolumes: [UUID: (songID: UUID, volume: Float)] = [:]
    private var trackLiveSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var trackMixPersistTasks: [UUID: Task<Void, Never>] = [:]

    private var trackMuteEditRevision: [UUID: UInt64] = [:]
    private var trackMuteAppliedRevision: [UUID: UInt64] = [:]
    private var desiredTrackMutes: [UUID: DesiredTrackFlag] = [:]

    private var trackSoloEditRevision: [UUID: UInt64] = [:]
    private var trackSoloAppliedRevision: [UUID: UInt64] = [:]
    private var desiredTrackSolos: [UUID: DesiredTrackFlag] = [:]

    // Serialización de cargas de canción para evitar desfase pantalla/motor (Puntos 5 y 10)
    private var activeLoadTask: Task<Void, Never>?
    private var loadingTargetItemID: UUID?
    private var queuedLoadItemID: UUID?
    private var needsEngineReloadForSelection = false

    private var lastDeviceRefreshDate = Date.distantPast
    private var hasStarted = false
    private let enableSimulatedRealtimeClock: Bool
    private let switchConfirmationTimeoutSeconds: TimeInterval

    // MARK: - Inicialización

    public init(
        launchConfiguration: AppLaunchConfiguration,
        workspace: SequenceWorkspace,
        engine: AudioEngine,
        simulatedBackend: SimulatedAudioOutputBackend? = nil,
        enableSimulatedRealtimeClock: Bool = true,
        switchConfirmationTimeoutSeconds: TimeInterval = 5.0
    ) {
        self.launchConfiguration = launchConfiguration
        self.workspace = workspace
        self.engineController = AudioEngineController(engine: engine)
        self.waveformGenerator = WaveformGenerator(workspaceRootURL: workspace.rootURL)
        self.simulatedBackend = simulatedBackend
        self.enableSimulatedRealtimeClock = enableSimulatedRealtimeClock
        self.switchConfirmationTimeoutSeconds = switchConfirmationTimeoutSeconds
        if let simulatedBackend, enableSimulatedRealtimeClock {
            self.simulatedClockDriver = SimulatedAudioClockDriver(backend: simulatedBackend)
        } else {
            self.simulatedClockDriver = nil
        }

        self.snapshot = engine.snapshot()
        self.diagnostics = engine.diagnostics()
        self.routingProfile = engine.currentRoutingProfile()
        self.activeTracks = engine.activeTracks()

        // Cargar biblioteca y restaurar última sesión (siempre detenida, R2).
        self.songs = workspace.library.allSongs()
        self.setlists = workspace.setlists.allSetlists()
        let restored = workspace.restoreSession()
        self.activeSetlistID = restored.activeSetlist?.id
        self.currentSetlistItemID = restored.activeSetlist?.items.first?.id

        self.engineController.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleEngineEvent(event)
            }
        }
    }

    /// Fábrica estándar para la app macOS: usa `CoreAudioHALOutputBackend` en producción
    /// o `SimulatedAudioOutputBackend` cuando se arranca con `--simulated-audio`.
    public static func makeDefault(
        launchConfiguration: AppLaunchConfiguration,
        sleepController: any SleepPreventing = SystemSleepPreventionController(),
        enableSimulatedRealtimeClock: Bool = true
    ) throws -> AppSessionStore {
        let workspace = try SequenceWorkspace(rootURL: launchConfiguration.dataDirectoryURL)
        let backend: any AudioOutputBackend
        let simBackend: SimulatedAudioOutputBackend?

        if launchConfiguration.useSimulatedAudio {
            let simulated = SimulatedAudioOutputBackend(devices: launchConfiguration.makeSimulatedDevices())
            backend = simulated
            simBackend = simulated
        } else {
            #if os(macOS)
            backend = CoreAudioHALOutputBackend()
            #else
            backend = SimulatedAudioOutputBackend(devices: launchConfiguration.makeSimulatedDevices())
            #endif
            simBackend = nil
        }

        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: sleepController
        )

        return AppSessionStore(
            launchConfiguration: launchConfiguration,
            workspace: workspace,
            engine: engine,
            simulatedBackend: simBackend,
            enableSimulatedRealtimeClock: enableSimulatedRealtimeClock
        )
    }

    // MARK: - Ciclo de vida

    /// Arranca la sesión: descubre interfaces, restaura interfaz guardada (sin pasar nunca a bocinas de la Mac),
    /// carga la primera canción detenida, precarga la siguiente e inicia el polling periódico del motor.
    public func startSession() async {
        guard !hasStarted else { return }
        hasStarted = true

        simulatedClockDriver?.start()
        refreshCatalogStateFromDisk()

        let devices = await engineController.availableOutputDevices()
        availableDevices = devices
        lastDeviceRefreshDate = Date()

        // Restaurar la última interfaz seleccionada explícitamente si sigue conectada.
        // Nunca elegir automáticamente las bocinas integradas de la Mac.
        let savedUID = workspace.routing.selectedDeviceUID()
        if let savedUID, devices.contains(where: { $0.uid == savedUID }) {
            await selectOutputDevice(uid: savedUID)
        } else if launchConfiguration.useSimulatedAudio,
                  let firstSimulated = devices.first(where: { !$0.isBuiltIn }) {
            await selectOutputDevice(uid: firstSimulated.uid)
        } else {
            let message: String
            if savedUID != nil {
                message = "La última interfaz de audio no está conectada. Conéctala o selecciona una interfaz en «Salidas y Audio». No se usarán automáticamente las bocinas de la Mac."
            } else {
                message = "Selecciona una interfaz de audio en «Salidas y Audio» para comenzar."
            }
            upsertAlert(
                OperationalAlert(
                    kind: .deviceUnselected,
                    severity: .warning,
                    title: "Sin interfaz de audio seleccionada",
                    message: message,
                    isDismissible: false
                )
            )
        }

        // Cargar la canción inicial del setlist restaurado (siempre detenida) y precargar la siguiente.
        if let initialItem = currentSetlistItem {
            await enqueueSongLoad(itemID: initialItem.id)
        } else {
            needsEngineReloadForSelection = true
            await refreshEnginePoll()
        }

        if launchConfiguration.startInLiveMode {
            await setLiveMode(true)
        }

        startPollingLoop()
    }

    public func stopPollingAndShutdown() {
        pollingTask?.cancel()
        pollingTask = nil
        pendingSwitchExpiryTask?.cancel()
        pendingSwitchExpiryTask = nil
        waveformTask?.cancel()
        waveformTask = nil

        // Aplicar y guardar en disco cualquier cambio de volumen pendiente antes de cerrar (Punto 1).
        flushPendingMixerChangesSync()

        // Apagar servidor remoto, cerrar puerto y revocar sesiones activas (R6).
        pendingPlaybackStart = false
        remotePendingSongSwitches.removeAll()
        remoteServer?.stopSync()
        remoteServer = nil
        remoteStatus = .stopped

        simulatedClockDriver?.stop()
        engineController.shutdownSync()
    }

    /// Política de confirmación al intentar cerrar la ventana o salir de la app (Punto 9).
    public func exitConfirmationDecision(isSystemShutdownOrLogout: Bool = false) -> ExitConfirmationDecision {
        ExitConfirmationPolicy.evaluate(
            transportState: snapshot.transportState,
            isLiveModeActive: isLiveModeActive,
            isSystemShutdownOrLogout: isSystemShutdownOrLogout
        )
    }

    /// Aplica y persiste de forma síncrona los cambios pendientes de volumen de buses y pistas.
    public func flushPendingMixerChangesSync() {
        for task in busLiveSyncTasks.values { task.cancel() }
        busLiveSyncTasks.removeAll()
        for task in busVolumePersistTasks.values { task.cancel() }
        busVolumePersistTasks.removeAll()

        if !dirtyBusVolumes.isEmpty {
            let pendingBuses = dirtyBusVolumes
            dirtyBusVolumes.removeAll()
            engineController.flushBusVolumesSync(pendingBuses)
            for busID in pendingBuses.keys {
                busVolumeAppliedRevision[busID] = busVolumeEditRevision[busID] ?? 0
            }
        }

        for task in trackLiveSyncTasks.values { task.cancel() }
        trackLiveSyncTasks.removeAll()
        for task in trackMixPersistTasks.values { task.cancel() }
        trackMixPersistTasks.removeAll()

        if !dirtyTrackVolumes.isEmpty {
            let pendingTracks = dirtyTrackVolumes
            dirtyTrackVolumes.removeAll()
            for (trackID, entry) in pendingTracks {
                if let updated = try? workspace.library.updateTrackMix(
                    songID: entry.songID,
                    trackID: trackID,
                    volume: entry.volume
                ) {
                    replaceSongInMemory(updated)
                }
                trackVolumeAppliedRevision[trackID] = trackVolumeEditRevision[trackID] ?? 0
            }
        }
    }

    // MARK: - Propiedades derivadas del setlist y canción actual/siguiente

    public var activeSetlist: Setlist? {
        guard let activeSetlistID else { return nil }
        return setlists.first { $0.id == activeSetlistID }
    }

    public var currentSetlistItem: SetlistItem? {
        guard let setlist = activeSetlist, let currentSetlistItemID else { return nil }
        return setlist.items.first { $0.id == currentSetlistItemID }
    }

    public var currentSong: Song? {
        guard let item = currentSetlistItem else { return nil }
        return song(for: item.songID)
    }

    public var nextSetlistItem: SetlistItem? {
        guard let setlist = activeSetlist, let currentSetlistItemID else { return nil }
        return setlist.nextItem(after: currentSetlistItemID)
    }

    public var nextSong: Song? {
        guard let nextItem = nextSetlistItem else { return nil }
        return song(for: nextItem.songID)
    }

    public func song(for id: UUID) -> Song? {
        songs.first { $0.id == id }
    }

    public var isEditingLocked: Bool {
        isLiveModeActive
    }

    public var isMusicalFadedOrFading: Bool {
        snapshot.isMusicalFadeActive || snapshot.musicalFadeGain < 0.99
    }

    /// Indica si hay reproducción activa o recién aceptada por el motor antes de procesar el primer bloque de audio.
    public var isPlaybackActiveOrStarting: Bool {
        snapshot.transportState.isActivelyPlaying || pendingPlaybackStart
    }

    // MARK: - Polling periódico del motor (20 Hz -> entre 10 y 30 veces/s)

    private func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshEnginePoll()

                if Date().timeIntervalSince(self.lastDeviceRefreshDate) >= 2.0 {
                    let devices = await self.engineController.availableOutputDevices()
                    self.availableDevices = devices
                    self.lastDeviceRefreshDate = Date()
                }

                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Ejecuta una encuesta sincronizada del motor (`pollEngineTransitions`, `snapshot`, `diagnostics`)
    /// preservando cambios recientes de faders de bus y pista para evitar saltos en pantalla (Punto 2).
    public func refreshEnginePoll() async {
        let appliedBusVolBeforePoll = busVolumeAppliedRevision
        let appliedBusMuteBeforePoll = busMuteAppliedRevision
        let appliedTrackVolBeforePoll = trackVolumeAppliedRevision
        let appliedTrackMuteBeforePoll = trackMuteAppliedRevision
        let appliedTrackSoloBeforePoll = trackSoloAppliedRevision

        let result = await engineController.pollState()
        snapshot = result.snapshot
        diagnostics = result.diagnostics
        if result.snapshot.transportState.isActivelyPlaying || !result.snapshot.deviceConnectionState.isConnected {
            pendingPlaybackStart = false
        }

        if var polledProfile = result.routingProfile {
            let currentDeviceUID = routingProfile?.deviceUID
            let sameDevice = (currentDeviceUID == nil || currentDeviceUID == polledProfile.deviceUID)
            if sameDevice {
                for busID in BusID.allCases {
                    var state = polledProfile.state(for: busID)

                    let volEditRev = busVolumeEditRevision[busID] ?? 0
                    let volAppliedBefore = appliedBusVolBeforePoll[busID] ?? 0
                    if volEditRev > volAppliedBefore, let desiredVol = desiredBusVolumes[busID] {
                        state.volume = desiredVol
                    } else if volEditRev == volAppliedBefore {
                        desiredBusVolumes.removeValue(forKey: busID)
                    }

                    let muteEditRev = busMuteEditRevision[busID] ?? 0
                    let muteAppliedBefore = appliedBusMuteBeforePoll[busID] ?? 0
                    if muteEditRev > muteAppliedBefore, let desiredMute = desiredBusMutes[busID] {
                        state.isMuted = desiredMute
                    } else if muteEditRev == muteAppliedBefore {
                        desiredBusMutes.removeValue(forKey: busID)
                    }

                    polledProfile.setState(state)
                }
            } else {
                clearPendingBusOverrides()
            }
            routingProfile = polledProfile
        } else {
            routingProfile = nil
        }

        if let currentSongID = currentSong?.id,
           !needsEngineReloadForSelection,
           result.snapshot.activeSongID == currentSongID {
            var mergedTracks = result.activeTracks
            for idx in mergedTracks.indices {
                let trackID = mergedTracks[idx].id

                let volEditRev = trackVolumeEditRevision[trackID] ?? 0
                let volAppliedBefore = appliedTrackVolBeforePoll[trackID] ?? 0
                if volEditRev > volAppliedBefore,
                   let desired = desiredTrackVolumes[trackID],
                   desired.songID == currentSongID {
                    mergedTracks[idx].volume = desired.volume
                } else if volEditRev == volAppliedBefore {
                    desiredTrackVolumes.removeValue(forKey: trackID)
                }

                let muteEditRev = trackMuteEditRevision[trackID] ?? 0
                let muteAppliedBefore = appliedTrackMuteBeforePoll[trackID] ?? 0
                if muteEditRev > muteAppliedBefore,
                   let desired = desiredTrackMutes[trackID],
                   desired.songID == currentSongID {
                    mergedTracks[idx].isMuted = desired.value
                } else if muteEditRev == muteAppliedBefore {
                    desiredTrackMutes.removeValue(forKey: trackID)
                }

                let soloEditRev = trackSoloEditRevision[trackID] ?? 0
                let soloAppliedBefore = appliedTrackSoloBeforePoll[trackID] ?? 0
                if soloEditRev > soloAppliedBefore,
                   let desired = desiredTrackSolos[trackID],
                   desired.songID == currentSongID {
                    mergedTracks[idx].isSolo = desired.value
                } else if soloEditRev == soloAppliedBefore {
                    desiredTrackSolos.removeValue(forKey: trackID)
                }
            }
            activeTracks = mergedTracks
        } else if currentSong == nil || needsEngineReloadForSelection {
            activeTracks = []
        } else {
            activeTracks = result.activeTracks
        }

        if !result.snapshot.isTestToneActive {
            activeTestToneChannel = nil
        }
        if !result.diagnostics.failedTrackNames.isEmpty {
            failedTrackNames.formUnion(result.diagnostics.failedTrackNames)
        }
    }

    public func refreshAvailableDevices() async {
        availableDevices = await engineController.availableOutputDevices()
        lastDeviceRefreshDate = Date()
    }

    // MARK: - Manejo de eventos del motor de audio (R3 / R4)

    private func handleEngineEvent(_ event: AudioEngineEvent) {
        switch event {
        case .deviceChanged(let report):
            routingProfile = report.profile
            removeAlert(kind: .deviceUnselected)
            removeAlert(kind: .deviceDisconnected)
            removeAlert(kind: .deviceReconnected)
            removeAlert(kind: .sampleRateError)

            if !report.validation.isValid {
                removeAlert(kind: .routingReview)
                upsertAlert(
                    OperationalAlert(
                        kind: .routingInvalid,
                        severity: .critical,
                        title: "Salidas inexistentes en «\(report.device.name)»",
                        message: report.validation.warningsES.joined(separator: " "),
                        isDismissible: false
                    )
                )
            } else {
                removeAlert(kind: .routingInvalid)
                if report.requiresRoutingReview {
                    upsertAlert(
                        OperationalAlert(
                            kind: .routingReview,
                            severity: .warning,
                            title: "Revisa la ruta de salidas",
                            message: report.messagesES.first
                                ?? "Se seleccionó «\(report.device.name)» (\(report.device.outputChannelCount) salidas). Verifica la asignación de buses antes de reproducir.",
                            isDismissible: false
                        )
                    )
                } else {
                    removeAlert(kind: .routingReview)
                }
            }

            Task { @MainActor [weak self] in
                await self?.refreshAvailableDevices()
                await self?.refreshEnginePoll()
            }

        case .deviceDisconnected(_, let name, _, let messageES):
            pendingPlaybackStart = false
            activeTestToneChannel = nil
            clearPendingSongSwitch()
            remotePendingSongSwitches.removeAll()
            removeAlert(kind: .deviceReconnected)
            upsertAlert(
                OperationalAlert(
                    kind: .deviceDisconnected,
                    severity: .critical,
                    title: "Interfaz desconectada: «\(name)»",
                    message: messageES,
                    isDismissible: false
                )
            )
            Task { @MainActor [weak self] in
                await self?.refreshAvailableDevices()
                await self?.refreshEnginePoll()
            }

        case .deviceReconnectedAwaitingOperator(let device, let messageES):
            removeAlert(kind: .deviceDisconnected)
            removeAlert(kind: .deviceUnselected)
            upsertAlert(
                OperationalAlert(
                    kind: .deviceReconnected,
                    severity: .warning,
                    title: "Interfaz reconectada: «\(device.name)»",
                    message: messageES,
                    isDismissible: false
                )
            )
            Task { @MainActor [weak self] in
                await self?.refreshAvailableDevices()
                await self?.refreshEnginePoll()
            }

        case .sampleRateError(let deviceName, _, let messageES):
            pendingPlaybackStart = false
            activeTestToneChannel = nil
            upsertAlert(
                OperationalAlert(
                    kind: .sampleRateError,
                    severity: .critical,
                    title: "Frecuencia incompatible en «\(deviceName)»",
                    message: messageES,
                    isDismissible: false
                )
            )
            Task { @MainActor [weak self] in
                await self?.refreshEnginePoll()
            }

        case .songFinished(_, let nextSongID, _):
            pendingPlaybackStart = false
            clearPendingSongSwitch()
            remotePendingSongSwitches.removeAll()
            if let nextSongID,
               let nextItem = nextSetlistItem,
               nextItem.songID == nextSongID {
                currentSetlistItemID = nextItem.id
                loadWaveformForCurrentSong()
                Task { @MainActor [weak self] in
                    await self?.preloadUpcomingSongForCurrentItem()
                    await self?.refreshEnginePoll()
                }
            } else {
                Task { @MainActor [weak self] in
                    await self?.refreshEnginePoll()
                }
            }

        case .activeSongChanged(let songID):
            // Ignorar eventos retrasados mientras hay una carga coordinada en curso (Punto 10).
            guard !isBusyLoadingSong else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isBusyLoadingSong else { return }
                await self.refreshEnginePoll()
                guard !self.isBusyLoadingSong,
                      !self.needsEngineReloadForSelection,
                      let liveSongID = self.snapshot.activeSongID,
                      liveSongID == songID,
                      self.currentSong?.id != liveSongID,
                      let setlist = self.activeSetlist else {
                    return
                }
                if let nextItem = self.nextSetlistItem, nextItem.songID == liveSongID {
                    self.currentSetlistItemID = nextItem.id
                } else if let matching = setlist.items.first(where: { $0.songID == liveSongID }) {
                    self.currentSetlistItemID = matching.id
                }
                self.loadWaveformForCurrentSong()
            }

        case .routingInvalidated(let validation):
            if validation.isValid {
                removeAlert(kind: .routingInvalid)
            } else {
                upsertAlert(
                    OperationalAlert(
                        kind: .routingInvalid,
                        severity: .critical,
                        title: "Salidas no válidas en el ruteo",
                        message: validation.warningsES.joined(separator: " "),
                        isDismissible: false
                    )
                )
            }

        case .diskReadError(let trackName, _, let messageES):
            failedTrackNames.insert(trackName)
            upsertAlert(
                OperationalAlert(
                    kind: .diskReadError,
                    severity: .critical,
                    title: "Error de lectura en pista «\(trackName)»",
                    message: messageES,
                    isDismissible: true
                )
            )
        }
    }

    // MARK: - Modo en vivo (R3 / R5)

    public func setLiveMode(_ enabled: Bool) async {
        isLiveModeActive = enabled
        if enabled {
            editingMetadataSong = nil
            pendingSetlistDeletion = nil
            pendingSongDeletion = nil
        }
        await engineController.setLiveMode(enabled)
        await refreshEnginePoll()
    }

    public func toggleLiveMode() async {
        await setLiveMode(!isLiveModeActive)
    }

    // MARK: - Transporte y atajos en vivo (R3 / R5)

    /// Acción de la barra espaciadora (`Espacio`): reproducir o pausar.
    public func togglePlayPause() async {
        guard !isBusyLoadingSong else { return }
        if isPlaybackActiveOrStarting {
            await pause()
        } else {
            await play()
        }
    }

    public func play() async {
        _ = await startPlayback()
    }

    /// Inicia la reproducción y devuelve explícitamente si el motor aceptó la orden o el error exacto.
    @discardableResult
    public func startPlayback() async -> PlaybackStartResult {
        guard !isBusyLoadingSong else {
            return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
        }
        clearPendingSongSwitch()

        // Punto 5: Con setlist vacío o sin canción actual, nunca hacer sonar una canción previa del motor.
        guard let setlist = activeSetlist,
              !setlist.items.isEmpty,
              let currentItem = currentSetlistItem,
              let currentSong = song(for: currentItem.songID) else {
            let message = "Agrega o selecciona una canción en el setlist activo antes de reproducir."
            upsertAlert(
                OperationalAlert(
                    kind: .generalError,
                    severity: .info,
                    title: "No hay ninguna canción seleccionada",
                    message: message,
                    isDismissible: true
                )
            )
            return .rejected(messageES: message)
        }

        // Punto 5 y 10: Verificar que el motor esté exactamente en la canción mostrada en pantalla.
        if needsEngineReloadForSelection || snapshot.activeSongID != currentSong.id {
            await refreshEnginePoll()
            if needsEngineReloadForSelection || snapshot.activeSongID != currentSong.id {
                let message = "Vuelve a seleccionar «\(currentSong.title)» antes de iniciar la reproducción."
                upsertAlert(
                    OperationalAlert(
                        kind: .loadSongError,
                        severity: .warning,
                        title: "La canción seleccionada no está cargada",
                        message: message,
                        isDismissible: true
                    )
                )
                return .rejected(messageES: message)
            }
        }

        if snapshot.transportState == .playing {
            pendingPlaybackStart = false
            return .alreadyPlaying
        }

        do {
            try await engineController.play()
            pendingPlaybackStart = true
            removeAlert(kind: .deviceReconnected)
            removeAlert(kind: .sampleRateError)
            removeAlert(kind: .loadSongError)
            removeAlert(kind: .generalError)
            await refreshEnginePoll()
            return .started
        } catch {
            pendingPlaybackStart = false
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            presentErrorAlert(kind: .generalError, title: "No se pudo iniciar la reproducción", error: error)
            await refreshEnginePoll()
            return .rejected(messageES: message)
        }
    }

    public func pause() async {
        pendingPlaybackStart = false
        await engineController.pause()
        await refreshEnginePoll()
    }

    public func stop() async {
        pendingPlaybackStart = false
        clearPendingSongSwitch()
        remotePendingSongSwitches.removeAll()
        await engineController.stop(immediate: false)
        await refreshEnginePoll()
    }

    public func returnToStart() async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        pendingPlaybackStart = false
        clearPendingSongSwitch()
        await engineController.returnToStart(keepPlaying: false)
        await refreshEnginePoll()
    }

    public func seek(toFrame frame: Int64) async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        _ = await engineController.seek(toFrame: frame, waitForPrefillTimeoutMs: 1_500)
        await refreshEnginePoll()
    }

    public func seek(toNormalizedProgress progress: Double) async {
        guard !isBusyLoadingSong, let song = currentSong else { return }
        let clamped = max(0.0, min(1.0, progress))
        let targetFrame = Int64((clamped * Double(song.durationFrames)).rounded())
        let clampedToTrim = max(song.trimStartFrame, min(song.trimEndFrame, targetFrame))
        await seek(toFrame: clampedToTrim)
    }

    /// Acción explícita de fade musical: `true` baja las pistas musicales (mientras click y guía siguen),
    /// `false` restaura el volumen de las pistas. Idempotente ante órdenes repetidas o retrasadas (R6).
    public func setMusicalFade(active: Bool) async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        if active {
            if !isMusicalFadedOrFading {
                await engineController.triggerMusicalFadeOut()
                await refreshEnginePoll()
            }
        } else {
            if isMusicalFadedOrFading {
                await engineController.restoreMusicalFade(durationSeconds: 0.08)
                await refreshEnginePoll()
            }
        }
    }

    /// Acción de la tecla `F`: fade de salida de pistas musicales (mientras click y guía siguen) o restaurar.
    public func toggleMusicalFade() async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        await setMusicalFade(active: !isMusicalFadedOrFading)
    }

    // MARK: - Selección de canción con protección de segunda pulsación (R5) y carga serializada (Punto 10)

    /// Cambia a otra canción del setlist. Si actualmente está sonando otra canción,
    /// exige una segunda pulsación sobre la misma canción antes de detener y cambiar (R5).
    /// Si ya hay una carga en curso, encola la última elección para que pantalla y motor jamás queden desfasados.
    public func requestSelectSetlistItem(_ itemID: UUID) async {
        guard let setlist = activeSetlist,
              let targetItem = setlist.items.first(where: { $0.id == itemID }),
              let targetSong = song(for: targetItem.songID) else {
            return
        }

        if isBusyLoadingSong {
            clearPendingSongSwitch()
            await enqueueSongLoad(itemID: itemID)
            return
        }

        if itemID == currentSetlistItemID && !needsEngineReloadForSelection && snapshot.activeSongID == targetSong.id {
            clearPendingSongSwitch()
            return
        }

        let now = Date()
        if isPlaybackActiveOrStarting {
            if let pending = pendingSongSwitch,
               pending.targetItemID == itemID,
               pending.expiresAt > now {
                // Segunda pulsación confirmada.
                clearPendingSongSwitch()
                await enqueueSongLoad(itemID: itemID)
            } else {
                // Primera pulsación mientras suena: armar confirmación sin interrumpir audio.
                armPendingSongSwitch(itemID: itemID, songTitle: targetSong.title)
            }
        } else {
            clearPendingSongSwitch()
            await enqueueSongLoad(itemID: itemID)
        }
    }

    /// Solicita avanzar a la siguiente canción del setlist (respeta la segunda pulsación si está sonando).
    public func requestLoadNextSong() async {
        guard let nextItem = nextSetlistItem else { return }
        await requestSelectSetlistItem(nextItem.id)
    }

    public func cancelPendingSongSwitch() {
        clearPendingSongSwitch()
    }

    private func armPendingSongSwitch(itemID: UUID, songTitle: String) {
        let expiresAt = Date().addingTimeInterval(switchConfirmationTimeoutSeconds)
        pendingSongSwitch = PendingSongSwitch(
            targetItemID: itemID,
            songTitle: songTitle,
            expiresAt: expiresAt
        )

        pendingSwitchExpiryTask?.cancel()
        let timeoutNs = UInt64(max(0.5, switchConfirmationTimeoutSeconds) * 1_000_000_000.0)
        pendingSwitchExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            if self.pendingSongSwitch?.targetItemID == itemID {
                self.pendingSongSwitch = nil
            }
        }
    }

    private func clearPendingSongSwitch() {
        pendingSwitchExpiryTask?.cancel()
        pendingSwitchExpiryTask = nil
        pendingSongSwitch = nil
    }

    /// Serializa las cargas de canción con política «última pulsación gana» (Punto 10),
    /// garantizando que nunca se solapen dos `loadSong` ni quede desfasada la UI respecto al motor.
    private func enqueueSongLoad(itemID: UUID) async {
        if let existingTask = activeLoadTask {
            if loadingTargetItemID == itemID {
                queuedLoadItemID = nil
            } else {
                queuedLoadItemID = itemID
            }
            await existingTask.value
            while let followUp = activeLoadTask {
                await followUp.value
            }
            return
        }

        queuedLoadItemID = itemID
        isBusyLoadingSong = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.loadingTargetItemID = nil
                self.queuedLoadItemID = nil
                self.isBusyLoadingSong = false
                self.activeLoadTask = nil
            }
            while let nextItemID = self.queuedLoadItemID {
                self.queuedLoadItemID = nil
                self.loadingTargetItemID = nextItemID
                await self.performSingleSongLoad(nextItemID)
            }
        }
        activeLoadTask = task
        await task.value
    }

    /// Ejecuta una única carga de canción fuera del hilo principal.
    /// Si `loadSong` falla, conserva la canción anterior cargada y muestra el error sin perder estado.
    private func performSingleSongLoad(_ itemID: UUID) async {
        guard let setlist = activeSetlist,
              let item = setlist.items.first(where: { $0.id == itemID }),
              let targetSong = song(for: item.songID) else {
            return
        }

        let previousItemID = currentSetlistItemID
        pendingPlaybackStart = false
        clearPendingTrackOverrides()

        let canPromotePreloaded = !needsEngineReloadForSelection
            && (nextSetlistItem?.id == itemID)
            && (snapshot.preloadedNextSongID == targetSong.id)
            && (snapshot.activeSongID != nil)

        do {
            if canPromotePreloaded {
                try await engineController.activatePreloadedNextSong()
                await engineController.setActiveSongTransitionMode(item.transitionMode)
            } else {
                try await engineController.loadSong(
                    targetSong,
                    library: workspace.library,
                    transitionMode: item.transitionMode
                )
            }

            currentSetlistItemID = itemID
            needsEngineReloadForSelection = false
            failedTrackNames.removeAll()
            removeAlert(kind: .loadSongError)
            loadWaveformForCurrentSong()

            // Si ya hay otra canción encolada detrás, omitir la precarga intermedia y pasar directo a la última elegida.
            if queuedLoadItemID == nil {
                await preloadUpcomingSongForCurrentItem()
            }
            await refreshEnginePoll()
        } catch {
            // Reconciliar el elemento activo con lo que realmente quedó cargado en AudioEngine.
            await refreshEnginePoll()
            if !needsEngineReloadForSelection, let engineActiveSongID = snapshot.activeSongID {
                if let prev = previousItemID,
                   let prevItem = setlist.items.first(where: { $0.id == prev }),
                   prevItem.songID == engineActiveSongID {
                    currentSetlistItemID = prev
                } else if let matching = setlist.items.first(where: { $0.songID == engineActiveSongID }) {
                    currentSetlistItemID = matching.id
                }
            }
            presentErrorAlert(
                kind: .loadSongError,
                title: "No se pudo cargar «\(targetSong.title)»",
                error: error
            )
        }
    }

    private func preloadUpcomingSongForCurrentItem() async {
        if let nextItem = nextSetlistItem, let nextSong = song(for: nextItem.songID) {
            do {
                try await engineController.preloadNextSong(
                    nextSong,
                    library: workspace.library,
                    transitionMode: nextItem.transitionMode
                )
            } catch {
                presentErrorAlert(
                    kind: .loadSongError,
                    title: "No se pudo precargar la siguiente canción («\(nextSong.title)»)",
                    error: error
                )
            }
        } else {
            try? await engineController.preloadNextSong(
                nil,
                library: workspace.library,
                transitionMode: .waitAtNext
            )
        }
    }

    private func loadWaveformForCurrentSong() {
        waveformTask?.cancel()
        guard let song = currentSong else {
            activeWaveform = nil
            isLoadingWaveform = false
            return
        }

        if activeWaveform?.songID == song.id && activeWaveform?.durationFrames == song.durationFrames {
            return
        }

        isLoadingWaveform = true
        let library = workspace.library
        let generator = waveformGenerator
        waveformTask = Task { @MainActor [weak self] in
            let data = await generator.loadOrGenerate(for: song, library: library)
            guard !Task.isCancelled, let self else { return }
            if self.currentSong?.id == song.id {
                self.activeWaveform = data
                self.isLoadingWaveform = false
            }
        }
    }

    // MARK: - Interfaces de audio, ruteo y tono de prueba (R4)

    public func selectOutputDevice(uid: String) async {
        // Punto 6: Mientras suena una canción, cambiar a otra interfaz se rechaza con aviso en cualquier modo.
        // Si el motor está detenido (p. ej. tras una desconexión), elegir interfaz sigue permitido incluso en Modo en vivo.
        if snapshot.transportState.isActivelyPlaying {
            if snapshot.activeDevice?.uid == uid && snapshot.deviceConnectionState.isConnected {
                return
            }
            _ = ensureNotPlaying(action: "cambiar la interfaz de audio")
            return
        }

        // Persistir cualquier volumen de bus pendiente antes de cambiar de interfaz.
        pendingPlaybackStart = false
        await flushPendingBusVolumesAsync()
        clearPendingBusOverrides()

        do {
            let report = try await engineController.selectOutputDevice(uid: uid)
            routingProfile = report.profile
            activeTestToneChannel = nil
            await refreshAvailableDevices()
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(
                kind: .generalError,
                title: "No se pudo seleccionar la interfaz",
                error: error
            )
        }
    }

    public func acknowledgeRoutingReview() async {
        await engineController.acknowledgeRoutingReview()
        removeAlert(kind: .routingReview)
        await refreshEnginePoll()
    }

    /// Ajusta el volumen de un bus de forma continua en el motor (<= ~16 ms, sin escribir a disco en cada movimiento)
    /// y programa la persistencia a disco en una espera aparte (Punto 1 y Punto 2).
    public func setBusVolume(_ volume: Float, for busID: BusID) {
        let clamped = MixerGainBounds.clamp(volume)
        let nextRev = (busVolumeEditRevision[busID] ?? 0) &+ 1
        busVolumeEditRevision[busID] = nextRev
        desiredBusVolumes[busID] = clamped
        dirtyBusVolumes[busID] = clamped

        if var profile = routingProfile {
            var state = profile.state(for: busID)
            state.volume = clamped
            profile.setState(state)
            routingProfile = profile
        }

        // 1) Sincronización continua con el motor en tiempo real (coalescida, sin I/O de disco).
        if busLiveSyncTasks[busID] == nil {
            busLiveSyncTasks[busID] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.busLiveSyncTasks[busID] = nil }
                while !Task.isCancelled {
                    let targetRev = self.busVolumeEditRevision[busID] ?? 0
                    let appliedRev = self.busVolumeAppliedRevision[busID] ?? 0
                    guard targetRev > appliedRev, let targetVol = self.desiredBusVolumes[busID] else {
                        break
                    }
                    await self.engineController.setBusVolumeLive(targetVol, for: busID)
                    guard !Task.isCancelled else { break }
                    if targetRev > (self.busVolumeAppliedRevision[busID] ?? 0) {
                        self.busVolumeAppliedRevision[busID] = targetRev
                    }
                    if (self.busVolumeEditRevision[busID] ?? 0) > targetRev {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }
        }

        // 2) Persistencia a disco separada con espera (debounce) para evitar escrituras en cada movimiento.
        busVolumePersistTasks[busID]?.cancel()
        busVolumePersistTasks[busID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            let revToPersist = self.busVolumeEditRevision[busID] ?? 0
            guard let valueToPersist = self.dirtyBusVolumes[busID] else { return }
            do {
                try await self.engineController.setBusVolume(valueToPersist, for: busID, persist: true)
                if revToPersist > (self.busVolumeAppliedRevision[busID] ?? 0) {
                    self.busVolumeAppliedRevision[busID] = revToPersist
                }
                if (self.busVolumeEditRevision[busID] ?? 0) == revToPersist {
                    self.dirtyBusVolumes.removeValue(forKey: busID)
                }
            } catch {
                self.presentErrorAlert(kind: .generalError, title: "Error al guardar volumen de bus", error: error)
            }
        }
    }

    public func setBusVolumeImmediately(_ volume: Float, for busID: BusID) async {
        busLiveSyncTasks[busID]?.cancel()
        busLiveSyncTasks[busID] = nil
        busVolumePersistTasks[busID]?.cancel()
        busVolumePersistTasks[busID] = nil

        let clamped = MixerGainBounds.clamp(volume)
        let nextRev = (busVolumeEditRevision[busID] ?? 0) &+ 1
        busVolumeEditRevision[busID] = nextRev
        desiredBusVolumes[busID] = clamped
        dirtyBusVolumes[busID] = clamped

        if var profile = routingProfile {
            var state = profile.state(for: busID)
            state.volume = clamped
            profile.setState(state)
            routingProfile = profile
        }
        do {
            try await engineController.setBusVolume(clamped, for: busID, persist: true)
            if nextRev > (busVolumeAppliedRevision[busID] ?? 0) {
                busVolumeAppliedRevision[busID] = nextRev
            }
            if (busVolumeEditRevision[busID] ?? 0) == nextRev {
                dirtyBusVolumes.removeValue(forKey: busID)
            }
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "Error al ajustar volumen de bus", error: error)
        }
    }

    public func setBusMuted(_ isMuted: Bool, for busID: BusID) async {
        let nextRev = (busMuteEditRevision[busID] ?? 0) &+ 1
        busMuteEditRevision[busID] = nextRev
        desiredBusMutes[busID] = isMuted

        if var profile = routingProfile {
            var state = profile.state(for: busID)
            state.isMuted = isMuted
            profile.setState(state)
            routingProfile = profile
        }
        do {
            try await engineController.setBusMuted(isMuted, for: busID)
            if nextRev > (busMuteAppliedRevision[busID] ?? 0) {
                busMuteAppliedRevision[busID] = nextRev
            }
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "Error al silenciar bus", error: error)
        }
    }

    public func setBusOutput(_ assignment: OutputChannelAssignment, for busID: BusID) async {
        guard ensureEditingAllowed(action: "cambiar la ruta de salidas") else { return }
        do {
            let validation = try await engineController.setBusOutput(assignment, for: busID)
            await refreshEnginePoll()
            if validation.isValid {
                removeAlert(kind: .routingInvalid)
            } else {
                upsertAlert(
                    OperationalAlert(
                        kind: .routingInvalid,
                        severity: .critical,
                        title: "Salida no disponible en esta interfaz",
                        message: validation.warningsES.joined(separator: " "),
                        isDismissible: false
                    )
                )
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "Error al asignar salida", error: error)
        }
    }

    public func resetRoutingToDefaults() async {
        guard ensureEditingAllowed(action: "restablecer el ruteo predeterminado") else { return }
        clearPendingBusOverrides()
        do {
            let defaults = try await engineController.resetCurrentDeviceRoutingToDefaults()
            routingProfile = defaults
            removeAlert(kind: .routingInvalid)
            removeAlert(kind: .routingReview)
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo restablecer el ruteo", error: error)
        }
    }

    public func startTestTone(channel: Int, amplitude: Float? = nil) async {
        do {
            try await engineController.startTestTone(channel: channel, amplitude: amplitude)
            activeTestToneChannel = channel
            removeAlert(kind: .generalError)
            await refreshEnginePoll()
        } catch {
            activeTestToneChannel = nil
            presentErrorAlert(kind: .generalError, title: "Tono de prueba no disponible", error: error)
            await refreshEnginePoll()
        }
    }

    public func stopTestTone() async {
        await engineController.stopTestTone()
        activeTestToneChannel = nil
        await refreshEnginePoll()
    }

    public func toggleTestTone(channel: Int) async {
        if snapshot.isTestToneActive && activeTestToneChannel == channel {
            await stopTestTone()
        } else {
            await startTestTone(channel: channel)
        }
    }

    public func resetDiagnostics() async {
        await engineController.resetDiagnostics()
        failedTrackNames.removeAll()
        removeAlert(kind: .diskReadError)
        await refreshEnginePoll()
    }

    // MARK: - Mezcla y edición de pistas (R1 / R4)

    public func setTrackVolume(_ volume: Float, trackID: UUID) {
        guard let songID = currentSong?.id else { return }
        let clamped = MixerGainBounds.clamp(volume)
        let nextRev = (trackVolumeEditRevision[trackID] ?? 0) &+ 1
        trackVolumeEditRevision[trackID] = nextRev
        desiredTrackVolumes[trackID] = DesiredTrackVolume(songID: songID, volume: clamped)
        dirtyTrackVolumes[trackID] = (songID: songID, volume: clamped)

        if let idx = activeTracks.firstIndex(where: { $0.id == trackID }) {
            activeTracks[idx].volume = clamped
        }
        if let sIdx = songs.firstIndex(where: { $0.id == songID }),
           let tIdx = songs[sIdx].tracks.firstIndex(where: { $0.id == trackID }) {
            songs[sIdx].tracks[tIdx].volume = clamped
        }

        // Sincronización continua y coalescida con el motor en tiempo real (Puntos 1 y 2).
        if trackLiveSyncTasks[trackID] == nil {
            trackLiveSyncTasks[trackID] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.trackLiveSyncTasks[trackID] = nil }
                while !Task.isCancelled {
                    let targetRev = self.trackVolumeEditRevision[trackID] ?? 0
                    let appliedRev = self.trackVolumeAppliedRevision[trackID] ?? 0
                    guard targetRev > appliedRev,
                          let desired = self.desiredTrackVolumes[trackID],
                          desired.songID == self.currentSong?.id else {
                        break
                    }
                    await self.engineController.setTrackVolume(desired.volume, trackID: trackID)
                    guard !Task.isCancelled else { break }
                    if targetRev > (self.trackVolumeAppliedRevision[trackID] ?? 0) {
                        self.trackVolumeAppliedRevision[trackID] = targetRev
                    }
                    if (self.trackVolumeEditRevision[trackID] ?? 0) > targetRev {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }
        }

        // Persistir de forma atómica con espera aparte para no saturar disco al arrastrar.
        trackMixPersistTasks[trackID]?.cancel()
        trackMixPersistTasks[trackID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            let revToPersist = self.trackVolumeEditRevision[trackID] ?? 0
            guard let entry = self.dirtyTrackVolumes[trackID] else { return }
            do {
                let updated = try self.workspace.library.updateTrackMix(
                    songID: entry.songID,
                    trackID: trackID,
                    volume: entry.volume
                )
                self.replaceSongInMemory(updated)
                if (self.trackVolumeEditRevision[trackID] ?? 0) == revToPersist {
                    self.dirtyTrackVolumes.removeValue(forKey: trackID)
                }
            } catch {
                self.presentErrorAlert(kind: .generalError, title: "No se pudo guardar volumen de pista", error: error)
            }
        }
    }

    public func setTrackMuted(_ isMuted: Bool, trackID: UUID) async {
        guard let songID = currentSong?.id else { return }
        let nextRev = (trackMuteEditRevision[trackID] ?? 0) &+ 1
        trackMuteEditRevision[trackID] = nextRev
        desiredTrackMutes[trackID] = DesiredTrackFlag(songID: songID, value: isMuted)

        if let idx = activeTracks.firstIndex(where: { $0.id == trackID }) {
            activeTracks[idx].isMuted = isMuted
        }
        await engineController.setTrackMuted(isMuted, trackID: trackID)
        if nextRev > (trackMuteAppliedRevision[trackID] ?? 0) {
            trackMuteAppliedRevision[trackID] = nextRev
        }
        do {
            let updated = try workspace.library.updateTrackMix(
                songID: songID,
                trackID: trackID,
                isMuted: isMuted
            )
            replaceSongInMemory(updated)
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar silencio de pista", error: error)
        }
    }

    public func setTrackSolo(_ isSolo: Bool, trackID: UUID) async {
        guard let songID = currentSong?.id else { return }
        let nextRev = (trackSoloEditRevision[trackID] ?? 0) &+ 1
        trackSoloEditRevision[trackID] = nextRev
        desiredTrackSolos[trackID] = DesiredTrackFlag(songID: songID, value: isSolo)

        if let idx = activeTracks.firstIndex(where: { $0.id == trackID }) {
            activeTracks[idx].isSolo = isSolo
        }
        await engineController.setTrackSolo(isSolo, trackID: trackID)
        if nextRev > (trackSoloAppliedRevision[trackID] ?? 0) {
            trackSoloAppliedRevision[trackID] = nextRev
        }
        do {
            let updated = try workspace.library.updateTrackMix(
                songID: songID,
                trackID: trackID,
                isSolo: isSolo
            )
            replaceSongInMemory(updated)
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar solo de pista", error: error)
        }
    }

    public func setTrackBus(_ busID: BusID, trackID: UUID) async {
        guard ensureEditingAllowed(action: "cambiar el bus de una pista") else { return }
        guard let songID = currentSong?.id else { return }
        await engineController.setTrackBus(busID, trackID: trackID)
        do {
            let updated = try workspace.library.updateTrackBus(
                songID: songID,
                trackID: trackID,
                busID: busID
            )
            replaceSongInMemory(updated)
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo cambiar el bus de pista", error: error)
        }
    }

    public func updateTrackCategory(
        songID: UUID,
        trackID: UUID,
        category: TrackCategory,
        updateBusToDefault: Bool = true
    ) async {
        guard ensureEditingAllowed(action: "cambiar la categoría de una pista") else { return }
        do {
            let updated = try workspace.library.updateTrackCategory(
                songID: songID,
                trackID: trackID,
                category: category,
                updateBusToDefault: updateBusToDefault
            )
            replaceSongInMemory(updated)
            if currentSong?.id == songID,
               let updatedTrack = updated.tracks.first(where: { $0.id == trackID }) {
                await engineController.setTrackBus(updatedTrack.busID, trackID: trackID)
                await refreshEnginePoll()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo cambiar la categoría", error: error)
        }
    }

    // MARK: - Importación y biblioteca (R1 / A6)

    public func importSongFolders(_ folderURLs: [URL], addToActiveSetlist: Bool = false) async {
        guard ensureEditingAllowed(action: "importar canciones") else { return }
        guard !folderURLs.isEmpty else { return }
        // Si se pide agregar al setlist pero no existe setlist activo y hay audio sonando, no cambiar de setlist.
        if addToActiveSetlist && activeSetlistID == nil {
            guard ensureNotPlaying(action: "crear un setlist para las canciones importadas") else { return }
        }

        isImporting = true
        importProgress = nil
        defer {
            isImporting = false
            importProgress = nil
        }

        let outcomes = await workspace.importer.importSongs(from: folderURLs) { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.importProgress = progress
            }
        }

        var imported: [Song] = []
        var failures: [(folderName: String, message: String)] = []

        for outcome in outcomes {
            switch outcome {
            case .success(_, let song):
                imported.append(song)
            case .failure(let folderURL, let error):
                failures.append((folderURL.lastPathComponent, error.localizedDescription))
            }
        }

        refreshCatalogStateFromDisk()

        if addToActiveSetlist, !imported.isEmpty {
            if let setlistID = activeSetlistID {
                for song in imported {
                    _ = try? workspace.setlists.addSong(song.id, toSetlist: setlistID)
                }
                refreshCatalogStateFromDisk()
                await syncLoadedAndPreloadedAfterSetlistEdit()
            } else if ensureNotPlaying(action: "crear un setlist para las canciones importadas") {
                if let created = try? workspace.setlists.createSetlist(name: "Culto principal") {
                    try? workspace.setlists.selectActiveSetlist(id: created.id)
                    for song in imported {
                        _ = try? workspace.setlists.addSong(song.id, toSetlist: created.id)
                    }
                    refreshCatalogStateFromDisk()
                    await syncLoadedAndPreloadedAfterSetlistEdit()
                }
            }
        }

        if !failures.isEmpty {
            let detail = failures.map { "• \($0.folderName): \($0.message)" }.joined(separator: "\n")
            upsertAlert(
                OperationalAlert(
                    kind: .importError,
                    severity: .warning,
                    title: failures.count == 1
                        ? "No se pudo importar una carpeta"
                        : "No se pudieron importar \(failures.count) carpetas",
                    message: detail,
                    isDismissible: true
                )
            )
        } else {
            removeAlert(kind: .importError)
        }

        lastBatchImportSummary = BatchImportSummary(importedSongs: imported, failures: failures)
    }

    public func updateSongMetadata(songID: UUID, update: SongMetadataUpdate) async -> Bool {
        guard ensureEditingAllowed(action: "editar los metadatos de la canción") else { return false }

        let existingSong = song(for: songID) ?? workspace.library.song(id: songID)
        let isCurrentSong = (currentSong?.id == songID)
        let changesTrim: Bool = {
            guard let existing = existingSong else {
                return update.trimStartFrame != nil || update.trimEndFrame != nil
            }
            let startChanged = update.trimStartFrame.map { $0 != existing.trimStartFrame } ?? false
            let endChanged = update.trimEndFrame.map { $0 != existing.trimEndFrame } ?? false
            return startChanged || endChanged
        }()

        // Puntos 3 y 4: cambiar inicio o final de la canción actual mientras suena se rechaza con aviso.
        if isCurrentSong && changesTrim {
            guard ensureNotPlaying(action: "cambiar el inicio o final de la canción actual") else {
                return false
            }
        }

        do {
            let updated = try workspace.library.updateSongMetadata(songID: songID, update: update)
            replaceSongInMemory(updated)

            // Si es la canción actual y cambió su inicio/final estando detenida o pausada, recargar en el motor
            // y reportar cualquier error de recarga sin ignorarlo con `try?`.
            if isCurrentSong && changesTrim, let item = currentSetlistItem {
                guard ensureNotPlaying(action: "aplicar el recorte a la canción actual") else {
                    return false
                }
                do {
                    try await engineController.loadSong(
                        updated,
                        library: workspace.library,
                        transitionMode: item.transitionMode
                    )
                    needsEngineReloadForSelection = false
                    removeAlert(kind: .loadSongError)
                    await refreshEnginePoll()
                } catch {
                    presentErrorAlert(
                        kind: .loadSongError,
                        title: "No se pudo recargar «\(updated.title)» tras editar el recorte",
                        error: error
                    )
                    await refreshEnginePoll()
                    return false
                }
            } else if nextSong?.id == songID {
                await preloadUpcomingSongForCurrentItem()
            }
            return true
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudieron guardar los metadatos", error: error)
            return false
        }
    }

    public func requestDeleteSong(_ song: Song) {
        guard ensureEditingAllowed(action: "borrar una canción") else { return }
        if currentSong?.id == song.id {
            guard ensureNotPlaying(action: "borrar la canción que está sonando") else { return }
        }
        pendingSongDeletion = song
    }

    public func confirmDeleteSong(_ song: Song) async {
        guard ensureEditingAllowed(action: "borrar una canción") else { return }
        pendingSongDeletion = nil
        let wasCurrent = (currentSong?.id == song.id)
        if wasCurrent {
            guard ensureNotPlaying(action: "borrar la canción que está sonando") else { return }
            await engineController.stop(immediate: true)
        }
        do {
            try workspace.deleteSong(id: song.id)
            waveformGenerator.removeCache(for: song.id)
            refreshCatalogStateFromDisk()
            await syncLoadedAndPreloadedAfterSetlistEdit()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo eliminar la canción", error: error)
        }
    }

    // MARK: - Gestión de Setlists (R2)

    public func selectSetlist(id: UUID) async {
        guard ensureNotPlaying(action: "cambiar de setlist") else { return }
        do {
            try workspace.setlists.selectActiveSetlist(id: id)
            refreshCatalogStateFromDisk()
            currentSetlistItemID = activeSetlist?.items.first?.id
            if let first = currentSetlistItem {
                await enqueueSongLoad(itemID: first.id)
            } else {
                await clearSelectionInEngineWhenStopped()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo seleccionar el setlist", error: error)
        }
    }

    public func createSetlist(name: String, defaultTransitionMode: SongTransitionMode = .waitAtNext) async -> Bool {
        guard ensureEditingAllowed(action: "crear un setlist") else { return false }
        guard ensureNotPlaying(action: "crear un setlist") else { return false }
        do {
            let created = try workspace.setlists.createSetlist(
                name: name,
                defaultTransitionMode: defaultTransitionMode
            )
            try workspace.setlists.selectActiveSetlist(id: created.id)
            refreshCatalogStateFromDisk()
            currentSetlistItemID = nil
            await clearSelectionInEngineWhenStopped()
            return true
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo crear el setlist", error: error)
            return false
        }
    }

    public func renameActiveSetlist(to newName: String) async -> Bool {
        guard ensureEditingAllowed(action: "renombrar el setlist") else { return false }
        guard let setlistID = activeSetlistID else { return false }
        do {
            _ = try workspace.setlists.renameSetlist(id: setlistID, newName: newName)
            refreshCatalogStateFromDisk()
            return true
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo renombrar el setlist", error: error)
            return false
        }
    }

    public func duplicateActiveSetlist(newName: String? = nil) async -> Bool {
        guard ensureEditingAllowed(action: "duplicar el setlist") else { return false }
        guard ensureNotPlaying(action: "duplicar el setlist activo") else { return false }
        guard let setlistID = activeSetlistID else { return false }
        do {
            let duplicate = try workspace.setlists.duplicateSetlist(id: setlistID, newName: newName)
            try workspace.setlists.selectActiveSetlist(id: duplicate.id)
            refreshCatalogStateFromDisk()
            await syncLoadedAndPreloadedAfterSetlistEdit()
            return true
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo duplicar el setlist", error: error)
            return false
        }
    }

    /// Prepara la confirmación explícita requerida por R2 antes de borrar un setlist.
    public func requestDeleteActiveSetlist() {
        guard ensureEditingAllowed(action: "borrar un setlist") else { return }
        guard ensureNotPlaying(action: "borrar el setlist activo") else { return }
        guard let setlistID = activeSetlistID else { return }
        do {
            pendingSetlistDeletion = try workspace.setlists.prepareDeletion(of: setlistID)
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo preparar el borrado", error: error)
        }
    }

    public func confirmDeleteSetlist(_ confirmation: SetlistDeleteConfirmation) async {
        guard ensureEditingAllowed(action: "borrar un setlist") else { return }
        pendingSetlistDeletion = nil
        if confirmation.setlistID == activeSetlistID {
            guard ensureNotPlaying(action: "borrar el setlist activo") else { return }
        }
        await engineController.stop(immediate: true)
        do {
            try workspace.setlists.deleteSetlist(id: confirmation.setlistID, confirmation: confirmation)
            refreshCatalogStateFromDisk()
            currentSetlistItemID = activeSetlist?.items.first?.id
            if let first = currentSetlistItem {
                await enqueueSongLoad(itemID: first.id)
            } else {
                await clearSelectionInEngineWhenStopped()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo borrar el setlist", error: error)
        }
    }

    public func addSongToActiveSetlist(_ songID: UUID) async {
        guard ensureEditingAllowed(action: "agregar canciones al setlist") else { return }
        do {
            let targetSetlistID: UUID
            if let existing = activeSetlistID {
                targetSetlistID = existing
            } else {
                guard ensureNotPlaying(action: "crear un setlist") else { return }
                let created = try workspace.setlists.createSetlist(name: "Culto principal")
                try workspace.setlists.selectActiveSetlist(id: created.id)
                targetSetlistID = created.id
            }

            _ = try workspace.setlists.addSong(songID, toSetlist: targetSetlistID)
            refreshCatalogStateFromDisk()
            await syncLoadedAndPreloadedAfterSetlistEdit()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo agregar al setlist", error: error)
        }
    }

    public func removeSetlistItem(_ itemID: UUID) async {
        guard ensureEditingAllowed(action: "quitar canciones del setlist") else { return }
        if itemID == currentSetlistItemID {
            guard ensureNotPlaying(action: "quitar la canción que está sonando del setlist") else { return }
        }
        guard let setlistID = activeSetlistID else { return }
        do {
            _ = try workspace.setlists.removeItem(itemID, fromSetlist: setlistID)
            refreshCatalogStateFromDisk()
            await syncLoadedAndPreloadedAfterSetlistEdit()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo quitar la canción del setlist", error: error)
        }
    }

    public func moveSetlistItem(fromIndex: Int, toIndex: Int) async {
        guard ensureEditingAllowed(action: "reordenar el setlist") else { return }
        guard let setlistID = activeSetlistID else { return }
        do {
            _ = try workspace.setlists.moveItem(inSetlist: setlistID, fromIndex: fromIndex, toIndex: toIndex)
            refreshCatalogStateFromDisk()
            await syncLoadedAndPreloadedAfterSetlistEdit()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo reordenar el setlist", error: error)
        }
    }

    public func setItemTransitionMode(_ mode: SongTransitionMode, forItem itemID: UUID) async {
        guard ensureEditingAllowed(action: "cambiar el modo al terminar la canción") else { return }
        guard let setlistID = activeSetlistID else { return }
        do {
            _ = try workspace.setlists.setTransitionMode(mode, forItem: itemID, inSetlist: setlistID)
            refreshCatalogStateFromDisk()
            if itemID == currentSetlistItemID {
                await engineController.setActiveSongTransitionMode(mode)
            } else if itemID == nextSetlistItem?.id {
                await preloadUpcomingSongForCurrentItem()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo actualizar la transición", error: error)
        }
    }

    public func setActiveSetlistDefaultTransitionMode(
        _ mode: SongTransitionMode,
        applyToExistingItems: Bool = false
    ) async {
        guard ensureEditingAllowed(action: "cambiar el modo predeterminado del setlist") else { return }
        guard let setlistID = activeSetlistID else { return }
        do {
            _ = try workspace.setlists.setDefaultTransitionMode(
                mode,
                forSetlist: setlistID,
                applyToExistingItems: applyToExistingItems
            )
            refreshCatalogStateFromDisk()
            if applyToExistingItems, let currentItem = currentSetlistItem {
                await engineController.setActiveSongTransitionMode(currentItem.transitionMode)
                await preloadUpcomingSongForCurrentItem()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo actualizar el setlist", error: error)
        }
    }

    // MARK: - Alertas

    public func dismissAlert(_ alert: OperationalAlert) {
        guard alert.isDismissible else { return }
        alerts.removeAll { $0.id == alert.id }
    }

    private func upsertAlert(_ alert: OperationalAlert) {
        if let index = alerts.firstIndex(where: { $0.kind == alert.kind }) {
            alerts[index] = alert
        } else {
            alerts.append(alert)
        }
    }

    private func removeAlert(kind: OperationalAlert.Kind) {
        alerts.removeAll { $0.kind == kind }
    }

    private func presentErrorAlert(kind: OperationalAlert.Kind, title: String, error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        upsertAlert(
            OperationalAlert(
                kind: kind,
                severity: .critical,
                title: title,
                message: message,
                isDismissible: true
            )
        )
    }

    // MARK: - Helpers de sincronización interna

    private func ensureEditingAllowed(action: String) -> Bool {
        if isLiveModeActive {
            upsertAlert(
                OperationalAlert(
                    kind: .generalError,
                    severity: .info,
                    title: "Edición bloqueada en Modo en vivo",
                    message: "Desactiva «Modo en vivo» para \(action).",
                    isDismissible: true
                )
            )
            return false
        }
        return true
    }

    /// Regla común de protección durante reproducción activa o en transición a pausa/detención (Puntos 3, 4 y 6).
    private func ensureNotPlaying(action: String, detail: String? = nil) -> Bool {
        if isPlaybackActiveOrStarting {
            upsertAlert(
                OperationalAlert(
                    kind: .generalError,
                    severity: .warning,
                    title: "Detén la reproducción antes de \(action)",
                    message: detail ?? "No se puede \(action) mientras hay una canción sonando para evitar cortes accidentales.",
                    isDismissible: true
                )
            )
            return false
        }
        return true
    }

    private func flushPendingBusVolumesAsync() async {
        for task in busLiveSyncTasks.values { task.cancel() }
        busLiveSyncTasks.removeAll()
        for task in busVolumePersistTasks.values { task.cancel() }
        busVolumePersistTasks.removeAll()

        guard !dirtyBusVolumes.isEmpty else { return }
        let pending = dirtyBusVolumes
        dirtyBusVolumes.removeAll()
        do {
            try await engineController.flushBusVolumes(pending)
            for busID in pending.keys {
                busVolumeAppliedRevision[busID] = busVolumeEditRevision[busID] ?? 0
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar la mezcla de buses", error: error)
        }
    }

    private func clearPendingBusOverrides() {
        for task in busLiveSyncTasks.values { task.cancel() }
        busLiveSyncTasks.removeAll()
        for task in busVolumePersistTasks.values { task.cancel() }
        busVolumePersistTasks.removeAll()
        desiredBusVolumes.removeAll()
        dirtyBusVolumes.removeAll()
        desiredBusMutes.removeAll()
    }

    private func clearPendingTrackOverrides() {
        for task in trackLiveSyncTasks.values { task.cancel() }
        trackLiveSyncTasks.removeAll()
        desiredTrackVolumes.removeAll()
        desiredTrackMutes.removeAll()
        desiredTrackSolos.removeAll()
    }

    private func clearSelectionInEngineWhenStopped() async {
        pendingPlaybackStart = false
        clearPendingSongSwitch()
        remotePendingSongSwitches.removeAll()
        clearPendingTrackOverrides()
        needsEngineReloadForSelection = true
        if !snapshot.transportState.isActivelyPlaying {
            await engineController.stop(immediate: true)
        }
        activeWaveform = nil
        activeTracks = []
        await preloadUpcomingSongForCurrentItem()
        await refreshEnginePoll()
    }

    private func refreshCatalogStateFromDisk() {
        songs = workspace.library.allSongs()
        setlists = workspace.setlists.allSetlists()
        activeSetlistID = workspace.setlists.activeSetlistID() ?? setlists.first?.id
        if let setlist = activeSetlist {
            if let currentID = currentSetlistItemID, !setlist.items.contains(where: { $0.id == currentID }) {
                currentSetlistItemID = setlist.items.first?.id
            } else if currentSetlistItemID == nil {
                currentSetlistItemID = setlist.items.first?.id
            }
        } else {
            currentSetlistItemID = nil
        }
    }

    private func replaceSongInMemory(_ updated: Song) {
        if let idx = songs.firstIndex(where: { $0.id == updated.id }) {
            songs[idx] = updated
        } else {
            songs.append(updated)
        }
    }

    private func syncLoadedAndPreloadedAfterSetlistEdit() async {
        // Nunca cortar ni recargar la canción que está sonando; solo actualizar transición y precarga siguiente.
        if snapshot.transportState.isActivelyPlaying {
            if let currentItem = currentSetlistItem {
                await engineController.setActiveSongTransitionMode(currentItem.transitionMode)
            }
            await preloadUpcomingSongForCurrentItem()
            await refreshEnginePoll()
            return
        }

        guard let currentItem = currentSetlistItem, let currentSong = song(for: currentItem.songID) else {
            await clearSelectionInEngineWhenStopped()
            return
        }

        if needsEngineReloadForSelection || snapshot.activeSongID != currentSong.id {
            await enqueueSongLoad(itemID: currentItem.id)
        } else {
            await engineController.setActiveSongTransitionMode(currentItem.transitionMode)
            await preloadUpcomingSongForCurrentItem()
            await refreshEnginePoll()
        }
    }

    // MARK: - Control remoto en red local (R6)

    /// Enciende el servidor HTTP de control remoto en red local (apagado por defecto).
    @discardableResult
    public func startRemoteControl(
        configuration: RemoteServerConfiguration = RemoteServerConfiguration()
    ) async -> Bool {
        if let existing = remoteServer, remoteStatus.isRunning {
            remoteStatus = existing.statusSnapshot()
            return true
        }
        guard !isStartingOrStoppingRemote else { return remoteStatus.isRunning }
        isStartingOrStoppingRemote = true
        defer { isStartingOrStoppingRemote = false }

        let bridge = ensureRemoteBridge()
        let server = LocalRemoteServer(configuration: configuration, bridge: bridge)
        server.onStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.remoteServer === server else { return }
                self.remoteStatus = status
            }
        }

        do {
            let status = try await server.start()
            remoteServer = server
            remoteStatus = status
            return true
        } catch {
            await server.stop()
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            remoteServer = nil
            remoteStatus = RemoteServerStatusSnapshot(
                isRunning: false,
                lastErrorMessageES: message
            )
            upsertAlert(
                OperationalAlert(
                    kind: .generalError,
                    severity: .warning,
                    title: "No se pudo encender el control remoto",
                    message: message,
                    isDismissible: true
                )
            )
            return false
        }
    }

    /// Apaga el servidor remoto, cierra el puerto y revoca todas las sesiones activas.
    public func stopRemoteControl() async {
        isStartingOrStoppingRemote = true
        defer { isStartingOrStoppingRemote = false }

        let server = remoteServer
        remoteServer = nil
        remotePendingSongSwitches.removeAll()
        // Invalidar sesiones de forma síncrona antes de suspender para impedir cualquier orden en vuelo.
        server?.router.invalidateAllSync()
        await server?.stop()
        remoteStatus = .stopped
    }

    /// Genera un nuevo código criptográfico de vinculación desde la Mac.
    public func regenerateRemotePairingCode() {
        guard let server = remoteServer else { return }
        _ = server.regeneratePairingCode()
        remoteStatus = server.statusSnapshot()
    }

    /// Revoca el acceso de un equipo vinculado específico desde la Mac.
    public func revokeRemoteDevice(sessionID: UUID) async {
        remotePendingSongSwitches.removeValue(forKey: sessionID)
        guard let server = remoteServer else { return }
        await server.revokeSession(id: sessionID)
        remoteStatus = server.statusSnapshot()
    }

    /// Revoca todos los equipos vinculados manteniendo encendido el servidor.
    public func revokeAllRemoteDevices() async {
        remotePendingSongSwitches.removeAll()
        guard let server = remoteServer else { return }
        await server.revokeAllSessions()
        remoteStatus = server.statusSnapshot()
    }

    /// Enrutador activo del servidor remoto (útil para verificación e inspección en pruebas).
    public var activeRemoteRouter: RemoteControlRouter? {
        remoteServer?.router
    }

    /// Crea un enrutador conectado directamente a este `AppSessionStore` sin abrir puertos de red
    /// (útil para pruebas deterministas cuando el entorno restringe sockets o se inyecta reloj).
    public func makeDetachedRemoteRouter(
        configuration: RemoteServerConfiguration = RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
        listeningPort: UInt16? = 8080,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> RemoteControlRouter {
        RemoteControlRouter(
            configuration: configuration,
            bridge: ensureRemoteBridge(),
            listeningPort: listeningPort,
            clock: clock
        )
    }

    private func ensureRemoteBridge() -> AppRemoteControlBridge {
        if let existing = remoteBridge {
            return existing
        }
        let created = AppRemoteControlBridge(store: self)
        remoteBridge = created
        return created
    }

    /// Fotografía del estado actual expuesta a una sesión remota autenticada (solo lectura).
    internal func makeRemoteStateSnapshot(forSession sessionID: UUID) -> RemoteStateSnapshot {
        pruneExpiredRemotePendingSwitches()

        let currentSongValue = currentSong
        let nextSongValue = nextSong
        let currentItemIDValue = currentSetlistItemID
        let nextItemIDValue = nextSetlistItem?.id

        let setlistItems: [RemoteSetlistItemSummary] = (activeSetlist?.items ?? []).compactMap { item in
            guard let s = song(for: item.songID) else { return nil }
            return RemoteSetlistItemSummary(
                id: item.id,
                songID: s.id,
                title: s.title,
                tempoBPM: s.tempoBPM,
                timeSignature: s.timeSignature.description,
                musicalKey: s.musicalKey?.rawValue,
                durationSeconds: s.effectiveDurationSeconds,
                isCurrent: item.id == currentItemIDValue,
                isNext: item.id == nextItemIDValue
            )
        }

        let busStates: [RemoteBusState] = BusID.allCases.map { busID in
            if let profile = routingProfile {
                let st = profile.state(for: busID)
                return RemoteBusState(
                    busID: busID,
                    displayName: busID.displayNameES,
                    volume: st.volume,
                    isMuted: st.isMuted,
                    outputLabel: st.outputAssignment.displayNameES
                )
            }
            return RemoteBusState(
                busID: busID,
                displayName: busID.displayNameES,
                volume: MixerGainBounds.unity,
                isMuted: false,
                outputLabel: "Sin interfaz"
            )
        }

        let alertSummaries = alerts.map { alert in
            let sev: String
            switch alert.severity {
            case .info: sev = "info"
            case .warning: sev = "warning"
            case .critical: sev = "critical"
            }
            return RemoteAlertSummary(severity: sev, title: alert.title, message: alert.message)
        }

        remoteStateSequence &+= 1
        return RemoteStateSnapshot(
            stateSequence: remoteStateSequence,
            serverTime: Date(),
            transportState: snapshot.transportState,
            isPlaying: snapshot.transportState.isActivelyPlaying,
            isMusicalFaded: isMusicalFadedOrFading,
            musicalFadeGain: snapshot.musicalFadeGain,
            isLiveModeActive: isLiveModeActive,
            isBusyLoadingSong: isBusyLoadingSong,
            activeSetlistName: activeSetlist?.name,
            currentItemID: currentItemIDValue,
            currentSongTitle: currentSongValue?.title,
            currentSongTempoBPM: currentSongValue?.tempoBPM,
            currentSongTimeSignature: currentSongValue?.timeSignature.description,
            currentSongKey: currentSongValue?.musicalKey?.rawValue,
            nextSongTitle: nextSongValue?.title,
            isNextSongPreloaded: snapshot.isNextSongPreloaded,
            elapsedSeconds: snapshot.elapsedSeconds,
            remainingSeconds: snapshot.remainingSeconds,
            durationSeconds: currentSongValue?.effectiveDurationSeconds ?? 0,
            deviceName: snapshot.activeDevice?.name,
            deviceConnected: snapshot.deviceConnectionState.isConnected,
            setlistItems: setlistItems,
            buses: busStates,
            alerts: alertSummaries,
            pendingSongSwitch: remotePendingSongSwitches[sessionID]
        )
    }

    /// Ejecuta una orden remota pasando exclusivamente por las operaciones de `AppSessionStore`.
    internal func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID,
        isSessionStillValid: @escaping @Sendable () -> Bool = { true }
    ) async -> RemoteCommandExecutionOutcome {
        // Comprobación inmediata en el actor principal justo antes de ejecutar (evita carreras con revocación/apagado).
        guard isSessionStillValid() else {
            return .unauthorized(messageES: "Sesión revocada o control remoto apagado.")
        }

        switch action {
        case .play:
            if snapshot.transportState == .playing {
                return .executed(messageES: "La canción ya se está reproduciendo.")
            }
            if pendingPlaybackStart {
                return .executed(messageES: "Reproducción iniciada.")
            }
            switch await startPlayback() {
            case .started:
                return .executed(messageES: "Reproducción iniciada.")
            case .alreadyPlaying:
                return .executed(messageES: "La canción ya se está reproduciendo.")
            case .rejected(let messageES):
                return .rejected(messageES: messageES)
            }

        case .pause:
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            if snapshot.transportState == .playing || pendingPlaybackStart {
                await pause()
                return .executed(messageES: "Reproducción en pausa.")
            }
            return .executed(messageES: "La reproducción ya está en pausa o detenida.")

        case .returnToStart:
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            guard currentSong != nil else {
                return .rejected(messageES: "No hay ninguna canción seleccionada.")
            }
            remotePendingSongSwitches.removeAll()
            await returnToStart()
            return .executed(messageES: "Canción devuelta al inicio.")

        case .setMusicalFade(let active):
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            guard currentSong != nil else {
                return .rejected(messageES: "No hay ninguna canción seleccionada.")
            }
            await setMusicalFade(active: active)
            if active {
                return .executed(messageES: "Fade de salida activado (Click y Guía continúan).")
            } else {
                return .executed(messageES: "Pistas musicales restauradas.")
            }

        case .selectSong(let itemID, let confirmationToken):
            return await requestRemoteSelectSetlistItem(
                itemID,
                sessionID: sessionID,
                confirmationToken: confirmationToken
            )

        case .cancelSongSwitch:
            clearRemotePendingConfirmation(forSession: sessionID)
            return .executed(messageES: "Cambio de canción cancelado.")

        case .setBusVolume(let busID, let volume):
            setBusVolume(volume, for: busID)
            return .executed(messageES: "Volumen de \(busID.displayNameES) actualizado.")
        }
    }

    /// Selección de canción desde un cliente remoto con confirmación aislada por sesión:
    /// si otra canción está sonando (o acaba de aceptar iniciar reproducción), cada teléfono debe confirmar su propia solicitud.
    public func requestRemoteSelectSetlistItem(
        _ itemID: UUID,
        sessionID: UUID,
        confirmationToken: String?
    ) async -> RemoteCommandExecutionOutcome {
        guard let setlist = activeSetlist,
              let targetItem = setlist.items.first(where: { $0.id == itemID }),
              let targetSong = song(for: targetItem.songID) else {
            return .rejected(messageES: "La canción solicitada no existe en el setlist activo.")
        }

        pruneExpiredRemotePendingSwitches()

        if isBusyLoadingSong {
            remotePendingSongSwitches.removeValue(forKey: sessionID)
            await requestSelectSetlistItem(itemID)
            return .executed(messageES: "Cargando «\(targetSong.title)».")
        }

        if itemID == currentSetlistItemID && !needsEngineReloadForSelection && snapshot.activeSongID == targetSong.id {
            remotePendingSongSwitches.removeValue(forKey: sessionID)
            return .executed(messageES: "«\(targetSong.title)» ya está seleccionada.")
        }

        if isPlaybackActiveOrStarting {
            let now = Date()
            if let providedToken = confirmationToken,
               let pending = remotePendingSongSwitches[sessionID],
               pending.itemID == itemID,
               pending.expiresAt > now,
               RemoteCrypto.constantTimeEquals(pending.confirmationToken, providedToken) {
                remotePendingSongSwitches.removeAll()
                clearPendingSongSwitch()
                await enqueueSongLoad(itemID: itemID)
                return .executed(messageES: "Cambiando a «\(targetSong.title)».")
            }

            let freshPending = RemotePendingSongSwitch(
                itemID: itemID,
                songTitle: targetSong.title,
                confirmationToken: RemoteCrypto.generateConfirmationToken(),
                expiresAt: now.addingTimeInterval(switchConfirmationTimeoutSeconds)
            )
            remotePendingSongSwitches[sessionID] = freshPending
            return .confirmationRequired(
                freshPending,
                messageES: "Hay una canción reproduciéndose. Pulsa de nuevo para confirmar el cambio a «\(targetSong.title)»."
            )
        } else {
            remotePendingSongSwitches.removeAll()
            await requestSelectSetlistItem(itemID)
            return .executed(messageES: "Canción cargada: «\(targetSong.title)».")
        }
    }

    internal func clearRemotePendingConfirmation(forSession sessionID: UUID) {
        remotePendingSongSwitches.removeValue(forKey: sessionID)
    }

    internal func clearAllRemotePendingConfirmations() {
        remotePendingSongSwitches.removeAll()
    }

    private func pruneExpiredRemotePendingSwitches() {
        let now = Date()
        remotePendingSongSwitches = remotePendingSongSwitches.filter { $0.value.expiresAt > now }
    }
}

/// Puente ligero que enlaza `LocalRemoteServer` con `AppSessionStore` en `@MainActor`
/// sin tocar nunca directamente `AudioEngine`.
private final class AppRemoteControlBridge: RemoteControlBridge, @unchecked Sendable {
    private weak var store: AppSessionStore?

    init(store: AppSessionStore) {
        self.store = store
    }

    func remoteStateSnapshot(forSession sessionID: UUID) async -> RemoteStateSnapshot {
        await MainActor.run { [weak store] in
            guard let store else { return RemoteStateSnapshot() }
            return store.makeRemoteStateSnapshot(forSession: sessionID)
        }
    }

    func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID
    ) async -> RemoteCommandExecutionOutcome {
        await executeRemoteCommand(action, sessionID: sessionID, isSessionStillValid: { true })
    }

    func executeRemoteCommand(
        _ action: RemoteCommandAction,
        sessionID: UUID,
        isSessionStillValid: @escaping @Sendable () -> Bool
    ) async -> RemoteCommandExecutionOutcome {
        await runOnMainActor(action, sessionID: sessionID, isSessionStillValid: isSessionStillValid)
    }

    @MainActor
    private func runOnMainActor(
        _ action: RemoteCommandAction,
        sessionID: UUID,
        isSessionStillValid: @escaping @Sendable () -> Bool
    ) async -> RemoteCommandExecutionOutcome {
        guard isSessionStillValid() else {
            return .unauthorized(messageES: "Sesión revocada o control remoto apagado.")
        }
        guard let strongStore = store else {
            return .rejected(messageES: "La sesión principal no está disponible.")
        }
        return await strongStore.executeRemoteCommand(
            action,
            sessionID: sessionID,
            isSessionStillValid: isSessionStillValid
        )
    }

    func clearPendingConfirmation(forSession sessionID: UUID) async {
        await MainActor.run { [weak store] in
            store?.clearRemotePendingConfirmation(forSession: sessionID)
        }
    }

    func clearAllPendingConfirmations() async {
        await MainActor.run { [weak store] in
            store?.clearAllRemotePendingConfirmations()
        }
    }
}
