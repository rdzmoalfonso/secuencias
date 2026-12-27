import CoreGraphics
import Foundation
import SequenceCore

/// Ventana visible horizontal sobre la forma de onda, expresada en frames de audio.
/// Siempre permanece acotada a `[0, durationFrames]` y respeta una ventana mínima de 4 segundos
/// (o la canción completa si dura menos), evitando cualquier división por cero.
public struct WaveformViewport: Equatable, Sendable {
    /// Ventana mínima de zoom horizontal en segundos.
    public static let minimumVisibleSeconds: TimeInterval = 4.0

    /// Duración total de la canción en frames (`>= 0`).
    public let durationFrames: Int64
    /// Frecuencia de muestreo en Hz (`> 0`).
    public let sampleRate: Double
    /// Primer frame visible (`0...max(0, durationFrames - visibleFrameCount)`).
    public private(set) var visibleStartFrame: Int64
    /// Cantidad de frames visibles (`minimumVisibleFrames...durationFrames`, o `0` si `durationFrames == 0`).
    public private(set) var visibleFrameCount: Int64

    /// Ventana vacía para cuando no hay canción cargada o su duración es 0.
    public static let empty = WaveformViewport(durationFrames: 0)

    /// Crea una ventana acotada a los límites de la canción y a la ventana mínima de 4 s.
    public init(
        durationFrames: Int64,
        sampleRate: Double = LibraryAudioFormat.sampleRate,
        visibleStartFrame: Int64 = 0,
        visibleFrameCount: Int64? = nil
    ) {
        let safeDuration = max(Int64(0), durationFrames)
        let safeRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : LibraryAudioFormat.sampleRate

        self.durationFrames = safeDuration
        self.sampleRate = safeRate

        guard safeDuration > 0 else {
            self.visibleStartFrame = 0
            self.visibleFrameCount = 0
            return
        }

        let minFrames = Self.computeMinimumVisibleFrames(durationFrames: safeDuration, sampleRate: safeRate)
        let requestedCount = visibleFrameCount ?? safeDuration
        let clampedCount = max(minFrames, min(safeDuration, requestedCount))
        let maxStart = max(Int64(0), safeDuration - clampedCount)
        let clampedStart = max(Int64(0), min(maxStart, visibleStartFrame))

        self.visibleStartFrame = clampedStart
        self.visibleFrameCount = clampedCount
    }

    /// Ventana que muestra la canción completa.
    public static func full(
        durationFrames: Int64,
        sampleRate: Double = LibraryAudioFormat.sampleRate
    ) -> WaveformViewport {
        WaveformViewport(
            durationFrames: durationFrames,
            sampleRate: sampleRate,
            visibleStartFrame: 0,
            visibleFrameCount: max(Int64(0), durationFrames)
        )
    }

    /// Mínimo de frames visibles permitidos (4 segundos, o la canción completa si dura menos).
    public var minimumVisibleFrames: Int64 {
        Self.computeMinimumVisibleFrames(durationFrames: durationFrames, sampleRate: sampleRate)
    }

    /// Último frame visible (inclusive en el borde derecho).
    public var visibleEndFrame: Int64 {
        min(durationFrames, visibleStartFrame + visibleFrameCount)
    }

    /// `true` cuando se muestra solo una porción de la canción.
    public var isZoomed: Bool {
        durationFrames > 0 && visibleFrameCount > 0 && visibleFrameCount < durationFrames
    }

    /// `true` si todavía es posible acercar más sin bajar de la ventana mínima.
    public var canZoomIn: Bool {
        durationFrames > 0 && visibleFrameCount > minimumVisibleFrames
    }

    /// Inicio visible normalizado en `[0, 1]` respecto a la canción completa.
    public var visibleStartNormalized: Double {
        guard durationFrames > 0 else { return 0.0 }
        return max(0.0, min(1.0, Double(visibleStartFrame) / Double(durationFrames)))
    }

    /// Ancho visible normalizado en `[0, 1]` respecto a la canción completa.
    public var visibleLengthNormalized: Double {
        guard durationFrames > 0 else { return 1.0 }
        return max(0.0, min(1.0, Double(visibleFrameCount) / Double(durationFrames)))
    }

    /// Fin visible normalizado en `[0, 1]` respecto a la canción completa.
    public var visibleEndNormalized: Double {
        guard durationFrames > 0 else { return 1.0 }
        return max(0.0, min(1.0, Double(visibleEndFrame) / Double(durationFrames)))
    }

    /// Indica si `frame` cae dentro del rango visible `[visibleStartFrame, visibleEndFrame]`.
    public func contains(frame: Int64) -> Bool {
        guard durationFrames > 0, visibleFrameCount > 0 else { return false }
        return frame >= visibleStartFrame && frame <= visibleEndFrame
    }

    // MARK: - Conversión frame <-> x

    /// Convierte un frame de audio a coordenada horizontal `x` para un ancho en puntos.
    /// No recorta el resultado para permitir detectar elementos fuera de la ventana visible.
    public func x(forFrame frame: Int64, width: CGFloat) -> CGFloat {
        guard durationFrames > 0,
              visibleFrameCount > 0,
              width.isFinite,
              width > 0 else {
            return 0
        }
        let ratio = Double(frame - visibleStartFrame) / Double(visibleFrameCount)
        return CGFloat(ratio) * width
    }

    /// Convierte una coordenada horizontal `x` en puntos a frame de audio.
    public func frame(forX x: CGFloat, width: CGFloat, clampedToSong: Bool = true) -> Int64 {
        guard durationFrames > 0,
              visibleFrameCount > 0,
              width.isFinite,
              width > 0,
              x.isFinite else {
            return 0
        }
        let ratio = Double(x / width)
        let rawFrame = Double(visibleStartFrame) + ratio * Double(visibleFrameCount)
        let clampedDouble = max(Double(Int64.min / 2), min(Double(Int64.max / 2), rawFrame))
        let rounded = Int64(clampedDouble.rounded())
        if clampedToSong {
            return max(Int64(0), min(durationFrames, rounded))
        }
        return rounded
    }

    /// Convierte una coordenada horizontal `x` dentro del ancho visible a progreso normalizado `[0, 1]`
    /// sobre la canción COMPLETA (para `store.seek(toNormalizedProgress:)`).
    public func normalizedSongProgress(forX x: CGFloat, width: CGFloat) -> Double {
        guard durationFrames > 0,
              visibleFrameCount > 0,
              width.isFinite,
              width > 0,
              x.isFinite else {
            return 0.0
        }
        let clampedX = max(0, min(width, x))
        let framePosition = Double(visibleStartFrame) + Double(clampedX / width) * Double(visibleFrameCount)
        return max(0.0, min(1.0, framePosition / Double(durationFrames)))
    }

    // MARK: - Transformaciones de ventana

    /// Aplica zoom multiplicativo (`factor > 1` acerca, `0 < factor < 1` aleja)
    /// manteniendo fijo el punto de tiempo bajo `anchorNormalizedX` (`0...1`).
    public func zoomed(by factor: Double, anchorNormalizedX: Double) -> WaveformViewport {
        guard durationFrames > 0,
              visibleFrameCount > 0,
              factor.isFinite,
              factor > 0 else {
            return self
        }

        let anchor = max(0.0, min(1.0, anchorNormalizedX.isFinite ? anchorNormalizedX : 0.5))
        let anchorFrame = Double(visibleStartFrame) + anchor * Double(visibleFrameCount)

        let rawCount = Double(visibleFrameCount) / factor
        let minCount = Double(minimumVisibleFrames)
        let maxCount = Double(durationFrames)
        let clampedCountDouble = max(minCount, min(maxCount, rawCount))
        let newCount = max(minimumVisibleFrames, min(durationFrames, Int64(clampedCountDouble.rounded())))

        if newCount >= durationFrames {
            return showingAll()
        }

        let rawStart = anchorFrame - anchor * Double(newCount)
        let maxStart = max(Int64(0), durationFrames - newCount)
        let clampedStart = Int64(max(0.0, min(Double(maxStart), rawStart.rounded())))

        return WaveformViewport(
            durationFrames: durationFrames,
            sampleRate: sampleRate,
            visibleStartFrame: clampedStart,
            visibleFrameCount: newCount
        )
    }

    /// Aplica zoom manteniendo fija la posición temporal bajo la coordenada `anchorX` en `width`.
    public func zoomed(by factor: Double, anchorX: CGFloat, width: CGFloat) -> WaveformViewport {
        let anchorNorm: Double
        if width.isFinite, width > 0, anchorX.isFinite {
            anchorNorm = max(0.0, min(1.0, Double(anchorX / width)))
        } else {
            anchorNorm = 0.5
        }
        return zoomed(by: factor, anchorNormalizedX: anchorNorm)
    }

    /// Desplaza la ventana en `deltaFrames` (positivo avanza hacia el final, negativo retrocede al inicio).
    public func panned(byFrames deltaFrames: Int64) -> WaveformViewport {
        guard durationFrames > 0, visibleFrameCount > 0 else { return self }
        let maxStart = max(Int64(0), durationFrames - visibleFrameCount)
        let rawStart = Double(visibleStartFrame) + Double(deltaFrames)
        let clampedStart = Int64(max(0.0, min(Double(maxStart), rawStart.rounded())))
        return WaveformViewport(
            durationFrames: durationFrames,
            sampleRate: sampleRate,
            visibleStartFrame: clampedStart,
            visibleFrameCount: visibleFrameCount
        )
    }

    /// Desplaza la ventana según un desplazamiento horizontal en puntos dentro de `width`.
    /// Un `deltaX > 0` mueve la ventana hacia adelante en la canción.
    public func panned(byViewportShiftX deltaX: CGFloat, width: CGFloat) -> WaveformViewport {
        guard durationFrames > 0,
              visibleFrameCount > 0,
              width.isFinite,
              width > 0,
              deltaX.isFinite else {
            return self
        }
        let deltaFramesDouble = Double(deltaX / width) * Double(visibleFrameCount)
        let clampedDouble = max(Double(-durationFrames), min(Double(durationFrames), deltaFramesDouble))
        return panned(byFrames: Int64(clampedDouble.rounded()))
    }

    /// Sitúa el inicio visible en `startFrame` conservando el ancho visible y acotando a la canción.
    public func positioned(atStartFrame startFrame: Int64) -> WaveformViewport {
        guard durationFrames > 0, visibleFrameCount > 0 else { return self }
        return WaveformViewport(
            durationFrames: durationFrames,
            sampleRate: sampleRate,
            visibleStartFrame: startFrame,
            visibleFrameCount: visibleFrameCount
        )
    }

    /// Centra la ventana visible alrededor de `frame`, acotándola a los límites de la canción.
    public func centered(onFrame frame: Int64) -> WaveformViewport {
        guard durationFrames > 0, visibleFrameCount > 0 else { return self }
        let clampedFrame = max(Int64(0), min(durationFrames, frame))
        let targetStart = clampedFrame - (visibleFrameCount / 2)
        return positioned(atStartFrame: targetStart)
    }

    /// Restaura la vista a la canción completa («Ver todo»).
    public func showingAll() -> WaveformViewport {
        Self.full(durationFrames: durationFrames, sampleRate: sampleRate)
    }

    /// Avanza la ventana una página cuando `frame` sale por el borde derecho durante la reproducción,
    /// colocando `frame` en `leftMarginFraction` (10 % por defecto) desde el borde izquierdo.
    public func pagedToFollow(frame: Int64, leftMarginFraction: Double = 0.10) -> WaveformViewport {
        guard isZoomed,
              durationFrames > 0,
              visibleFrameCount > 0,
              visibleEndFrame < durationFrames,
              frame > visibleEndFrame else {
            return self
        }
        let margin = max(0.0, min(0.5, leftMarginFraction.isFinite ? leftMarginFraction : 0.10))
        let offset = Int64((Double(visibleFrameCount) * margin).rounded())
        let clampedFrame = min(durationFrames, frame)
        return positioned(atStartFrame: clampedFrame - offset)
    }

    private static func computeMinimumVisibleFrames(durationFrames: Int64, sampleRate: Double) -> Int64 {
        guard durationFrames > 0 else { return 0 }
        let fourSecondsFrames = Int64((minimumVisibleSeconds * sampleRate).rounded())
        return min(durationFrames, max(Int64(1), fourSecondsFrames))
    }
}

// MARK: - Selección y agrupación de barras visibles para el Canvas

/// Barra individual lista para dibujar sobre el `Canvas` de la forma de onda.
public struct WaveformVisibleBar: Equatable, Sendable {
    public let x: CGFloat
    public let width: CGFloat
    public let musicalPeak: Float
    public let cuePeak: Float
    /// Centro normalizado `[0, 1]` respecto a la canción completa (para sombrear fuera del recorte).
    public let songNormalizedCenter: Double

    public init(
        x: CGFloat,
        width: CGFloat,
        musicalPeak: Float,
        cuePeak: Float,
        songNormalizedCenter: Double
    ) {
        self.x = x
        self.width = width
        self.musicalPeak = musicalPeak
        self.cuePeak = cuePeak
        self.songNormalizedCenter = songNormalizedCenter
    }
}

/// Cálculo puro de las barras visibles de la forma de onda.
/// Selecciona únicamente los bins dentro del `viewport` y, cuando hay más de una barra por punto
/// horizontal, agrupa tomando el máximo para preservar todos los transitorios.
public enum WaveformBarSampler {
    public static func visibleBars(
        musicalPeaks: [Float],
        cuePeaks: [Float],
        viewport: WaveformViewport,
        canvasWidth: CGFloat
    ) -> [WaveformVisibleBar] {
        let totalBins = max(musicalPeaks.count, cuePeaks.count)
        guard totalBins > 0,
              viewport.durationFrames > 0,
              viewport.visibleFrameCount > 0,
              canvasWidth.isFinite,
              canvasWidth > 0 else {
            return []
        }

        let startNorm = viewport.visibleStartNormalized
        let endNorm = viewport.visibleEndNormalized
        let spanNorm = endNorm - startNorm
        guard spanNorm > 0 else { return [] }

        let firstBin = max(0, min(totalBins - 1, Int(floor(startNorm * Double(totalBins)))))
        let lastBin = max(firstBin, min(totalBins - 1, Int(ceil(endNorm * Double(totalBins))) - 1))
        let visibleBinCount = lastBin - firstBin + 1
        let maxSlots = max(1, Int(floor(canvasWidth)))

        if visibleBinCount <= maxSlots {
            let step = canvasWidth / CGFloat(Double(totalBins) * spanNorm)
            let rawBarWidth = max(1.2, step * 0.72)
            let barWidth = viewport.isZoomed ? min(14.0, rawBarWidth) : rawBarWidth

            var bars: [WaveformVisibleBar] = []
            bars.reserveCapacity(visibleBinCount)

            for i in firstBin...lastBin {
                let songNorm = (Double(i) + 0.5) / Double(totalBins)
                let viewportNorm = (songNorm - startNorm) / spanNorm
                let x = CGFloat(viewportNorm) * canvasWidth
                let mPeak = i < musicalPeaks.count ? musicalPeaks[i] : 0
                let cPeak = i < cuePeaks.count ? cuePeaks[i] : 0
                bars.append(
                    WaveformVisibleBar(
                        x: x,
                        width: barWidth,
                        musicalPeak: mPeak,
                        cuePeak: cPeak,
                        songNormalizedCenter: songNorm
                    )
                )
            }
            return bars
        }

        let slotWidth = canvasWidth / CGFloat(maxSlots)
        let barWidth = max(1.0, slotWidth * 0.80)

        var bars: [WaveformVisibleBar] = []
        bars.reserveCapacity(maxSlots)

        for slot in 0..<maxSlots {
            let slotStartNorm = startNorm + (Double(slot) / Double(maxSlots)) * spanNorm
            let slotEndNorm = startNorm + (Double(slot + 1) / Double(maxSlots)) * spanNorm
            let binStart = max(0, min(totalBins - 1, Int(floor(slotStartNorm * Double(totalBins)))))
            let binEnd = max(binStart, min(totalBins - 1, Int(ceil(slotEndNorm * Double(totalBins))) - 1))

            var maxMusical: Float = 0
            var maxCue: Float = 0
            for i in binStart...binEnd {
                if i < musicalPeaks.count {
                    let v = musicalPeaks[i]
                    if v > maxMusical { maxMusical = v }
                }
                if i < cuePeaks.count {
                    let v = cuePeaks[i]
                    if v > maxCue { maxCue = v }
                }
            }

            let x = (CGFloat(slot) + 0.5) * slotWidth
            let centerSongNorm = (slotStartNorm + slotEndNorm) * 0.5
            bars.append(
                WaveformVisibleBar(
                    x: x,
                    width: barWidth,
                    musicalPeak: maxMusical,
                    cuePeak: maxCue,
                    songNormalizedCenter: centerSongNorm
                )
            )
        }
        return bars
    }
}

// MARK: - Interpretación de rueda y trackpad sobre la forma de onda

/// Qué hace un movimiento de rueda o de dos dedos: vertical = zoom, horizontal = desplazamiento.
public enum WaveformScrollAction: Equatable, Sendable {
    case zoom
    case pan

    /// `nil` si todavía no hay movimiento. Mayúsculas fuerza desplazamiento y Cmd fuerza zoom.
    public static func resolve(
        deltaX: CGFloat,
        deltaY: CGFloat,
        shiftPressed: Bool,
        commandPressed: Bool
    ) -> WaveformScrollAction? {
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else { return nil }
        if commandPressed { return .zoom }
        if shiftPressed { return .pan }
        return abs(deltaX) > abs(deltaY) ? .pan : .zoom
    }

    /// Factor de zoom acotado para que un giro brusco de la rueda no salte de un extremo a otro.
    public static func zoomFactor(deltaY: CGFloat, isPrecise: Bool) -> Double {
        guard deltaY.isFinite else { return 1 }
        return max(0.5, min(2.0, exp(Double(deltaY) * (isPrecise ? 0.01 : 0.15))))
    }
}
