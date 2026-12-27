import AppKit
import CoreGraphics
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas del Encargo 3 (Mezclador, Modo en vivo y proporción ajustable):
/// - Reparto dinámico de canales en todo el ancho (sin tope de 96 pt, mínimo 74 pt, sin hueco antes del MAESTRO)
///   para 4, 8, 12, 17, 24 y 40 pistas a 1120, 1280, 1440, 1920 y 2560 pt.
/// - Modo en vivo recupera altura de ganancia, selector de salida y barra de indicaciones para el fader y la onda,
///   y elimina el tope de 216 pt en pantallas grandes.
/// - Separador arrastrable entre onda y mezclador con límites seguros (onda >= mínimo y fader >= 90 pt útiles),
///   persistencia en `@AppStorage` y restablecimiento al valor inicial (~41 % / ~45 %).
/// - Medidores: una pista muda, silenciada por otro Solo o en silencio marca exactamente cero.
/// - Cambio entre Edición y En vivo sin interrumpir reproducción, sin mover posición ni volúmenes, y encaje completo
///   con barras `.legacy` en 1120×700, 1440×790, 1920×1080 y 2560×1440 con 0 y 2 avisos.
@MainActor
final class RedesignMixerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("RedesignMixerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        UserDefaults.standard.removeObject(forKey: LiveLayoutMetrics.waveformSplitRatioStorageKey)
        UserDefaults.standard.removeObject(forKey: SetlistStripView.collapsedStorageKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: LiveLayoutMetrics.waveformSplitRatioStorageKey)
        UserDefaults.standard.removeObject(forKey: SetlistStripView.collapsedStorageKey)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func writePCM48kWAV(
        to url: URL,
        frameCount: Int = 48_000,
        amplitude: Float = 0.25,
        frequency: Double = 440.0
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var samples = [Float](repeating: 0, count: frameCount)
        if amplitude > 0 {
            for f in 0..<frameCount {
                samples[f] = amplitude * Float(sin(2.0 * Double.pi * frequency * Double(f) / 48_000.0))
            }
        }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: url)
    }

    private func makeSyntheticUniversalPackDir() throws -> URL {
        let dir = tempRoot.appendingPathComponent("SyntheticPack", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var entries: [UniversalCueEntry] = []
        for preset in UniversalCuePreset.all {
            let frames = 12_000
            var samples = [Float](repeating: 0, count: frames)
            samples[960] = 0.75
            try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: dir.appendingPathComponent(preset.fileName))
            entries.append(
                UniversalCueEntry(
                    id: preset.id,
                    golpeMs: 20.0,
                    nombre: preset.displayName,
                    texto: preset.displayName,
                    archivo: preset.fileName,
                    tipo: preset.kind
                )
            )
        }
        let catalog = UniversalCueCatalog(version: 1, idioma: "es-MX", voz: "Prueba", indicaciones: entries)
        let data = try JSONEncoder().encode(catalog)
        try data.write(to: dir.appendingPathComponent("indicaciones.json"), options: .atomic)
        return dir
    }

    private func makeSongFolder(
        named folderName: String,
        fileSpecs: [(name: String, amplitude: Float)],
        frameCount: Int = 48_000
    ) throws -> URL {
        let folder = tempRoot.appendingPathComponent("Src/\(folderName)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (idx, spec) in fileSpecs.enumerated() {
            try writePCM48kWAV(
                to: folder.appendingPathComponent(spec.name),
                frameCount: frameCount,
                amplitude: spec.amplitude,
                frequency: 220.0 + Double(idx) * 35.0
            )
        }
        return folder
    }

    private func makeSimulatedStore(
        subdir: String,
        channelCount: Int = 18,
        packDir: URL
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
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
        return (store, backend)
    }

    private func forceLegacyScrollbars(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scrollView = view as? NSScrollView {
            scrollView.scrollerStyle = .legacy
            scrollView.autohidesScrollers = false
            scrollView.hasHorizontalScroller = true
            scrollView.tile()
            found.append(scrollView)
        }
        for subview in view.subviews {
            found.append(contentsOf: forceLegacyScrollbars(in: subview))
        }
        return found
    }

    @MainActor
    private final class MasterFrameBox {
        var master: CGRect = .zero
    }

    private struct MainLiveProbeView: View {
        let store: AppSessionStore
        let size: CGSize
        let box: MasterFrameBox

        var body: some View {
            MainLiveView(
                store: store,
                layoutSizeOverride: size,
                enforceWindowMinimumFrame: false
            )
            .onPreferenceChange(MasterStripFramePreferenceKey.self) { rect in
                if rect != .zero {
                    box.master = rect
                }
            }
        }
    }

    private struct MeasuredLayout {
        let masterFrame: CGRect
        let fittingHeight: CGFloat
        let consoleOverflowScrollViews: Int
    }

    private func measureMainLive(
        store: AppSessionStore,
        width: CGFloat,
        height: CGFloat
    ) -> MeasuredLayout {
        let box = MasterFrameBox()
        let size = CGSize(width: width, height: height)
        let root = MainLiveProbeView(store: store, size: size, box: box)
        let hosting = NSHostingView(rootView: root.preferredColorScheme(.dark))
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = CGRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: CGRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
            styleMask: [.borderless], // una ventana con título se recorta al tamaño de la pantalla de la Mac
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        let scrollers = forceLegacyScrollbars(in: hosting)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        let consoleOverflow = scrollers.filter { sv in
            let frameInWindow = sv.convert(sv.bounds, to: hosting)
            let isInConsoleBand = frameInWindow.intersects(
                CGRect(x: 0, y: box.master.minY, width: width, height: max(1, box.master.height))
            )
            let docW = sv.documentView?.frame.width ?? 0
            return isInConsoleBand && docW > sv.bounds.width + 1.0
        }.count

        hosting.translatesAutoresizingMaskIntoConstraints = false
        let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
        wConstraint.isActive = true
        hosting.layoutSubtreeIfNeeded()
        let fittingHeight = hosting.fittingSize.height
        wConstraint.isActive = false

        window.orderOut(nil)
        return MeasuredLayout(
            masterFrame: box.master,
            fittingHeight: fittingHeight,
            consoleOverflowScrollViews: consoleOverflow
        )
    }

    // MARK: - 1. Reparto dinámico en todo el ancho (4, 8, 12, 17, 24, 40 pistas × 1120, 1280, 1440, 1920, 2560 pt)

    func testDynamicChannelDistributionAcrossTrackCountsAndWidthsWithoutGapOr96PtCap() {
        let trackCounts = [4, 8, 12, 17, 24, 40]
        let widths: [CGFloat] = [1120, 1280, 1440, 1920, 2560]

        for width in widths {
            let metrics = LiveLayoutMetrics.compute(availableWidth: width, availableHeight: 900, noticeCount: 0)
            let expectedViewport = width - LiveLayoutMetrics.masterStripWidth - LiveLayoutMetrics.masterSeparatorWidth
            XCTAssertEqual(metrics.consoleTracksViewportWidth, expectedViewport, accuracy: 0.01)

            for hasDirSep in [true, false] {
                for count in trackCounts {
                    let stripWidth = metrics.trackStripWidth(
                        forTrackCount: count,
                        hasDirectionGroupSeparator: hasDirSep
                    )
                    let totalWidth = metrics.totalTracksContentWidth(
                        forTrackCount: count,
                        hasDirectionGroupSeparator: hasDirSep
                    )
                    let gap = metrics.remainingGapBeforeMaster(
                        forTrackCount: count,
                        hasDirectionGroupSeparator: hasDirSep
                    )
                    let fits = metrics.fitsAllTracksWithoutHorizontalScroll(
                        trackCount: count,
                        hasDirectionGroupSeparator: hasDirSep
                    )

                    XCTAssertGreaterThanOrEqual(
                        stripWidth,
                        LiveLayoutMetrics.minTrackStripWidth,
                        "[\(Int(width))pt / \(count) pistas] Ningún canal puede bajar de 74 pt"
                    )

                    let separators = LiveLayoutMetrics.totalTrackSeparatorsWidth(
                        forTrackCount: count,
                        hasDirectionGroupSeparator: hasDirSep
                    )
                    let minRequired = CGFloat(count) * LiveLayoutMetrics.minTrackStripWidth + separators

                    if minRequired <= expectedViewport {
                        XCTAssertTrue(
                            fits,
                            "[\(Int(width))pt / \(count) pistas / dirSep=\(hasDirSep)] Debe caber sin desplazamiento horizontal"
                        )
                        XCTAssertLessThanOrEqual(
                            totalWidth,
                            expectedViewport,
                            "[\(Int(width))pt / \(count) pistas] No debe desbordar el ancho del viewport"
                        )
                        XCTAssertLessThan(
                            gap,
                            1.0,
                            "[\(Int(width))pt / \(count) pistas] No debe quedar hueco vacío antes del MAESTRO (hueco=\(gap) pt)"
                        )
                    } else {
                        XCTAssertFalse(
                            fits,
                            "[\(Int(width))pt / \(count) pistas / dirSep=\(hasDirSep)] Debe activar desplazamiento horizontal"
                        )
                        XCTAssertEqual(
                            stripWidth,
                            LiveLayoutMetrics.minTrackStripWidth,
                            accuracy: 0.01,
                            "[\(Int(width))pt / \(count) pistas] Al exceder el ancho, cada canal conserva 74 pt mínimos"
                        )
                        XCTAssertEqual(gap, 0.0, accuracy: 0.01)
                    }
                }
            }
        }

        // Sin tope de 96 pt: con pocas pistas los canales se reparten todo el ancho.
        let m1440 = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 0)
        XCTAssertGreaterThan(m1440.trackStripWidth(forTrackCount: 4), 300.0)
        XCTAssertGreaterThan(m1440.trackStripWidth(forTrackCount: 8), 160.0)
        XCTAssertGreaterThan(m1440.trackStripWidth(forTrackCount: 12), 105.0)
        // A 1440 pt siguen cabiendo completos 17 canales (con Grupo de Dirección) y el MAESTRO.
        XCTAssertTrue(m1440.fitsAllTracksWithoutHorizontalScroll(trackCount: 17, hasDirectionGroupSeparator: true))
        XCTAssertLessThan(m1440.remainingGapBeforeMaster(forTrackCount: 17, hasDirectionGroupSeparator: true), 1.0)
        XCTAssertFalse(m1440.fitsAllTracksWithoutHorizontalScroll(trackCount: 18, hasDirectionGroupSeparator: true))

        // En 1920 pt caben 24 pistas sin scroll; en 2560 pt caben 24 pistas con holgura y 40 activan scroll.
        let m1920 = LiveLayoutMetrics.compute(availableWidth: 1920, availableHeight: 1080, noticeCount: 0)
        XCTAssertTrue(m1920.fitsAllTracksWithoutHorizontalScroll(trackCount: 24, hasDirectionGroupSeparator: true))
        XCTAssertFalse(m1920.fitsAllTracksWithoutHorizontalScroll(trackCount: 40, hasDirectionGroupSeparator: true))

        let m2560 = LiveLayoutMetrics.compute(availableWidth: 2560, availableHeight: 1440, noticeCount: 0)
        XCTAssertTrue(m2560.fitsAllTracksWithoutHorizontalScroll(trackCount: 24, hasDirectionGroupSeparator: true))
        XCTAssertGreaterThan(m2560.trackStripWidth(forTrackCount: 24, hasDirectionGroupSeparator: true), 100.0)
        XCTAssertFalse(m2560.fitsAllTracksWithoutHorizontalScroll(trackCount: 40, hasDirectionGroupSeparator: true))

        // Los botones M/S y selector de salida tienen ancho máximo acotado para no estirarse con 4 pistas.
        XCTAssertLessThanOrEqual(LiveLayoutMetrics.maxChannelControlsWidth, 84.0)
        XCTAssertLessThanOrEqual(LiveLayoutMetrics.maxChannelOutputWidth, 96.0)
    }

    // MARK: - 2. Modo En vivo amplía el fader y elimina el tope de 216 pt en pantallas grandes

    func testLiveModeReclaimsHeightForFaderAndRemoves216PtFaderCap() {
        let sizes: [(w: CGFloat, h: CGFloat)] = [
            (1120, 700),
            (1280, 720),
            (1440, 790),
            (1440, 900),
            (1920, 1080),
            (2048, 1152),
            (2560, 1440),
            (3840, 2160)
        ]

        for size in sizes {
            for notices in [0, 2] {
                let edit = LiveLayoutMetrics.compute(
                    availableWidth: size.w,
                    availableHeight: size.h,
                    noticeCount: notices,
                    isLiveMode: false
                )
                let live = LiveLayoutMetrics.compute(
                    availableWidth: size.w,
                    availableHeight: size.h,
                    noticeCount: notices,
                    isLiveMode: true
                )

                XCTAssertFalse(edit.isLiveMode)
                XCTAssertTrue(live.isLiveMode)

                // Nunca se recorta ni la onda ni el recorrido mínimo del fader (90 pt).
                XCTAssertGreaterThanOrEqual(edit.faderUsableTravel, 90.0, "[\(Int(size.w))x\(Int(size.h)) edit \(notices)n]")
                XCTAssertGreaterThanOrEqual(live.faderUsableTravel, 90.0, "[\(Int(size.w))x\(Int(size.h)) live \(notices)n]")
                XCTAssertGreaterThanOrEqual(edit.waveformHeight, LiveLayoutMetrics.minimumWaveformHeight)
                XCTAssertGreaterThanOrEqual(live.waveformHeight, LiveLayoutMetrics.minimumWaveformHeight)

                // En Modo en vivo, ocultar ganancia y selector de salida entrega al menos ~55 pt extra directos al fader.
                XCTAssertGreaterThanOrEqual(
                    live.faderHeight - edit.faderHeight,
                    55.0,
                    "[\(Int(size.w))x\(Int(size.h)) \(notices)n] Modo en vivo debe pasar al fader el alto liberado por ganancia y salida"
                )
                // Y ocultar la barra de acciones de indicaciones da más altura a la forma de onda.
                XCTAssertGreaterThan(
                    live.waveformHeight,
                    edit.waveformHeight,
                    "[\(Int(size.w))x\(Int(size.h)) \(notices)n] Modo en vivo debe aprovechar el alto liberado de la barra de indicaciones"
                )
            }
        }

        // En pantallas grandes (1080p, 1440p, 4K) el fader supera holgadamente el antiguo tope de 216 pt.
        let m1080Edit = LiveLayoutMetrics.compute(availableWidth: 1920, availableHeight: 1080, noticeCount: 0, isLiveMode: false)
        let m1080Live = LiveLayoutMetrics.compute(availableWidth: 1920, availableHeight: 1080, noticeCount: 0, isLiveMode: true)
        let m1440pLive = LiveLayoutMetrics.compute(availableWidth: 2560, availableHeight: 1440, noticeCount: 0, isLiveMode: true)
        let m4KLive = LiveLayoutMetrics.compute(availableWidth: 3840, availableHeight: 2160, noticeCount: 0, isLiveMode: true)

        XCTAssertGreaterThan(m1080Edit.faderHeight, 260.0)
        XCTAssertGreaterThan(m1080Live.faderHeight, 340.0)
        XCTAssertGreaterThan(m1440pLive.faderHeight, 500.0)
        XCTAssertGreaterThan(m4KLive.faderHeight, 850.0)
        XCTAssertGreaterThan(m4KLive.faderHeight, m1440pLive.faderHeight)
        XCTAssertGreaterThan(m1440pLive.faderHeight, m1080Live.faderHeight)
    }

    // MARK: - 3. Separador arrastrable: límites seguros, ajuste incremental y restablecimiento (~41 % / ~45 %)

    func testDraggableSplitRatioClampingAdjustmentAndDefaultProportion() {
        // Proporción inicial cercana a 41 % onda / 45 % mezclador (41 / (41 + 45) ≈ 0.477).
        XCTAssertEqual(LiveLayoutMetrics.defaultWaveformSplitRatio, 41.0 / 86.0, accuracy: 0.001)

        // Llamada heredada con 3 argumentos mantiene compatibilidad sin cambios.
        let legacyCall = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 0)
        XCTAssertFalse(legacyCall.isLiveMode)
        XCTAssertEqual(legacyCall.waveformSplitRatio, LiveLayoutMetrics.defaultWaveformSplitRatio, accuracy: 0.01)

        let heights: [CGFloat] = [700, 790, 900, 1080, 1440]
        let extremeRatios: [Double] = [-10.0, 0.0, 0.05, 0.25, 0.50, 0.75, 0.95, 2.0, .nan, .infinity]

        for h in heights {
            for isLive in [false, true] {
                for notices in [0, 2] {
                    for ratio in extremeRatios {
                        let m = LiveLayoutMetrics.compute(
                            availableWidth: 1440,
                            availableHeight: h,
                            noticeCount: notices,
                            waveformSplitRatio: ratio,
                            isLiveMode: isLive
                        )
                        XCTAssertGreaterThanOrEqual(m.waveformSplitRatio, m.minWaveformSplitRatio - 1e-9)
                        XCTAssertLessThanOrEqual(m.waveformSplitRatio, m.maxWaveformSplitRatio + 1e-9)
                        XCTAssertGreaterThanOrEqual(
                            m.faderUsableTravel,
                            90.0,
                            "[\(Int(h))pt live=\(isLive) ratio=\(ratio)] El arrastre jamás puede recortar el fader por debajo de 90 pt"
                        )
                        XCTAssertGreaterThanOrEqual(
                            m.waveformHeight,
                            LiveLayoutMetrics.minimumWaveformHeight,
                            "[\(Int(h))pt live=\(isLive) ratio=\(ratio)] El arrastre jamás puede recortar la forma de onda por debajo de su mínimo"
                        )
                    }
                }
            }
        }

        // Arrastre incremental: bajar el separador (+delta) agranda onda y achica fader; subir (-delta) agranda fader.
        let base = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 900, noticeCount: 0, isLiveMode: true)
        let ratioDown = base.adjustedSplitRatio(from: base.waveformSplitRatio, verticalDelta: 80)
        let ratioUp = base.adjustedSplitRatio(from: base.waveformSplitRatio, verticalDelta: -80)
        XCTAssertGreaterThan(ratioDown, base.waveformSplitRatio)
        XCTAssertLessThan(ratioUp, base.waveformSplitRatio)

        let movedDown = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 900, noticeCount: 0, waveformSplitRatio: ratioDown, isLiveMode: true)
        let movedUp = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 900, noticeCount: 0, waveformSplitRatio: ratioUp, isLiveMode: true)

        XCTAssertGreaterThan(movedDown.waveformHeight, base.waveformHeight)
        XCTAssertLessThan(movedDown.faderHeight, base.faderHeight)
        XCTAssertLessThan(movedUp.waveformHeight, base.waveformHeight)
        XCTAssertGreaterThan(movedUp.faderHeight, base.faderHeight)

        // Arrastrar exageradamente más allá de los bordes queda acotado a [minWaveformSplitRatio, maxWaveformSplitRatio].
        XCTAssertEqual(base.adjustedSplitRatio(from: base.waveformSplitRatio, verticalDelta: 5_000), base.maxWaveformSplitRatio, accuracy: 1e-9)
        XCTAssertEqual(base.adjustedSplitRatio(from: base.waveformSplitRatio, verticalDelta: -5_000), base.minWaveformSplitRatio, accuracy: 1e-9)
    }

    // MARK: - 4. Medidores: pista muda, silenciada por otro Solo o en silencio marca exactamente cero

    func testMutedAndSilentTracksReportZeroMeterPeak() async throws {
        // A) Lógica pura de nivel efectivo mostrado por el medidor.
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: 0.75, isMuted: false, isSilencedByOtherSolo: false), 0.75, accuracy: 1e-6)
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: 0.75, isMuted: true, isSilencedByOtherSolo: false), 0.0, accuracy: 1e-6)
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: 0.75, isMuted: false, isSilencedByOtherSolo: true), 0.0, accuracy: 1e-6)
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: 0.0, isMuted: false, isSilencedByOtherSolo: false), 0.0, accuracy: 1e-6)
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: 0.0002, isMuted: false, isSilencedByOtherSolo: false), 0.0, accuracy: 1e-6)
        XCTAssertEqual(LiveMixerView.effectiveMeterPeak(rawPeak: .nan, isMuted: false, isSilencedByOtherSolo: false), 0.0, accuracy: 1e-6)

        // B) Verificación integrada con motor real y ConsoleMeterStore: pista silenciosa y pista muda marcan cero.
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, backend) = try makeSimulatedStore(subdir: "SilentAndMutedMeters", channelCount: 10, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try makeSongFolder(
            named: "MedidoresReales",
            fileSpecs: [
                ("01_Click.wav", 0.50),
                ("02_Piano.wav", 0.45),
                ("03_PadSilencio.wav", 0.0)
            ]
        )
        await store.importSongFolders([folder], addToActiveSetlist: true)
        let song = try XCTUnwrap(store.currentSong)
        let click = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "01_Click.wav" }))
        let piano = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "02_Piano.wav" }))
        let silentPad = try XCTUnwrap(song.tracks.first(where: { $0.originalFileName == "03_PadSilencio.wav" }))

        await store.setTrackMuted(true, trackID: piano.id)

        let meterStore = ConsoleMeterStore()
        meterStore.start(with: store.engineController)
        defer { meterStore.stop() }

        await store.play()
        _ = backend.renderTotalFrames(4_096, blockSize: 256)
        meterStore.applySnapshot(store.engineController.consumeMeters())

        let clickIdx = store.engineTrackIndex(for: click.id)
        let pianoIdx = store.engineTrackIndex(for: piano.id)
        let padIdx = store.engineTrackIndex(for: silentPad.id)

        XCTAssertGreaterThan(meterStore.level(forTrackIndex: clickIdx), 0.1, "La pista activa debe reportar señal real")
        XCTAssertEqual(meterStore.level(forTrackIndex: pianoIdx), 0.0, accuracy: 1e-5, "La pista silenciada (Mute) debe marcar cero")
        XCTAssertEqual(meterStore.level(forTrackIndex: padIdx), 0.0, accuracy: 1e-5, "La pista en silencio debe marcar cero")
        XCTAssertGreaterThan(meterStore.masterLevel, 0.1, "El maestro único debe reportar señal real")
    }

    // MARK: - 5. Cambio de modo sin tocar reproducción, posición ni volúmenes + encaje real en múltiples resoluciones

    func testModeSwitchPreservesPlaybackAndVolumesAndLayoutFitsAcrossWindowSizes() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, backend) = try makeSimulatedStore(subdir: "ModeSwitchAndLayout", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let seventeenMinusCue = [
            "Guide.wav", "Click Track.wav", "Drums.wav", "Perc.wav",
            "Bass.wav", "Synth Bass.wav", "Piano.wav", "Keys 1.wav",
            "Keys 2.wav", "Organ.wav", "EG 1.wav", "EG Group.wav",
            "BGVS 1.wav", "BGVS 2.wav", "Synth Fx.wav", "Strings.wav"
        ].map { ($0, Float(0.25)) }

        let folder17 = try makeSongFolder(named: "Diecisiete", fileSpecs: seventeenMinusCue, frameCount: 96_000)
        let folder4 = try makeSongFolder(
            named: "CuatroPistas",
            fileSpecs: [("Guide.wav", 0.25), ("Click.wav", 0.25), ("Piano.wav", 0.25)],
            frameCount: 48_000
        )

        await store.importSongFolders([folder17, folder4], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto 31 Dic")
        let song17 = try XCTUnwrap(store.songs.first(where: { $0.title == "Diecisiete" }))
        let song4 = try XCTUnwrap(store.songs.first(where: { $0.title == "CuatroPistas" }))
        await store.addSongToActiveSetlist(song17.id)
        await store.addSongToActiveSetlist(song4.id)

        _ = await store.addCue(atFrame: 0, phrase: .universal(id: "verso"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 24_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()

        XCTAssertEqual(store.consoleTracksIncludingCues.count, 17)

        // Ajustar volúmenes y comenzar reproducción.
        let piano = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))
        let bass = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .bass }))
        store.setTrackVolume(0.65, trackID: piano.id)
        store.setTrackGainDB(2.5, trackID: piano.id)
        await store.setTrackMuted(true, trackID: bass.id)
        await store.setMasterVolumeImmediately(0.82)

        await store.play()
        _ = backend.renderTotalFrames(8_192, blockSize: 256)
        await store.refreshEnginePoll()

        let frameBeforeSwitch = store.playbackPosition.currentFrame
        XCTAssertEqual(store.engineState.transportState, .playing)
        XCTAssertGreaterThan(frameBeforeSwitch, 0)

        // Cambiar a Modo en vivo y regresar a Edición en plena reproducción: nada del audio puede alterarse.
        await store.setLiveMode(true)
        await store.refreshEnginePoll()
        XCTAssertTrue(store.isLiveModeActive)
        XCTAssertEqual(store.engineState.transportState, .playing, "Pasar a Modo en vivo no debe detener la reproducción")
        XCTAssertGreaterThanOrEqual(store.playbackPosition.currentFrame, frameBeforeSwitch, "La posición no debe retroceder ni reiniciarse")
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == piano.id })?.volume ?? 0, 0.65, accuracy: 0.001)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == piano.id })?.gainDB ?? 0, 2.5, accuracy: 0.001)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == bass.id })?.isMuted, true)
        XCTAssertEqual(store.masterVolume, 0.82, accuracy: 0.001)

        await store.setLiveMode(false)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.isLiveModeActive)
        XCTAssertEqual(store.engineState.transportState, .playing, "Volver a Edición no debe detener la reproducción")
        XCTAssertGreaterThanOrEqual(store.playbackPosition.currentFrame, frameBeforeSwitch)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == piano.id })?.volume ?? 0, 0.65, accuracy: 0.001)
        XCTAssertEqual(store.activeTracks.first(where: { $0.id == piano.id })?.gainDB ?? 0, 2.5, accuracy: 0.001)
        XCTAssertEqual(store.masterVolume, 0.82, accuracy: 0.001)

        await store.pause()
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        await store.refreshEnginePoll()

        // Medición real en NSHostingView con barras `.legacy` en 1120×700, 1440×790, 1920×1080 y 2560×1440.
        let testResolutions: [(w: CGFloat, h: CGFloat, expectOverflowFor17: Bool)] = [
            (1120, 700, true),
            (1440, 790, false),
            (1920, 1080, false),
            (2560, 1440, false)
        ]

        for isLive in [false, true] {
            await store.setLiveMode(isLive)
            for res in testResolutions {
                let measured = measureMainLive(store: store, width: res.w, height: res.h)
                XCTAssertLessThanOrEqual(
                    measured.fittingHeight,
                    res.h,
                    "[\(Int(res.w))x\(Int(res.h)) live=\(isLive)] Debe caber sin recortes verticales"
                )
                XCTAssertGreaterThanOrEqual(measured.masterFrame.width, 84.0)
                XCTAssertLessThanOrEqual(measured.masterFrame.maxX, res.w)
                if res.expectOverflowFor17 {
                    XCTAssertGreaterThan(measured.consoleOverflowScrollViews, 0, "[\(Int(res.w))pt] 17 pistas requieren scroll horizontal")
                } else {
                    XCTAssertEqual(measured.consoleOverflowScrollViews, 0, "[\(Int(res.w))pt] 17 pistas deben caber sin scroll horizontal")
                }
            }
        }

        // Probar con proporción personalizada persistida en UserDefaults (arrastre guardado) y con 2 avisos.
        UserDefaults.standard.set(0.32, forKey: LiveLayoutMetrics.waveformSplitRatioStorageKey)
        await store.setLiveMode(false)
        await store.setTrackOutput(.mono(channel: 1), for: piano.id)
        if let secondDevice = store.availableDevices.last, let firstDevice = store.availableDevices.first {
            await store.selectOutputDevice(uid: secondDevice.uid)
            await store.selectOutputDevice(uid: firstDevice.uid)
            await store.setTrackOutput(.mono(channel: 1), for: piano.id)
        }
        await store.refreshEnginePoll()

        let customSplit1120 = measureMainLive(store: store, width: 1120, height: 700)
        let customSplit1440 = measureMainLive(store: store, width: 1440, height: 790)
        XCTAssertLessThanOrEqual(customSplit1120.fittingHeight, 700.0, "Con proporción personalizada y 2 avisos debe caber en 1120×700")
        XCTAssertLessThanOrEqual(customSplit1440.fittingHeight, 790.0, "Con proporción personalizada y 2 avisos debe caber en 1440×790")

        // Probar canción con 4 canales (3 pistas + Indicaciones) en 1440×790 y 2560×1440: sin scroll y encajando completo.
        UserDefaults.standard.set(LiveLayoutMetrics.defaultWaveformSplitRatio, forKey: LiveLayoutMetrics.waveformSplitRatioStorageKey)
        let secondItem = try XCTUnwrap(store.activeSetlist?.items.last)
        await store.requestSelectSetlistItem(secondItem.id)
        for _ in 0..<50 where store.currentSetlistItemID != secondItem.id || store.isBusyLoadingSong {
            try await Task.sleep(nanoseconds: 50_000_000)
            await store.refreshEnginePoll()
        }
        await store.refreshEnginePoll()
        XCTAssertEqual(store.consoleTracksIncludingCues.count, 4)

        let four1440 = measureMainLive(store: store, width: 1440, height: 790)
        let four2560 = measureMainLive(store: store, width: 2560, height: 1440)
        XCTAssertEqual(four1440.consoleOverflowScrollViews, 0)
        XCTAssertEqual(four2560.consoleOverflowScrollViews, 0)
        XCTAssertLessThanOrEqual(four1440.fittingHeight, 790.0)
        XCTAssertLessThanOrEqual(four2560.fittingHeight, 1440.0)
    }
}
