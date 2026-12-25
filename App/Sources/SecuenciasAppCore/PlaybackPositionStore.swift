import Foundation
import Observation
import SequenceCore

/// Almacén aislado para el tiempo y la posición de reproducción (Punto 6).
/// Al vivir fuera de `AppSessionStore`, los cambios de `currentFrame` / `elapsedSeconds` / `remainingSeconds`
/// durante la reproducción solo redibujan las vistas pequeñas de reloj y cabezal, nunca toda la ventana.
/// En pausa o detenido no se produce ninguna mutación observable.
@MainActor
@Observable
public final class PlaybackPositionStore {
    public private(set) var currentFrame: Int64 = 0
    public private(set) var elapsedSeconds: TimeInterval = 0
    public private(set) var remainingSeconds: TimeInterval = 0
    public private(set) var displayedElapsedSecond: Int = 0
    public private(set) var displayedRemainingSecond: Int = 0
    public private(set) var musicalFadeGain: Float = 1.0
    public private(set) var isMusicalFadeActive: Bool = false
    public private(set) var isActivelyPlaying: Bool = false

    public init() {}

    public func update(from snapshot: AudioEngineSnapshot) {
        if currentFrame != snapshot.currentFrame {
            currentFrame = snapshot.currentFrame
        }
        if elapsedSeconds != snapshot.elapsedSeconds {
            elapsedSeconds = snapshot.elapsedSeconds
        }
        if remainingSeconds != snapshot.remainingSeconds {
            remainingSeconds = snapshot.remainingSeconds
        }
        let nextElapsedSec = max(0, Int(snapshot.elapsedSeconds.rounded(.down)))
        if displayedElapsedSecond != nextElapsedSec {
            displayedElapsedSecond = nextElapsedSec
        }
        let nextRemainingSec = max(0, Int(snapshot.remainingSeconds.rounded(.up)))
        if displayedRemainingSecond != nextRemainingSec {
            displayedRemainingSecond = nextRemainingSec
        }
        if abs(musicalFadeGain - snapshot.musicalFadeGain) > 1e-4
            || (musicalFadeGain != snapshot.musicalFadeGain && (snapshot.musicalFadeGain == 0.0 || snapshot.musicalFadeGain == 1.0)) {
            musicalFadeGain = snapshot.musicalFadeGain
        }
        if isMusicalFadeActive != snapshot.isMusicalFadeActive {
            isMusicalFadeActive = snapshot.isMusicalFadeActive
        }
        let playing = snapshot.transportState.isActivelyPlaying
        if isActivelyPlaying != playing {
            isActivelyPlaying = playing
        }
    }
}

/// Estado estructural del motor (excluye tiempo, posición y contadores continuos) para que
/// las vistas grandes de la ventana no se redibujen en cada sondeo mientras reproduce o está en pausa.
public struct EngineStructuralState: Equatable, Sendable {
    public var transportState: AudioTransportState
    public var activeSongID: UUID?
    public var preloadedNextSongID: UUID?
    public var isNextSongPreloaded: Bool
    public var isMusicalFadeActive: Bool
    public var isMusicalFaded: Bool
    public var isTestToneActive: Bool
    public var canPlayTestTone: Bool
    public var isLiveModeActive: Bool
    public var isPreventingSleep: Bool
    public var deviceConnectionState: DeviceConnectionState
    public var activeDevice: AudioOutputDeviceInfo?
    public var outputSampleRateMode: OutputSampleRateMode
    public var isConvertingSampleRate: Bool
    public var canSwitchDeviceTo48kHz: Bool
    public var routingValidation: RoutingValidationResult?
    public var requiresRoutingReview: Bool

    public init(from snapshot: AudioEngineSnapshot) {
        self.transportState = snapshot.transportState
        self.activeSongID = snapshot.activeSongID
        self.preloadedNextSongID = snapshot.preloadedNextSongID
        self.isNextSongPreloaded = snapshot.isNextSongPreloaded
        self.isMusicalFadeActive = snapshot.isMusicalFadeActive
        self.isMusicalFaded = snapshot.isMusicalFadeActive || snapshot.musicalFadeGain < 0.99
        self.isTestToneActive = snapshot.isTestToneActive
        self.canPlayTestTone = snapshot.canPlayTestTone
        self.isLiveModeActive = snapshot.isLiveModeActive
        self.isPreventingSleep = snapshot.isPreventingSleep
        self.deviceConnectionState = snapshot.deviceConnectionState
        self.activeDevice = snapshot.activeDevice
        self.outputSampleRateMode = snapshot.outputSampleRateMode
        self.isConvertingSampleRate = snapshot.isConvertingSampleRate
        self.canSwitchDeviceTo48kHz = snapshot.canSwitchDeviceTo48kHz
        self.routingValidation = snapshot.routingValidation
        self.requiresRoutingReview = snapshot.requiresRoutingReview
    }
}
