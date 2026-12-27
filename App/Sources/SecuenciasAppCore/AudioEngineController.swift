import Foundation
import SequenceCore

/// Resultado combinado de una encuesta periódica del motor de audio.
public struct EnginePollResult: Equatable, Sendable {
    public let snapshot: AudioEngineSnapshot
    public let diagnostics: AudioDiagnosticsSnapshot
    public let deviceConfiguration: DeviceAudioConfiguration?
    public let activeTracks: [Track]
    public let activeTrackRoutes: [UUID: OutputChannelAssignment]
    public let masterVolume: Float
    public let cueMusicOverlap: CueMusicOverlapReport?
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
                deviceConfiguration: engine.currentDeviceConfiguration(),
                activeTracks: engine.activeTracks(),
                activeTrackRoutes: engine.activeTrackRoutes(),
                masterVolume: engine.currentMasterVolume(),
                cueMusicOverlap: engine.currentCueMusicOverlap()
            )
        }
    }

    public func availableOutputDevices() async -> [AudioOutputDeviceInfo] {
        await run { $0.availableOutputDevices() }
    }

    // MARK: - Medidores atómicos sin bloqueos (E4)
    // Llamadas directas sobre atómicos de C: jamás esperan a `commandQueue` ni bloquean audio o UI.

    public func setMeteringEnabled(_ enabled: Bool) {
        engine.setMeteringEnabled(enabled)
    }

    public func consumeMeters() -> AudioMeterSnapshot {
        engine.consumeMeters()
    }

    public func clearTrackClip(trackIndex: Int) {
        engine.clearTrackClip(trackIndex: trackIndex)
    }

    public func clearMasterClip() {
        engine.clearMasterClip()
    }

    public func clearAllClips() {
        engine.clearAllClips()
    }

    // MARK: - Dispositivo, fader maestro y rutas por pista

    public func selectOutputDevice(uid: String) async throws -> DeviceSwitchReport {
        try await runThrowing { try $0.selectOutputDevice(uid: uid) }
    }

    public func switchOutputDeviceSampleRateTo48kHz() async throws -> AudioOutputDeviceInfo {
        try await runThrowing { try $0.switchDeviceSampleRateTo48kHz() }
    }

    public func acknowledgeRoutingReview() async {
        await run { $0.acknowledgeRoutingReview() }
    }

    public func setMasterVolume(_ volume: Float, persist: Bool = true) async throws {
        try await runThrowing { try $0.setMasterVolume(volume, persist: persist) }
    }

    public func setMasterMuted(_ muted: Bool) async {
        await run { $0.setMasterMuted(muted) }
    }

    public func setMasterVolumeLive(_ volume: Float) async {
        await run { engine in
            try? engine.setMasterVolume(volume, persist: false)
        }
    }

    public func flushMasterVolumeSync(_ volume: Float) {
        commandQueue.sync { [engine] in
            try? engine.setMasterVolume(volume, persist: true)
        }
    }

    public func flushMasterVolume(_ volume: Float) async throws {
        try await runThrowing { engine in
            try engine.setMasterVolume(volume, persist: true)
        }
    }

    public func setTrackOutputs(
        _ assignment: OutputChannelAssignment,
        forTrackIDs trackIDs: [UUID],
        persist: Bool = true
    ) async throws -> RoutingValidationResult {
        try await runThrowing {
            try $0.setTrackOutputs(assignment, forTrackIDs: trackIDs, persist: persist)
        }
    }

    public func applySongTrackRoutes(
        _ routes: [UUID: OutputChannelAssignment],
        persist: Bool = true
    ) async throws -> RoutingValidationResult {
        try await runThrowing {
            try $0.applySongTrackRoutes(routes, persist: persist)
        }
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

    // MARK: - Pistas en vivo (fader, gain dB, M, S, categoría)

    public func setTrackVolume(_ volume: Float, trackID: UUID) async {
        await run { $0.setTrackVolume(volume, trackID: trackID) }
    }

    public func setTrackGainDB(_ gainDB: Float, trackID: UUID) async {
        await run { $0.setTrackGainDB(gainDB, trackID: trackID) }
    }

    public func setTrackMuted(_ isMuted: Bool, trackID: UUID) async {
        await run { $0.setTrackMuted(isMuted, trackID: trackID) }
    }

    public func setTrackSolo(_ isSolo: Bool, trackID: UUID) async {
        await run { $0.setTrackSolo(isSolo, trackID: trackID) }
    }

    public func setTrackCategory(_ category: TrackCategory, trackID: UUID) async {
        await run { $0.setTrackCategory(category, trackID: trackID) }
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
            engine.setMeteringEnabled(false)
            engine.stop(immediate: true)
            engine.setLiveMode(false)
            engine.backend.stop()
        }
    }
}
