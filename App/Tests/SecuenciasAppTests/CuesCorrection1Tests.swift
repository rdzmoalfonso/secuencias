import AppKit
@preconcurrency import AVFoundation
import CoreAudio
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas de Corrección 1 en la aplicación macOS:
/// - Punto 1 (BLOQUEANTE): Invocación desde hilo de fondo (`Thread`, NO el principal) de los callbacks REALES
///   de grabación (`CueVoiceAudioCallbacks.makeCaptureTapBlock` a 44.1/48 kHz, 1 y 2 canales) y de escucha previa
///   (`CueVoiceAudioCallbacks.previewRenderCallback` con `AudioBufferList` propio, aislamiento de canales y fin atómico
///   solo después de sonar el último bloque).
/// - Punto 3 (BLOQUEANTE): `MasterChannelStripView` fija a la derecha fuera del `ScrollView`, comprobando el marco REAL
///   de la tira dentro de ventanas de 1440×790 y 1120×700 con barras `.legacy` y 17 canales (y altura sin desbordes).
/// - Punto 4: Letra grande en Modo en vivo (26–30 pt actual, 20–24 pt siguiente) sin aumentar altura total, y
///   marcadores con nombres largos («Entran todos con palmas») acotados sin tapar otros marcadores.
/// - Punto 6: Cambio de canción en Modo en vivo con pista de indicaciones vieja usa la precargada tal como está,
///   conservando la regeneración solo fuera del Modo en vivo.
final class CuesCorrection1Tests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("CuesCorrection1Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Punto 1 (BLOQUEANTE): Tap de grabación desde hilo de fondo (44.1 y 48 kHz, 1 y 2 canales)

    func testPoint1_CaptureTapCallbackRunsSafelyOnBackgroundThreadAcrossSampleRatesAndChannels() throws {
        let configs: [(sampleRate: Double, channels: AVAudioChannelCount)] = [
            (44_100, 1),
            (44_100, 2),
            (48_000, 1),
            (48_000, 2)
        ]

        let targetFormat = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: LibraryAudioFormat.sampleRate,
                channels: 1,
                interleaved: false
            )
        )

        for cfg in configs {
            let hwFormat = try XCTUnwrap(
                AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: cfg.sampleRate,
                    channels: cfg.channels,
                    interleaved: false
                )
            )
            let converter = try XCTUnwrap(AVAudioConverter(from: hwFormat, to: targetFormat))
            let storage = CueVoiceCaptureStorage()

            // Usar el MISMO callback que instala `CueVoiceRecorder.startRecording`.
            let tapBlock = CueVoiceAudioCallbacks.makeCaptureTapBlock(
                hardwareFormat: hwFormat,
                targetFormat: targetFormat,
                converter: converter,
                storage: storage
            )

            // Generar 2 bloques de señal sinusoidal de 440 Hz.
            let framesPerBlock: AVAudioFrameCount = 2_048
            var buffers: [AVAudioPCMBuffer] = []
            for blockIdx in 0..<2 {
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hwFormat, frameCapacity: framesPerBlock))
                buf.frameLength = framesPerBlock
                let channelData = try XCTUnwrap(buf.floatChannelData)
                for f in 0..<Int(framesPerBlock) {
                    let globalIdx = blockIdx * Int(framesPerBlock) + f
                    let sample = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * Double(globalIdx) / cfg.sampleRate))
                    for ch in 0..<Int(cfg.channels) {
                        channelData[ch][f] = sample
                    }
                }
                buffers.append(buf)
            }

            // Invocar desde un hilo real de fondo (`Thread`, garantizado NO ser el hilo principal).
            let done = expectation(description: "tap-\(Int(cfg.sampleRate))-\(cfg.channels)ch")
            final class TapInvokeBox: @unchecked Sendable {
                let buffers: [AVAudioPCMBuffer]
                let tapBlock: AVAudioNodeTapBlock
                let sampleRate: Double
                var ranOffMainThread = false

                init(buffers: [AVAudioPCMBuffer], tapBlock: @escaping AVAudioNodeTapBlock, sampleRate: Double) {
                    self.buffers = buffers
                    self.tapBlock = tapBlock
                    self.sampleRate = sampleRate
                }
            }
            let box = TapInvokeBox(buffers: buffers, tapBlock: tapBlock, sampleRate: cfg.sampleRate)

            let bgThread = Thread {
                box.ranOffMainThread = !Thread.isMainThread
                let dummyTime = AVAudioTime(sampleTime: 0, atRate: box.sampleRate)
                for buf in box.buffers {
                    box.tapBlock(buf, dummyTime)
                }
                done.fulfill()
            }
            bgThread.name = "TestAudioTapThread-\(Int(cfg.sampleRate))-\(cfg.channels)ch"
            bgThread.start()

            wait(for: [done], timeout: 5.0)
            XCTAssertTrue(box.ranOffMainThread, "El tap debe ejecutarse en un hilo de fondo, no en el hilo principal")

            let captured = storage.drainSamples()
            let expectedApprox = Int((Double(Int(framesPerBlock) * buffers.count) * (48_000.0 / cfg.sampleRate)).rounded())
            XCTAssertGreaterThan(captured.count, expectedApprox - 512, "Debe convertir las muestras a 48 kHz mono (\(cfg))")
            XCTAssertLessThan(captured.count, expectedApprox + 512)

            let peak = captured.map { abs($0) }.max() ?? 0
            XCTAssertGreaterThan(peak, 0.25, "La señal capturada no debe quedar en silencio (\(cfg))")
            XCTAssertTrue(captured.allSatisfy(\.isFinite), "Todas las muestras deben ser finitas")
        }
    }

    // MARK: - Punto 1 (BLOQUEANTE): Callback de render desde hilo de fondo con AudioBufferList propio

    func testPoint1_PreviewRenderCallbackRunsSafelyOnBackgroundThreadIsolatesChannelsAndFinishesAfterLastBlockPlays() throws {
        // 6 canales de salida no intercalados; asignar únicamente el canal 3 (índice 2) y el canal 4 (índice 3).
        let channelCount = 6
        let framesPerBlock = 256
        let sampleCount = 400 // Ocupará 2 bloques: 256 + 144 muestras (con 112 ceros al final del 2.º bloque)
        let sourceSamples: [Float] = (0..<sampleCount).map { i in
            Float(0.1 + 0.001 * Double(i))
        }
        let assignedZeroBased = [2, 3]
        let renderState = CueVoicePreviewRenderState(
            samples: sourceSamples,
            targetChannelsZeroBased: assignedZeroBased,
            requiredSilentBlocksAfterEnd: 2
        )

        // Usar el MISMO callback de Core Audio que registra `CueVoiceRecorder.playPreview`.
        let renderProc = CueVoiceAudioCallbacks.previewRenderCallback

        final class RenderResultsBox: @unchecked Sendable {
            var ranOffMainThread = false
            var statuses: [OSStatus] = []
            var blockOutputs: [[[Float]]] = [] // [block][channel][frame]
            var finishedFlagsAfterEachBlock: [Bool] = []
        }
        let results = RenderResultsBox()
        let done = expectation(description: "render-callback-bg-thread")

        let bgThread = Thread {
            results.ranOffMainThread = !Thread.isMainThread

            // Reservar AudioBufferList real de 6 canales no intercalados.
            let ablMemory = AudioBufferList.allocate(maximumBuffers: channelCount)
            defer { free(ablMemory.unsafeMutablePointer) }

            var channelBuffers: [UnsafeMutablePointer<Float>] = []
            for ch in 0..<channelCount {
                let ptr = UnsafeMutablePointer<Float>.allocate(capacity: framesPerBlock)
                channelBuffers.append(ptr)
                ablMemory[ch] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(framesPerBlock * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(ptr)
                )
            }
            defer {
                for ptr in channelBuffers { ptr.deallocate() }
            }

            let refCon = Unmanaged.passUnretained(renderState).toOpaque()
            var flags: AudioUnitRenderActionFlags = []
            var timestamp = AudioTimeStamp()

            // Invocar 4 bloques:
            // Bloque 0: muestras 0..<256 (isFinished == false)
            // Bloque 1: muestras 256..<400 + ceros (último bloque copiado -> isFinished SIGUE siendo false para no cortar el final)
            // Bloque 2: silencio posterior 1 (isFinished == false)
            // Bloque 3: silencio posterior 2 (el último bloque ya sonó -> isFinished == true)
            for _ in 0..<4 {
                // Prellenar con basura distinta de cero para comprobar que el callback limpia todos los canales no asignados.
                for ch in 0..<channelCount {
                    for f in 0..<framesPerBlock {
                        channelBuffers[ch][f] = 9.99
                    }
                }
                let st = renderProc(
                    refCon,
                    &flags,
                    &timestamp,
                    0,
                    UInt32(framesPerBlock),
                    ablMemory.unsafeMutablePointer
                )
                results.statuses.append(st)

                var snapshot: [[Float]] = []
                for ch in 0..<channelCount {
                    snapshot.append(Array(UnsafeBufferPointer(start: channelBuffers[ch], count: framesPerBlock)))
                }
                results.blockOutputs.append(snapshot)
                results.finishedFlagsAfterEachBlock.append(renderState.isFinished)
            }

            done.fulfill()
        }
        bgThread.name = "TestAudioRenderThread"
        bgThread.start()

        wait(for: [done], timeout: 5.0)
        XCTAssertTrue(results.ranOffMainThread, "El callback de render debe ejecutarse desde un hilo de fondo")
        XCTAssertEqual(results.statuses, [noErr, noErr, noErr, noErr])

        // Verificar muestras exactas en los canales asignados (2 y 3) y silencio absoluto en los no asignados (0, 1, 4, 5).
        for ch in 0..<channelCount {
            let isAssigned = assignedZeroBased.contains(ch)
            // Bloque 0: muestras 0..<256
            for f in 0..<framesPerBlock {
                let expected: Float = isAssigned ? sourceSamples[f] : 0.0
                XCTAssertEqual(results.blockOutputs[0][ch][f], expected, accuracy: 1e-6)
            }
            // Bloque 1: muestras 256..<400, resto ceros
            for f in 0..<framesPerBlock {
                let expected: Float = (isAssigned && (256 + f) < sampleCount) ? sourceSamples[256 + f] : 0.0
                XCTAssertEqual(results.blockOutputs[1][ch][f], expected, accuracy: 1e-6)
            }
            // Bloques 2 y 3: silencio en todos los canales
            for b in 2...3 {
                for f in 0..<framesPerBlock {
                    XCTAssertEqual(results.blockOutputs[b][ch][f], 0.0, accuracy: 1e-6)
                }
            }
        }

        // Comprobar bandera atómica de finalización: NO se marca al copiar el último bloque (bloque 1),
        // sino hasta que pasaron los bloques de silencio posteriores (bloque 3).
        XCTAssertEqual(results.finishedFlagsAfterEachBlock, [false, false, false, true])
        XCTAssertTrue(renderState.isFinished)
    }

    // MARK: - Helpers compartidos para pruebas @MainActor de UI y sesión

    private func writePCM48kWAV(to url: URL, frameCount: Int = 24_000) throws {
        var samples = [Float](repeating: 0, count: frameCount)
        for f in 0..<frameCount {
            samples[f] = 0.25 * Float(sin(2.0 * Double.pi * 440.0 * Double(f) / 48_000.0))
        }
        try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: url)
    }

    private func makeSyntheticUniversalPackDir(name: String = "PackV1", version: Int = 1, amplitude: Float = 0.7) throws -> URL {
        let dir = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var entries: [UniversalCueEntry] = []
        for preset in UniversalCuePreset.all {
            let frames = 12_000
            var samples = [Float](repeating: 0, count: frames)
            samples[960] = amplitude
            for i in 961..<2_400 {
                samples[i] = amplitude * 0.5 * Float(sin(2.0 * Double.pi * 600.0 * Double(i) / 48_000.0))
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
        let catalog = UniversalCueCatalog(version: version, idioma: "es-MX", voz: "Prueba", indicaciones: entries)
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
            try writePCM48kWAV(to: folder.appendingPathComponent(file), frameCount: frameCount)
        }
        return folder
    }

    @MainActor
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

    @MainActor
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

    // MARK: - Punto 3 (BLOQUEANTE): Marco real del MAESTRO fijo a la derecha dentro de 1440×790 y 1120×700

    @MainActor
    func testPoint3_MasterStripFrameIsFullyVisibleAndPinnedOutsideScrollViewAt1440x790And1120x700() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let (store, _) = try makeSimulatedStore(subdir: "MasterPinnedFrame", channelCount: 18, packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = try make16TrackSongFolder(named: "Cancion17Canales")
        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Culto")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Agregar dos indicaciones para verificar también la fila de lectura en vivo sin aumentar altura.
        _ = await store.addCue(atFrame: 0, phrase: .universal(id: "verso"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 12_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        XCTAssertEqual(store.consoleTracksIncludingCues.count, 17)

        // Activar 2 avisos simultáneos (revisión de ruta + superposición).
        let piano = try XCTUnwrap(store.activeTracks.first(where: { $0.category == .piano }))
        await store.setTrackOutput(.mono(channel: 1), for: piano.id)
        await store.refreshEnginePoll()

        struct FrameProbeWrapper: View {
            let store: AppSessionStore
            let size: CGSize
            let onMasterFrame: (CGRect) -> Void

            var body: some View {
                MainLiveView(
                    store: store,
                    layoutSizeOverride: size,
                    enforceWindowMinimumFrame: false
                )
                .onPreferenceChange(MasterStripFramePreferenceKey.self) { rect in
                    if rect != .zero {
                        onMasterFrame(rect)
                    }
                }
            }
        }

        func verifyWindow(width: CGFloat, height: CGFloat, label: String) {
            var capturedMasterFrame: CGRect = .zero
            let targetSize = CGSize(width: width, height: height)
            let root = FrameProbeWrapper(store: store, size: targetSize) { rect in
                capturedMasterFrame = rect
            }
            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(origin: .zero, size: targetSize)

            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: targetSize),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hosting
            window.setContentSize(targetSize)
            hosting.layoutSubtreeIfNeeded()
            let scrollers = forceLegacyScrollbars(in: hosting)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()

            // Medir también altura de ajuste con ancho fijo y barras .legacy.
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
            wConstraint.isActive = true
            hosting.layoutSubtreeIfNeeded()
            let fittingHeight = hosting.fittingSize.height
            wConstraint.isActive = false

            print("MASTER_FRAME [\(label)] | window=\(Int(width))x\(Int(height)) | master=\(capturedMasterFrame) | fittingH=\(fittingHeight) | scrollers=\(scrollers.count)")

            XCTAssertGreaterThan(scrollers.count, 0, "Debe existir al menos un NSScrollView con estilo .legacy")
            XCTAssertLessThanOrEqual(fittingHeight, height, "[\(label)] El contenido debe caber en altura \(height) pt")

            // Comprobar el marco REAL de `MasterChannelStripView` dentro de la ventana:
            XCTAssertNotEqual(capturedMasterFrame, .zero, "[\(label)] Debe reportarse el marco real de la tira MAESTRO")
            XCTAssertGreaterThanOrEqual(capturedMasterFrame.width, 84.0, "[\(label)] La tira MAESTRO debe tener su ancho completo (~86 pt)")
            XCTAssertGreaterThanOrEqual(capturedMasterFrame.minX, 0.0, "[\(label)] MAESTRO no puede salirse por la izquierda")
            XCTAssertLessThanOrEqual(capturedMasterFrame.maxX, width, "[\(label)] MAESTRO no puede quedar cortado a la derecha")
            XCTAssertGreaterThanOrEqual(capturedMasterFrame.maxX, width - 36.0, "[\(label)] MAESTRO debe estar fijado a la derecha")
            XCTAssertGreaterThanOrEqual(capturedMasterFrame.minY, 0.0, "[\(label)] MAESTRO no puede salirse por arriba")
            XCTAssertLessThanOrEqual(capturedMasterFrame.maxY, height, "[\(label)] MAESTRO no puede quedar cortado por abajo")

            // Verificar que el ScrollView horizontal de pistas NO envuelve al maestro:
            // su borde derecho en coordenadas de ventana debe quedar a la izquierda de `capturedMasterFrame.minX`.
            let horizontalScrollViews = scrollers.filter { sv in
                let docW = sv.documentView?.frame.width ?? 0
                return docW > sv.bounds.width + 1
            }
            let consoleScrollViews = scrollers.filter { sv in
                sv.hasHorizontalScroller && sv.bounds.width > width * 0.5
            }
            XCTAssertFalse(consoleScrollViews.isEmpty, "[\(label)] Debe existir el ScrollView horizontal de la consola")
            for sv in consoleScrollViews {
                let svFrameInWindow = sv.convert(sv.bounds, to: hosting)
                XCTAssertLessThanOrEqual(
                    svFrameInWindow.maxX,
                    capturedMasterFrame.minX + 1.0,
                    "[\(label)] El ScrollView horizontal debe terminar ANTES de la tira MAESTRO fija"
                )
            }
            if width <= LiveLayoutMetrics.minimumWindowWidth {
                XCTAssertFalse(horizontalScrollViews.isEmpty, "[\(label)] En ventanas angostas (1120 pt) con 17 canales sigue el desplazamiento horizontal")
            } else {
                XCTAssertTrue(horizontalScrollViews.isEmpty, "[\(label)] A 1440 pt deben caber 17 canales y MAESTRO sin desplazamiento horizontal")
            }

            window.orderOut(nil)
        }

        // Verificar en Modo edición y en Modo en vivo (con lectura grande de indicación actual/siguiente), a 1440×790 y 1120×700.
        verifyWindow(width: 1440, height: 790, label: "Edicion-2Avisos-1440")
        verifyWindow(width: 1120, height: 700, label: "Edicion-2Avisos-1120")

        await store.setLiveMode(true)
        verifyWindow(width: 1440, height: 790, label: "EnVivo-2Avisos-1440")
        verifyWindow(width: 1120, height: 700, label: "EnVivo-2Avisos-1120")
    }

    // MARK: - Punto 4: Letra grande en vivo y marcadores largos sin solapamiento

    func testPoint4_LiveCueFontSizesAndNonOverlappingLongMarkerLabels() {
        // 1) Verificar tamaños de fuente en Modo en vivo (26–30 pt actual, 20–24 pt siguiente).
        let m1440 = LiveLayoutMetrics.compute(availableWidth: 1440, availableHeight: 790, noticeCount: 0)
        let m1120 = LiveLayoutMetrics.compute(availableWidth: 1120, availableHeight: 700, noticeCount: 2)
        XCTAssertGreaterThanOrEqual(m1440.liveCueTitleFontSize, 26)
        XCTAssertLessThanOrEqual(m1440.liveCueTitleFontSize, 30)
        XCTAssertGreaterThanOrEqual(m1440.liveCueNextFontSize, 20)
        XCTAssertLessThanOrEqual(m1440.liveCueNextFontSize, 24)
        XCTAssertGreaterThanOrEqual(m1120.liveCueTitleFontSize, 26)
        XCTAssertLessThanOrEqual(m1120.liveCueTitleFontSize, 30)
        XCTAssertGreaterThanOrEqual(m1120.liveCueNextFontSize, 20)
        XCTAssertLessThanOrEqual(m1120.liveCueNextFontSize, 24)

        // 2) Verificar marcadores con nombres propios largos muy cercanos: sin solapamiento y acotados.
        let longLabels = [
            "Entran todos con palmas",
            "Sube guitarra eléctrica con fuerza",
            "Coro",
            "Entran voces y batería fuerte",
            "Puente",
            "Última vez con toda la congregación"
        ]
        let inputs: [CueMarkerLayoutInput] = longLabels.enumerated().map { idx, text in
            CueMarkerLayoutInput(id: UUID(), x: CGFloat(120 + idx * 14), label: text)
        }

        let layout = CueMarkerLayout.compute(inputs: inputs, containerWidth: 760, containerHeight: 72)
        XCTAssertEqual(layout.count, inputs.count)

        for item in layout {
            XCTAssertLessThanOrEqual(item.pillWidth, CueMarkerLayout.maxPillWidth, "Cada etiqueta debe limitar su ancho máximo")
            XCTAssertGreaterThanOrEqual(item.pillRect.minX, 0)
            XCTAssertLessThanOrEqual(item.pillRect.maxX, 760)
            XCTAssertTrue(longLabels.contains(item.fullLabel), "El texto completo debe conservarse para .help")
        }

        // Ninguna etiqueta puede tapar a otra.
        for i in 0..<layout.count {
            for j in (i + 1)..<layout.count {
                XCTAssertFalse(
                    layout[i].pillRect.intersects(layout[j].pillRect),
                    "«\(layout[i].fullLabel)» (\(layout[i].pillRect)) no debe tapar a «\(layout[j].fullLabel)» (\(layout[j].pillRect))"
                )
            }
        }
    }

    // MARK: - Punto 6: Cambio de canción en Modo en vivo con pista vieja usa la precargada tal como está

    @MainActor
    func testPoint6_LiveModePromotesPreloadedSongEvenWhenCueTrackIsStaleWhileEditModeRegenerates() async throws {
        let packV1 = try makeSyntheticUniversalPackDir(name: "Pack6V1", version: 1, amplitude: 0.5)
        let (store, _) = try makeSimulatedStore(subdir: "LiveStalePreload", channelCount: 10, packDir: packV1)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folderA = try make16TrackSongFolder(named: "CancionA")
        let folderB = try make16TrackSongFolder(named: "CancionB")
        await store.importSongFolders([folderA, folderB], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Domingo")
        let songA = try XCTUnwrap(store.songs.first(where: { $0.title == "CancionA" }))
        let songB = try XCTUnwrap(store.songs.first(where: { $0.title == "CancionB" }))
        await store.addSongToActiveSetlist(songA.id)
        await store.addSongToActiveSetlist(songB.id)

        // Agregar indicación a CancionB y esperar su generación V1.
        let itemB = try XCTUnwrap(store.activeSetlist?.items.first(where: { $0.songID == songB.id }))
        await store.requestSelectSetlistItem(itemB.id)
        _ = await store.addCue(atFrame: 12_000, phrase: .universal(id: "coro"), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        let renderedBURL = store.workspace.cues.renderedTrackURL(for: songB.id)
        let hashV1 = try CueAudioIO.sha256Hex(of: renderedBURL)

        // Volver a CancionA para que CancionB quede precargada en el motor.
        let itemA = try XCTUnwrap(store.activeSetlist?.items.first(where: { $0.songID == songA.id }))
        await store.requestSelectSetlistItem(itemA.id)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.activeSongID, songA.id)
        XCTAssertEqual(store.snapshot.preloadedNextSongID, songB.id, "CancionB debe estar precargada")

        // Entrar a Modo en vivo y volver vieja la pista de indicaciones de CancionB (p. ej. cambiando el paquete universal).
        await store.setLiveMode(true)
        XCTAssertTrue(store.isLiveModeActive)

        let packV2 = try makeSyntheticUniversalPackDir(name: "Pack6V2", version: 2, amplitude: 0.9)
        store.universalCuePack = try UniversalCuePack.load(from: packV2)
        XCTAssertTrue(store.isCueTrackStale(for: songB), "La pista de CancionB debe detectarse como vieja respecto a V2")

        // En Modo en vivo, cambiar a CancionB debe promover la precargada tal como está, sin regenerar nada en disco.
        await store.requestSelectSetlistItem(itemB.id)
        await store.refreshEnginePoll()
        XCTAssertEqual(store.snapshot.activeSongID, songB.id)
        XCTAssertEqual(try CueAudioIO.sha256Hex(of: renderedBURL), hashV1, "En Modo en vivo NO debe regenerarse la pista vieja")
        XCTAssertTrue(store.isCueTrackStale(for: songB), "En Modo en vivo sigue usando la versión precargada sin regenerar")

        // Fuera del Modo en vivo, volver a A y luego a B SÍ debe regenerar y cargar la pista actualizada V2.
        await store.setLiveMode(false)
        await store.requestSelectSetlistItem(itemA.id)
        // Al precargar B fuera de Modo en vivo (o al cargar B), se regenera la pista vieja con V2.
        await store.requestSelectSetlistItem(itemB.id)
        await store.refreshEnginePoll()
        XCTAssertFalse(store.isCueTrackStale(for: songB), "Fuera de Modo en vivo la pista vieja debe regenerarse")
        XCTAssertNotEqual(try CueAudioIO.sha256Hex(of: renderedBURL), hashV1, "Fuera de Modo en vivo debe haberse actualizado la pista en disco")
    }
}
