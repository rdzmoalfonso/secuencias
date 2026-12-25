import Foundation
import SequenceCore

/// Utilidades de formato en español para tiempos, decibelios y frecuencias.
public enum TimeFormatting {
    /// Formatea segundos como `MM:SS` (o `H:MM:SS` si supera una hora).
    public static func mmss(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let totalSeconds = Int(clamped.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Formatea tiempo restante como `-MM:SS`.
    public static func remainingMMSS(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        if clamped < 0.05 {
            return "-00:00"
        }
        let totalSeconds = Int(clamped.rounded(.up))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "-%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "-%02d:%02d", minutes, secs)
    }

    /// Formatea segundos con décimas (`MM:SS.d`) para edición precisa de inicio/final y scrubbing.
    public static func mmssTenths(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let totalTenths = Int((clamped * 10.0).rounded())
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d.%d", minutes, secs, tenths)
    }

    /// Formatea una ganancia lineal (`0.0...+6 dB`) en decibelios legibles.
    public static func decibels(forLinearGain gain: Float) -> String {
        let g = MixerGainBounds.clamp(gain)
        if g <= 0.0005 {
            return "-∞ dB"
        }
        let db = 20.0 * log10(Double(g))
        if abs(db) < 0.05 {
            return "0.0 dB"
        }
        return String(format: "%+.1f dB", db)
    }

    /// Formatea un valor en decibelios (p. ej. perilla GAIN de -12 a +12 dB).
    public static func decibels(fromDB db: Float) -> String {
        guard db.isFinite else { return "-∞ dB" }
        if abs(db) < 0.05 {
            return "0.0 dB"
        }
        return String(format: "%+.1f dB", db)
    }

    /// Formatea una ganancia lineal como porcentaje entero (`0%` a `150%`).
    public static func percentage(forLinearGain gain: Float) -> String {
        let pct = Int((MixerGainBounds.clamp(gain) * 100.0).rounded())
        return "\(pct)%"
    }

    /// Formatea una frecuencia de muestreo en kHz o Hz.
    public static func sampleRate(_ hz: Double) -> String {
        guard hz.isFinite && hz > 0 else { return "—" }
        let khz = hz / 1_000.0
        if abs(khz.rounded() - khz) < 0.01 {
            return String(format: "%.0f kHz", khz)
        }
        return String(format: "%.1f kHz", khz)
    }
}
