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
        case sampleRateConversion
        case routingReview
        case routingInvalid
        case migrationNotice
        case diskReadError
        case loadSongError
        case importError
        case cuePendingReload
        case cueWarning
        case cueRenderError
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

    // Estado del motor de audio en tiempo real (R3 / R4 / Entrega 3B)
    public private(set) var snapshot: AudioEngineSnapshot
    /// Estado estructural del motor sin tiempo/posición para evitar redibujar la ventana 20 veces/s (Punto 6).
    public private(set) var engineState: EngineStructuralState
    /// Almacén aislado para tiempo y posición de reproducción (solo lo observan vistas pequeñas de reloj y cabezal).
    public let playbackPosition = PlaybackPositionStore()
    public private(set) var diagnostics: AudioDiagnosticsSnapshot
    public private(set) var diagnosticsUnderrunCount: UInt64 = 0
    public private(set) var diagnosticsDiskReadErrorCount: UInt64 = 0
    public private(set) var diagnosticsSampleRate: Double = LibraryAudioFormat.sampleRate
    public private(set) var availableDevices: [AudioOutputDeviceInfo] = []
    public private(set) var deviceConfiguration: DeviceAudioConfiguration?
    public private(set) var activeTracks: [Track] = []
    public private(set) var activeTrackRoutes: [UUID: OutputChannelAssignment] = [:]
    public private(set) var masterVolume: Float = MixerGainBounds.unity
    /// Mute del maestro: silencia todas las salidas sin mover el fader. No se guarda: la app siempre abre con sonido.
    public private(set) var isMasterMuted = false
    public private(set) var cueMusicOverlap: CueMusicOverlapReport?
    /// Avisos de salidas compartidas que ya se dieron por enterados en esta sesión, por canción.
    private var acknowledgedOverlaps: [UUID: AcknowledgedOverlap] = [:]
    /// Solo lo que importa del cruce: qué salidas y qué pistas. Mover otra pista o recargar la canción no lo cambia.
    private struct AcknowledgedOverlap: Equatable {
        let channels: Set<Int>
        let cueTracks: Set<String>
        let musicTracks: Set<String>

        init(_ report: CueMusicOverlapReport) {
            channels = Set(report.sharedChannels)
            cueTracks = Set(report.cueTrackNames)
            musicTracks = Set(report.musicTrackNames)
        }
    }
    /// Aviso que falta atender: vuelve a salir si cambian las salidas compartidas o en otra canción.
    public var unacknowledgedCueMusicOverlap: CueMusicOverlapReport? {
        guard let overlap = cueMusicOverlap else { return nil }
        if let songID = currentSong?.id, acknowledgedOverlaps[songID] == AcknowledgedOverlap(overlap) { return nil }
        return overlap
    }
    public private(set) var activeTestToneChannel: Int?

    // Selección múltiple de pistas para asignar salida en lote (A3)
    public var selectedTrackIDs: Set<UUID> = []

    // Confirmaciones de plantilla (A6) y rutas recomendadas (C3)
    public var pendingTemplateConflicts: [CategoryTemplateConflict]?
    public var isConfirmingRecommendedRoutes = false

    // Forma de onda de la canción activa (R5)
    public private(set) var activeWaveform: SongWaveformData?
    public private(set) var activeDetailWaveform: SongWaveformData?
    public private(set) var isLoadingWaveform = false
    public private(set) var isLoadingDetailWaveform = false
    public private(set) var isBusyLoadingSong = false
    /// Se incrementa al iniciar reproducción o saltar explícitamente (para reanudar el seguimiento con zoom).
    public private(set) var playbackNavigationRevision: UInt64 = 0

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
    public var isUpdaterSheetPresented = false
    public var editingMetadataSong: Song?
    public var pendingSetlistDeletion: SetlistDeleteConfirmation?
    public var pendingSongDeletion: Song?

    // Indicaciones, conteos, pulso y voces (Entrega 3C)
    public internal(set) var universalCuePack: UniversalCuePack?
    public internal(set) var activeCueDocument: SongCueDocument?
    public internal(set) var activeCuePlan: CueRenderPlan?
    public internal(set) var voiceLibrary: CueVoiceLibrary
    public internal(set) var isRenderingCueTrack = false
    public internal(set) var isAnalyzingClickPulse = false
    /// Canciones cuyo click no se pudo leer en esta sesión, para no repetir el intento en cada carga.
    @ObservationIgnored var songIDsWithUnreadableClick: Set<UUID> = []
    public internal(set) var hasPendingCueReloadOnStop = false
    @ObservationIgnored var cueReloadTask: Task<Void, Never>?
    public internal(set) var copiedCueEvent: CueEvent?
    public var selectedCueID: UUID?
    public var editingCueEvent: CueEvent?
    public var isAddingNewCuePresented = false
    public var isPulseSetupSheetPresented = false
    public var isVoiceManagerSheetPresented = false
    public var pendingLiveModeMissingRecordings: [(songTitle: String, phraseNames: [String])]?
    public let cueVoiceRecorder = CueVoiceRecorder()

    internal var cueUndoStack: [[CueEvent]] = []
    internal var cueRedoStack: [[CueEvent]] = []
    internal var cueRenderTask: Task<Void, Never>?
    internal var cueRenderQueued = false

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
    private var detailWaveformTask: Task<Void, Never>?
    private var detailWaveformGenerationID: UInt64 = 0
    private var pendingDetailWaveformSongID: UUID?

    // Sincronización continua y persistencia aparte para fader maestro, faders de pista y perillas GAIN (E7)
    private var masterVolumeEditRevision: UInt64 = 0
    private var masterVolumeAppliedRevision: UInt64 = 0
    private var desiredMasterVolume: Float?
    private var dirtyMasterVolume: Float?
    private var masterLiveSyncTask: Task<Void, Never>?
    private var masterPersistTask: Task<Void, Never>?

    private var trackVolumeEditRevision: [UUID: UInt64] = [:]
    private var trackVolumeAppliedRevision: [UUID: UInt64] = [:]
    private var desiredTrackVolumes: [UUID: DesiredTrackVolume] = [:]
    private var dirtyTrackVolumes: [UUID: (songID: UUID, volume: Float)] = [:]
    private var trackLiveSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var trackMixPersistTasks: [UUID: Task<Void, Never>] = [:]

    private var trackGainEditRevision: [UUID: UInt64] = [:]
    private var trackGainAppliedRevision: [UUID: UInt64] = [:]
    private var desiredTrackGains: [UUID: DesiredTrackVolume] = [:]
    private var dirtyTrackGains: [UUID: (songID: UUID, gainDB: Float)] = [:]
    private var trackGainLiveSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var trackGainPersistTasks: [UUID: Task<Void, Never>] = [:]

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
        switchConfirmationTimeoutSeconds: TimeInterval = 5.0,
        universalCuePackDirectoryURL: URL? = nil
    ) {
        self.launchConfiguration = launchConfiguration
        self.workspace = workspace
        self.engineController = AudioEngineController(engine: engine)
        self.waveformGenerator = WaveformGenerator(workspaceRootURL: workspace.rootURL)
        self.simulatedBackend = simulatedBackend
        self.enableSimulatedRealtimeClock = enableSimulatedRealtimeClock
        self.switchConfirmationTimeoutSeconds = switchConfirmationTimeoutSeconds
        self.voiceLibrary = workspace.cues.currentVoiceLibrary()
        if let dirURL = universalCuePackDirectoryURL ?? UniversalCuePack.defaultResourceDirectoryURL() {
            self.universalCuePack = try? UniversalCuePack.load(from: dirURL)
        } else {
            self.universalCuePack = nil
        }
        if let simulatedBackend, enableSimulatedRealtimeClock {
            self.simulatedClockDriver = SimulatedAudioClockDriver(backend: simulatedBackend)
        } else {
            self.simulatedClockDriver = nil
        }

        let initialSnapshot = engine.snapshot()
        let initialDiagnostics = engine.diagnostics()
        self.snapshot = initialSnapshot
        self.engineState = EngineStructuralState(from: initialSnapshot)
        self.diagnostics = initialDiagnostics
        self.diagnosticsUnderrunCount = initialDiagnostics.underrunCount
        self.diagnosticsDiskReadErrorCount = initialDiagnostics.diskReadErrorCount
        self.diagnosticsSampleRate = initialDiagnostics.sampleRate
        self.playbackPosition.update(from: initialSnapshot)
        self.deviceConfiguration = engine.currentDeviceConfiguration()
        self.activeTracks = engine.activeTracks()
        self.activeTrackRoutes = engine.activeTrackRoutes()
        self.masterVolume = engine.currentMasterVolume()
        self.cueMusicOverlap = engine.currentCueMusicOverlap()

        // Cargar biblioteca y restaurar última sesión (siempre detenida, R2).
        self.songs = workspace.library.allSongs()
        self.setlists = workspace.setlists.allSetlists()
        let restored = workspace.restoreSession()
        self.activeSetlistID = restored.activeSetlist?.id
        self.currentSetlistItemID = restored.activeSetlist?.items.first?.id

        if !workspace.migrationReport.warningsES.isEmpty {
            let title: String
            if !workspace.migrationReport.damagedFiles.isEmpty {
                title = "Archivo de configuración dañado conservado"
            } else if workspace.migrationReport.recoveredOrphanAudioURL != nil && !workspace.migrationReport.didMigrate {
                title = "Audio no catalogado movido a recuperación"
            } else {
                title = "Aviso de migración y biblioteca"
            }
            self.alerts.append(
                OperationalAlert(
                    kind: .migrationNotice,
                    severity: workspace.migrationReport.damagedFiles.isEmpty ? .warning : .critical,
                    title: title,
                    message: workspace.migrationReport.warningsES.joined(separator: " "),
                    isDismissible: true
                )
            )
        }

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
        try? workspace.cues.realignRecordingsIfNeeded()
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
        detailWaveformTask?.cancel()
        detailWaveformTask = nil
        pendingDetailWaveformSongID = nil
        cueRenderTask?.cancel()
        cueRenderTask = nil
        cueVoiceRecorder.stopPreview()
        _ = cueVoiceRecorder.stopRecording()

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

    /// Aplica y persiste de forma síncrona los cambios pendientes de fader maestro, faders de pista y perillas GAIN.
    public func flushPendingMixerChangesSync() {
        masterLiveSyncTask?.cancel()
        masterLiveSyncTask = nil
        masterPersistTask?.cancel()
        masterPersistTask = nil

        if let pendingMaster = dirtyMasterVolume {
            dirtyMasterVolume = nil
            engineController.flushMasterVolumeSync(pendingMaster)
            masterVolumeAppliedRevision = masterVolumeEditRevision
        }

        for task in trackLiveSyncTasks.values { task.cancel() }
        trackLiveSyncTasks.removeAll()
        for task in trackMixPersistTasks.values { task.cancel() }
        trackMixPersistTasks.removeAll()

        if !dirtyTrackVolumes.isEmpty {
            let pendingTracks = dirtyTrackVolumes
            dirtyTrackVolumes.removeAll()
            for (trackID, entry) in pendingTracks {
                if trackID == CueTrackSupport.trackID(forSongID: entry.songID) {
                    if let updatedDoc = try? workspace.cues.updateMixState(for: entry.songID, volume: entry.volume) {
                        if currentSong?.id == entry.songID {
                            activeCueDocument = updatedDoc
                        }
                    }
                } else if let updated = try? workspace.library.updateTrackMix(
                    songID: entry.songID,
                    trackID: trackID,
                    volume: entry.volume
                ) {
                    replaceSongInMemory(updated)
                }
                trackVolumeAppliedRevision[trackID] = trackVolumeEditRevision[trackID] ?? 0
            }
        }

        for task in trackGainLiveSyncTasks.values { task.cancel() }
        trackGainLiveSyncTasks.removeAll()
        for task in trackGainPersistTasks.values { task.cancel() }
        trackGainPersistTasks.removeAll()

        if !dirtyTrackGains.isEmpty {
            let pendingGains = dirtyTrackGains
            dirtyTrackGains.removeAll()
            for (trackID, entry) in pendingGains {
                if trackID == CueTrackSupport.trackID(forSongID: entry.songID) {
                    if let updatedDoc = try? workspace.cues.updateMixState(for: entry.songID, gainDB: entry.gainDB) {
                        if currentSong?.id == entry.songID {
                            activeCueDocument = updatedDoc
                        }
                    }
                } else if let updated = try? workspace.library.updateTrackMix(
                    songID: entry.songID,
                    trackID: trackID,
                    gainDB: entry.gainDB
                ) {
                    replaceSongInMemory(updated)
                }
                trackGainAppliedRevision[trackID] = trackGainEditRevision[trackID] ?? 0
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
        engineState.isMusicalFaded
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
                    if self.availableDevices != devices {
                        self.availableDevices = devices
                    }
                    self.lastDeviceRefreshDate = Date()
                }

                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Ejecuta una encuesta sincronizada del motor (`pollEngineTransitions`, `snapshot`, `diagnostics`)
    /// preservando cambios recientes de fader maestro, faders de pista y perillas GAIN para evitar saltos (E7).
    /// Asigna cada propiedad observable únicamente si su valor cambió para que en pausa el consumo sea ~0 (Punto 6).
    public func refreshEnginePoll() async {
        let appliedMasterBeforePoll = masterVolumeAppliedRevision
        let appliedTrackVolBeforePoll = trackVolumeAppliedRevision
        let appliedTrackGainBeforePoll = trackGainAppliedRevision
        let appliedTrackMuteBeforePoll = trackMuteAppliedRevision
        let appliedTrackSoloBeforePoll = trackSoloAppliedRevision

        let result = await engineController.pollState()

        if snapshot != result.snapshot {
            snapshot = result.snapshot
        }
        let nextEngineState = EngineStructuralState(from: result.snapshot)
        if engineState != nextEngineState {
            engineState = nextEngineState
        }
        playbackPosition.update(from: result.snapshot)

        let operationalDiagChanged = Self.hasOperationalDiagnosticsChange(old: diagnostics, new: result.diagnostics)
        if (isDiagnosticsSheetPresented && diagnostics != result.diagnostics) || operationalDiagChanged {
            diagnostics = result.diagnostics
        }
        if diagnosticsUnderrunCount != result.diagnostics.underrunCount {
            diagnosticsUnderrunCount = result.diagnostics.underrunCount
        }
        if diagnosticsDiskReadErrorCount != result.diagnostics.diskReadErrorCount {
            diagnosticsDiskReadErrorCount = result.diagnostics.diskReadErrorCount
        }
        if diagnosticsSampleRate != result.diagnostics.sampleRate {
            diagnosticsSampleRate = result.diagnostics.sampleRate
        }

        if result.snapshot.transportState.isActivelyPlaying || !result.snapshot.deviceConnectionState.isConnected {
            pendingPlaybackStart = false
        }

        let currentDeviceUID = deviceConfiguration?.deviceUID
        let polledDeviceUID = result.deviceConfiguration?.deviceUID
        let sameDevice = (currentDeviceUID == nil || currentDeviceUID == polledDeviceUID)
        if deviceConfiguration != result.deviceConfiguration {
            deviceConfiguration = result.deviceConfiguration
        }

        let nextMasterVolume: Float
        if sameDevice {
            if masterVolumeEditRevision > appliedMasterBeforePoll, let desired = desiredMasterVolume {
                nextMasterVolume = desired
            } else {
                if masterVolumeEditRevision == appliedMasterBeforePoll {
                    desiredMasterVolume = nil
                }
                nextMasterVolume = result.masterVolume
            }
        } else {
            clearPendingMasterOverride()
            nextMasterVolume = result.masterVolume
        }
        if masterVolume != nextMasterVolume {
            masterVolume = nextMasterVolume
        }

        let nextTracks: [Track]
        let nextTrackRoutes: [UUID: OutputChannelAssignment]
        let nextOverlap: CueMusicOverlapReport?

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

                let gainEditRev = trackGainEditRevision[trackID] ?? 0
                let gainAppliedBefore = appliedTrackGainBeforePoll[trackID] ?? 0
                if gainEditRev > gainAppliedBefore,
                   let desired = desiredTrackGains[trackID],
                   desired.songID == currentSongID {
                    mergedTracks[idx].gainDB = desired.volume
                } else if gainEditRev == gainAppliedBefore {
                    desiredTrackGains.removeValue(forKey: trackID)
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
            nextTracks = mergedTracks
            nextTrackRoutes = result.activeTrackRoutes
            nextOverlap = result.cueMusicOverlap
            // Sin pistas todavía (canción cargando) no significa que el cruce se haya corregido.
            if nextOverlap == nil, !result.activeTracks.isEmpty, !isBusyLoadingSong, acknowledgedOverlaps[currentSongID] != nil {
                acknowledgedOverlaps[currentSongID] = nil
            }
        } else if currentSong == nil || needsEngineReloadForSelection {
            nextTracks = []
            nextTrackRoutes = [:]
            nextOverlap = nil
        } else {
            nextTracks = result.activeTracks
            nextTrackRoutes = result.activeTrackRoutes
            nextOverlap = result.cueMusicOverlap
        }

        if activeTracks != nextTracks {
            activeTracks = nextTracks
        }
        if activeTrackRoutes != nextTrackRoutes {
            activeTrackRoutes = nextTrackRoutes
        }
        if cueMusicOverlap != nextOverlap {
            cueMusicOverlap = nextOverlap
        }

        if !result.snapshot.isTestToneActive && activeTestToneChannel != nil {
            activeTestToneChannel = nil
        }
        if !result.diagnostics.failedTrackNames.isEmpty {
            let incomingFailed = Set(result.diagnostics.failedTrackNames)
            if !failedTrackNames.isSuperset(of: incomingFailed) {
                failedTrackNames.formUnion(incomingFailed)
            }
        }

        // D3: Al terminar la rampa de pausa o detención, aplicar la pista nueva de indicaciones.
        if hasPendingCueReloadOnStop,
           !isLiveModeActive,
           !pendingPlaybackStart,
           !isBusyLoadingSong,
           result.snapshot.transportState == .stopped || result.snapshot.transportState == .paused {
            await applyPendingCueTrackReloadIfNeeded()
        }

        // Forma de onda de detalle: cancelar si está sonando; lanzar pendiente al detener/pausar en modo edición.
        if nextEngineState.transportState.isActivelyPlaying || pendingPlaybackStart {
            if detailWaveformTask != nil {
                cancelDetailWaveformGeneration(keepPendingRequest: true)
            }
        } else if pendingDetailWaveformSongID != nil,
                  !isLoadingDetailWaveform,
                  !isLiveModeActive,
                  !isBusyLoadingSong {
            startDetailWaveformLoadIfNeeded()
        }
    }

    private static func hasOperationalDiagnosticsChange(
        old: AudioDiagnosticsSnapshot,
        new: AudioDiagnosticsSnapshot
    ) -> Bool {
        old.underrunCount != new.underrunCount
            || old.underrunFrames != new.underrunFrames
            || old.diskReadErrorCount != new.diskReadErrorCount
            || old.sampleRate != new.sampleRate
            || old.isSampleRateConverting != new.isSampleRateConverting
            || old.outputSampleRateMode != new.outputSampleRateMode
            || old.outputChannelCount != new.outputChannelCount
            || old.deviceName != new.deviceName
            || old.deviceConnectionState != new.deviceConnectionState
            || old.lastAlertMessageES != new.lastAlertMessageES
            || old.failedTrackNames != new.failedTrackNames
            || old.lastFailedTrackName != new.lastFailedTrackName
    }

    public func refreshAvailableDevices() async {
        let devices = await engineController.availableOutputDevices()
        if availableDevices != devices {
            availableDevices = devices
        }
        lastDeviceRefreshDate = Date()
    }

    // MARK: - Manejo de eventos del motor de audio (R3 / R4)

    private func handleEngineEvent(_ event: AudioEngineEvent) {
        switch event {
        case .deviceChanged(let report):
            deviceConfiguration = report.deviceConfiguration
            masterVolume = report.deviceConfiguration.masterVolume
            removeAlert(kind: .deviceUnselected)
            removeAlert(kind: .deviceDisconnected)
            removeAlert(kind: .deviceReconnected)
            removeAlert(kind: .sampleRateError)
            removeAlert(kind: .sampleRateConversion)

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
                                ?? "Se seleccionó «\(report.device.name)» (\(report.device.outputChannelCount) salidas). Verifica las salidas de cada pista antes de reproducir.",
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
            removeAlert(kind: .sampleRateError)
            removeAlert(kind: .sampleRateConversion)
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
                    title: "Cambio de frecuencia en «\(deviceName)»",
                    message: messageES,
                    isDismissible: false
                )
            )
            Task { @MainActor [weak self] in
                await self?.refreshEnginePoll()
            }

        case .sampleRateSwitchRequired(let deviceName, let currentRate, let messageES):
            pendingPlaybackStart = false
            activeTestToneChannel = nil
            removeAlert(kind: .sampleRateConversion)
            removeAlert(kind: .generalError)
            upsertAlert(
                OperationalAlert(
                    kind: .sampleRateError,
                    severity: .warning,
                    title: "«\(deviceName)» está en \(TimeFormatting.sampleRate(currentRate)) (admite 48 kHz)",
                    message: messageES,
                    isDismissible: false
                )
            )
            Task { @MainActor [weak self] in
                await self?.refreshEnginePoll()
            }

        case .sampleRateConversionChanged(_, let outputRate, let isBluetooth, let isActive, let messageES):
            if isActive {
                let rateText = TimeFormatting.sampleRate(outputRate)
                let title = isBluetooth
                    ? "Convirtiendo a \(rateText) (ensayo • Bluetooth con retraso)"
                    : "Convirtiendo a \(rateText) (solo para ensayo)"
                upsertAlert(
                    OperationalAlert(
                        kind: .sampleRateConversion,
                        severity: isBluetooth ? .warning : .info,
                        title: title,
                        message: messageES,
                        isDismissible: false
                    )
                )
            } else {
                removeAlert(kind: .sampleRateConversion)
                if !snapshot.canSwitchDeviceTo48kHz && !alerts.contains(where: { $0.kind == .sampleRateError && $0.severity == .critical }) {
                    removeAlert(kind: .sampleRateError)
                }
            }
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
                syncCueStateForCurrentSong(resetUndo: true)
                Task { @MainActor [weak self] in
                    await self?.preloadUpcomingSongForCurrentItem()
                    await self?.refreshEnginePoll()
                }
            } else {
                Task { @MainActor [weak self] in
                    await self?.applyPendingCueTrackReloadIfNeeded()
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
            pendingTemplateConflicts = nil
            isConfirmingRecommendedRoutes = false
            selectedTrackIDs.removeAll()
            editingCueEvent = nil
            isAddingNewCuePresented = false
            isPulseSetupSheetPresented = false
            isVoiceManagerSheetPresented = false
            pendingLiveModeMissingRecordings = nil
            cueVoiceRecorder.stopPreview()
            _ = cueVoiceRecorder.stopRecording()
            cancelDetailWaveformGeneration(keepPendingRequest: false)
        }
        await engineController.setLiveMode(enabled)
        await refreshEnginePoll()
        if !enabled {
            // Al salir de Modo en vivo estando detenidos, regenerar si la pista estaba vieja o pendiente (C2, D3).
            await applyPendingCueTrackReloadIfNeeded()
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        }
    }

    public func toggleLiveMode() async {
        if !isLiveModeActive {
            let report = missingRecordingsInActiveSetlist()
            if !report.isEmpty {
                pendingLiveModeMissingRecordings = report
                return
            }
        }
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

        // Nunca arrancar con una pista de indicaciones vieja: lo borrado seguiría sonando.
        if !isLiveModeActive, !isPlaybackActiveOrStarting {
            await waitForPendingCueRender()
            await applyPendingCueTrackReloadIfNeeded()
        }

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

        cancelDetailWaveformGeneration(keepPendingRequest: true)

        do {
            try await engineController.play()
            pendingPlaybackStart = true
            playbackNavigationRevision &+= 1
            removeAlert(kind: .deviceReconnected)
            removeAlert(kind: .sampleRateError)
            removeAlert(kind: .loadSongError)
            removeAlert(kind: .generalError)
            await refreshEnginePoll()
            return .started
        } catch let error as SequenceCoreError {
            pendingPlaybackStart = false
            if case .sampleRateSwitchRequired(let deviceName, let currentRate, _) = error {
                let message = error.localizedDescription
                removeAlert(kind: .generalError)
                upsertAlert(
                    OperationalAlert(
                        kind: .sampleRateError,
                        severity: .warning,
                        title: "«\(deviceName)» está en \(TimeFormatting.sampleRate(currentRate)) (admite 48 kHz)",
                        message: message,
                        isDismissible: false
                    )
                )
                await refreshEnginePoll()
                return .rejected(messageES: message)
            }
            let message = error.localizedDescription
            presentErrorAlert(kind: .generalError, title: "No se pudo iniciar la reproducción", error: error)
            await refreshEnginePoll()
            return .rejected(messageES: message)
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
        await applyPendingCueTrackReloadIfNeeded()
    }

    public func returnToStart() async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        pendingPlaybackStart = false
        clearPendingSongSwitch()
        await engineController.returnToStart(keepPlaying: false)
        playbackNavigationRevision &+= 1
        await refreshEnginePoll()
        await applyPendingCueTrackReloadIfNeeded()
    }

    public func seek(toFrame frame: Int64) async {
        guard !isBusyLoadingSong, currentSong != nil else { return }
        _ = await engineController.seek(toFrame: frame, waitForPrefillTimeoutMs: 1_500)
        playbackNavigationRevision &+= 1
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

        await detectPulseIfMissing(for: targetSong)

        let previousItemID = currentSetlistItemID
        pendingPlaybackStart = false
        selectedTrackIDs.removeAll()
        clearPendingTrackOverrides()

        let canPromotePreloaded = !needsEngineReloadForSelection
            && (nextSetlistItem?.id == itemID)
            && (snapshot.preloadedNextSongID == targetSong.id)
            && (snapshot.activeSongID != nil)
            && (isLiveModeActive || !isCueTrackStale(for: targetSong))

        do {
            // Si la pista de indicaciones quedó vieja (p. ej. cambio de audios universales) y estamos fuera de Modo en vivo,
            // regenerarla antes de cargar (C2), salvo que el documento de indicaciones esté en solo lectura.
            if !isLiveModeActive
                && !workspace.cues.isSongCueReadOnly(for: targetSong.id)
                && isCueTrackStale(for: targetSong) {
                let doc = workspace.cues.document(for: targetSong.id)
                _ = try? await CueTrackRenderer.renderTrackAsync(
                    for: targetSong,
                    document: doc,
                    cueStore: workspace.cues,
                    universalPack: universalCuePack
                )
            }

            let playbackSong = workspace.playbackSong(for: targetSong)
            if canPromotePreloaded {
                try await engineController.activatePreloadedNextSong()
                await engineController.setActiveSongTransitionMode(item.transitionMode)
            } else {
                try await engineController.loadSong(
                    playbackSong,
                    library: workspace.library,
                    transitionMode: item.transitionMode
                )
            }

            currentSetlistItemID = itemID
            needsEngineReloadForSelection = false
            failedTrackNames.removeAll()
            hasPendingCueReloadOnStop = false
            removeAlert(kind: .loadSongError)
            removeAlert(kind: .cuePendingReload)
            loadWaveformForCurrentSong()
            syncCueStateForCurrentSong(resetUndo: true)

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

    internal func preloadUpcomingSongForCurrentItem() async {
        if let nextItem = nextSetlistItem, let nextSong = song(for: nextItem.songID) {
            if !isLiveModeActive
                && !workspace.cues.isSongCueReadOnly(for: nextSong.id)
                && isCueTrackStale(for: nextSong) {
                let doc = workspace.cues.document(for: nextSong.id)
                _ = try? await CueTrackRenderer.renderTrackAsync(
                    for: nextSong,
                    document: doc,
                    cueStore: workspace.cues,
                    universalPack: universalCuePack
                )
            }
            let playbackNext = workspace.playbackSong(for: nextSong)
            do {
                try await engineController.preloadNextSong(
                    playbackNext,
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

    /// Solicita picos de detalle (~20 ms) para la canción actual al acercar en modo edición.
    /// Nunca lee disco mientras hay reproducción activa ni en Modo en vivo: si está sonando, espera a detenerse.
    public func requestDetailWaveformForCurrentSong() {
        guard !isLiveModeActive, let song = currentSong else { return }
        if activeDetailWaveform?.songID == song.id
            && activeDetailWaveform?.durationFrames == song.durationFrames {
            pendingDetailWaveformSongID = nil
            return
        }

        pendingDetailWaveformSongID = song.id

        if isPlaybackActiveOrStarting || engineState.transportState.isActivelyPlaying {
            cancelDetailWaveformGeneration(keepPendingRequest: true)
            return
        }

        startDetailWaveformLoadIfNeeded()
    }

    private func cancelDetailWaveformGeneration(keepPendingRequest: Bool) {
        detailWaveformGenerationID &+= 1
        detailWaveformTask?.cancel()
        detailWaveformTask = nil
        isLoadingDetailWaveform = false
        if !keepPendingRequest {
            pendingDetailWaveformSongID = nil
        }
    }

    private func startDetailWaveformLoadIfNeeded() {
        guard !isLiveModeActive,
              !isPlaybackActiveOrStarting,
              !engineState.transportState.isActivelyPlaying,
              !isBusyLoadingSong,
              let song = currentSong,
              pendingDetailWaveformSongID == song.id else {
            return
        }

        if activeDetailWaveform?.songID == song.id
            && activeDetailWaveform?.durationFrames == song.durationFrames {
            pendingDetailWaveformSongID = nil
            isLoadingDetailWaveform = false
            return
        }

        if detailWaveformTask != nil && isLoadingDetailWaveform {
            return
        }

        detailWaveformTask?.cancel()
        detailWaveformGenerationID &+= 1
        let generationID = detailWaveformGenerationID
        isLoadingDetailWaveform = true
        let targetSongID = song.id
        let targetDuration = song.durationFrames
        let library = workspace.library
        let generator = waveformGenerator

        detailWaveformTask = Task { @MainActor [weak self] in
            let data = await generator.loadOrGenerateDetail(for: song, library: library)
            guard let self, self.detailWaveformGenerationID == generationID else { return }
            self.detailWaveformTask = nil
            self.isLoadingDetailWaveform = false

            guard !Task.isCancelled,
                  let data,
                  !self.isLiveModeActive,
                  !self.isPlaybackActiveOrStarting,
                  !self.engineState.transportState.isActivelyPlaying,
                  let activeSong = self.currentSong,
                  activeSong.id == targetSongID,
                  activeSong.durationFrames == targetDuration else {
                return
            }

            self.activeDetailWaveform = data
            if self.pendingDetailWaveformSongID == targetSongID {
                self.pendingDetailWaveformSongID = nil
            }
        }
    }

    private func loadWaveformForCurrentSong() {
        waveformTask?.cancel()
        cancelDetailWaveformGeneration(keepPendingRequest: false)
        guard let song = currentSong else {
            activeWaveform = nil
            activeDetailWaveform = nil
            isLoadingWaveform = false
            return
        }

        if activeDetailWaveform?.songID != song.id || activeDetailWaveform?.durationFrames != song.durationFrames {
            activeDetailWaveform = nil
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

    // MARK: - Interfaces de audio, fader maestro, salidas por pista y tono de prueba

    public func selectOutputDevice(uid: String) async {
        if snapshot.transportState.isActivelyPlaying {
            if snapshot.activeDevice?.uid == uid && snapshot.deviceConnectionState.isConnected {
                return
            }
            _ = ensureNotPlaying(action: "cambiar la interfaz de audio")
            return
        }

        pendingPlaybackStart = false
        await flushPendingMasterVolumeAsync()
        clearPendingMasterOverride()

        do {
            let report = try await engineController.selectOutputDevice(uid: uid)
            deviceConfiguration = report.deviceConfiguration
            masterVolume = report.deviceConfiguration.masterVolume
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

    /// Cambia explícitamente la frecuencia de la interfaz activa a 48 kHz cuando el usuario pulsa «Cambiar a 48 kHz» (B.1).
    public func switchActiveDeviceSampleRateTo48kHz() async {
        guard ensureNotPlaying(action: "cambiar la frecuencia de la interfaz a 48 kHz") else { return }
        do {
            _ = try await engineController.switchOutputDeviceSampleRateTo48kHz()
            removeAlert(kind: .sampleRateError)
            removeAlert(kind: .sampleRateConversion)
            removeAlert(kind: .generalError)
            await refreshAvailableDevices()
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(
                kind: .sampleRateError,
                title: "No se pudo cambiar a 48 kHz",
                error: error
            )
            await refreshAvailableDevices()
            await refreshEnginePoll()
        }
    }

    /// Ajusta el fader maestro de forma continua en el motor (<= 16 ms, sin escribir disco en cada movimiento)
    /// y programa la persistencia por dispositivo en una espera aparte (E5, E7). Disponible en Modo en vivo (E9).
    public func setMasterVolume(_ volume: Float) {
        let clamped = MixerGainBounds.clamp(volume)
        let nextRev = masterVolumeEditRevision &+ 1
        masterVolumeEditRevision = nextRev
        desiredMasterVolume = clamped
        dirtyMasterVolume = clamped
        masterVolume = clamped

        if masterLiveSyncTask == nil {
            masterLiveSyncTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.masterLiveSyncTask = nil }
                while !Task.isCancelled {
                    let targetRev = self.masterVolumeEditRevision
                    let appliedRev = self.masterVolumeAppliedRevision
                    guard targetRev > appliedRev, let targetVol = self.desiredMasterVolume else {
                        break
                    }
                    await self.engineController.setMasterVolumeLive(targetVol)
                    guard !Task.isCancelled else { break }
                    if targetRev > self.masterVolumeAppliedRevision {
                        self.masterVolumeAppliedRevision = targetRev
                    }
                    if self.masterVolumeEditRevision > targetRev {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }
        }

        masterPersistTask?.cancel()
        masterPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            let revToPersist = self.masterVolumeEditRevision
            guard let valueToPersist = self.dirtyMasterVolume else { return }
            do {
                try await self.engineController.setMasterVolume(valueToPersist, persist: true)
                if revToPersist > self.masterVolumeAppliedRevision {
                    self.masterVolumeAppliedRevision = revToPersist
                }
                if self.masterVolumeEditRevision == revToPersist {
                    self.dirtyMasterVolume = nil
                }
            } catch {
                self.presentErrorAlert(kind: .generalError, title: "Error al guardar el fader maestro", error: error)
            }
        }
    }

    public func setMasterMuted(_ muted: Bool) async {
        isMasterMuted = muted
        await engineController.setMasterMuted(muted)
    }

    public func setMasterVolumeImmediately(_ volume: Float) async {
        masterLiveSyncTask?.cancel()
        masterLiveSyncTask = nil
        masterPersistTask?.cancel()
        masterPersistTask = nil

        let clamped = MixerGainBounds.clamp(volume)
        let nextRev = masterVolumeEditRevision &+ 1
        masterVolumeEditRevision = nextRev
        desiredMasterVolume = clamped
        dirtyMasterVolume = clamped
        masterVolume = clamped

        do {
            try await engineController.setMasterVolume(clamped, persist: true)
            if nextRev > masterVolumeAppliedRevision {
                masterVolumeAppliedRevision = nextRev
            }
            if masterVolumeEditRevision == nextRev {
                dirtyMasterVolume = nil
            }
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "Error al ajustar el fader maestro", error: error)
        }
    }

    /// Asigna una salida a una pista de la canción actual (A1, A6, A8, A9; bloqueado en Modo en vivo, D / E9).
    public func setTrackOutput(_ assignment: OutputChannelAssignment, for trackID: UUID) async {
        await setTrackOutputs(assignment, forTrackIDs: [trackID])
    }

    /// Asigna la misma salida a una o varias pistas seleccionadas a la vez (A3, A6, A8, A9).
    public func setTrackOutputs(_ assignment: OutputChannelAssignment, forTrackIDs trackIDs: [UUID]) async {
        guard ensureEditingAllowed(action: "cambiar la salida de las pistas") else { return }
        guard !trackIDs.isEmpty else { return }
        do {
            let validation = try await engineController.setTrackOutputs(assignment, forTrackIDs: trackIDs, persist: true)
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

    /// Aplica las rutas recomendadas de `DefaultRoutingFactory` a todas las pistas de la canción actual (C3).
    public func applyRecommendedRoutesForCurrentSong() async {
        guard ensureEditingAllowed(action: "aplicar las rutas recomendadas") else { return }
        guard let song = currentSong, let device = snapshot.activeDevice else { return }
        var recommended: [UUID: OutputChannelAssignment] = [:]
        for track in song.tracks {
            recommended[track.id] = DefaultRoutingFactory.defaultAssignment(
                for: track.category,
                outputChannelCount: device.outputChannelCount
            )
        }
        do {
            let validation = try await engineController.applySongTrackRoutes(recommended, persist: true)
            isConfirmingRecommendedRoutes = false
            if validation.isValid {
                removeAlert(kind: .routingInvalid)
            }
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudieron aplicar las rutas recomendadas", error: error)
        }
    }

    /// Inicia el guardado de la plantilla de dispositivo («Usar estas salidas para canciones nuevas», A6).
    /// Si un mismo tipo de instrumento tiene salidas distintas en la canción actual, pide elegir antes de guardar.
    public func requestSaveDeviceTemplateFromCurrentSong() {
        guard ensureEditingAllowed(action: "guardar la plantilla de salidas") else { return }
        guard let song = currentSong, let device = snapshot.activeDevice else { return }
        let conflicts = workspace.routing.analyzeTemplateConflicts(for: song, device: device)
        if conflicts.isEmpty {
            Task {
                await confirmSaveDeviceTemplate(resolvedConflicts: [:])
            }
        } else {
            pendingTemplateConflicts = conflicts
        }
    }

    /// Confirma y guarda la plantilla del dispositivo actual a partir de la canción actual (A6).
    /// No modifica las rutas ya guardadas de otras canciones.
    public func confirmSaveDeviceTemplate(resolvedConflicts: [TrackCategory: OutputChannelAssignment]) async {
        guard ensureEditingAllowed(action: "guardar la plantilla de salidas") else { return }
        guard let song = currentSong, let device = snapshot.activeDevice else { return }
        do {
            let savedConfig = try workspace.routing.saveDeviceTemplate(
                from: song,
                device: device,
                resolvedConflicts: resolvedConflicts
            )
            pendingTemplateConflicts = nil
            deviceConfiguration = savedConfig
            upsertAlert(
                OperationalAlert(
                    kind: .generalError,
                    severity: .info,
                    title: "Plantilla guardada para «\(device.name)»",
                    message: "Las canciones nuevas sin rutas en esta interfaz usarán estas salidas por tipo de instrumento. Las canciones que ya tenían rutas no cambiaron.",
                    isDismissible: true
                )
            )
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar la plantilla", error: error)
        }
    }

    // MARK: - Selección múltiple de pistas (A3)

    public func toggleTrackSelection(_ trackID: UUID) {
        guard !isLiveModeActive else { return }
        if selectedTrackIDs.contains(trackID) {
            selectedTrackIDs.remove(trackID)
        } else {
            selectedTrackIDs.insert(trackID)
        }
    }

    public func clearTrackSelection() {
        selectedTrackIDs.removeAll()
    }

    public func selectAllTracks() {
        guard !isLiveModeActive else { return }
        selectedTrackIDs = Set(activeTracks.map(\.id))
    }

    /// Índice inválido para pistas que no están cargadas en el motor de audio (nivel 0 y sin limpiar saturación de otra).
    public static let unloadedTrackMeterIndex: Int = -1

    /// Mapa `track.id -> índice real en el orden del motor (activeTracks)` para medidores y saturación.
    /// Cualquier pista que no esté cargada en el motor (por ejemplo «Indicaciones» aún sin generar)
    /// queda fuera del mapa y debe usar `unloadedTrackMeterIndex`.
    /// Lee `engineState` y no `snapshot`: este último cambia en cada sondeo y redibujaría toda la consola mientras suena.
    public func engineTrackIndicesByID() -> [UUID: Int] {
        guard !needsEngineReloadForSelection else { return [:] }
        if let activeSongID = engineState.activeSongID,
           let currentSongID = currentSong?.id,
           activeSongID != currentSongID {
            return [:]
        }
        var indices: [UUID: Int] = [:]
        indices.reserveCapacity(activeTracks.count)
        for (index, track) in activeTracks.enumerated() {
            indices[track.id] = index
        }
        return indices
    }

    /// Índice real de `trackID` en el orden del motor (`activeTracks`),
    /// o `unloadedTrackMeterIndex` (-1) si no está cargada en el motor.
    public func engineTrackIndex(for trackID: UUID) -> Int {
        guard !needsEngineReloadForSelection else { return Self.unloadedTrackMeterIndex }
        if let activeSongID = engineState.activeSongID,
           let currentSongID = currentSong?.id,
           activeSongID != currentSongID {
            return Self.unloadedTrackMeterIndex
        }
        return activeTracks.firstIndex(where: { $0.id == trackID }) ?? Self.unloadedTrackMeterIndex
    }

    /// Devuelve la salida resuelta actual de una pista en la canción activa.
    public func outputAssignment(for track: Track) -> OutputChannelAssignment {
        if let explicit = activeTrackRoutes[track.id] {
            return explicit
        }
        if let song = currentSong, CueTrackSupport.isCueTrack(track, songID: song.id) {
            if let device = snapshot.activeDevice {
                return workspace.routing.resolvedCueTrackRoute(for: song, device: device)
            }
            if let importedGuide = song.tracks.first(where: { $0.category == .guide }),
               let guideRoute = activeTrackRoutes[importedGuide.id] {
                return guideRoute
            }
        }
        let channels = snapshot.activeDevice?.outputChannelCount ?? 10
        return DefaultRoutingFactory.defaultAssignment(for: track.category, outputChannelCount: channels)
    }

    public func startTestTone(channel: Int, amplitude: Float? = nil) async {
        do {
            try await engineController.startTestTone(channel: channel, amplitude: amplitude)
            activeTestToneChannel = channel
            removeAlert(kind: .generalError)
            await refreshEnginePoll()
        } catch let error as SequenceCoreError {
            activeTestToneChannel = nil
            if case .sampleRateSwitchRequired(let deviceName, let currentRate, _) = error {
                removeAlert(kind: .generalError)
                upsertAlert(
                    OperationalAlert(
                        kind: .sampleRateError,
                        severity: .warning,
                        title: "«\(deviceName)» está en \(TimeFormatting.sampleRate(currentRate)) (admite 48 kHz)",
                        message: error.localizedDescription,
                        isDismissible: false
                    )
                )
            } else {
                presentErrorAlert(kind: .generalError, title: "Tono de prueba no disponible", error: error)
            }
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

    // MARK: - Mezcla y edición de pistas (fader, gain dB, M, S, tipo)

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
        if trackID == CueTrackSupport.trackID(forSongID: songID) {
            activeCueDocument?.mixState.volume = clamped
        } else if let sIdx = songs.firstIndex(where: { $0.id == songID }),
           let tIdx = songs[sIdx].tracks.firstIndex(where: { $0.id == trackID }) {
            songs[sIdx].tracks[tIdx].volume = clamped
        }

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

        trackMixPersistTasks[trackID]?.cancel()
        trackMixPersistTasks[trackID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            let revToPersist = self.trackVolumeEditRevision[trackID] ?? 0
            guard let entry = self.dirtyTrackVolumes[trackID] else { return }
            do {
                if trackID == CueTrackSupport.trackID(forSongID: entry.songID) {
                    let updatedDoc = try self.workspace.cues.updateMixState(
                        for: entry.songID,
                        volume: entry.volume
                    )
                    if self.currentSong?.id == entry.songID {
                        self.activeCueDocument = updatedDoc
                    }
                } else {
                    let updated = try self.workspace.library.updateTrackMix(
                        songID: entry.songID,
                        trackID: trackID,
                        volume: entry.volume
                    )
                    self.replaceSongInMemory(updated)
                }
                if (self.trackVolumeEditRevision[trackID] ?? 0) == revToPersist {
                    self.dirtyTrackVolumes.removeValue(forKey: trackID)
                }
            } catch {
                self.presentErrorAlert(kind: .generalError, title: "No se pudo guardar volumen de pista", error: error)
            }
        }
    }

    /// Ajusta la perilla GAIN (-12 a +12 dB) de una pista con envío continuo al motor y guardado aparte (E2, E7).
    /// Bloqueado en Modo en vivo con explicación (E9).
    public func setTrackGainDB(_ gainDB: Float, trackID: UUID) {
        guard ensureEditingAllowed(action: "ajustar el GAIN de una pista") else { return }
        guard let songID = currentSong?.id else { return }
        let clamped = MixerGainBounds.clampGainDB(gainDB)
        let nextRev = (trackGainEditRevision[trackID] ?? 0) &+ 1
        trackGainEditRevision[trackID] = nextRev
        desiredTrackGains[trackID] = DesiredTrackVolume(songID: songID, volume: clamped)
        dirtyTrackGains[trackID] = (songID: songID, gainDB: clamped)

        if let idx = activeTracks.firstIndex(where: { $0.id == trackID }) {
            activeTracks[idx].gainDB = clamped
        }
        if trackID == CueTrackSupport.trackID(forSongID: songID) {
            activeCueDocument?.mixState.gainDB = clamped
        } else if let sIdx = songs.firstIndex(where: { $0.id == songID }),
           let tIdx = songs[sIdx].tracks.firstIndex(where: { $0.id == trackID }) {
            songs[sIdx].tracks[tIdx].gainDB = clamped
        }

        if trackGainLiveSyncTasks[trackID] == nil {
            trackGainLiveSyncTasks[trackID] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.trackGainLiveSyncTasks[trackID] = nil }
                while !Task.isCancelled {
                    let targetRev = self.trackGainEditRevision[trackID] ?? 0
                    let appliedRev = self.trackGainAppliedRevision[trackID] ?? 0
                    guard targetRev > appliedRev,
                          let desired = self.desiredTrackGains[trackID],
                          desired.songID == self.currentSong?.id else {
                        break
                    }
                    await self.engineController.setTrackGainDB(desired.volume, trackID: trackID)
                    guard !Task.isCancelled else { break }
                    if targetRev > (self.trackGainAppliedRevision[trackID] ?? 0) {
                        self.trackGainAppliedRevision[trackID] = targetRev
                    }
                    if (self.trackGainEditRevision[trackID] ?? 0) > targetRev {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }
        }

        trackGainPersistTasks[trackID]?.cancel()
        trackGainPersistTasks[trackID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            let revToPersist = self.trackGainEditRevision[trackID] ?? 0
            guard let entry = self.dirtyTrackGains[trackID] else { return }
            do {
                if trackID == CueTrackSupport.trackID(forSongID: entry.songID) {
                    let updatedDoc = try self.workspace.cues.updateMixState(
                        for: entry.songID,
                        gainDB: entry.gainDB
                    )
                    if self.currentSong?.id == entry.songID {
                        self.activeCueDocument = updatedDoc
                    }
                } else {
                    let updated = try self.workspace.library.updateTrackMix(
                        songID: entry.songID,
                        trackID: trackID,
                        gainDB: entry.gainDB
                    )
                    self.replaceSongInMemory(updated)
                }
                if (self.trackGainEditRevision[trackID] ?? 0) == revToPersist {
                    self.dirtyTrackGains.removeValue(forKey: trackID)
                }
            } catch {
                self.presentErrorAlert(kind: .generalError, title: "No se pudo guardar el GAIN de la pista", error: error)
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
        if trackID == CueTrackSupport.trackID(forSongID: songID) {
            activeCueDocument?.mixState.isMuted = isMuted
        }
        await engineController.setTrackMuted(isMuted, trackID: trackID)
        if nextRev > (trackMuteAppliedRevision[trackID] ?? 0) {
            trackMuteAppliedRevision[trackID] = nextRev
        }
        let valueToPersist = (trackMuteEditRevision[trackID] == nextRev)
            ? isMuted
            : (desiredTrackMutes[trackID]?.value ?? isMuted)
        do {
            if trackID == CueTrackSupport.trackID(forSongID: songID) {
                let updatedDoc = try workspace.cues.updateMixState(for: songID, isMuted: valueToPersist)
                activeCueDocument = updatedDoc
            } else {
                let updated = try workspace.library.updateTrackMix(
                    songID: songID,
                    trackID: trackID,
                    isMuted: valueToPersist
                )
                replaceSongInMemory(updated)
            }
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
        if trackID == CueTrackSupport.trackID(forSongID: songID) {
            activeCueDocument?.mixState.isSolo = isSolo
        }
        await engineController.setTrackSolo(isSolo, trackID: trackID)
        if nextRev > (trackSoloAppliedRevision[trackID] ?? 0) {
            trackSoloAppliedRevision[trackID] = nextRev
        }
        do {
            if trackID == CueTrackSupport.trackID(forSongID: songID) {
                let updatedDoc = try workspace.cues.updateMixState(for: songID, isSolo: isSolo)
                activeCueDocument = updatedDoc
            } else {
                let updated = try workspace.library.updateTrackMix(
                    songID: songID,
                    trackID: trackID,
                    isSolo: isSolo
                )
                replaceSongInMemory(updated)
            }
            await refreshEnginePoll()
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar solo de pista", error: error)
        }
    }

    /// Corrige el tipo de instrumento de una pista (bloqueado en Modo en vivo, E9).
    /// Nunca cambia una salida ya asignada a la pista (A4); sí actualiza si la pista es Click/Guía para el fade (E6).
    public func updateTrackCategory(
        songID: UUID,
        trackID: UUID,
        category: TrackCategory
    ) async {
        guard ensureEditingAllowed(action: "cambiar el tipo de instrumento") else { return }
        do {
            // Si la canción todavía no tenía rutas guardadas explícitamente para el dispositivo actual,
            // fijar primero las salidas actuales para que cambiar el tipo no altere la salida en uso (A4).
            if let song = song(for: songID), let device = snapshot.activeDevice,
               !workspace.routing.hasSavedRoutes(forSongID: songID, deviceUID: device.uid) {
                let currentRoutes = workspace.routing.resolvedRoutes(for: song, device: device)
                try workspace.routing.setSongRoutes(currentRoutes, forSongID: songID, device: device)
            }

            let updated = try workspace.library.updateTrackCategory(
                songID: songID,
                trackID: trackID,
                category: category,
                updateBusToDefault: false
            )
            replaceSongInMemory(updated)
            if currentSong?.id == songID {
                await engineController.setTrackCategory(category, trackID: trackID)
                await refreshEnginePoll()
            }
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo cambiar el tipo de instrumento", error: error)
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

    /// Cierra el aviso de salidas compartidas sin cambiar ninguna ruta.
    public func acknowledgeCueMusicOverlap() {
        guard let songID = currentSong?.id, let overlap = cueMusicOverlap else { return }
        acknowledgedOverlaps[songID] = AcknowledgedOverlap(overlap)
    }

    public func dismissAlert(_ alert: OperationalAlert) {
        guard alert.isDismissible else { return }
        alerts.removeAll { $0.id == alert.id }
    }

    internal func upsertAlert(_ alert: OperationalAlert) {
        if let index = alerts.firstIndex(where: { $0.kind == alert.kind }) {
            alerts[index] = alert
        } else {
            alerts.append(alert)
        }
    }

    internal func removeAlert(kind: OperationalAlert.Kind) {
        alerts.removeAll { $0.kind == kind }
    }

    internal func presentErrorAlert(kind: OperationalAlert.Kind, title: String, error: Error) {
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

    internal func ensureEditingAllowed(action: String) -> Bool {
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

    private func flushPendingMasterVolumeAsync() async {
        masterLiveSyncTask?.cancel()
        masterLiveSyncTask = nil
        masterPersistTask?.cancel()
        masterPersistTask = nil

        guard let pending = dirtyMasterVolume else { return }
        dirtyMasterVolume = nil
        do {
            try await engineController.flushMasterVolume(pending)
            masterVolumeAppliedRevision = masterVolumeEditRevision
        } catch {
            presentErrorAlert(kind: .generalError, title: "No se pudo guardar el fader maestro", error: error)
        }
    }

    private func clearPendingMasterOverride() {
        masterLiveSyncTask?.cancel()
        masterLiveSyncTask = nil
        masterPersistTask?.cancel()
        masterPersistTask = nil
        desiredMasterVolume = nil
        dirtyMasterVolume = nil
    }

    private func clearPendingTrackOverrides() {
        for task in trackLiveSyncTasks.values { task.cancel() }
        trackLiveSyncTasks.removeAll()
        for task in trackGainLiveSyncTasks.values { task.cancel() }
        trackGainLiveSyncTasks.removeAll()
        desiredTrackVolumes.removeAll()
        desiredTrackGains.removeAll()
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
        cancelDetailWaveformGeneration(keepPendingRequest: false)
        activeWaveform = nil
        activeDetailWaveform = nil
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
        // Revocar de forma síncrona antes de ceder el actor principal.
        server.router.revokeSessionSync(id: sessionID)
        await server.revokeSession(id: sessionID)
        remoteStatus = server.statusSnapshot()
    }

    /// Revoca todos los equipos vinculados manteniendo encendido el servidor.
    public func revokeAllRemoteDevices() async {
        remotePendingSongSwitches.removeAll()
        guard let server = remoteServer else { return }
        // Revocar de forma síncrona antes de ceder el actor principal.
        server.router.revokeAllSessionsSync(invalidatePairingCode: false)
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

        let trackStates: [RemoteTrackState] = currentSongValue.map { remoteOrderedTracks(for: $0) } ?? []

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
            currentSongID: needsEngineReloadForSelection ? nil : currentSongValue?.id,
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
            masterVolume: masterVolume,
            setlistItems: setlistItems,
            tracks: trackStates,
            alerts: alertSummaries,
            pendingSongSwitch: remotePendingSongSwitches[sessionID]
        )
    }

    /// Devuelve las pistas de la canción cargada en formato compacto para el remoto,
    /// en el mismo orden de presentación que la consola de la Mac:
    /// Guías importadas -> «Indicaciones» (si está presente) -> Clicks -> resto en orden original.
    private func remoteOrderedTracks(for song: Song) -> [RemoteTrackState] {
        guard !needsEngineReloadForSelection else { return [] }
        let loadedTracks = remoteLoadedTracks(for: song)
        let ordered = CueTrackSupport.orderedForConsolePresentation(loadedTracks, songID: song.id)

        return ordered.map { track in
            RemoteTrackState(
                id: track.id,
                name: track.name,
                category: track.category,
                volume: track.volume,
                isMuted: track.isMuted,
                isCueTrack: CueTrackSupport.isCueTrack(track, songID: song.id)
            )
        }
    }

    private func remoteLoadedTracks(for song: Song) -> [Track] {
        if !activeTracks.isEmpty && snapshot.activeSongID == song.id {
            return activeTracks
        }
        return song.tracks
    }

    /// Devuelve un mensaje claro en español si el archivo de indicaciones de `song` está en solo lectura; `nil` si es escribible.
    private func remoteCueReadOnlyErrorMessage(for song: Song) -> String? {
        if workspace.cues.isSongCueReadOnly(for: song.id) {
            return workspace.cues.songCueIssue(for: song.id)?.formattedMessageES(songTitle: song.title)
                ?? "El archivo de indicaciones de «\(song.title)» está en modo solo lectura y no se puede modificar."
        }
        let fm = FileManager.default
        let docURL = workspace.cues.songCueDocumentURL(for: song.id)
        if fm.fileExists(atPath: docURL.path), !fm.isWritableFile(atPath: docURL.path) {
            return "El archivo de indicaciones de «\(song.title)» está en solo lectura; no se modificó el canal «Indicaciones»."
        }
        let cuesDirURL = workspace.cues.cuesRootURL
        if fm.fileExists(atPath: cuesDirURL.path), !fm.isWritableFile(atPath: cuesDirURL.path) {
            return "La carpeta de indicaciones está en solo lectura; no se modificó el canal «Indicaciones»."
        }
        return nil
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

        case .setTrackVolume(let songID, let trackID, let volume):
            let maxAllowed = MixerGainBounds.maximum + 1e-4
            guard volume.isFinite, volume >= MixerGainBounds.minimum, volume <= maxAllowed else {
                return .rejected(messageES: "El volumen de pista debe ser un valor finito entre -∞ y +6 dB.")
            }
            guard let loadedSong = currentSong, !needsEngineReloadForSelection else {
                return .rejected(messageES: "No hay ninguna canción cargada.")
            }
            guard loadedSong.id == songID else {
                return .rejected(messageES: "La canción cambió; la orden de volumen corresponde a otra canción y no se aplicó.")
            }
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            let loadedTracks = remoteLoadedTracks(for: loadedSong)
            guard loadedTracks.contains(where: { $0.id == trackID }) else {
                return .rejected(messageES: "La pista indicada no pertenece a la canción actual.")
            }
            if trackID == CueTrackSupport.trackID(forSongID: songID),
               let readOnlyMsg = remoteCueReadOnlyErrorMessage(for: loadedSong) {
                return .rejected(messageES: readOnlyMsg)
            }
            let clamped = MixerGainBounds.clamp(volume)
            setTrackVolume(clamped, trackID: trackID)
            if let syncTask = trackLiveSyncTasks[trackID] {
                await syncTask.value
            }
            return .executed(messageES: "Volumen de pista actualizado.")

        case .setTrackMuted(let songID, let trackID, let muted):
            guard let loadedSong = currentSong, !needsEngineReloadForSelection else {
                return .rejected(messageES: "No hay ninguna canción cargada.")
            }
            guard loadedSong.id == songID else {
                return .rejected(messageES: "La canción cambió; la orden de silencio corresponde a otra canción y no se aplicó.")
            }
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            let loadedTracks = remoteLoadedTracks(for: loadedSong)
            guard loadedTracks.contains(where: { $0.id == trackID }) else {
                return .rejected(messageES: "La pista indicada no pertenece a la canción actual.")
            }
            if trackID == CueTrackSupport.trackID(forSongID: songID),
               let readOnlyMsg = remoteCueReadOnlyErrorMessage(for: loadedSong) {
                return .rejected(messageES: readOnlyMsg)
            }
            await setTrackMuted(muted, trackID: trackID)
            return .executed(messageES: muted ? "Pista silenciada." : "Silencio desactivado.")

        case .setMasterVolume(let songID, let volume):
            let maxAllowed = MixerGainBounds.maximum + 1e-4
            guard volume.isFinite, volume >= MixerGainBounds.minimum, volume <= maxAllowed else {
                return .rejected(messageES: "El volumen maestro debe ser un valor finito entre -∞ y +6 dB.")
            }
            guard let loadedSong = currentSong, !needsEngineReloadForSelection else {
                return .rejected(messageES: "No hay ninguna canción cargada.")
            }
            guard loadedSong.id == songID else {
                return .rejected(messageES: "La canción cambió; la orden de volumen maestro corresponde a otra canción y no se aplicó.")
            }
            guard !isBusyLoadingSong else {
                return .rejected(messageES: "Espera a que termine de cargar la canción actual.")
            }
            let clamped = MixerGainBounds.clamp(volume)
            setMasterVolume(clamped)
            if let syncTask = masterLiveSyncTask {
                await syncTask.value
            }
            return .executed(messageES: "Volumen maestro actualizado.")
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
