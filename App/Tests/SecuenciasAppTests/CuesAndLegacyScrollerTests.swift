import AppKit
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas de Entrega 3C en la aplicación macOS:
/// - Punto F: `LiveLayoutMetrics` y `MainLiveView` con `NSScroller.Style.legacy` (barras fijas de ratón),
///   17 canales (16 pistas + canal «Indicaciones»), con 2 avisos y sin avisos, a 1440×790 y 1120×700.
/// - Punto A1 / D3: editar indicaciones mientras suena NO interrumpe el audio, muestra
///   «Se aplicará al pausar o detener» y aplica la pista nueva al pausar o detener; deshacer/rehacer;
///   bloqueo en Modo en vivo con explicación.
/// - Punto C3 / E / D4: aviso antes de entrar al Modo en vivo si hay «Falta grabar» sin impedirlo,
///   indicación actual y siguiente en vivo con compases/segundos, y canal «Indicaciones» en consola.
@MainActor
final class CuesAndLegacyScrollerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("CuesAppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    private func writePCM48kWAV(to url: URL, channels: Int = 1, frameCount: Int = 24_000) throws {
        var samples = [Float](repeating: 0, count: frameCount)
        for f in 0..<frameCount {
            samples[f] = 0.25 * Float(sin(2.0 * Double.pi * 440.0 * Double(f) / 48_000.0))
        }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: url)
    }

    private func makeSyntheticUniversalPackDir() throws -> URL {
        let dir = tempRoot.appendingPathComponent("SyntheticPack", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var entries: [UniversalCueEntry] = []
        for preset in UniversalCuePreset.all {
            let frames = 12_000 // 250 ms
            var samples = [Float](repeating: 0, count: frames)
            samples[960] = 0.8 // golpe_ms = 20 ms
            for i in 961..<2400 {
                samples[i] = 0.4 * Float(sin(2.0 * Double.pi * 600.0 * Double(i) / 48_000.0))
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

    private func make16TrackSongFolder(named name: String, frameCount: Int = 24_000) throws -> URL {
        let folder = tempRoot.appendingPathComponent("Src/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let trackNames = [
            "01_Click.wav", "02_Guia.wav", "03_Bateria.wav", "04_Perc.wav",
            "05_Bajo.wav", "06_Loops.wav", "07_Piano.wav", "08_Keys.wav",
            "09_Pad1.wav", "10_Pad2.wav", "11_EG1.wav", "12_EG2.wav",
            "13_AG.wav", "14_BGVS.wav", "15_Strings.wav", "16_FX.wav"
        ]
        for file in trackNames {
            try writePCM48kWAV(to: folder.appendingPathComponent(file), channels: 1, frameCount: frameCount)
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

    /// Recorre todos los `NSScrollView` de una jerarquía AppKit y fuerza `NSScroller.Style.legacy` (barra fija de ratón).
    private func forceLegacyScrollbars(in view: NSView) -> Int {
        var count = 0
        if let scrollView = view as? NSScrollView {
            scrollView.scrollerStyle = .legacy
            scrollView.autohidesScrollers = false
            scrollView.hasHorizontalScroller = true
            scrollView.tile()
            count += 1
        }
        for subview in view.subviews {
            count += forceLegacyScrollbars(in: subview)
        }
        return count
    }

    // MARK: - Punto F: Layout con NSScroller.Style.legacy, 17 canales (incl. Indicaciones), 2 avisos y sin avisos, 1440×790 y 1120×700

    func testF_MainLiveViewFitsWithLegacyScrollers17ChannelsIncludingIndicacionesAt1440x790And1120x700() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "LegacyScroller17Ch", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try make16TrackSongFolder(named: "Culto16MasIndicaciones")
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Domingo")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Agregar una indicación para probar también marcadores y barra en vivo.
        _ = await store.addCue(atFrame: 12_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()

        // Confirmar 17 canales en la consola (16 importadas + «Indicaciones»).
        XCTAssertEqual(store.consoleTracksIncludingCues.count, 17, "Deben mostrarse los 17 canales incluyendo Indicaciones")
        XCTAssertTrue(store.consoleTracksIncludingCues.contains(where: { $0.name == CueTrackSupport.displayName }))

        func measureWithLegacyScrollers(width: CGFloat, targetHeight: CGFloat) -> (fittingHeight: CGFloat, scrollerCount: Int) {
            let view = MainLiveView(
                store: store,
                layoutSizeOverride: CGSize(width: width, height: targetHeight),
                enforceWindowMinimumFrame: false
            )
            let hosting = NSHostingView(rootView: view)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
            wConstraint.isActive = true
            hosting.layoutSubtreeIfNeeded()
            let scrollers = forceLegacyScrollbars(in: hosting)
            hosting.layoutSubtreeIfNeeded()
            let size = hosting.fittingSize
            wConstraint.isActive = false
            return (size.height, scrollers)
        }

        // 1) Con 2 avisos simultáneos (revisión de ruta + superposición Click/Guía con música)
        let pianoTrack = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))
        await store.setTrackOutput(.mono(channel: 1), for: pianoTrack.id)
        await store.refreshEnginePoll()
        if store.alerts.isEmpty {
            let second = try XCTUnwrap(store.availableDevices.last)
            let first = try XCTUnwrap(store.availableDevices.first)
            await store.selectOutputDevice(uid: second.uid)
            await store.selectOutputDevice(uid: first.uid)
            await store.setTrackOutput(.mono(channel: 1), for: pianoTrack.id)
            await store.refreshEnginePoll()
        }
        let twoNoticesCount = store.alerts.count + (store.cueMusicOverlap != nil ? 1 : 0) + (store.pendingSongSwitch != nil ? 1 : 0)
        XCTAssertGreaterThanOrEqual(twoNoticesCount, 2)

        let res1440Two = measureWithLegacyScrollers(width: 1440, targetHeight: 790)
        let res1120Two = measureWithLegacyScrollers(width: 1120, targetHeight: 700)
        print("LEGACY_SCROLLER_2_NOTICES | 1440x790=\(res1440Two.fittingHeight) pt | 1120x700=\(res1120Two.fittingHeight) pt | scrollers=\(res1440Two.scrollerCount)")

        XCTAssertGreaterThan(res1440Two.scrollerCount, 0, "Debe haber al menos un NSScrollView forzado a .legacy")
        XCTAssertLessThanOrEqual(res1440Two.fittingHeight, 790.0, "Con NSScroller.Style.legacy, 17 canales y 2 avisos debe caber en 1440×790")
        XCTAssertLessThanOrEqual(res1120Two.fittingHeight, 700.0, "Con NSScroller.Style.legacy, 17 canales y 2 avisos debe caber en 1120×700")

        // 2) Sin avisos (0 avisos)
        await store.setTrackOutput(.stereo(leftChannel: 7, rightChannel: 8), for: pianoTrack.id)
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()

        let res1440Zero = measureWithLegacyScrollers(width: 1440, targetHeight: 790)
        let res1120Zero = measureWithLegacyScrollers(width: 1120, targetHeight: 700)
        print("LEGACY_SCROLLER_0_NOTICES | 1440x790=\(res1440Zero.fittingHeight) pt | 1120x700=\(res1120Zero.fittingHeight) pt")

        XCTAssertLessThanOrEqual(res1440Zero.fittingHeight, 790.0, "Sin avisos con NSScroller.Style.legacy y 17 canales debe caber en 1440×790")
        XCTAssertLessThanOrEqual(res1120Zero.fittingHeight, 700.0, "Sin avisos con NSScroller.Style.legacy y 17 canales debe caber en 1120×700")

        // Verificar que la reserva de barra legacy está aplicada y el fader mantiene >= 90 pt de recorrido útil
        let m1120 = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 700, noticeCount: 2)
        XCTAssertGreaterThanOrEqual(m1120.consoleScrollerAllowance, 15.0)
        XCTAssertGreaterThanOrEqual(m1120.faderUsableTravel, 90.0)
    }

    // MARK: - Dar por enterado el aviso de salidas compartidas

    func testAcknowledgedOverlapStaysClosedUntilRoutesChange() async throws {
        let (store, _) = try makeSimulatedStore(subdir: "Enterado", channelCount: 10, packDir: try makeSyntheticUniversalPackDir())
        defer { store.stopPollingAndShutdown() }
        await store.startSession()
        await store.importSongFolders([try make16TrackSongFolder(named: "Enterado")], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first).id)
        let piano = try XCTUnwrap(store.activeTracks.first { $0.category == .piano })
        let original = store.outputAssignment(for: piano)

        await store.setTrackOutput(.mono(channel: 1), for: piano.id)
        await store.refreshEnginePoll()
        XCTAssertNotNil(store.unacknowledgedCueMusicOverlap)

        store.acknowledgeCueMusicOverlap()
        await store.refreshEnginePoll()
        XCTAssertNil(store.unacknowledgedCueMusicOverlap)
        XCTAssertNotNil(store.cueMusicOverlap, "El cruce sigue existiendo; solo se cerró el aviso")

        // Cambiar a otra entrada con la misma canción la recarga: el aviso debe seguir cerrado.
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first).id)
        let second = try XCTUnwrap(store.activeSetlist?.items.last)
        await store.requestSelectSetlistItem(second.id)
        for _ in 0..<50 where store.cueMusicOverlap == nil || store.currentSetlistItemID != second.id {
            try await Task.sleep(nanoseconds: 100_000_000)
            await store.refreshEnginePoll()
        }
        XCTAssertEqual(store.currentSetlistItemID, second.id)
        XCTAssertNotNil(store.cueMusicOverlap)
        XCTAssertNil(store.unacknowledgedCueMusicOverlap, "Recargar la canción no debe reabrir el aviso")

        await store.setTrackOutput(.mono(channel: 2), for: piano.id)
        await store.refreshEnginePoll()
        XCTAssertNotNil(store.unacknowledgedCueMusicOverlap, "Otro cruce debe avisar de nuevo")

        store.acknowledgeCueMusicOverlap()
        await store.setTrackOutput(original, for: piano.id)
        await store.refreshEnginePoll()
        XCTAssertNil(store.cueMusicOverlap)
        await store.setTrackOutput(.mono(channel: 2), for: piano.id)
        await store.refreshEnginePoll()
        XCTAssertNotNil(store.unacknowledgedCueMusicOverlap, "Si se corrigió y vuelve a pasar, debe avisar")
    }

    // MARK: - Lo borrado (palabra y conteo) no vuelve a sonar al pausar y seguir

    /// Canción muda: lo único que puede sonar es la pista de indicaciones.
    private func makeSilentSongStore(subdir: String) async throws -> (AppSessionStore, SimulatedAudioOutputBackend, CueEvent) {
        let (store, backend) = try makeSimulatedStore(subdir: subdir, channelCount: 10, packDir: try makeSyntheticUniversalPackDir())
        await store.startSession()
        let folder = tempRoot.appendingPathComponent("Src/\(subdir)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try CueAudioIO.writeMonoFloat48kAtomic(
            samples: [Float](repeating: 0, count: 480_000), to: folder.appendingPathComponent("01_Piano.wav")
        )
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto")
        await store.addSongToActiveSetlist(try XCTUnwrap(store.songs.first).id)
        let added = await store.addCue(atFrame: 336_000, phrase: .universal(id: "coro"), leadIn: .bars(1), countIn: .oneBar)
        await store.waitForPendingCueRender()
        XCTAssertGreaterThan(store.activeCuePlan?.scheduledClips.filter(\.isCountInNumber).count ?? 0, 1)
        return (store, backend, try XCTUnwrap(added))
    }

    private func renderToEnd(_ store: AppSessionStore, _ backend: SimulatedAudioOutputBackend, frames: Int = 400_000) async throws -> Float {
        var peak: Float = 0
        for _ in 0..<(frames / 8_192) {
            peak = max(peak, backend.renderTotalFrames(8_192, blockSize: 512).flatMap { $0 }.map { abs($0) }.max() ?? 0)
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        await store.refreshEnginePoll()
        return peak
    }

    func testOpeningCueMovesSongToItsPointAndLiveModeBlocksIt() async throws {
        let (store, _, cue) = try await makeSilentSongStore(subdir: "IrAIndicacion")
        defer { store.stopPollingAndShutdown() }
        await store.seek(toFrame: 0)
        await store.goToCueAndEdit(id: cue.id)
        XCTAssertEqual(store.playbackPosition.currentFrame, cue.targetFrame)
        XCTAssertEqual(store.editingCueEvent?.id, cue.id)
        XCTAssertEqual(store.selectedCueID, cue.id)

        store.editingCueEvent = nil
        await store.seek(toFrame: 0)
        await store.toggleLiveMode()
        XCTAssertTrue(store.isLiveModeActive)
        await store.goToCueAndEdit(id: cue.id)
        XCTAssertEqual(store.playbackPosition.currentFrame, 0)
        XCTAssertNil(store.editingCueEvent)
    }

    private func makeClickStore(
        _ name: String, bpm: Double, meter: Int, pack: URL
    ) async throws -> (AppSessionStore, first: Double, step: Double) {
        let step = 60 * 48_000 / bpm, first = 13_777.0
        var click = [Float](repeating: 0, count: 48_000 * 20)
        for hit in 0..<Int((Double(click.count) - first - 1_500) / step) {
            let accent = hit % meter == 0, start = Int((first + Double(hit) * step).rounded())
            for i in 0..<1_400 {
                click[start + i] = (accent ? 0.9 : 0.6) * exp(-Float(i) / 300)
                    * Float(sin(2 * Double.pi * (accent ? 1_600 : 1_100) * Double(i) / 48_000))
            }
        }
        let folder = tempRoot.appendingPathComponent("Src/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try CueAudioIO.writeMonoFloat48kAtomic(samples: click, to: folder.appendingPathComponent("01_Click.wav"))
        let (store, _) = try makeSimulatedStore(subdir: name, channelCount: 10, packDir: pack)
        await store.startSession()
        await store.importSongFolders([folder], addToActiveSetlist: false)
        let song = try XCTUnwrap(store.songs.first)
        _ = await store.updateSongMetadata(
            songID: song.id,
            update: SongMetadataUpdate(timeSignature: TimeSignature(numerator: meter, denominator: 4))
        )
        _ = await store.createSetlist(name: "Culto")
        await store.addSongToActiveSetlist(song.id)
        return (store, first, step)
    }

    /// Sin tocar «Pulso»: el conteo debe caer en cada golpe del click, aunque el punto se elija a ojo.
    func testCountFollowsTheClickWithoutOpeningPulse() async throws {
        let pack = try makeSyntheticUniversalPackDir()
        for (n, bpm, meter) in [(1, 60.0, 4), (2, 72, 4), (3, 97.3, 3), (4, 130, 4), (5, 174, 4)] {
            let (store, first, step) = try await makeClickStore("Click\(n)", bpm: bpm, meter: meter, pack: pack)
            defer { store.stopPollingAndShutdown() }
            let bar = Int((9 * bpm / 60 / Double(meter)).rounded())
            let one = first + Double(bar * meter) * step
            let cue = await store.addCue(atFrame: Int64(one) + 4_320, phrase: .universal(id: "coro"), countIn: .oneBar)
            XCTAssertEqual(Double(try XCTUnwrap(cue).targetFrame), one, accuracy: 96, "\(bpm) BPM")
            let anchors = (store.activeCuePlan?.scheduledClips ?? []).map { Double($0.anchorFrame) }
            XCTAssertEqual(anchors.count, meter, "\(bpm) BPM")
            for (i, anchor) in anchors.enumerated() {
                XCTAssertEqual(anchor, one - Double(meter - i) * step, accuracy: 96, "\(bpm) BPM, tiempo \(i + 1)")
            }
        }
    }

    func testMovingAVoiceShiftsItEverywhereAndSurvivesReload() async throws {
        let (store, _, cue) = try await makeSilentSongStore(subdir: "AjusteDeVoz")
        defer { store.stopPollingAndShutdown() }
        func start(_ label: String) -> Int64? { store.activeCuePlan?.scheduledClips.first { $0.label == label }?.startFrame }
        let word = try XCTUnwrap(start("Coro")), two = try XCTUnwrap(start("2"))
        await store.setVoiceTimingAdjustment(for: cue.phrase, milliseconds: -30)
        await store.waitForPendingCueRender()
        XCTAssertEqual(start("Coro"), word - 1_440)
        XCTAssertEqual(start("2"), two)
        await store.setVoiceTimingAdjustment(for: cue.phrase, milliseconds: 50) // Más que su propio golpe (20 ms).
        await store.waitForPendingCueRender()
        XCTAssertEqual(start("Coro"), word + 2_400)
        let reopened = try CueStore(rootURL: store.workspace.cues.rootURL)
        XCTAssertEqual(reopened.currentVoiceLibrary().timingAdjustmentMs(for: cue.phrase), 50)
        XCTAssertFalse(store.isCueTrackStale(for: try XCTUnwrap(store.currentSong)))
    }

    func testCueStillSoundsWhenNotDeleted() async throws {
        let (store, backend, _) = try await makeSilentSongStore(subdir: "Control")
        defer { store.stopPollingAndShutdown() }
        await store.play()
        let peak = try await renderToEnd(store, backend)
        XCTAssertGreaterThan(peak, 0.05)
    }

    func testDeletingWhilePlayingThenPausingRemovesPhraseAndCount() async throws {
        let (store, backend, cue) = try await makeSilentSongStore(subdir: "BorrarSonando")
        defer { store.stopPollingAndShutdown() }
        await store.play()
        _ = backend.renderTotalFrames(24_576, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .playing)

        await store.deleteCue(id: cue.id)
        await store.waitForPendingCueRender()
        XCTAssertEqual(store.activeCuePlan?.scheduledClips.count, 0)
        XCTAssertEqual(store.activeCuePlan?.warnings.count, 0)
        XCTAssertTrue(store.hasPendingCueReloadOnStop)

        await store.pause()
        _ = backend.renderTotalFrames(8_192, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.hasPendingCueReloadOnStop, "Pausar basta para aplicar lo borrado")
        // El motor atiende el salto en el siguiente bloque de audio.
        _ = backend.renderTotalFrames(2_048, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertGreaterThan(store.playbackPosition.currentFrame, 20_000, "No debe regresar al inicio")

        await store.play()
        _ = backend.renderTotalFrames(2_048, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .playing)
        XCTAssertGreaterThan(store.playbackPosition.currentFrame, 20_000, "Debe seguir desde donde se pausó")
        let peak = try await renderToEnd(store, backend)
        XCTAssertLessThan(peak, 0.001, "Ni la palabra ni el conteo deben sonar")
    }

    func testDeletingWhileStoppedAndPlayingImmediatelyIsSilent() async throws {
        let (store, backend, cue) = try await makeSilentSongStore(subdir: "BorrarDetenida")
        defer { store.stopPollingAndShutdown() }
        await store.deleteCue(id: cue.id)
        await store.play()
        let peak = try await renderToEnd(store, backend)
        XCTAssertLessThan(peak, 0.001)
    }

    // MARK: - Editar indicaciones mientras suena no corta el audio, avisa y aplica al detener + Modo en vivo bloquea + Falta grabar

    func testEditingCuesWhilePlayingDoesNotInterruptAudioAppliesOnStopAndLiveModeLocks() async throws {
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, backend) = try makeSimulatedStore(subdir: "EditWhilePlaying", channelCount: 10, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try make16TrackSongFolder(named: "LiveEditSong", frameCount: 48_000)
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Iniciar reproducción.
        await store.play()
        _ = backend.renderTotalFrames(4_096, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .playing)

        // Agregar indicación mientras suena (fuera de Modo en vivo, A1 & D3):
        let added = await store.addCueAtCurrentPosition(phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        XCTAssertNotNil(added)
        await store.waitForPendingCueRender()

        // El audio NO debe haberse interrumpido; debe mostrarse el aviso «Se aplicará al pausar o detener».
        let midAudio = backend.renderTotalFrames(4_096, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.engineState.transportState, .playing, "Editar una indicación mientras suena JAMÁS debe cortar la música")
        XCTAssertEqual(store.diagnosticsUnderrunCount, 0)
        XCTAssertTrue(store.hasPendingCueReloadOnStop, "Debe quedar pendiente aplicar la pista nueva al detener")
        XCTAssertTrue(
            store.alerts.contains(where: { $0.kind == .cuePendingReload && $0.message.contains("Se aplicará al pausar o detener") }),
            "Debe mostrar «Se aplicará al pausar o detener»"
        )
        // Confirmar que las pistas musicales siguieron emitiendo audio continuo.
        let musicPeak = midAudio[6].map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(musicPeak, 0.05)

        // Deshacer mientras suena también funciona sin cortar el audio y rehacer lo restaura (A1).
        await store.undoCues()
        await store.waitForPendingCueRender()
        XCTAssertEqual(store.activeCueDocument?.cues.count, 0)
        XCTAssertEqual(store.engineState.transportState, .playing)

        await store.redoCues()
        await store.waitForPendingCueRender()
        XCTAssertEqual(store.activeCueDocument?.cues.count, 1)
        XCTAssertEqual(store.engineState.transportState, .playing)

        // Detener: la pista nueva de indicaciones se aplica automáticamente al detener (D3).
        await store.stop()
        _ = backend.renderTotalFrames(2_048, blockSize: 512)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.hasPendingCueReloadOnStop, "Al detener debe haberse aplicado la pista nueva")
        XCTAssertEqual(store.activeTracks.count, 17, "La pista «Indicaciones» generada ya está cargada en el motor")

        // Comprobar estado en vivo de indicación actual y siguiente (E).
        let liveBefore = store.liveCueDisplayState(at: 0)
        XCTAssertEqual(liveBefore.nextCueLabel, "Coro")
        XCTAssertNotNil(liveBefore.countdownText)

        // Agregar frase personalizada «Falta grabar» (C3) -> intentar activar Modo en vivo avisa sin impedirlo.
        let unrecorded = try XCTUnwrap(store.createCustomCuePhrase(name: "Espontáneo"))
        _ = await store.addCue(atFrame: 24_000, phrase: .custom(phraseID: unrecorded.id), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()

        await store.toggleLiveMode()
        XCTAssertFalse(store.isLiveModeActive, "Primero debe mostrar el aviso de «Falta grabar» antes de entrar")
        XCTAssertEqual(store.pendingLiveModeMissingRecordings?.first?.phraseNames, ["Espontáneo"])

        // Confirmar entrar a Modo en vivo a pesar del aviso (sin impedirlo, C3).
        await store.confirmEnterLiveModeWithMissingRecordings()
        XCTAssertTrue(store.isLiveModeActive)

        // En Modo en vivo toda edición de indicaciones queda bloqueada con explicación (A1).
        let countBeforeBlocked = store.activeCueDocument?.cues.count ?? 0
        let blockedAdd = await store.addCueAtCurrentPosition(phrase: .universal(id: "puente"))
        XCTAssertNil(blockedAdd)
        XCTAssertEqual(store.activeCueDocument?.cues.count, countBeforeBlocked)
        XCTAssertTrue(store.alerts.contains(where: { $0.title.contains("Modo en vivo") }))
    }
}
