import Foundation
import Observation
import SequenceCore

/// Almacén aislado para medidores post-fader a <= 30 cuadros/s (E4).
/// Al vivir fuera de `AppSessionStore`, solo las barras de medidor se redibujan y nunca toda la ventana.
/// Activa la publicación atómica en el callback únicamente mientras la consola está visible.
@MainActor
@Observable
public final class ConsoleMeterStore {
    public private(set) var trackLevels: [Float] = []
    public private(set) var trackClipped: [Bool] = []
    public private(set) var masterLevel: Float = 0.0
    public private(set) var masterClipped: Bool = false

    private weak var engineController: AudioEngineController?
    private var timerTask: Task<Void, Never>?
    private let frameIntervalNanoseconds: UInt64 = 35_000_000 // ~28.5 fps (<= 30 fps)
    private let decayFactor: Float = 0.82

    public init() {}

    public func start(with controller: AudioEngineController) {
        engineController = controller
        controller.setMeteringEnabled(true)

        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let ctrl = self.engineController else { return }
                let snap = ctrl.consumeMeters()
                self.applySnapshot(snap)
                try? await Task.sleep(nanoseconds: self.frameIntervalNanoseconds)
            }
        }
    }

    public func stop() {
        timerTask?.cancel()
        timerTask = nil
        engineController?.setMeteringEnabled(false)
    }

    public func level(forTrackIndex index: Int) -> Float {
        guard index >= 0 && index < trackLevels.count else { return 0.0 }
        return trackLevels[index]
    }

    public func isClipped(trackIndex index: Int) -> Bool {
        guard index >= 0 && index < trackClipped.count else { return false }
        return trackClipped[index]
    }

    public func clearTrackClip(index: Int) {
        guard index >= 0 else { return }
        engineController?.clearTrackClip(trackIndex: index)
        if index < trackClipped.count {
            trackClipped[index] = false
        }
    }

    public func clearMasterClip() {
        engineController?.clearMasterClip()
        masterClipped = false
    }

    func applySnapshot(_ snap: AudioMeterSnapshot) {
        let count = snap.trackPeaks.count
        if trackLevels.count != count {
            trackLevels = snap.trackPeaks
            trackClipped = snap.trackClipped
        } else {
            for i in 0..<count {
                let incoming = snap.trackPeaks[i]
                let decayed = trackLevels[i] * decayFactor
                let next = max(incoming, decayed < 0.0005 ? 0.0 : decayed)
                if abs(next - trackLevels[i]) > 0.0005 || (next == 0.0 && trackLevels[i] != 0.0) {
                    trackLevels[i] = next
                }
                if trackClipped[i] != snap.trackClipped[i] {
                    trackClipped[i] = snap.trackClipped[i]
                }
            }
        }

        let decayedMaster = masterLevel * decayFactor
        let nextMaster = max(snap.masterPeak, decayedMaster < 0.0005 ? 0.0 : decayedMaster)
        if abs(nextMaster - masterLevel) > 0.0005 || (nextMaster == 0.0 && masterLevel != 0.0) {
            masterLevel = nextMaster
        }
        if masterClipped != snap.masterClipped {
            masterClipped = snap.masterClipped
        }
    }
}
