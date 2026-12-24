import Foundation
import SequenceCore

/// Reloj silencioso para modo de revisión simulada (`--simulated-audio`).
/// Llama periódicamente a `renderNextBlock` en `SimulatedAudioOutputBackend` a ritmo de 48 kHz
/// y descarta las muestras resultantes para que la pantalla avance sin emitir sonido real por hardware.
public final class SimulatedAudioClockDriver: @unchecked Sendable {
    private let backend: SimulatedAudioOutputBackend
    private let blockFrames: Int
    private let queue = DispatchQueue(label: "com.secuencias.app.simulated-clock", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var started = false

    public init(backend: SimulatedAudioOutputBackend, blockFrames: Int = 512) {
        self.backend = backend
        self.blockFrames = max(64, blockFrames)
    }

    deinit {
        stop()
    }

    public func start() {
        lock.withLock {
            guard !started else { return }
            started = true
            let intervalNs = UInt64((Double(blockFrames) / LibraryAudioFormat.sampleRate) * 1_000_000_000.0)
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(
                deadline: .now() + .nanoseconds(Int(intervalNs)),
                repeating: .nanoseconds(Int(intervalNs)),
                leeway: .milliseconds(2)
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.backend.isRunning {
                    _ = self.backend.renderNextBlock(frameCount: self.blockFrames)
                }
            }
            timer = source
            source.resume()
        }
    }

    public func stop() {
        let existing: DispatchSourceTimer? = lock.withLock {
            started = false
            let t = timer
            timer = nil
            return t
        }
        existing?.cancel()
    }
}
