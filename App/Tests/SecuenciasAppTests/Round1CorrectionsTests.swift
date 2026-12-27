import AppKit
import Foundation
import Observation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas automáticas de Ronda 1 para `SecuenciasAppCore`:
/// - Punto 2: medición real de altura mínima de `MainLiveView` a 1440×790 y 1120×700 con 16 pistas y 2 avisos.
/// - Punto 3: arrastre relativo del fader, umbral de 2 pt, clic simple sin cambio, doble clic directo a 0 dB y Mayúsculas fino.
/// - Punto 4: alineación geométrica exacta entre escala (0/-12/-24/-48), fader y medidor + saturación > 0 dB.
/// - Punto 6: el sondeo en pausa (20 Hz) NO provoca mutaciones observables, y el tiempo está aislado del resto de la ventana.
@MainActor
final class Round1CorrectionsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("Round1AppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    private func writePCM48kWAV(to url: URL, channels: Int = 2, frameCount: Int = 9_600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytesPerSample = 4
        let blockAlign = UInt16(channels * bytesPerSample)
        let sampleRate: UInt32 = 48_000
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(frameCount * channels * bytesPerSample)
        let riffSize = UInt32(36) + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(3))
        appendLE(UInt16(channels))
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(UInt16(32))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        for f in 0..<frameCount {
            let val = Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double(f) / 48_000.0))
            for _ in 0..<channels {
                var s = val
                withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
            }
        }
        try data.write(to: url, options: .atomic)
    }

    private func make16TrackSongFolder(named name: String) throws -> URL {
        let folder = tempRoot.appendingPathComponent("Src/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let trackNames = [
            "01_Click.wav", "02_Guia.wav", "03_Bateria.wav", "04_Perc.wav",
            "05_Bajo.wav", "06_Loops.wav", "07_Piano.wav", "08_Keys.wav",
            "09_Pad1.wav", "10_Pad2.wav", "11_EG1.wav", "12_EG2.wav",
            "13_AG.wav", "14_BGVS.wav", "15_Strings.wav", "16_FX.wav"
        ]
        for (idx, file) in trackNames.enumerated() {
            try writePCM48kWAV(
                to: folder.appendingPathComponent(file),
                channels: idx < 2 ? 1 : 2,
                frameCount: 9_600
            )
        }
        return folder
    }

    private func makeSimulatedStore(
        subdir: String,
        channelCount: Int = 18
    ) throws -> (store: AppSessionStore, backend: SimulatedAudioOutputBackend) {
        let dataDir = tempRoot.appendingPathComponent(subdir, isDirectory: true)
        let config = AppLaunchConfiguration(
            useSimulatedAudio: true,
            simulatedChannelCount: channelCount,
            dataDirectoryURL: dataDir
        )
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        let store = AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false
        )
        return (store, backend)
    }

    // MARK: - Punto 2: Altura mínima requerida a 1440×790 y 1120×700 con 16 pistas y 2 avisos

    func testMainLiveViewFitsIn1440x790And1120x700With16TracksAndTwoNotices() async throws {
        // Inicializar NSApplication en modo headless si hace falta para medir con NSHostingView.
        _ = NSApplication.shared

        let (store, _) = try makeSimulatedStore(subdir: "LayoutFit16Tracks", channelCount: 18)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try make16TrackSongFolder(named: "Culto16Pistas")
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Domingo")
        let song = try XCTUnwrap(store.songs.first)
        XCTAssertEqual(song.tracks.count, 16)
        await store.addSongToActiveSetlist(song.id)

        // Forzar 2 avisos visibles simultáneamente:
        // 1) Aviso operativo de revisión de ruta (ya presente o añadido al seleccionar dispositivo) +
        // 2) Aviso de superposición Click/Guía con música (enviar Piano a salida 1 donde está Click).
        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))
        await store.setTrackOutput(.mono(channel: 1), for: pianoTrack.id)
        await store.refreshEnginePoll()

        // Asegurar que haya al menos 1 alerta en `store.alerts` + 1 banner `cueMusicOverlap` = 2 avisos visibles a la vez.
        if store.alerts.isEmpty {
            await store.setLiveMode(false)
            // Dispara alerta operativa visible seleccionando dispositivo de nuevo o comprobando overlap.
            let secondDevice = try XCTUnwrap(store.availableDevices.last)
            await store.selectOutputDevice(uid: secondDevice.uid)
            let primaryDevice = try XCTUnwrap(store.availableDevices.first)
            await store.selectOutputDevice(uid: primaryDevice.uid)
            await store.setTrackOutput(.mono(channel: 1), for: pianoTrack.id)
            await store.refreshEnginePoll()
        }

        XCTAssertEqual(store.activeTracks.count, 16, "Deben cargarse las 16 pistas en consola")
        XCTAssertFalse(store.alerts.isEmpty, "Debe haber al menos 1 alerta operativa visible")
        XCTAssertNotNil(store.cueMusicOverlap, "Debe estar visible el aviso de superposición Click/Guía")

        let noticeCount = store.alerts.count + (store.cueMusicOverlap != nil ? 1 : 0) + (store.pendingSongSwitch != nil ? 1 : 0)
        XCTAssertGreaterThanOrEqual(noticeCount, 2, "Deben haber al menos 2 avisos visibles a la vez")

        func measureMinimumHeight(width: CGFloat, targetHeight: CGFloat) -> CGFloat {
            let view = MainLiveView(
                store: store,
                layoutSizeOverride: CGSize(width: width, height: targetHeight),
                enforceWindowMinimumFrame: false
            )
            let hosting = NSHostingView(rootView: view)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let widthConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
            widthConstraint.isActive = true
            hosting.layoutSubtreeIfNeeded()
            let measured = hosting.fittingSize
            widthConstraint.isActive = false
            return measured.height
        }

        let requiredAt1440 = measureMinimumHeight(width: 1440, targetHeight: 790)
        let requiredAt1120 = measureMinimumHeight(width: 1120, targetHeight: 700)
        let metrics1440Actual = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: noticeCount)
        let metrics1120Actual = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 700, noticeCount: noticeCount)
        print("LAYOUT_MIN_HEIGHT | 1440x790_required=\(requiredAt1440) pt (faderTravel=\(metrics1440Actual.faderUsableTravel) pt) | 1120x700_required=\(requiredAt1120) pt (faderTravel=\(metrics1120Actual.faderUsableTravel) pt) | notices=\(noticeCount)")

        XCTAssertLessThanOrEqual(
            requiredAt1440,
            790.0,
            "La vista a 1440 de ancho con 16 pistas y 2 avisos requiere \(requiredAt1440) pt y NO cabe en 790 pt"
        )
        XCTAssertLessThanOrEqual(
            requiredAt1120,
            700.0,
            "La vista a 1120 de ancho con 16 pistas y 2 avisos requiere \(requiredAt1120) pt y NO cabe en 700 pt"
        )
        // Proporción inicial pedida (41 % onda, 45 % mezclador): en Edición el fader conserva 90 pt útiles y
        // en En vivo recibe el alto de la ganancia y el selector de salida.
        XCTAssertGreaterThanOrEqual(metrics1440Actual.faderUsableTravel, 90.0)
        let metrics1440Live = LiveLayoutMetrics.compute(
            availableWidth: 1440, availableHeight: 790, noticeCount: noticeCount, isLiveMode: true
        )
        XCTAssertGreaterThanOrEqual(
            metrics1440Live.faderUsableTravel,
            180.0,
            "A 1440x790 con 2 avisos el espacio recuperado en En vivo debe ampliar el recorrido útil del fader"
        )

        // También verificar que sin avisos (0 avisos) sigue cabiendo sin recortes en ambos tamaños
        await store.setTrackOutput(.stereo(leftChannel: 7, rightChannel: 8), for: pianoTrack.id)
        await store.acknowledgeRoutingReview()
        await store.refreshEnginePoll()
        let zeroNoticeCount = store.alerts.count + (store.cueMusicOverlap != nil ? 1 : 0) + (store.pendingSongSwitch != nil ? 1 : 0)
        if zeroNoticeCount == 0 {
            let req1440NoNotice = measureMinimumHeight(width: 1440, targetHeight: 790)
            let req1120NoNotice = measureMinimumHeight(width: 1120, targetHeight: 700)
            print("LAYOUT_MIN_HEIGHT_NO_NOTICE | 1440x790_required=\(req1440NoNotice) pt | 1120x700_required=\(req1120NoNotice) pt")
            XCTAssertLessThanOrEqual(req1440NoNotice, 790.0, "Sin avisos a 1440x790 no debe recortarse")
            XCTAssertLessThanOrEqual(req1120NoNotice, 700.0, "Sin avisos a 1120x700 no debe recortarse")
        }

        // Verificar prioridad de compresión y recorrido mínimo del fader (>= 90 pt)
        let metricsSpacious = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 920, noticeCount: 2)
        let metrics1440 = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 2)
        let metrics1120 = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 700, noticeCount: 2)
        let metricsTight = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 620, noticeCount: 2)

        XCTAssertLessThan(metrics1120.waveformHeight, metricsSpacious.waveformHeight, "La forma de onda debe comprimirse primero")
        XCTAssertEqual(metrics1120.transportButtonHeight, metricsSpacious.transportButtonHeight, "El transporte compacto conserva su tamaño en cualquier ventana")
        XCTAssertGreaterThanOrEqual(metrics1440.faderUsableTravel, 90.0, "El fader en 1440x790 debe tener >= 90 pt de recorrido")
        XCTAssertGreaterThanOrEqual(metrics1120.faderUsableTravel, 90.0, "El fader en 1120x700 debe tener >= 90 pt de recorrido")
        XCTAssertGreaterThanOrEqual(metricsTight.faderUsableTravel, 90.0, "Incluso al límite, el fader conserva mínimo 90 pt de recorrido")
    }

    // MARK: - Punto 3: Arrastre relativo del fader, umbral 2 pt, clic simple sin cambio y Mayúsculas fino

    func testRelativeFaderMathNoJumpOnClickThresholdAndShiftFineControl() {
        let usableHeight: CGFloat = 120.0
        let initialLinear: Float = 0.5 // ~ -6 dB

        // 1) Un clic simple (0 pt) o movimiento menor que 2 pt NO cambia el volumen (devuelve nil)
        XCTAssertNil(
            ConsoleFaderMath.relativeDragValue(
                startLinearGain: initialLinear,
                translation: .zero,
                usableHeight: usableHeight,
                isFineAdjustment: false
            )
        )
        XCTAssertNil(
            ConsoleFaderMath.relativeDragValue(
                startLinearGain: initialLinear,
                translation: CGSize(width: 1.0, height: -1.5),
                usableHeight: usableHeight,
                isFineAdjustment: false
            )
        )

        // 2) Arrastre relativo hacia arriba (-12 pt = +10% del recorrido desde el valor actual, sin importar dónde se hizo clic)
        let startPos = MixerGainBounds.faderPosition(forLinearGain: initialLinear)
        let up = ConsoleFaderMath.relativeDragValue(
            startLinearGain: initialLinear,
            translation: CGSize(width: 0, height: -12),
            usableHeight: usableHeight,
            isFineAdjustment: false
        )
        XCTAssertNotNil(up)
        XCTAssertEqual(up?.position ?? -1, startPos + 0.10, accuracy: 1e-6)
        XCTAssertGreaterThan(up?.linearGain ?? 0, initialLinear)

        // 3) Arrastre relativo hacia abajo (+24 pt = -20% del recorrido)
        let down = ConsoleFaderMath.relativeDragValue(
            startLinearGain: initialLinear,
            translation: CGSize(width: 0, height: 24),
            usableHeight: usableHeight,
            isFineAdjustment: false
        )
        XCTAssertEqual(down?.position ?? -1, startPos - 0.20, accuracy: 1e-6)
        XCTAssertLessThan(down?.linearGain ?? 1, initialLinear)

        // 4) Con Mayúsculas (fineAdjustment), el mismo desplazamiento mueve exactamente 0.2x (5 veces más fino)
        let fineUp = ConsoleFaderMath.relativeDragValue(
            startLinearGain: initialLinear,
            translation: CGSize(width: 0, height: -12),
            usableHeight: usableHeight,
            isFineAdjustment: true
        )
        let normalDelta = (up?.position ?? 0) - startPos
        let fineDelta = (fineUp?.position ?? 0) - startPos
        XCTAssertEqual(fineDelta, normalDelta * ConsoleFaderMath.fineAdjustmentScale, accuracy: 1e-6)

        // 5) Activar/desactivar Mayúsculas a mitad de arrastre con pasos incrementales nunca produce saltos
        let step1 = ConsoleFaderMath.applyRelativeStep(currentPosition: startPos, deltaY: -10, usableHeight: usableHeight, isFineAdjustment: false)
        let step2 = ConsoleFaderMath.applyRelativeStep(currentPosition: step1.position, deltaY: -10, usableHeight: usableHeight, isFineAdjustment: true)
        XCTAssertGreaterThan(step2.position, step1.position)
        XCTAssertEqual(step2.position - step1.position, (10.0 / Double(usableHeight)) * ConsoleFaderMath.fineAdjustmentScale, accuracy: 1e-6)

        // 6) Limites exactos: subir mucho se detiene en +6 dB (1.0), bajar mucho llega a -∞ (0.0)
        let maxStep = ConsoleFaderMath.applyRelativeStep(currentPosition: startPos, deltaY: -500, usableHeight: usableHeight, isFineAdjustment: false)
        XCTAssertEqual(maxStep.position, 1.0, accuracy: 1e-6)
        XCTAssertEqual(maxStep.linearGain, MixerGainBounds.maximum, accuracy: 1e-5)

        let minStep = ConsoleFaderMath.applyRelativeStep(currentPosition: startPos, deltaY: 500, usableHeight: usableHeight, isFineAdjustment: false)
        XCTAssertEqual(minStep.position, 0.0, accuracy: 1e-6)
        XCTAssertEqual(minStep.linearGain, 0.0, accuracy: 1e-6)
    }

    // MARK: - Punto 4: Alineación geométrica exacta entre escala, fader y barra del medidor

    func testScaleFaderAndMeterShareExactYCoordinates() {
        let heights: [CGFloat] = [106, 128, 152]
        let marksDB: [Float] = [6.0, 0.0, -12.0, -24.0, -48.0]
        let capHalf = ConsoleFaderMath.faderCapHeight * 0.5

        for h in heights {
            let meterBottomY = h - capHalf
            for db in marksDB {
                let linear = MixerGainBounds.linearGain(fromDecibels: db)
                let scaleY = ConsoleFaderMath.yCoordinate(forDecibels: db, totalHeight: h)
                let faderY = ConsoleFaderMath.yCoordinate(forLinearLevel: linear, totalHeight: h)
                let fillH = ConsoleFaderMath.meterFillHeight(forLinearPeak: linear, totalHeight: h)
                let meterTopY = meterBottomY - fillH

                XCTAssertEqual(faderY, scaleY, accuracy: 0.01, "Fader y escala deben coincidir en \(db) dB (h=\(h))")
                XCTAssertEqual(meterTopY, scaleY, accuracy: 0.01, "El tope del medidor debe coincidir con la marca \(db) dB (h=\(h))")
            }

            // Señal de 0 dB (1.0) llega exactamente a la marca 0 y NO enciende saturación
            let zeroScaleY = ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: h)
            let zeroMeterTopY = meterBottomY - ConsoleFaderMath.meterFillHeight(forLinearPeak: 1.0, totalHeight: h)
            XCTAssertEqual(zeroMeterTopY, zeroScaleY, accuracy: 0.01)
            XCTAssertFalse(MixerGainBounds.isOverZeroDB(1.0))

            // Señal por encima de 0 dB (+3 dB) sube por encima de la marca 0 y enciende saturación
            let plus3Linear = MixerGainBounds.linearGain(fromDecibels: 3.0)
            let plus3MeterTopY = meterBottomY - ConsoleFaderMath.meterFillHeight(forLinearPeak: plus3Linear, totalHeight: h)
            XCTAssertLessThan(plus3MeterTopY, zeroScaleY, "Por encima de 0 dB la barra debe subir sobre la marca 0")
            XCTAssertTrue(MixerGainBounds.isOverZeroDB(plus3Linear))
        }
    }

    // MARK: - Corrección 2, Punto 1: Alineación real en mapa de bits (NSHostingView fuera de pantalla) en pista y maestro

    func testRenderedBitmapAlignmentBetweenMeterFaderCapAndScaleInTrackAndMaster() async throws {
        _ = NSApplication.shared

        let (store, _) = try makeSimulatedStore(subdir: "BitmapAlignment", channelCount: 10)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let metrics = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 2)
        let device = store.engineState.activeDevice
        let faderTopY = metrics.stripVerticalPadding + metrics.stripHeaderHeight + metrics.stripSpacing
        let faderBottomY = faderTopY + metrics.faderHeight
        let capHalf = ConsoleFaderMath.faderCapHeight * 0.5
        let scale: CGFloat = 2.0

        func renderToBitmap<V: View>(_ view: V, width: CGFloat) throws -> (rep: NSBitmapImageRep, size: CGSize) {
            // El canal plano no pinta fondo propio: se compone sobre el fondo real de la consola.
            let hosting = NSHostingView(rootView: view.background(LiveTheme.canvasBackground).preferredColorScheme(.dark))
            hosting.appearance = NSAppearance(named: .darkAqua)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let widthConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
            widthConstraint.isActive = true
            hosting.layoutSubtreeIfNeeded()
            let measured = hosting.fittingSize
            widthConstraint.isActive = false

            let size = CGSize(width: ceil(width), height: ceil(measured.height))
            hosting.translatesAutoresizingMaskIntoConstraints = true
            hosting.frame = NSRect(origin: .zero, size: size)

            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()

            let pxW = max(1, Int((size.width * scale).rounded()))
            let pxH = max(1, Int((size.height * scale).rounded()))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                XCTFail("No se pudo crear NSBitmapImageRep")
                throw NSError(domain: "BitmapAlignmentTest", code: 1)
            }
            rep.size = NSSize(width: size.width, height: size.height)
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            return (rep, size)
        }

        func rgbAt(_ rep: NSBitmapImageRep, xPt: CGFloat, yPx: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            let xPx = max(0, min(rep.pixelsWide - 1, Int((xPt * scale).rounded(.down))))
            let clampedY = max(0, min(rep.pixelsHigh - 1, yPx))
            guard let c = rep.colorAt(x: xPx, y: clampedY)?.usingColorSpace(.deviceRGB) else {
                return (0, 0, 0)
            }
            return (c.redComponent, c.greenComponent, c.blueComponent)
        }

        func luminance(_ c: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
            0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
        }

        /// Encuentra la coordenada Y (en puntos) del pico de luminancia en una columna X dentro de [minYPt, maxYPt].
        func brightestRowCenterY(in rep: NSBitmapImageRep, xPt: CGFloat, minYPt: CGFloat, maxYPt: CGFloat) -> CGFloat {
            let yStart = max(0, Int((minYPt * scale).rounded(.up)))
            let yEnd = min(rep.pixelsHigh - 1, Int((maxYPt * scale).rounded(.down)))
            var bestY = yStart
            var bestLum: CGFloat = -1
            for py in yStart...yEnd {
                let lum = luminance(rgbAt(rep, xPt: xPt, yPx: py))
                if lum > bestLum {
                    bestLum = lum
                    bestY = py
                }
            }
            // Promedio ponderado en una pequeña vecindad alrededor del pico para precisión subpíxel
            let lo = max(yStart, bestY - 3)
            let hi = min(yEnd, bestY + 3)
            var baselineLum: CGFloat = 1.0
            for py in [max(yStart, bestY - 5), min(yEnd, bestY + 5)] {
                baselineLum = min(baselineLum, luminance(rgbAt(rep, xPt: xPt, yPx: py)))
            }
            var weightedSum: CGFloat = 0
            var weightTotal: CGFloat = 0
            for py in lo...hi {
                let excess = max(0, luminance(rgbAt(rep, xPt: xPt, yPx: py)) - baselineLum)
                if excess > 0.05 {
                    weightedSum += (CGFloat(py) + 0.5) * excess
                    weightTotal += excess
                }
            }
            if weightTotal > 0 {
                return (weightedSum / weightTotal) / scale
            }
            return (CGFloat(bestY) + 0.5) / scale
        }

        /// Encuentra el centroide vertical (en puntos) de una etiqueta de escala en [minXPt, maxXPt] × [centerApproxY - halfWin, centerApproxY + halfWin].
        func scaleLabelCenterY(
            in rep: NSBitmapImageRep,
            minXPt: CGFloat,
            maxXPt: CGFloat,
            approxYPt: CGFloat,
            halfWindowPt: CGFloat = 12.0
        ) -> CGFloat {
            let xStart = max(0, Int((minXPt * scale).rounded(.up)))
            let xEnd = min(rep.pixelsWide - 1, Int((maxXPt * scale).rounded(.down)))
            let yStart = max(0, Int(((approxYPt - halfWindowPt) * scale).rounded(.up)))
            let yEnd = min(rep.pixelsHigh - 1, Int(((approxYPt + halfWindowPt) * scale).rounded(.down)))

            // Luminancia de fondo medida en las esquinas de la ventana de búsqueda
            let bgLum = luminance(rgbAt(rep, xPt: minXPt + 1, yPx: yStart))
            var weightedSum: CGFloat = 0
            var weightTotal: CGFloat = 0
            for py in yStart...yEnd {
                var rowExcess: CGFloat = 0
                for px in xStart...xEnd {
                    guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { continue }
                    let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                    let ex = lum - bgLum
                    if ex > 0.08 {
                        rowExcess += ex
                    }
                }
                if rowExcess > 0 {
                    weightedSum += (CGFloat(py) + 0.5) * rowExcess
                    weightTotal += rowExcess
                }
            }
            XCTAssertGreaterThan(weightTotal, 0, "No se detectaron píxeles de la etiqueta de escala cerca de y=\(approxYPt)")
            return (weightedSum / weightTotal) / scale
        }

        /// Encuentra la coordenada Y (en puntos) del borde superior del relleno verde del medidor.
        func meterFillTopY(in rep: NSBitmapImageRep, meterCenterX: CGFloat, minYPt: CGFloat, maxYPt: CGFloat) -> CGFloat? {
            let yStart = max(0, Int((minYPt * scale).rounded(.up)))
            let yEnd = min(rep.pixelsHigh - 1, Int((maxYPt * scale).rounded(.down)))
            for py in yStart...yEnd {
                let c = rgbAt(rep, xPt: meterCenterX, yPx: py)
                // El relleno a -12 dB usa `LiveTheme.accentPlay` (verde intenso: G - R > 0.25)
                if c.g - c.r > 0.25 && c.g > 0.35 {
                    return CGFloat(py) / scale
                }
            }
            return nil
        }

        /// Verifica la medición completa en píxeles de una columna de canal (pista o maestro).
        func verifyStripPixelAlignment(
            name: String,
            stripWidth: CGFloat,
            faderCenterX: CGFloat,
            scaleMinX: CGFloat,
            scaleMaxX: CGFloat,
            meterCenterX: CGFloat,
            renderWithState: (_ faderLinear: Float, _ meterPeak: Float, _ isClipped: Bool) async throws -> NSBitmapImageRep
        ) async throws {
            let expectedZeroY = faderTopY + ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: metrics.faderHeight)
            let expectedMinus12Y = faderTopY + ConsoleFaderMath.yCoordinate(forDecibels: -12.0, totalHeight: metrics.faderHeight)
            let minus12Linear = MixerGainBounds.linearGain(fromDecibels: -12.0)

            // 1) Fader en -∞ (sin tapar la marca de 0 dB) y medidor en 0.0 (sin relleno):
            //    mide marca de 0 dB del fader, marca de 0 dB del medidor y etiquetas 0 y -12 de la escala.
            let repMarks = try await renderWithState(0.0, 0.0, false)
            // En el fader, x = faderCenterX - 6 queda fuera del carril central (ancho 6) pero sobre la marca de 0 dB (ancho 18)
            let faderZeroMarkY = brightestRowCenterY(
                in: repMarks,
                xPt: faderCenterX - 6.0,
                minYPt: faderTopY + 4.0,
                maxYPt: faderBottomY - 24.0
            )
            // En el medidor, buscar dentro del interior de la barra (evitando el borde superior en capHalf y el inferior en height - capHalf)
            let meterZeroMarkY = brightestRowCenterY(
                in: repMarks,
                xPt: meterCenterX,
                minYPt: faderTopY + capHalf + 4.0,
                maxYPt: faderBottomY - capHalf - 4.0
            )
            let scaleZeroY = scaleLabelCenterY(in: repMarks, minXPt: scaleMinX, maxXPt: scaleMaxX, approxYPt: expectedZeroY)
            let scaleMinus12Y = scaleLabelCenterY(in: repMarks, minXPt: scaleMinX, maxXPt: scaleMaxX, approxYPt: expectedMinus12Y)

            // 2) Fader en 0 dB (1.0): mide la línea blanca central de la tapa del fader.
            let repCapZero = try await renderWithState(MixerGainBounds.unity, 0.0, false)
            let faderCapZeroY = brightestRowCenterY(
                in: repCapZero,
                xPt: faderCenterX,
                minYPt: faderTopY + 2.0,
                maxYPt: faderBottomY - 2.0
            )

            // 3) Medidor con señal de -12 dB y saturación encendida:
            //    mide el tope del relleno verde contra la marca de -12 y verifica que el indicador de saturación esté en y = 0 (faderTopY).
            let repMinus12AndClip = try await renderWithState(MixerGainBounds.unity, minus12Linear, true)
            let fillTopMinus12Y = try XCTUnwrap(
                meterFillTopY(
                    in: repMinus12AndClip,
                    meterCenterX: meterCenterX,
                    minYPt: faderTopY + capHalf,
                    maxYPt: faderBottomY - capHalf
                ),
                "\(name): no se detectó el relleno verde del medidor para -12 dB"
            )

            // Indicador de saturación (rojo vivo `accentDanger`: R - G > 0.30) debe comenzar en y ≈ faderTopY (no desplazado +8 pt)
            var clipFirstLitY: CGFloat?
            let clipScanStart = max(0, Int((faderTopY * scale).rounded(.down)))
            let clipScanEnd = min(repMinus12AndClip.pixelsHigh - 1, Int(((faderTopY + capHalf + 6.0) * scale).rounded(.up)))
            for py in clipScanStart...clipScanEnd {
                let c = rgbAt(repMinus12AndClip, xPt: meterCenterX, yPx: py)
                if c.r - c.g > 0.30 && c.r > 0.55 {
                    clipFirstLitY = CGFloat(py) / scale
                    break
                }
            }
            let clipLitY = try XCTUnwrap(clipFirstLitY, "\(name): no se detectó el indicador rojo de saturación")

            print("BITMAP_ALIGN | \(name) | zero: meter=\(meterZeroMarkY) faderMark=\(faderZeroMarkY) cap=\(faderCapZeroY) scale0=\(scaleZeroY) (exp=\(expectedZeroY)) | -12dB: fillTop=\(fillTopMinus12Y) scale-12=\(scaleMinus12Y) (exp=\(expectedMinus12Y)) | clipY=\(clipLitY) (top=\(faderTopY))")

            XCTAssertEqual(meterZeroMarkY, faderZeroMarkY, accuracy: 1.0, "\(name): la marca de 0 dB del medidor debe coincidir con la del fader (<= 1 pt)")
            XCTAssertEqual(meterZeroMarkY, faderCapZeroY, accuracy: 1.0, "\(name): la marca de 0 dB del medidor debe coincidir con la tapa a 0 dB (<= 1 pt)")
            XCTAssertEqual(faderZeroMarkY, faderCapZeroY, accuracy: 1.0, "\(name): la marca de 0 dB del fader debe coincidir con la tapa a 0 dB (<= 1 pt)")
            XCTAssertEqual(meterZeroMarkY, scaleZeroY, accuracy: 1.0, "\(name): la marca de 0 dB del medidor debe coincidir con el número 0 de la escala (<= 1 pt)")

            XCTAssertEqual(fillTopMinus12Y, scaleMinus12Y, accuracy: 1.0, "\(name): el tope del relleno a -12 dB debe coincidir con la marca de -12 (<= 1 pt)")
            XCTAssertEqual(fillTopMinus12Y, expectedMinus12Y, accuracy: 1.0, "\(name): el tope del relleno a -12 dB debe coincidir con la coordenada geométrica de -12 dB (<= 1 pt)")

            XCTAssertEqual(clipLitY, faderTopY + 1.0, accuracy: 1.5, "\(name): el indicador de saturación debe estar arriba (y = 0) y no desplazado hacia abajo")
        }

        // A) Prueba real de pista (`TrackChannelStripView`, stripWidth = 75):
        //    padding.horizontal = 5 -> inner [5, 70], HStack(28 + 3 + 18 + 3 + 12 = 64) centrado en x0 = 5.5
        //    fader center = 19.5, scale = [36.5, 54.5], meter center = 63.5
        let baseTrack = Track(
            name: "Piano",
            originalFileName: "piano.wav",
            originalFormat: .wav,
            relativeAudioPath: "piano.wav",
            category: .piano,
            channelCount: 2,
            frameCount: 4_800,
            volume: MixerGainBounds.unity,
            gainDB: 0.0
        )
        try await verifyStripPixelAlignment(
            name: "Pista",
            stripWidth: 75,
            faderCenterX: 19.5,
            scaleMinX: 36.5,
            scaleMaxX: 54.5,
            meterCenterX: 63.5
        ) { faderLinear, meterPeak, isClipped in
            var track = baseTrack
            track.volume = faderLinear
            let meterStore = ConsoleMeterStore()
            meterStore.applySnapshot(AudioMeterSnapshot(
                trackPeaks: [meterPeak],
                trackClipped: [isClipped],
                masterPeak: 0.0,
                masterClipped: false
            ))
            let strip = TrackChannelStripView(
                store: store,
                meterStore: meterStore,
                metrics: metrics,
                track: track,
                trackIndex: 0,
                anySolo: false,
                device: device,
                assignment: .stereo(leftChannel: 3, rightChannel: 4),
                isInvalidRoute: false,
                isSelected: false,
                hasDiskError: false,
                stripWidth: 75
            )
            return try renderToBitmap(strip, width: 75).rep
        }

        // B) Prueba real de maestro (`MasterChannelStripView`, stripWidth = 86):
        //    padding.horizontal = 6 -> inner [6, 80], HStack(30 + 4 + 18 + 4 + 14 = 70) centrado en x0 = 8.0
        //    fader center = 23.0, scale = [42.0, 60.0], meter center = 71.0
        try await verifyStripPixelAlignment(
            name: "Maestro",
            stripWidth: 86,
            faderCenterX: 23.0,
            scaleMinX: 42.0,
            scaleMaxX: 60.0,
            meterCenterX: 71.0
        ) { faderLinear, meterPeak, isClipped in
            await store.setMasterVolumeImmediately(faderLinear)
            let meterStore = ConsoleMeterStore()
            meterStore.applySnapshot(AudioMeterSnapshot(
                trackPeaks: [],
                trackClipped: [],
                masterPeak: meterPeak,
                masterClipped: isClipped
            ))
            let strip = MasterChannelStripView(
                store: store,
                meterStore: meterStore,
                metrics: metrics,
                device: device,
                stripWidth: 86
            )
            return try renderToBitmap(strip, width: 86).rep
        }
    }

    // MARK: - Punto 6: Sondeo en pausa no provoca cambios observables; tiempo aislado durante reproducción

    func testPausedPollingCausesZeroObservableChangesAndTimeIsIsolated() async throws {
        let (store, backend) = try makeSimulatedStore(subdir: "IdlePollingZeroMutations", channelCount: 10)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try make16TrackSongFolder(named: "IdlePollSong")
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Idle")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Reproducir brevemente y luego PAUSAR
        await store.play()
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .playing)

        await store.pause()
        // Completar la rampa de pausa y estabilizar el estado pausado
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .paused)

        final class ObservationFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var _triggered = false
            var triggered: Bool { lock.withLock { _triggered } }
            func mark() { lock.withLock { _triggered = true } }
        }

        // Medir con withObservationTracking que 20 sondeos consecutivos en pausa (incluso mientras el backend sigue
        // ejecutando callbacks de silencio e incrementando totalCallbacks/totalFramesRendered) NO provocan cambios observables.
        let storeMutated = ObservationFlag()
        let positionMutated = ObservationFlag()

        withObservationTracking {
            _ = store.snapshot
            _ = store.engineState
            _ = store.diagnostics
            _ = store.diagnosticsUnderrunCount
            _ = store.diagnosticsDiskReadErrorCount
            _ = store.diagnosticsSampleRate
            _ = store.activeTracks
            _ = store.activeTrackRoutes
            _ = store.masterVolume
            _ = store.deviceConfiguration
            _ = store.cueMusicOverlap
            _ = store.availableDevices
            _ = store.alerts
            _ = store.failedTrackNames
        } onChange: {
            storeMutated.mark()
        }

        withObservationTracking {
            _ = store.playbackPosition.currentFrame
            _ = store.playbackPosition.elapsedSeconds
            _ = store.playbackPosition.remainingSeconds
            _ = store.playbackPosition.displayedElapsedSecond
            _ = store.playbackPosition.displayedRemainingSecond
            _ = store.playbackPosition.musicalFadeGain
            _ = store.playbackPosition.isMusicalFadeActive
            _ = store.playbackPosition.isActivelyPlaying
        } onChange: {
            positionMutated.mark()
        }

        for _ in 0..<20 {
            _ = backend.renderTotalFrames(512, blockSize: 256)
            await store.refreshEnginePoll()
        }

        XCTAssertFalse(storeMutated.triggered, "El sondeo en pausa no debe provocar cambios observables en AppSessionStore")
        XCTAssertFalse(positionMutated.triggered, "El sondeo en pausa no debe provocar cambios observables en PlaybackPositionStore")

        // Verificar también que durante la reproducción, avanzar el tiempo actualiza `playbackPosition`
        // SIN mutar `engineState`, `activeTracks` ni los contadores estructurales de la barra superior.
        await store.play()
        _ = backend.renderTotalFrames(1_024, blockSize: 256)
        await store.refreshEnginePoll()

        let structuralMutatedDuringPlayback = ObservationFlag()
        let positionMutatedDuringPlayback = ObservationFlag()

        withObservationTracking {
            _ = store.engineState
            _ = store.activeTracks
            _ = store.activeTrackRoutes
            _ = store.masterVolume
            _ = store.diagnosticsUnderrunCount
            _ = store.diagnosticsDiskReadErrorCount
            _ = store.diagnosticsSampleRate
        } onChange: {
            structuralMutatedDuringPlayback.mark()
        }

        withObservationTracking {
            _ = store.playbackPosition.currentFrame
        } onChange: {
            positionMutatedDuringPlayback.mark()
        }

        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()

        XCTAssertTrue(positionMutatedDuringPlayback.triggered, "La posición aislada debe actualizarse al reproducir")
        XCTAssertFalse(structuralMutatedDuringPlayback.triggered, "El estado estructural de la ventana no debe mutar al avanzar el tiempo")

        // Verificar que los avisos operativos (p. ej. desconexión) siguen llegando de inmediato sin retraso
        backend.simulateDisconnect()
        try await Task.sleep(for: .milliseconds(60))
        await store.refreshEnginePoll()
        XCTAssertTrue(store.alerts.contains(where: { $0.kind == .deviceDisconnected }))
    }
}
