import CoreGraphics
import Foundation
import SequenceCore

/// Cálculos puros de posición, geometría y arrastre relativo para el fader vertical,
/// la escala y el medidor de la consola (Puntos 3 y 4).
public enum ConsoleFaderMath {
    /// Distancia mínima de arrastre en puntos antes de mover el fader (un clic simple no cambia nada).
    public static let minimumDragDistance: CGFloat = 2.0
    /// Factor de precisión al mantener pulsada la tecla Mayúsculas (Shift).
    public static let fineAdjustmentScale: Double = 0.2
    /// Altura fija de la tapa del fader vertical.
    public static let faderCapHeight: CGFloat = 16.0

    /// Recorrido útil vertical en puntos para una altura total de fader/escala/medidor.
    public static func usableTravel(forHeight totalHeight: CGFloat, capHeight: CGFloat = faderCapHeight) -> CGFloat {
        max(1.0, totalHeight - capHeight)
    }

    /// Coordenada Y dentro de una columna de altura `totalHeight` correspondiente a una posición normalizada `position` (`0` abajo = -∞, `1` arriba = +6 dB).
    /// Compartida exactamente por la tapa del fader, las marcas `0 / -12 / -24 / -48` y el tope de la barra del medidor.
    public static func yCoordinate(
        forNormalizedPosition position: Double,
        totalHeight: CGFloat,
        capHeight: CGFloat = faderCapHeight
    ) -> CGFloat {
        let clamped = max(0.0, min(1.0, position))
        let usable = usableTravel(forHeight: totalHeight, capHeight: capHeight)
        return (1.0 - CGFloat(clamped)) * usable + capHeight * 0.5
    }

    /// Coordenada Y para un nivel en decibelios (p. ej. `0`, `-12`, `-24`, `-48`).
    public static func yCoordinate(
        forDecibels db: Float,
        totalHeight: CGFloat,
        capHeight: CGFloat = faderCapHeight
    ) -> CGFloat {
        let pos = MixerGainBounds.consoleScalePosition(forDecibels: db)
        return yCoordinate(forNormalizedPosition: pos, totalHeight: totalHeight, capHeight: capHeight)
    }

    /// Coordenada Y para un nivel lineal (fader o pico de medidor).
    public static func yCoordinate(
        forLinearLevel linear: Float,
        totalHeight: CGFloat,
        capHeight: CGFloat = faderCapHeight
    ) -> CGFloat {
        let pos = MixerGainBounds.consoleScalePosition(forLinearLevel: linear)
        return yCoordinate(forNormalizedPosition: pos, totalHeight: totalHeight, capHeight: capHeight)
    }

    /// Altura de relleno del medidor desde su base (`totalHeight - capHeight / 2`) hasta `yCoordinate(forLinearLevel:)`.
    public static func meterFillHeight(
        forLinearPeak peak: Float,
        totalHeight: CGFloat,
        capHeight: CGFloat = faderCapHeight
    ) -> CGFloat {
        let usable = usableTravel(forHeight: totalHeight, capHeight: capHeight)
        let pos = MixerGainBounds.meterFill(forLinearPeak: peak)
        return CGFloat(max(0.0, min(1.0, pos))) * usable
    }

    /// Aplica un desplazamiento vertical relativo incremental (`deltaY < 0` sube volumen, `deltaY > 0` baja volumen).
    /// Permite activar o soltar Mayúsculas a mitad de un arrastre sin saltos.
    public static func applyRelativeStep(
        currentPosition: Double,
        deltaY: CGFloat,
        usableHeight: CGFloat,
        isFineAdjustment: Bool
    ) -> (position: Double, linearGain: Float) {
        let safeHeight = max(1.0, Double(usableHeight))
        let sensitivity = isFineAdjustment ? fineAdjustmentScale : 1.0
        let deltaPosition = (-Double(deltaY) / safeHeight) * sensitivity
        let nextPosition = max(0.0, min(1.0, currentPosition + deltaPosition))
        let nextLinear = MixerGainBounds.linearGain(forFaderPosition: nextPosition)
        return (nextPosition, nextLinear)
    }

    /// Calcula el resultado de un gesto de arrastre relativo respecto al valor inicial.
    /// Si el desplazamiento total es menor que `minimumDistance` (p. ej. clic simple), devuelve `nil` (sin cambio).
    public static func relativeDragValue(
        startLinearGain: Float,
        translation: CGSize,
        usableHeight: CGFloat,
        isFineAdjustment: Bool,
        minimumDistance: CGFloat = minimumDragDistance
    ) -> (position: Double, linearGain: Float)? {
        let distance = hypot(translation.width, translation.height)
        guard distance >= minimumDistance else {
            return nil
        }
        let startPosition = MixerGainBounds.faderPosition(forLinearGain: startLinearGain)
        return applyRelativeStep(
            currentPosition: startPosition,
            deltaY: translation.height,
            usableHeight: usableHeight,
            isFineAdjustment: isFineAdjustment
        )
    }
}
