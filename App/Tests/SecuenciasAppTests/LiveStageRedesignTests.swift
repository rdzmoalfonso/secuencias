import AppKit
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas de disposición superior de transporte, escala tipográfica legible (>= 11 pt),
/// capacidad de 16 canales + maestro a 1440 pt y exportación opcional de capturas PNG.
@MainActor
final class LiveStageRedesignTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("LiveStageRedesignTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func writePCM48kWAV(to url: URL, frameCount: Int = 24_000, frequency: Double = 440.0) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var samples = [Float](repeating: 0, count: frameCount)
        for f in 0..<frameCount {
            samples[f] = 0.25 * Float(sin(2.0 * Double.pi * frequency * Double(f) / 48_000.0))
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
            for i in 961..<2_400 {
                samples[i] = 0.35 * Float(sin(2.0 * Double.pi * 600.0 * Double(i) / 48_000.0))
            }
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

    private func makeSongFolder(named folderName: String, fileNames: [String], frameCount: Int = 24_000) throws -> URL {
        let folder = tempRoot.appendingPathComponent("Src/\(folderName)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (idx, fileName) in fileNames.enumerated() {
            try writePCM48kWAV(
                to: folder.appendingPathComponent(fileName),
                frameCount: frameCount,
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
    private final class LayoutFramesBox {
        var transport: CGRect = .zero
        var master: CGRect = .zero
    }

    private struct LayoutProbeView: View {
        let store: AppSessionStore
        let size: CGSize
        let box: LayoutFramesBox

        var body: some View {
            MainLiveView(
                store: store,
                layoutSizeOverride: size,
                enforceWindowMinimumFrame: false
            )
            .onPreferenceChange(TransportBarFramePreferenceKey.self) { rect in
                if rect != .zero {
                    box.transport = rect
                }
            }
            .onPreferenceChange(MasterStripFramePreferenceKey.self) { rect in
                if rect != .zero {
                    box.master = rect
                }
            }
        }
    }

    private struct MeasuredWindowResult {
        let transportFrame: CGRect
        let masterFrame: CGRect
        let fittingHeight: CGFloat
        let horizontalOverflowScrollViews: Int
    }

    private func measureMainLiveWindow(
        store: AppSessionStore,
        width: CGFloat,
        height: CGFloat
    ) -> MeasuredWindowResult {
        let box = LayoutFramesBox()
        let targetSize = CGSize(width: width, height: height)
        let root = LayoutProbeView(store: store, size: targetSize, box: box)
        let hosting = NSHostingView(rootView: root.preferredColorScheme(.dark))
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = CGRect(origin: .zero, size: targetSize)

        let window = NSWindow(
            contentRect: CGRect(origin: NSPoint(x: -10_000, y: -10_000), size: targetSize),
            styleMask: [.borderless], // una ventana con título se recorta al tamaño de la pantalla
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.setContentSize(targetSize)
        hosting.layoutSubtreeIfNeeded()
        let scrollers = forceLegacyScrollbars(in: hosting)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        let overflowCount = scrollers.filter { sv in
            let docW = sv.documentView?.frame.width ?? 0
            return docW > sv.bounds.width + 1.0
        }.count

        hosting.translatesAutoresizingMaskIntoConstraints = false
        let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
        wConstraint.isActive = true
        hosting.layoutSubtreeIfNeeded()
        let fittingHeight = hosting.fittingSize.height
        wConstraint.isActive = false

        window.orderOut(nil)
        return MeasuredWindowResult(
            transportFrame: box.transport,
            masterFrame: box.master,
            fittingHeight: fittingHeight,
            horizontalOverflowScrollViews: overflowCount
        )
    }

    private func renderMainLivePNG(
        store: AppSessionStore,
        width: CGFloat,
        height: CGFloat,
        outputURL: URL
    ) throws {
        let size = CGSize(width: width, height: height)
        let scale: CGFloat = 2.0
        let rootView = MainLiveView(
            store: store,
            layoutSizeOverride: size,
            enforceWindowMinimumFrame: false
        )
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: rootView)
        hosting.appearance = NSAppearance(named: .darkAqua)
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
        _ = forceLegacyScrollbars(in: hosting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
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
            window.orderOut(nil)
            XCTFail("No se pudo crear NSBitmapImageRep para la captura")
            return
        }
        rep.size = NSSize(width: size.width, height: size.height)
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        window.orderOut(nil)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            XCTFail("No se pudo codificar PNG para \(outputURL.lastPathComponent)")
            return
        }
        try pngData.write(to: outputURL, options: .atomic)
    }

    // MARK: - 1. Ningún tamaño de la escala tipográfica es menor de 11 pt + contraste y etiquetas compactas

    func testTypographyScaleHasNoSizeBelow11PtAndMeetsMinimumsAndContrast() {
        XCTAssertGreaterThanOrEqual(LiveTypography.minimumPointSize, 11.0)
        XCTAssertFalse(LiveTypography.Sizes.allDefinedSizes.isEmpty)

        for size in LiveTypography.Sizes.allDefinedSizes {
            XCTAssertGreaterThanOrEqual(
                size,
                11.0,
                "Ningún tamaño de la escala tipográfica puede ser menor de 11 pt (encontrado: \(size) pt)"
            )
        }

        XCTAssertGreaterThanOrEqual(LiveTypography.Sizes.channelName, 13.0, "El nombre de canal debe ser >= 13 pt")
        XCTAssertGreaterThanOrEqual(LiveTypography.Sizes.channelDB, 12.0, "El valor en dB de cada canal debe ser >= 12 pt")
        XCTAssertGreaterThanOrEqual(LiveTypography.Sizes.muteSolo, 13.0, "Los botones M y S deben ser >= 13 pt")

        XCTAssertGreaterThanOrEqual(LiveTheme.textSecondaryOpacity, 0.82, "textSecondary debe tener opacidad >= 0.82")
        XCTAssertGreaterThanOrEqual(LiveTheme.textMutedOpacity, 0.66, "textMuted debe tener opacidad >= 0.66")

        XCTAssertEqual(LiveMixerView.compactOutputLabel(for: .stereo(leftChannel: 1, rightChannel: 2)), "1–2")
        XCTAssertEqual(LiveMixerView.compactOutputLabel(for: .mono(channel: 3)), "3")
        XCTAssertEqual(LiveMixerView.compactOutputLabel(for: .unassigned), "Sin salida")
    }

    // MARK: - 2. Botones de transporte arriba y posición invariante con 0 o 2 avisos

    func testTransportBarIsAtTopAndDoesNotShiftBetweenZeroAndTwoNotices() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "TransportStability", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let sixteenFiles = [
            "01_Click.wav", "02_Guia.wav", "03_Bateria.wav", "04_Perc.wav",
            "05_Bajo.wav", "06_Loops.wav", "07_Piano.wav", "08_Keys.wav",
            "09_Pad1.wav", "10_Pad2.wav", "11_EG1.wav", "12_EG2.wav",
            "13_AG.wav", "14_BGVS.wav", "15_Strings.wav", "16_FX.wav"
        ]
        let folder = try makeSongFolder(named: "CultoEstabilidad", fileNames: sixteenFiles)
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto 31 Dic")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Confirmar 17 canales en consola (16 importados + Indicaciones).
        XCTAssertEqual(store.consoleTracksIncludingCues.count, 17)

        // A) Estado con 0 avisos
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()
        let noticesZero = store.alerts.count + (store.cueMusicOverlap != nil ? 1 : 0) + (store.pendingSongSwitch != nil ? 1 : 0)
        XCTAssertEqual(noticesZero, 0, "Debe empezar la medición con 0 avisos")

        let zero1440 = measureMainLiveWindow(store: store, width: 1440, height: 790)
        let zero1120 = measureMainLiveWindow(store: store, width: 1120, height: 700)

        // B) Estado con 2 avisos simultáneos (revisión de ruta + superposición Click/Guía con música)
        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))
        let secondDevice = try XCTUnwrap(store.availableDevices.last)
        let firstDevice = try XCTUnwrap(store.availableDevices.first)
        await store.selectOutputDevice(uid: secondDevice.uid)
        await store.selectOutputDevice(uid: firstDevice.uid)
        await store.setTrackOutput(.mono(channel: 1), for: pianoTrack.id)
        await store.refreshEnginePoll()

        let noticesTwo = store.alerts.count + (store.cueMusicOverlap != nil ? 1 : 0) + (store.pendingSongSwitch != nil ? 1 : 0)
        XCTAssertGreaterThanOrEqual(noticesTwo, 2, "Debe haber al menos 2 avisos visibles para la comparación")

        let two1440 = measureMainLiveWindow(store: store, width: 1440, height: 790)
        let two1120 = measureMainLiveWindow(store: store, width: 1120, height: 700)

        // Verificar en Modo en vivo con 2 avisos
        await store.setLiveMode(true)
        let live1440 = measureMainLiveWindow(store: store, width: 1440, height: 790)
        let live1120 = measureMainLiveWindow(store: store, width: 1120, height: 700)

        for (label, z, t, l, w, h) in [
            ("1440x790", zero1440, two1440, live1440, CGFloat(1440), CGFloat(790)),
            ("1120x700", zero1120, two1120, live1120, CGFloat(1120), CGFloat(700))
        ] {
            XCTAssertNotEqual(z.transportFrame, .zero, "[\(label)] Debe reportarse el marco de la franja de transporte (0 avisos)")
            XCTAssertNotEqual(t.transportFrame, .zero, "[\(label)] Debe reportarse el marco de la franja de transporte (2 avisos)")

            // Los botones deben estar en la parte superior, dentro de topStatusBar y por encima de la consola.
            XCTAssertLessThanOrEqual(z.transportFrame.maxY, 48.0, "[\(label)] El transporte debe estar en la parte superior de la ventana")
            XCTAssertLessThan(z.transportFrame.maxY, z.masterFrame.minY, "[\(label)] El transporte debe estar por encima de la consola")
            XCTAssertGreaterThanOrEqual(z.transportFrame.minX, 0, "[\(label)] El transporte no debe salirse por la izquierda")
            XCTAssertLessThanOrEqual(z.transportFrame.width, 260.0, "[\(label)] Los botones de transporte deben ser compactos")
            XCTAssertLessThan(z.transportFrame.maxX, w * 0.5, "[\(label)] El transporte deja libre la zona de estado")

            // Posición y tamaño idénticos con 0 o 2 avisos.
            XCTAssertEqual(t.transportFrame.minY, z.transportFrame.minY, accuracy: 0.5, "[\(label)] Los botones no deben moverse verticalmente al aparecer avisos")
            XCTAssertEqual(t.transportFrame.maxY, z.transportFrame.maxY, accuracy: 0.5, "[\(label)] El alto de los botones no debe cambiar al aparecer avisos")
            XCTAssertEqual(t.transportFrame.minX, z.transportFrame.minX, accuracy: 0.5, "[\(label)] La posición X no debe cambiar")
            XCTAssertEqual(t.transportFrame.width, z.transportFrame.width, accuracy: 0.5, "[\(label)] El ancho no debe cambiar")

            // Sin recortes en ningún escenario (0 avisos, 2 avisos, Modo en vivo).
            XCTAssertLessThanOrEqual(z.fittingHeight, h, "[\(label)] 0 avisos debe caber en \(h) pt")
            XCTAssertLessThanOrEqual(t.fittingHeight, h, "[\(label)] 2 avisos en edición debe caber en \(h) pt")
            XCTAssertLessThanOrEqual(l.fittingHeight, h, "[\(label)] 2 avisos en Modo en vivo debe caber en \(h) pt")
            XCTAssertEqual(l.transportFrame.minY, z.transportFrame.minY, accuracy: 1.0, "[\(label)] En Modo en vivo la franja superior permanece fija")
        }
    }

    // MARK: - 3. Caben 17 canales (con Grupo de Dirección) y maestro a 1440 pt sin desplazamiento horizontal

    func testSeventeenChannelsAndMasterFitAt1440WithoutHorizontalScroll() async throws {
        _ = NSApplication.shared

        // A) Verificación de métricas adaptativas de ancho de canal (74..96 pt) incluyendo separación de 8 pt tras Grupo de Dirección
        let metrics1440Zero = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 0)
        let metrics1440Two = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 2)
        let metrics1120 = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 700, noticeCount: 0)

        for metrics in [metrics1440Zero, metrics1440Two] {
            XCTAssertTrue(
                metrics.fitsAllTracksWithoutHorizontalScroll(trackCount: 16, hasDirectionGroupSeparator: true),
                "A 1440 pt deben caber 16 canales y el maestro sin desplazamiento horizontal"
            )
            XCTAssertTrue(
                metrics.fitsAllTracksWithoutHorizontalScroll(trackCount: 17, hasDirectionGroupSeparator: true),
                "A 1440 pt deben caber 17 canales (incluyendo la separación del Grupo de Dirección) y el maestro sin desplazamiento horizontal"
            )
            let w17 = metrics.trackStripWidth(forTrackCount: 17, hasDirectionGroupSeparator: true)
            XCTAssertGreaterThanOrEqual(w17, LiveLayoutMetrics.minTrackStripWidth)
            XCTAssertLessThanOrEqual(w17, LiveLayoutMetrics.maxTrackStripWidth)

            // Con menos pistas los canales se reparten todo el ancho, sin hueco antes del maestro.
            XCTAssertGreaterThan(metrics.trackStripWidth(forTrackCount: 8), LiveLayoutMetrics.maxTrackStripWidth)
            XCTAssertLessThan(metrics.remainingGapBeforeMaster(forTrackCount: 8), 1)
            // Con 18+ pistas nunca baja del mínimo y requiere desplazamiento horizontal.
            XCTAssertEqual(metrics.trackStripWidth(forTrackCount: 18, hasDirectionGroupSeparator: true), LiveLayoutMetrics.minTrackStripWidth)
            XCTAssertFalse(metrics.fitsAllTracksWithoutHorizontalScroll(trackCount: 18, hasDirectionGroupSeparator: true))
        }

        // En ventanas angostas (1120 pt) sigue el desplazamiento horizontal con 17 canales.
        XCTAssertFalse(metrics1120.fitsAllTracksWithoutHorizontalScroll(trackCount: 17, hasDirectionGroupSeparator: true))

        // B) Verificación real en NSHostingView a 1440×790 con 17 canales en consola (16 pistas + Indicaciones) + Maestro
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "Fit17At1440", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let sixteenFiles = [
            "Guide.wav", "Click Track.wav", "Drums (Live) Q.wav", "Perc.wav",
            "Bass.wav", "Synth Bass.wav", "Piano.wav", "Keys 1.wav",
            "Organ.wav", "Pad Warm.wav", "EG Group.wav", "EG Lead.wav",
            "BGVS 1.wav", "BGVS 2.wav", "Strings.wav", "Synth Fx.wav"
        ]
        let folder = try makeSongFolder(named: "DiecisieteCanales", fileNames: sixteenFiles)
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Domingo")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)
        await store.acknowledgeRoutingReview()
        await store.refreshEnginePoll()

        XCTAssertEqual(store.consoleTracksIncludingCues.count, 17, "16 pistas importadas + Indicaciones = 17 canales en consola")

        let measured1440 = measureMainLiveWindow(store: store, width: 1440, height: 790)
        XCTAssertEqual(
            measured1440.horizontalOverflowScrollViews,
            0,
            "Con 17 canales (incluyendo Grupo de Dirección) y maestro a 1440 pt no debe requerirse desplazamiento horizontal"
        )
        XCTAssertGreaterThanOrEqual(measured1440.masterFrame.width, 84.0)
        XCTAssertLessThanOrEqual(measured1440.masterFrame.maxX, 1440.0)
        XCTAssertLessThanOrEqual(measured1440.fittingHeight, 790.0)

        let measured1120 = measureMainLiveWindow(store: store, width: 1120, height: 700)
        XCTAssertGreaterThan(
            measured1120.horizontalOverflowScrollViews,
            0,
            "A 1120 pt con 17 canales debe mantenerse el desplazamiento horizontal"
        )
        XCTAssertLessThanOrEqual(measured1120.fittingHeight, 700.0)
    }

    // MARK: - 3B. Función pura del Grupo de Dirección (por categoría/identidad, nunca por posición fija)

    func testDirectionGroupPartitionUsesCategoryAndCueIdentityNotFixedPosition() {
        let songID = UUID()
        func makeTrack(name: String, category: TrackCategory, id: UUID = UUID()) -> Track {
            Track(
                id: id,
                name: name,
                originalFileName: "\(name).wav",
                originalFormat: .wav,
                relativeAudioPath: "\(name).wav",
                category: category,
                channelCount: 1,
                frameCount: 48_000
            )
        }

        let piano = makeTrack(name: "Piano", category: .piano)
        let bass = makeTrack(name: "Bajo", category: .bass)
        let guide = makeTrack(name: "Guía", category: .guide)
        let cue = makeTrack(name: CueTrackSupport.displayName, category: .guide, id: CueTrackSupport.trackID(forSongID: songID))
        let click = makeTrack(name: "Click", category: .click)
        let drums = makeTrack(name: "Batería", category: .drums)

        // 1) Mezclados en posiciones arbitrarias: separa por categoría/identidad, preservando orden relativo.
        let mixed = [piano, click, bass, guide, drums, cue]
        let partMixed = ConsoleDirectionGroupPartition.partition(mixed, songID: songID)
        XCTAssertTrue(partMixed.hasDirectionGroup)
        XCTAssertTrue(partMixed.hasSeparatorBetweenGroups)
        XCTAssertEqual(partMixed.directionTracks.map(\.id), [click.id, guide.id, cue.id])
        XCTAssertEqual(partMixed.musicalTracks.map(\.id), [piano.id, bass.id, drums.id])

        // 2) Orden unificado de consola (Guía, Indicaciones, Click, resto).
        let ordered = CueTrackSupport.orderedForConsolePresentation(mixed, songID: songID)
        let partOrdered = ConsoleDirectionGroupPartition.partition(ordered, songID: songID)
        XCTAssertEqual(partOrdered.directionTracks.map(\.id), [guide.id, cue.id, click.id])
        XCTAssertEqual(partOrdered.musicalTracks.map(\.id), [piano.id, bass.id, drums.id])

        // 3) Sin canales de dirección: no se dibuja grupo ni separación.
        let musicOnly = ConsoleDirectionGroupPartition.partition([piano, bass, drums], songID: songID)
        XCTAssertFalse(musicOnly.hasDirectionGroup)
        XCTAssertFalse(musicOnly.hasSeparatorBetweenGroups)
        XCTAssertTrue(musicOnly.directionTracks.isEmpty)
        XCTAssertEqual(musicOnly.musicalTracks.count, 3)

        // 4) Solo canales de dirección (sin musicales): hay grupo, sin separación posterior.
        let dirOnly = ConsoleDirectionGroupPartition.partition([guide, click], songID: songID)
        XCTAssertTrue(dirOnly.hasDirectionGroup)
        XCTAssertFalse(dirOnly.hasSeparatorBetweenGroups)
        XCTAssertEqual(dirOnly.directionTracks.count, 2)
        XCTAssertTrue(dirOnly.musicalTracks.isEmpty)

        // 5) Solo Click + musicales: sí forma grupo y separación.
        let clickOnly = ConsoleDirectionGroupPartition.partition([click, piano], songID: songID)
        XCTAssertTrue(clickOnly.hasDirectionGroup)
        XCTAssertTrue(clickOnly.hasSeparatorBetweenGroups)
        XCTAssertEqual(clickOnly.directionTracks.map(\.id), [click.id])
        XCTAssertEqual(clickOnly.musicalTracks.map(\.id), [piano.id])
    }

    // MARK: - 3C. Función pura de marcas de la regla de tiempo sobre la forma de onda

    func testWaveformTimeRulerTicksShortSong8m17ZeroDurationAndNoOverlaps() {
        let sr = 48_000.0

        func assertNoOverlappingLabels(_ ticks: [WaveformRulerTick], width: CGFloat, context: String) {
            let labeled = ticks.compactMap { tick -> (label: String, rect: CGRect)? in
                guard let label = tick.label, let rect = tick.labelRect else { return nil }
                return (label, rect)
            }
            for item in labeled {
                XCTAssertGreaterThanOrEqual(item.rect.minX, 0, "[\(context)] «\(item.label)» se sale por la izquierda")
                XCTAssertLessThanOrEqual(item.rect.maxX, width, "[\(context)] «\(item.label)» se sale por la derecha")
            }
            for i in 0..<labeled.count {
                for j in (i + 1)..<labeled.count {
                    XCTAssertFalse(
                        labeled[i].rect.intersects(labeled[j].rect),
                        "[\(context)] «\(labeled[i].label)» (\(labeled[i].rect)) se encima con «\(labeled[j].label)» (\(labeled[j].rect))"
                    )
                }
            }
        }

        // 1) Duración 0 (y parámetros inválidos): devuelve vacío sin fallar.
        XCTAssertTrue(WaveformTimeRuler.computeTicks(visibleStartFrame: 0, visibleEndFrame: 0, sampleRate: sr, width: 800).isEmpty)
        XCTAssertTrue(WaveformTimeRuler.computeTicks(visibleStartFrame: 48_000, visibleEndFrame: 48_000, sampleRate: sr, width: 800).isEmpty)
        XCTAssertTrue(WaveformTimeRuler.computeTicks(visibleStartFrame: 96_000, visibleEndFrame: 48_000, sampleRate: sr, width: 800).isEmpty)
        XCTAssertTrue(WaveformTimeRuler.computeTicks(visibleStartFrame: 0, visibleEndFrame: 48_000, sampleRate: 0, width: 800).isEmpty)
        XCTAssertTrue(WaveformTimeRuler.computeTicks(visibleStartFrame: 0, visibleEndFrame: 48_000, sampleRate: sr, width: 0).isEmpty)

        // 2) Canción corta (30 s a 900 pt): empieza en 0:00, marcas finas (p. ej. cada 5 s) y sin solapamientos.
        let shortFrames = Int64(30.0 * sr)
        let shortTicks = WaveformTimeRuler.computeTicks(
            visibleStartFrame: 0,
            visibleEndFrame: shortFrames,
            sampleRate: sr,
            width: 900
        )
        let shortLabels = shortTicks.compactMap(\.label)
        XCTAssertEqual(shortLabels.first, "0:00")
        XCTAssertGreaterThanOrEqual(shortLabels.count, 5, "Una canción corta de 30 s en 900 pt debe mostrar varias marcas")
        XCTAssertTrue(shortTicks.contains(where: { !$0.isMajor }), "Debe incluir marcas menores intermedias")
        assertNoOverlappingLabels(shortTicks, width: 900, context: "Corta 30s @ 900pt")

        // 3) Canción de 8:17 (497 s): marcas de minutos (0:00, 1:00, ..., 8:00) a 1100 pt, y sin encimarse en anchos angostos.
        let song8m17Frames = Int64((8 * 60 + 17) * Int(sr))
        let ticks8m17Wide = WaveformTimeRuler.computeTicks(
            visibleStartFrame: 0,
            visibleEndFrame: song8m17Frames,
            sampleRate: sr,
            width: 1100
        )
        let labels8m17Wide = ticks8m17Wide.compactMap(\.label)
        XCTAssertEqual(labels8m17Wide.first, "0:00")
        XCTAssertTrue(labels8m17Wide.contains("1:00"), "A 1100 pt en una canción de 8:17 debe mostrar marcas cada minuto")
        XCTAssertTrue(labels8m17Wide.contains("8:00"), "Debe mostrar la marca de 8:00 sin recortarse")
        assertNoOverlappingLabels(ticks8m17Wide, width: 1100, context: "8:17 @ 1100pt")

        // 4) Rango parcial simulando zoom futuro (1:00 a 1:30).
        let zoomedTicks = WaveformTimeRuler.computeTicks(
            visibleStartFrame: Int64(60.0 * sr),
            visibleEndFrame: Int64(90.0 * sr),
            sampleRate: sr,
            width: 900
        )
        let zoomedLabels = zoomedTicks.compactMap(\.label)
        XCTAssertEqual(zoomedLabels.first, "1:00")
        XCTAssertTrue(zoomedLabels.contains("1:15"))
        assertNoOverlappingLabels(zoomedTicks, width: 900, context: "Zoom 1:00-1:30 @ 900pt")

        // 5) Matriz de anchos y duraciones: ninguna combinación puede encimar etiquetas ni sacarlas del ancho.
        let durations: [Double] = [5, 18, 30, 185, 497, 3_720]
        let widths: [CGFloat] = [80, 150, 280, 520, 820, 1120]
        for dur in durations {
            for w in widths {
                let ticks = WaveformTimeRuler.computeTicks(
                    visibleStartFrame: 0,
                    visibleEndFrame: Int64(dur * sr),
                    sampleRate: sr,
                    width: w
                )
                XCTAssertFalse(ticks.isEmpty, "Duración \(dur)s a \(w)pt debe generar al menos una marca")
                assertNoOverlappingLabels(ticks, width: w, context: "\(dur)s @ \(Int(w))pt")
            }
        }
    }

    // MARK: - 4. Exportación opcional de capturas PNG cuando existe SECUENCIAS_SNAPSHOT_DIR

    func testExportMainLiveSnapshotsWhenEnvVarIsSet() async throws {
        guard let rawDir = ProcessInfo.processInfo.environment["SECUENCIAS_SNAPSHOT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDir.isEmpty else {
            return
        }

        _ = NSApplication.shared
        let outputDir = URL(fileURLWithPath: rawDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "SnapshotExport", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        // 16 pistas con nombres reales de secuencias en vivo.
        let realTrackFiles = [
            "Bass.wav",
            "BGVS 1.wav",
            "BGVS 2.wav",
            "Click Track.wav",
            "Drums (Live) Q.wav",
            "EG Group.wav",
            "EG Lead.wav",
            "Guide.wav",
            "Keys 1.wav",
            "Organ.wav",
            "Pad Warm.wav",
            "Perc.wav",
            "Piano.wav",
            "Strings High.wav",
            "Synth Bass.wav",
            "Synth Fx.wav"
        ]
        let songFolder1 = try makeSongFolder(named: "Digno Es El Señor", fileNames: realTrackFiles, frameCount: 48_000)
        let songFolder2 = try makeSongFolder(named: "Grande Es Tu Fidelidad", fileNames: ["Guide.wav", "Click Track.wav", "Piano.wav"], frameCount: 48_000)

        await store.importSongFolders([songFolder1, songFolder2], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto 31 de Diciembre")

        let song1 = try XCTUnwrap(store.songs.first(where: { $0.title == "Digno Es El Señor" }))
        let song2 = try XCTUnwrap(store.songs.first(where: { $0.title == "Grande Es Tu Fidelidad" }))
        await store.addSongToActiveSetlist(song1.id)
        await store.addSongToActiveSetlist(song2.id)

        // Agregar indicaciones de ejemplo sobre la forma de onda.
        _ = await store.addCue(atFrame: 0, phrase: .universal(id: "verso"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 24_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()

        // A) Capturas en Modo edición sin avisos
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()

        let snap1440Edit = outputDir.appendingPathComponent("main-live-1440x790-edit-0notices.png")
        let snap1120Edit = outputDir.appendingPathComponent("main-live-1120x700-edit-0notices.png")
        try renderMainLivePNG(store: store, width: 1440, height: 790, outputURL: snap1440Edit)
        try renderMainLivePNG(store: store, width: 1120, height: 700, outputURL: snap1120Edit)

        // B) Capturas en Modo edición con 2 avisos
        if let piano = store.activeTracks.first(where: { $0.category == .piano }),
           let secondDevice = store.availableDevices.last,
           let firstDevice = store.availableDevices.first {
            await store.selectOutputDevice(uid: secondDevice.uid)
            await store.selectOutputDevice(uid: firstDevice.uid)
            await store.setTrackOutput(.mono(channel: 1), for: piano.id)
            await store.refreshEnginePoll()
        }

        let snap1440Notices = outputDir.appendingPathComponent("main-live-1440x790-edit-2notices.png")
        let snap1120Notices = outputDir.appendingPathComponent("main-live-1120x700-edit-2notices.png")
        try renderMainLivePNG(store: store, width: 1440, height: 790, outputURL: snap1440Notices)
        try renderMainLivePNG(store: store, width: 1120, height: 700, outputURL: snap1120Notices)

        // C) Capturas en Modo en vivo sin avisos
        if let piano = store.activeTracks.first(where: { $0.category == .piano }) {
            await store.setTrackOutput(.stereo(leftChannel: 7, rightChannel: 8), for: piano.id)
        }
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.setLiveMode(true)
        await store.refreshEnginePoll()

        let snap1440Live = outputDir.appendingPathComponent("main-live-1440x790-live-0notices.png")
        let snap1120Live = outputDir.appendingPathComponent("main-live-1120x700-live-0notices.png")
        try renderMainLivePNG(store: store, width: 1440, height: 790, outputURL: snap1440Live)
        try renderMainLivePNG(store: store, width: 1120, height: 700, outputURL: snap1120Live)

        for url in [snap1440Edit, snap1120Edit, snap1440Notices, snap1120Notices, snap1440Live, snap1120Live] {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertGreaterThan(size, 1_024, "La captura \(url.lastPathComponent) debe ser un PNG válido no vacío")
        }
    }
}
