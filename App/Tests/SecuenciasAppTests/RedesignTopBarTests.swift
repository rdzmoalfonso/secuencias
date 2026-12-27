import AppKit
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas del Encargo 1: paleta `LiveTheme`, cálculo puro de `MusicalStatusView`,
/// independencia de anchos de la barra superior de tres zonas y formato/reordenado del setlist compacto.
@MainActor
final class RedesignTopBarTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("RedesignTopBarTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        UserDefaults.standard.removeObject(forKey: SetlistStripView.collapsedStorageKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: SetlistStripView.collapsedStorageKey)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func writePCM48kWAV(to url: URL, frameCount: Int = 48_000, frequency: Double = 440.0) throws {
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

    private func makeSongFolder(named folderName: String, fileNames: [String], frameCount: Int = 48_000) throws -> URL {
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

    private func makeSampleSong(
        title: String,
        musicalKey: MusicalKey?,
        tempoBPM: Double?,
        durationSeconds: TimeInterval
    ) -> Song {
        let sr = 48_000.0
        let frames = Int64((durationSeconds * sr).rounded())
        let track = Track(
            name: "Piano",
            originalFileName: "Piano.wav",
            originalFormat: .wav,
            relativeAudioPath: "Piano.wav",
            category: .piano,
            channelCount: 2,
            sampleRate: sr,
            frameCount: max(1, frames)
        )
        return Song(
            title: title,
            sourceFolderName: title,
            tempoBPM: tempoBPM,
            timeSignature: .common,
            musicalKey: musicalKey,
            sampleRate: sr,
            durationFrames: frames,
            tracks: [track]
        )
    }

    // MARK: - 1. Paleta LiveTheme (nuevos tokens y constantes preservadas)

    func testThemePaletteProvidesRedesignTokensAndPreservesOpacityConstants() {
        // Verifica la existencia de los nuevos colores centralizados y la conservación de constantes usadas en pruebas.
        _ = LiveTheme.controlBackground
        _ = LiveTheme.waveformPending
        _ = LiveTheme.accentNext
        _ = LiveTheme.cueTrackColor

        XCTAssertGreaterThanOrEqual(LiveTheme.textSecondaryOpacity, 0.82)
        XCTAssertGreaterThanOrEqual(LiveTheme.textMutedOpacity, 0.66)

        for category in TrackCategory.allCases {
            _ = LiveTheme.categoryColor(for: category)
        }
    }

    // MARK: - 2. Cálculo puro de MusicalStatusCalculator

    func testMusicalStatusCountdownWhilePlayingRoundsUpAndHighlightsLastFiveSeconds() {
        let sr = 48_000.0
        let intro = CueEvent(targetFrame: Int64(10.0 * sr), phrase: .universal(id: "intro"))
        let instrumental = CueEvent(targetFrame: Int64(40.0 * sr), phrase: .universal(id: "instrumental"))
        let puente = CueEvent(targetFrame: Int64(120.0 * sr), phrase: .universal(id: "puente"))
        let cues = [puente, intro, instrumental] // Desordenados a propósito

        let labels: [UUID: String] = [
            intro.id: "Intro",
            instrumental.id: "Instrumental",
            puente.id: "Puente"
        ]

        // Antes de la primera indicación (t = 2.1 s -> faltan 7.9 s -> redondeado hacia arriba = 8 s -> en 00:08)
        let beforeFirst = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(2.1 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertTrue(beforeFirst.hasCues)
        XCTAssertNil(beforeFirst.currentSection)
        XCTAssertEqual(beforeFirst.nextSection, "Intro")
        XCTAssertEqual(beforeFirst.countdownSeconds, 8)
        XCTAssertEqual(beforeFirst.countdownText, "en 00:08")
        XCTAssertFalse(beforeFirst.isImminent)
        XCTAssertFalse(beforeFirst.isEndOfSong)

        // Durante Instrumental, a 12.0 s exactos de Puente -> en 00:12 (no inminente)
        let twelveSecondsOut = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(108.0 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(twelveSecondsOut.currentSection, "Instrumental")
        XCTAssertEqual(twelveSecondsOut.nextSection, "Puente")
        XCTAssertEqual(twelveSecondsOut.countdownSeconds, 12)
        XCTAssertEqual(twelveSecondsOut.countdownText, "en 00:12")
        XCTAssertFalse(twelveSecondsOut.isImminent)

        // A 11.01 s de Puente -> sigue redondeando hacia arriba a 00:12
        let elevenPointZeroOne = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(108.99 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(elevenPointZeroOne.countdownSeconds, 12)
        XCTAssertEqual(elevenPointZeroOne.countdownText, "en 00:12")

        // A 65.2 s de Puente -> formato mm:ss mayor a un minuto = en 01:06
        let overOneMinute = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(54.8 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(overOneMinute.countdownSeconds, 66)
        XCTAssertEqual(overOneMinute.countdownText, "en 01:06")
        XCTAssertFalse(overOneMinute.isImminent)

        // Límite de 5 segundos: 5.001 s -> 6 s (no inminente); 5.0 s -> 5 s (inminente); 0.1 s -> 1 s (inminente)
        let justOverFive = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(114.99 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(justOverFive.countdownSeconds, 6)
        XCTAssertFalse(justOverFive.isImminent)

        let exactFive = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(115.0 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(exactFive.countdownSeconds, 5)
        XCTAssertEqual(exactFive.countdownText, "en 00:05")
        XCTAssertTrue(exactFive.isImminent)

        let finalMoment = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(119.9 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(finalMoment.countdownSeconds, 1)
        XCTAssertEqual(finalMoment.countdownText, "en 00:01")
        XCTAssertTrue(finalMoment.isImminent)
    }

    func testMusicalStatusUpdatesAfterSeekForwardAndBackward() {
        let sr = 48_000.0
        let verso = CueEvent(targetFrame: Int64(10.0 * sr), phrase: .universal(id: "verso"))
        let coro = CueEvent(targetFrame: Int64(45.0 * sr), phrase: .universal(id: "coro"))
        let puente = CueEvent(targetFrame: Int64(90.0 * sr), phrase: .universal(id: "puente"))
        let cues = [verso, coro, puente]
        let labels = [verso.id: "Verso", coro.id: "Coro", puente.id: "Puente"]

        // Salto hacia adelante a t = 86.2 s -> en Coro, falta 00:04 para Puente (inminente)
        let afterForwardSeek = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(86.2 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(afterForwardSeek.currentSection, "Coro")
        XCTAssertEqual(afterForwardSeek.nextSection, "Puente")
        XCTAssertEqual(afterForwardSeek.countdownSeconds, 4)
        XCTAssertEqual(afterForwardSeek.countdownText, "en 00:04")
        XCTAssertTrue(afterForwardSeek.isImminent)

        // Salto hacia atrás a t = 15.0 s -> regresa a Verso, faltan 00:30 para Coro
        let afterBackwardSeek = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(15.0 * sr),
            sampleRate: sr,
            cues: cues,
            labelForCue: { labels[$0.id] ?? "" }
        )
        XCTAssertEqual(afterBackwardSeek.currentSection, "Verso")
        XCTAssertEqual(afterBackwardSeek.nextSection, "Coro")
        XCTAssertEqual(afterBackwardSeek.countdownSeconds, 30)
        XCTAssertEqual(afterBackwardSeek.countdownText, "en 00:30")
        XCTAssertFalse(afterBackwardSeek.isImminent)
    }

    func testMusicalStatusWithoutCuesAndEndOfSongAndMissingRecording() {
        let sr = 48_000.0

        // Sin indicaciones: solo el nombre de la canción, sin «Fin de canción» ni cuenta regresiva.
        let withoutCues = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(30.0 * sr),
            sampleRate: sr,
            cues: [],
            labelForCue: { _ in "" }
        )
        XCTAssertEqual(withoutCues.songTitle, "Mesías")
        XCTAssertFalse(withoutCues.hasCues)
        XCTAssertNil(withoutCues.currentSection)
        XCTAssertNil(withoutCues.nextSection)
        XCTAssertNil(withoutCues.countdownText)
        XCTAssertFalse(withoutCues.isEndOfSong)

        // Sin indicación siguiente (en la última indicación o después): «Fin de canción».
        let coro = CueEvent(targetFrame: Int64(20.0 * sr), phrase: .universal(id: "coro"))
        let finalCue = CueEvent(targetFrame: Int64(60.0 * sr), phrase: .universal(id: "final"))
        let endState = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(65.0 * sr),
            sampleRate: sr,
            cues: [coro, finalCue],
            labelForCue: { $0.id == coro.id ? "Coro" : "Final" },
            isMissingAudio: { $0.id == finalCue.id },
            barCountdownHelp: nil
        )
        XCTAssertTrue(endState.hasCues)
        XCTAssertEqual(endState.currentSection, "Final")
        XCTAssertNil(endState.nextSection)
        XCTAssertNil(endState.countdownText)
        XCTAssertTrue(endState.isEndOfSong)
        XCTAssertTrue(endState.currentCueIsMissingAudio)
        XCTAssertTrue(endState.helpText.contains("Fin de canción"))
        XCTAssertTrue(endState.helpText.contains("Falta grabar"))

        // Dentro de la tolerancia de 20 ms antes de la última indicación ya transiciona sin quedar en 00:00.
        let withinTolerance = MusicalStatusCalculator.evaluate(
            songTitle: "Mesías",
            currentFrame: Int64(59.99 * sr),
            sampleRate: sr,
            cues: [coro, finalCue],
            labelForCue: { $0.id == coro.id ? "Coro" : "Final" }
        )
        XCTAssertEqual(withinTolerance.currentSection, "Final")
        XCTAssertTrue(withinTolerance.isEndOfSong)
        XCTAssertNil(withinTolerance.countdownText)
    }

    func testMusicalStatusTickKeyStaysStableAcross50msPollsWithinSameSecond() {
        let sr = 48_000.0
        let a = CueEvent(targetFrame: Int64(10.0 * sr), phrase: .universal(id: "verso"))
        let b = CueEvent(targetFrame: Int64(30.0 * sr), phrase: .universal(id: "coro"))
        let cues = [a, b]

        // 18 sondeos de 50 ms dentro del mismo segundo redondeado (t = 17.05 s .. 17.90 s -> todos en 00:13).
        let baseKey = MusicalStatusCalculator.tickKey(currentFrame: Int64(17.05 * sr), sampleRate: sr, cues: cues)
        XCTAssertEqual(baseKey.countdownSeconds, 13)
        for step in 1...17 {
            let t = 17.05 + Double(step) * 0.05
            let pollKey = MusicalStatusCalculator.tickKey(currentFrame: Int64(t * sr), sampleRate: sr, cues: cues)
            XCTAssertEqual(pollKey, baseKey, "La clave no debe cambiar durante el mismo segundo (t = \(t))")
        }

        // Al pasar al siguiente segundo (t = 18.05 s -> faltan 11.95 s -> 00:12), la clave sí cambia.
        let nextSecondKey = MusicalStatusCalculator.tickKey(currentFrame: Int64(18.05 * sr), sampleRate: sr, cues: cues)
        XCTAssertNotEqual(nextSecondKey, baseKey)
        XCTAssertEqual(nextSecondKey.countdownSeconds, 12)
    }

    // MARK: - 3. Formato de canción del setlist y reordenamiento puro

    func testSetlistItemFormattingOmitsMissingFieldsWithoutInventingValues() {
        XCTAssertEqual(SetlistItemFormatting.positionNumber(forIndex: 0), "01")
        XCTAssertEqual(SetlistItemFormatting.positionNumber(forIndex: 8), "09")
        XCTAssertEqual(SetlistItemFormatting.positionNumber(forIndex: 9), "10")

        let fullSong = makeSampleSong(title: "Mesías", musicalKey: MusicalKey("G#"), tempoBPM: 72.0, durationSeconds: 496)
        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: fullSong), "G# · 72 BPM · 08:16")

        let noKeySong = makeSampleSong(title: "Sin tono", musicalKey: nil, tempoBPM: 120.4, durationSeconds: 245)
        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: noKeySong), "120 BPM · 04:05")

        let noBPMSong = makeSampleSong(title: "Sin tempo", musicalKey: MusicalKey("Dm"), tempoBPM: nil, durationSeconds: 180)
        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: noBPMSong), "Dm · 03:00")

        let durationOnlySong = makeSampleSong(title: "Solo duración", musicalKey: nil, tempoBPM: nil, durationSeconds: 65)
        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: durationOnlySong), "01:05")

        let emptyKeyZeroDuration = makeSampleSong(title: "Vacía", musicalKey: MusicalKey("   "), tempoBPM: 0, durationSeconds: 0)
        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: emptyKeyZeroDuration), "")

        XCTAssertEqual(SetlistItemFormatting.metadataLine(for: nil), "")
    }

    func testSetlistReorderHelperComputesExactMoveIndices() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let ids = [a, b, c]

        let forward = SetlistReorderHelper.moveIndices(itemIDs: ids, draggingID: a, targetID: c)
        XCTAssertEqual(forward?.fromIndex, 0)
        XCTAssertEqual(forward?.toIndex, 2)

        let backward = SetlistReorderHelper.moveIndices(itemIDs: ids, draggingID: c, targetID: a)
        XCTAssertEqual(backward?.fromIndex, 2)
        XCTAssertEqual(backward?.toIndex, 0)

        XCTAssertNil(SetlistReorderHelper.moveIndices(itemIDs: ids, draggingID: b, targetID: b))
        XCTAssertNil(SetlistReorderHelper.moveIndices(itemIDs: ids, draggingID: UUID(), targetID: a))
    }

    // MARK: - 4. Integración: barra superior de tres zonas invariante al texto central + reordenar bloqueado en En vivo

    @MainActor
    private final class TopBarFramesBox {
        var leftZone: CGRect = .zero
        var rightZone: CGRect = .zero
        var transport: CGRect = .zero
        var master: CGRect = .zero
    }

    private struct TopBarProbeView: View {
        let store: AppSessionStore
        let size: CGSize
        let box: TopBarFramesBox

        var body: some View {
            MainLiveView(
                store: store,
                layoutSizeOverride: size,
                enforceWindowMinimumFrame: false
            )
            .onPreferenceChange(TopBarLeftZoneFramePreferenceKey.self) { rect in
                if rect != .zero { box.leftZone = rect }
            }
            .onPreferenceChange(TopBarRightZoneFramePreferenceKey.self) { rect in
                if rect != .zero { box.rightZone = rect }
            }
            .onPreferenceChange(TransportBarFramePreferenceKey.self) { rect in
                if rect != .zero { box.transport = rect }
            }
            .onPreferenceChange(MasterStripFramePreferenceKey.self) { rect in
                if rect != .zero { box.master = rect }
            }
        }
    }

    private func measureTopBar(
        store: AppSessionStore,
        width: CGFloat,
        height: CGFloat
    ) -> (left: CGRect, right: CGRect, transport: CGRect, fittingHeight: CGFloat) {
        let box = TopBarFramesBox()
        let targetSize = CGSize(width: width, height: height)
        let hosting = NSHostingView(rootView: TopBarProbeView(store: store, size: targetSize, box: box).preferredColorScheme(.dark))
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = CGRect(origin: .zero, size: targetSize)

        let window = NSWindow(
            contentRect: CGRect(origin: NSPoint(x: -10_000, y: -10_000), size: targetSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.setContentSize(targetSize)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        hosting.translatesAutoresizingMaskIntoConstraints = false
        let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
        wConstraint.isActive = true
        hosting.layoutSubtreeIfNeeded()
        let fittingHeight = hosting.fittingSize.height
        wConstraint.isActive = false

        window.orderOut(nil)
        return (box.leftZone, box.rightZone, box.transport, fittingHeight)
    }

    func testTopBarLeftAndRightZoneWidthsDoNotDependOnCenterTextAndFitExpandedOrCollapsed() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "TopBarZones", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let shortFolder = try makeSongFolder(named: "A", fileNames: ["Guide.wav", "Click.wav", "Piano.wav"], frameCount: 48_000 * 5)
        let longFolder = try makeSongFolder(
            named: "Canción Con Nombre Muy Largo Para Comprobar Truncado En Ventana Angosta",
            fileNames: ["Guide.wav", "Click.wav", "Piano.wav"],
            frameCount: 48_000 * 30
        )
        await store.importSongFolders([shortFolder, longFolder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto 31 Dic")

        let shortSong = try XCTUnwrap(store.songs.first(where: { $0.title == "A" }))
        let longSong = try XCTUnwrap(store.songs.first(where: { $0.title.hasPrefix("Canción Con Nombre") }))
        await store.addSongToActiveSetlist(shortSong.id)
        await store.addSongToActiveSetlist(longSong.id)
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()

        // Medir con canción corta y sin indicaciones
        let short1120 = measureTopBar(store: store, width: 1120, height: 700)
        let short1440 = measureTopBar(store: store, width: 1440, height: 790)

        // Cambiar a canción con nombre largo e indicaciones largas
        let longItem = try XCTUnwrap(store.activeSetlist?.items.first(where: { $0.songID == longSong.id }))
        await store.requestSelectSetlistItem(longItem.id)
        _ = await store.addCue(atFrame: 0, phrase: .universal(id: "instrumental"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: Int64(25 * 48_000), phrase: .universal(id: "puente-2"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.refreshEnginePoll()

        // Verificar también la integración directa con `store.liveCueDisplayState(at:)`
        let liveDisplay = store.liveCueDisplayState(at: Int64(13 * 48_000))
        let evaluated = MusicalStatusCalculator.evaluate(
            songTitle: store.currentSong?.title,
            currentFrame: Int64(13 * 48_000),
            sampleRate: longSong.sampleRate,
            cues: store.activeCueDocument?.cues ?? [],
            liveCueDisplay: liveDisplay
        )
        XCTAssertEqual(evaluated.currentSection, "Instrumental")
        XCTAssertEqual(evaluated.nextSection, "Segundo puente")
        XCTAssertEqual(evaluated.countdownText, "en 00:12")

        let long1120 = measureTopBar(store: store, width: 1120, height: 700)
        let long1440 = measureTopBar(store: store, width: 1440, height: 790)

        for (label, s, l, h) in [
            ("1120x700", short1120, long1120, CGFloat(700)),
            ("1440x790", short1440, long1440, CGFloat(790))
        ] {
            XCTAssertNotEqual(s.left, .zero, "[\(label)] Debe reportarse el marco de la zona izquierda")
            XCTAssertNotEqual(s.right, .zero, "[\(label)] Debe reportarse el marco de la zona derecha")
            XCTAssertEqual(l.left.width, s.left.width, accuracy: 0.5, "[\(label)] El ancho izquierdo no debe depender del texto central")
            XCTAssertEqual(l.right.width, s.right.width, accuracy: 0.5, "[\(label)] El ancho derecho no debe depender del texto central")
            XCTAssertEqual(l.transport.minX, s.transport.minX, accuracy: 0.5, "[\(label)] El transporte no debe desplazarse al cambiar el texto central")
            XCTAssertLessThan(l.left.maxX, l.right.minX, "[\(label)] Izquierda y derecha no deben superponerse")
            XCTAssertLessThanOrEqual(l.fittingHeight, h, "[\(label)] La vista completa debe caber sin recortes")
        }

        // Comprobar setlist contraído en Modo en vivo y verificar que reordenar está bloqueado en En vivo
        UserDefaults.standard.set(true, forKey: SetlistStripView.collapsedStorageKey)
        await store.setLiveMode(true)
        let collapsedLive1120 = measureTopBar(store: store, width: 1120, height: 700)
        XCTAssertLessThanOrEqual(collapsedLive1120.fittingHeight, 700.0)

        let orderBeforeLiveMove = store.activeSetlist?.items.map(\.id) ?? []
        await store.moveSetlistItem(fromIndex: 0, toIndex: 1)
        XCTAssertEqual(store.activeSetlist?.items.map(\.id) ?? [], orderBeforeLiveMove, "En Modo en vivo reordenar debe estar bloqueado")

        await store.setLiveMode(false)
        await store.moveSetlistItem(fromIndex: 0, toIndex: 1)
        XCTAssertEqual(store.activeSetlist?.items.map(\.id) ?? [], Array(orderBeforeLiveMove.reversed()), "En Modo edición reordenar debe funcionar")
    }
}
