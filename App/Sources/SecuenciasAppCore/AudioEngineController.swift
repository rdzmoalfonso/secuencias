import Foundation
import SequenceCore

/// Resultado combinado de una encuesta periódica del motor de audio.
public struct EnginePollResult: Equatable, Sendable {
    public let snapshot: AudioEngineSnapshot
    public let diagnostics: AudioDiagnosticsSnapshot
    public let routingProfile: DeviceRoutingProfile?
    public let activeTracks: [Track]
}

/// Ejecutor serie fuera del hilo principal para todas las operaciones sobre `AudioEngine`.
/// Garantiza que `loadSong`, `preloadNextSong`, `activatePreloadedNextSong`, `play`, `seek`
/// y selección de interfaz jamás bloqueen el hilo principal y se ejecuten en orden estricto.
public final class AudioEngineController: @unchecked Sendable {
    public let engine: AudioEngine
    private let commandQueue = DispatchQueue(
        label: "com.secuencias.app.engine-commands",
        qos: .userInitiated
    )

    public init(engine: AudioEngine) {
        self.engine = engine
    }

    public func setEventHandler(_ handler: (@Sendable (AudioEngineEvent) -> Void)?) {
        engine.onEvent = handler
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (AudioEngine) -> T) async -> T {
        await withCheckedContinuation { continuation in
            commandQueue.async { [engine] in
                continuation.resume(returning: work(engine))
            }
        }
    }

    private func runThrowing<T: Sendable>(_ work: @escaping @Sendable (AudioEngine) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            commandQueue.async { [engine] in
                do {
                    continuation.resume(returning: try work(engine))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Polling y consultas

    public func pollState() async -> EnginePollResult {
        await run { engine in
            engine.pollEngineTransitions()
            return EnginePollResult(
                snapshot: engine.snapshot(),
                diagnostics: engine.diagnostics(),
                routingProfile: engine.currentRoutingProfile(),
                activeTracks: engine.activeTracks()
            )
        }
    }

    public func availableOutputDevices() async -> [AudioOutputDeviceInfo] {
        await run { $0.availableOutputDevices() }
    }

    // MARK: - Dispositivo y ruteo

    public func selectOutputDevice(uid: String) async throws -> DeviceSwitchReport {
        try await runThrowing { try $0.selectOutputDevice(uid: uid) }
    }

    public func acknowledgeRoutingReview() async {
        await run { $0.acknowledgeRoutingReview() }
    }

    public func setBusVolume(_ volume: Float, for busID: BusID, persist: Bool = true) async throws {
        try await runThrowing { try $0.setBusVolume(volume, for: busID, persist: persist) }
    }

    public func setBusVolumeLive(_ volume: Float, for busID: BusID) async {
        await run { engine in
            try? engine.setBusVolume(volume, for: busID, persist: false)
        }
    }

    /// Aplica y persiste de forma síncrona un lote de volúmenes de bus pendientes (p. ej. al cerrar la app).
    public func flushBusVolumesSync(_ volumes: [BusID: Float]) {
        guard !volumes.isEmpty else { return }
        commandQueue.sync { [engine] in
            for (busID, volume) in volumes {
                try? engine.setBusVolume(volume, for: busID, persist: true)
            }
        }
    }

    /// Aplica y persiste de forma asíncrona un lote de volúmenes de bus pendientes (p. ej. antes de cambiar interfaz).
    public func flushBusVolumes(_ volumes: [BusID: Float]) async throws {
        guard !volumes.isEmpty else { return }
        try await runThrowing { engine in
            for (busID, volume) in volumes {
                try engine.setBusVolume(volume, for: busID, persist: true)
            }
        }
    }

    public func setBusMuted(_ isMuted: Bool, for busID: BusID) async throws {
        try await runThrowing { try $0.setBusMuted(isMuted, for: busID) }
    }

    public func setBusOutput(_ assignment: OutputChannelAssignment, for busID: BusID) async throws -> RoutingValidationResult {
        try await runThrowing { try $0.setBusOutput(assignment, for: busID) }
    }

    public func resetCurrentDeviceRoutingToDefaults() async throws -> DeviceRoutingProfile {
        try await runThrowing { try $0.resetCurrentDeviceRoutingToDefaults() }
    }

    // MARK: - Carga y precarga

    public func loadSong(
        _ song: Song,
        library: LibraryStore,
        transitionMode: SongTransitionMode,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) async throws {
        try await runThrowing {
            try $0.loadSong(
                song,
                library: library,
                transitionMode: transitionMode,
                waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
            )
        }
    }

    public func preloadNextSong(
        _ song: Song?,
        library: LibraryStore,
        transitionMode: SongTransitionMode,
        waitForPrefillTimeoutMs: UInt32 = 2_000
    ) async throws {
        try await runThrowing {
            try $0.preloadNextSong(
                song,
                library: library,
                transitionMode: transitionMode,
                waitForPrefillTimeoutMs: waitForPrefillTimeoutMs
            )
        }
    }

    public func setActiveSongTransitionMode(_ mode: SongTransitionMode) async {
        await run { $0.setActiveSongTransitionMode(mode) }
    }

    public func activatePreloadedNextSong() async throws {
        try await runThrowing { try $0.activatePreloadedNextSong() }
    }

    // MARK: - Transporte

    public func play() async throws {
        try await runThrowing { try $0.play() }
    }

    public func pause() async {
        await run { $0.pause() }
    }

    public func stop(immediate: Bool = false) async {
        await run { $0.stop(immediate: immediate) }
    }

    public func returnToStart(keepPlaying: Bool = false) async {
        await run { $0.returnToStart(keepPlaying: keepPlaying) }
    }

    @discardableResult
    public func seek(toFrame targetFrame: Int64, waitForPrefillTimeoutMs: UInt32 = 1_500) async -> Bool {
        await run { $0.seek(toFrame: targetFrame, waitForPrefillTimeoutMs: waitForPrefillTimeoutMs) }
    }

    public func triggerMusicalFadeOut(durationSeconds: TimeInterval? = nil) async {
        await run { $0.triggerMusicalFadeOut(durationSeconds: durationSeconds) }
    }

    public func restoreMusicalFade(durationSeconds: TimeInterval = 0.08) async {
        await run { $0.restoreMusicalFade(durationSeconds: durationSeconds) }
    }

    // MARK: - Pistas en vivo

    public func setTrackVolume(_ volume: Float, trackID: UUID) async {
        await run { $0.setTrackVolume(volume, trackID: trackID) }
    }

    public func setTrackMuted(_ isMuted: Bool, trackID: UUID) async {
        await run { $0.setTrackMuted(isMuted, trackID: trackID) }
    }

    public func setTrackSolo(_ isSolo: Bool, trackID: UUID) async {
        await run { $0.setTrackSolo(isSolo, trackID: trackID) }
    }

    public func setTrackBus(_ busID: BusID, trackID: UUID) async {
        await run { $0.setTrackBus(busID, trackID: trackID) }
    }

    // MARK: - Tono de prueba, modo en vivo y diagnóstico

    public func startTestTone(
        channel: Int,
        frequencyHz: Float? = nil,
        amplitude: Float? = nil,
        durationSeconds: TimeInterval? = nil
    ) async throws {
        try await runThrowing {
            try $0.startTestTone(
                channel: channel,
                frequencyHz: frequencyHz,
                amplitude: amplitude,
                durationSeconds: durationSeconds
            )
        }
    }

    public func stopTestTone() async {
        await run { $0.stopTestTone() }
    }

    public func setLiveMode(_ enabled: Bool) async {
        await run { $0.setLiveMode(enabled) }
    }

    public func resetDiagnostics() async {
        await run { $0.resetDiagnostics() }
    }

    /// Cierre seguro al salir de la aplicación: detiene audio y libera bloqueo de reposo.
    public func shutdownSync() {
        commandQueue.sync { [engine] in
            engine.stop(immediate: true)
            engine.setLiveMode(false)
            engine.backend.stop()
        }
    }
}
