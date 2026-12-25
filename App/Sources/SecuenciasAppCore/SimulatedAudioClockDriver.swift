import Foundation
import SequenceCore

/// Reloj silencioso para modo de revisión simulada (`--simulated-audio`).
/// Llama periódicamente a `renderNextBlock` en `SimulatedAudioOutputBackend` al ritmo de la frecuencia
/// activa del dispositivo simulado (48 kHz, 44.1 kHz, etc.) y descarta las muestras resultantes para
/// que la pantalla avance a velocidad real sin emitir sonido por hardware.
public final class SimulatedAudioClockDriver: @unchecked Sendable {
    private let backend: SimulatedAudioOutputBackend
    private let blockFrames: Int
    private let queue = DispatchQueue(label: "com.secuencias.app.simulated-clock", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var started = false
    private var lastTickUptimeNs: UInt64 = 0
    private var fractionalFrameRemainder: Double = 0.0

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
            lastTickUptimeNs = DispatchTime.now().uptimeNanoseconds
            fractionalFrameRemainder = 0.0
            let intervalNs = UInt64((Double(blockFrames) / LibraryAudioFormat.sampleRate) * 1_000_000_000.0)
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(
                deadline: .now() + .nanoseconds(Int(intervalNs)),
                repeating: .nanoseconds(Int(intervalNs)),
                leeway: .milliseconds(2)
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let elapsedSec: Double = self.lock.withLock {
                    let delta = nowNs >= self.lastTickUptimeNs ? (nowNs - self.lastTickUptimeNs) : 0
                    self.lastTickUptimeNs = nowNs
                    return min(0.05, Double(delta) / 1_000_000_000.0)
                }
                guard self.backend.isRunning else {
                    self.lock.withLock { self.fractionalFrameRemainder = 0.0 }
                    return
                }
                let rate = self.backend.currentDevice?.nominalSampleRate ?? LibraryAudioFormat.sampleRate
                let exactFrames: Double = self.lock.withLock {
                    let total = elapsedSec * max(8_000.0, rate) + self.fractionalFrameRemainder
                    let whole = floor(total)
                    self.fractionalFrameRemainder = total - whole
                    return whole
                }
                let framesToRender = max(1, min(4_096, Int(exactFrames)))
                _ = self.backend.renderNextBlock(frameCount: framesToRender)
            }
            timer = source
            source.resume()
        }
    }

    public func stop() {
        let existing: DispatchSourceTimer? = lock.withLock {
            started = false
            fractionalFrameRemainder = 0.0
            let t = timer
            timer = nil
            return t
        }
        existing?.cancel()
    }
}
