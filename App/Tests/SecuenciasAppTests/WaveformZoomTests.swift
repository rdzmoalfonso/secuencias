import CoreGraphics
import Foundation
import SecuenciasAppCore
import SequenceCore
import XCTest

/// Pruebas unitarias de `WaveformViewport`, muestreo de barras visibles (`WaveformBarSampler`),
/// caché separada de detalle (~20 ms) y cancelación limpia sin archivos parciales.
@MainActor
final class WaveformZoomTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("WaveformZoomTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private final class AtomicCancelCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let cancelAfterCalls: Int
        private var calls = 0

        init(cancelAfterCalls: Int) {
            self.cancelAfterCalls = cancelAfterCalls
        }

        func checkShouldCancel() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            calls += 1
            return calls >= cancelAfterCalls
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private func writePCM48kWAV(
        to url: URL,
        channels: Int = 1,
        frameCount: Int,
        sampleGenerator: (_ frame: Int, _ channel: Int) -> Float
    ) throws {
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
        appendLE(UInt16(3)) // IEEE Float 32-bit
        appendLE(UInt16(channels))
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(UInt16(32))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for frame in 0..<frameCount {
            for ch in 0..<channels {
                var sample = sampleGenerator(frame, ch)
                withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
            }
        }

        try data.write(to: url, options: .atomic)
    }

    private func makeGeneratedSongFolder(
        named folderName: String,
        durationFrames: Int
    ) throws -> URL {
        let folder = tempRoot
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try writePCM48kWAV(
            to: folder.appendingPathComponent("Click.wav"),
            channels: 1,
            frameCount: durationFrames
        ) { frame, _ in
            (frame % 24_000) < 200 ? 0.7 : 0.0
        }

        try writePCM48kWAV(
            to: folder.appendingPathComponent("Piano.wav"),
            channels: 2,
            frameCount: durationFrames
        ) { frame, _ in
            0.4 * Float(sin(2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0))
        }

        return folder
    }

    // MARK: - 1. Ida y vuelta frame <-> x y progreso normalizado sobre canción completa

    func testFrameAndXRoundTripFullAndZoomed() {
        let sr = 48_000.0
        let duration = Int64((8 * 60 + 17) * Int(sr)) // 8:17 = 23_856_000 frames

        let full = WaveformViewport.full(durationFrames: duration, sampleRate: sr)
        XCTAssertFalse(full.isZoomed)
        XCTAssertTrue(full.canZoomIn)
        XCTAssertEqual(full.visibleStartFrame, 0)
        XCTAssertEqual(full.visibleFrameCount, duration)
        XCTAssertEqual(full.visibleEndFrame, duration)

        let widths: [CGFloat] = [320, 845, 1120]
        let sampleFrames: [Int64] = [0, 48_000, duration / 4, duration / 2, duration - 12_345, duration]

        for width in widths {
            for frame in sampleFrames {
                let x = full.x(forFrame: frame, width: width)
                let back = full.frame(forX: x, width: width)
                XCTAssertEqual(back, frame, "Ida y vuelta frame->x->frame debe coincidir sin zoom (w=\(width))")
            }
        }

        // Ventana con zoom (del minuto 2:00 al minuto 3:00 = 60 s)
        let start = Int64(120 * Int(sr))
        let span = Int64(60 * Int(sr))
        let zoomed = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: start,
            visibleFrameCount: span
        )
        XCTAssertTrue(zoomed.isZoomed)
        XCTAssertEqual(zoomed.visibleStartFrame, start)
        XCTAssertEqual(zoomed.visibleEndFrame, start + span)

        let width: CGFloat = 900
        let zoomedFrames: [Int64] = [start, start + 10_000, start + span / 2, start + span - 1, start + span]
        for frame in zoomedFrames {
            let x = zoomed.x(forFrame: frame, width: width)
            XCTAssertGreaterThanOrEqual(x, 0)
            XCTAssertLessThanOrEqual(x, width)
            let back = zoomed.frame(forX: x, width: width)
            XCTAssertLessThanOrEqual(abs(back - frame), 1, "Ida y vuelta frame->x->frame con zoom")
        }

        // Coordenada x -> frame -> x
        for x in stride(from: CGFloat(0), through: width, by: 75) {
            let f = zoomed.frame(forX: x, width: width)
            let backX = zoomed.x(forFrame: f, width: width)
            XCTAssertEqual(backX, x, accuracy: 0.01)
        }

        // Progreso normalizado siempre sobre la canción COMPLETA
        let midNorm = zoomed.normalizedSongProgress(forX: width * 0.5, width: width)
        let expectedMidNorm = Double(start + span / 2) / Double(duration)
        XCTAssertEqual(midNorm, expectedMidNorm, accuracy: 1e-6)
        XCTAssertEqual(zoomed.normalizedSongProgress(forX: 0, width: width), Double(start) / Double(duration), accuracy: 1e-6)
        XCTAssertEqual(zoomed.normalizedSongProgress(forX: width, width: width), Double(start + span) / Double(duration), accuracy: 1e-6)
    }

    // MARK: - 2. Ancla fija al hacer zoom (acercar y alejar)

    func testZoomKeepsAnchorPointFixed() {
        let sr = 48_000.0
        let duration = Int64(300 * Int(sr)) // 5:00
        let width: CGFloat = 1_000

        let initial = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: Int64(60 * Int(sr)),
            visibleFrameCount: Int64(120 * Int(sr))
        )

        let anchors: [Double] = [0.20, 0.35, 0.50, 0.78]
        for anchor in anchors {
            let anchorX = CGFloat(anchor) * width
            let anchorFrameBefore = initial.frame(forX: anchorX, width: width)

            // Acercar 2.5x alrededor del ancla
            let zoomedIn = initial.zoomed(by: 2.5, anchorX: anchorX, width: width)
            XCTAssertLessThan(zoomedIn.visibleFrameCount, initial.visibleFrameCount)
            let xAfterIn = zoomedIn.x(forFrame: anchorFrameBefore, width: width)
            XCTAssertEqual(xAfterIn, anchorX, accuracy: 0.5, "El punto ancla debe quedar fijo al acercar (anchor=\(anchor))")

            // Alejar 0.5x desde zoomedIn alrededor del mismo ancla
            let zoomedOut = zoomedIn.zoomed(by: 0.5, anchorX: anchorX, width: width)
            XCTAssertGreaterThan(zoomedOut.visibleFrameCount, zoomedIn.visibleFrameCount)
            let xAfterOut = zoomedOut.x(forFrame: anchorFrameBefore, width: width)
            XCTAssertEqual(xAfterOut, anchorX, accuracy: 0.5, "El punto ancla debe quedar fijo al alejar (anchor=\(anchor))")
        }
    }

    // MARK: - 3. Límites, desplazamiento, centrado, avance de página y «Ver todo»

    func testViewportBoundsPanCenterPageFollowAndShowAll() {
        let sr = 48_000.0
        let duration = Int64(200 * Int(sr))
        let windowFrames = Int64(40 * Int(sr))
        let vp = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: Int64(80 * Int(sr)),
            visibleFrameCount: windowFrames
        )

        // Desplazar más allá del inicio se acota a 0
        let pannedLeft = vp.panned(byFrames: -duration)
        XCTAssertEqual(pannedLeft.visibleStartFrame, 0)
        XCTAssertEqual(pannedLeft.visibleFrameCount, windowFrames)

        // Desplazar más allá del final se acota a duration - visibleFrameCount
        let pannedRight = vp.panned(byFrames: duration)
        XCTAssertEqual(pannedRight.visibleStartFrame, duration - windowFrames)
        XCTAssertEqual(pannedRight.visibleEndFrame, duration)

        // Centrar en medio, cerca del inicio y cerca del final
        let centeredMid = vp.centered(onFrame: Int64(100 * Int(sr)))
        XCTAssertEqual(centeredMid.visibleStartFrame, Int64(80 * Int(sr)))
        let centeredStart = vp.centered(onFrame: Int64(5 * Int(sr)))
        XCTAssertEqual(centeredStart.visibleStartFrame, 0)
        let centeredEnd = vp.centered(onFrame: duration - 1_000)
        XCTAssertEqual(centeredEnd.visibleEndFrame, duration)

        // Seguimiento por página: no cambia mientras el cabezal esté dentro; avanza al 10 % izquierdo al salir por la derecha
        XCTAssertEqual(vp.pagedToFollow(frame: Int64(100 * Int(sr))), vp)
        let exitedFrame = Int64(121 * Int(sr)) // > visibleEndFrame (120 s)
        let paged = vp.pagedToFollow(frame: exitedFrame, leftMarginFraction: 0.10)
        let expectedStart = exitedFrame - Int64((Double(windowFrames) * 0.10).rounded())
        XCTAssertEqual(paged.visibleStartFrame, expectedStart)
        XCTAssertEqual(paged.visibleFrameCount, windowFrames)

        // Factores de zoom inválidos no alteran la ventana ni generan NaN
        XCTAssertEqual(vp.zoomed(by: 0, anchorNormalizedX: 0.5), vp)
        XCTAssertEqual(vp.zoomed(by: -2, anchorNormalizedX: 0.5), vp)
        XCTAssertEqual(vp.zoomed(by: .nan, anchorNormalizedX: 0.5), vp)
        XCTAssertEqual(vp.zoomed(by: .infinity, anchorNormalizedX: 0.5), vp)

        // Ver todo restaura la canción completa
        let all = vp.showingAll()
        XCTAssertFalse(all.isZoomed)
        XCTAssertEqual(all.visibleStartFrame, 0)
        XCTAssertEqual(all.visibleFrameCount, duration)
    }

    // MARK: - 4. Ventana mínima de 4 s, canción corta y duración 0

    func testMinimumWindowShortSongAndZeroDuration() {
        let sr = 48_000.0

        // Canción de 8:17: zoom extremo se acota exactamente a 4 s (192 000 frames)
        let longDuration = Int64(497 * Int(sr))
        let longFull = WaveformViewport.full(durationFrames: longDuration, sampleRate: sr)
        let maxZoomed = longFull.zoomed(by: 10_000, anchorNormalizedX: 0.5)
        XCTAssertTrue(maxZoomed.isZoomed)
        XCTAssertEqual(maxZoomed.visibleFrameCount, Int64(4 * Int(sr)))
        XCTAssertFalse(maxZoomed.canZoomIn)

        // Alejar mucho vuelve a la canción completa
        let zoomedOutAll = maxZoomed.zoomed(by: 0.0001, anchorNormalizedX: 0.5)
        XCTAssertFalse(zoomedOutAll.isZoomed)
        XCTAssertEqual(zoomedOutAll.visibleStartFrame, 0)
        XCTAssertEqual(zoomedOutAll.visibleFrameCount, longDuration)

        // Canción corta de 2 s (< 4 s): la ventana mínima es la canción completa y nunca permite zoom
        let shortDuration = Int64(2 * Int(sr))
        let shortFull = WaveformViewport.full(durationFrames: shortDuration, sampleRate: sr)
        XCTAssertEqual(shortFull.minimumVisibleFrames, shortDuration)
        XCTAssertFalse(shortFull.isZoomed)
        XCTAssertFalse(shortFull.canZoomIn)
        let shortAttempt = shortFull.zoomed(by: 4.0, anchorNormalizedX: 0.5)
        XCTAssertEqual(shortAttempt, shortFull)
        XCTAssertFalse(shortAttempt.isZoomed)

        // Duración 0 y duración negativa: sin divisiones por cero ni NaN
        for zeroOrNeg in [Int64(0), Int64(-500)] {
            let empty = WaveformViewport(durationFrames: zeroOrNeg, sampleRate: sr)
            XCTAssertEqual(empty.durationFrames, 0)
            XCTAssertEqual(empty.visibleStartFrame, 0)
            XCTAssertEqual(empty.visibleFrameCount, 0)
            XCTAssertFalse(empty.isZoomed)
            XCTAssertFalse(empty.canZoomIn)
            XCTAssertFalse(empty.contains(frame: 0))
            XCTAssertEqual(empty.x(forFrame: 100, width: 800), 0)
            XCTAssertEqual(empty.frame(forX: 400, width: 800), 0)
            XCTAssertEqual(empty.normalizedSongProgress(forX: 400, width: 800), 0)
            XCTAssertEqual(empty.zoomed(by: 2.0, anchorNormalizedX: 0.5), empty)
            XCTAssertEqual(empty.panned(byFrames: 1_000), empty)
            XCTAssertEqual(empty.panned(byViewportShiftX: 50, width: 800), empty)
            XCTAssertEqual(empty.centered(onFrame: 1_000), empty)
            XCTAssertEqual(empty.pagedToFollow(frame: 1_000), empty)
        }

        // Ancho 0 / negativo / NaN: sin divisiones por cero
        XCTAssertEqual(longFull.x(forFrame: 48_000, width: 0), 0)
        XCTAssertEqual(longFull.x(forFrame: 48_000, width: -100), 0)
        XCTAssertEqual(longFull.frame(forX: 100, width: 0), 0)
        XCTAssertEqual(longFull.normalizedSongProgress(forX: 100, width: 0), 0)
        XCTAssertEqual(longFull.panned(byViewportShiftX: 50, width: 0), longFull)
    }

    // MARK: - 5. Selección de barras visibles y agrupación por máximo

    func testVisibleBarSelectionAndMaxGrouping() {
        let sr = 48_000.0
        let duration = Int64(400 * Int(sr)) // 400 s

        // A) Sin zoom con 420 barras en ancho 900 pt -> devuelve exactamente 420 barras 1 a 1
        var overviewMusic = Array(repeating: Float(0.2), count: 420)
        var overviewCue = Array(repeating: Float(0.05), count: 420)
        overviewMusic[100] = 0.91
        overviewCue[210] = 0.82

        let fullVP = WaveformViewport.full(durationFrames: duration, sampleRate: sr)
        let unzoomedBars = WaveformBarSampler.visibleBars(
            musicalPeaks: overviewMusic,
            cuePeaks: overviewCue,
            viewport: fullVP,
            canvasWidth: 900
        )
        XCTAssertEqual(unzoomedBars.count, 420)
        XCTAssertEqual(unzoomedBars[100].musicalPeak, 0.91, accuracy: 1e-5)
        XCTAssertEqual(unzoomedBars[210].cuePeak, 0.82, accuracy: 1e-5)

        // B) Con 20 000 barras de detalle, ventana [25 %, 50 %] (5 000 barras visibles) en 500 pt -> agrupa en 500 barras tomando el máximo
        var detailMusic = Array(repeating: Float(0.1), count: 20_000)
        var detailCue = Array(repeating: Float(0.0), count: 20_000)
        detailMusic[500] = 0.99   // Fuera de la ventana (izquierda): NO debe aparecer
        detailMusic[18_000] = 0.98 // Fuera de la ventana (derecha): NO debe aparecer
        detailMusic[7_500] = 0.95  // Dentro de la ventana (a mitad del rango visible): SÍ debe preservarse
        detailCue[6_200] = 0.88    // Pico de click/guía dentro de la ventana

        let quarterVP = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: duration / 4,
            visibleFrameCount: duration / 4
        )
        let groupedBars = WaveformBarSampler.visibleBars(
            musicalPeaks: detailMusic,
            cuePeaks: detailCue,
            viewport: quarterVP,
            canvasWidth: 500
        )
        XCTAssertEqual(groupedBars.count, 500, "Cuando hay más de una barra por punto debe agrupar a 1 barra por punto")
        XCTAssertEqual(groupedBars.map(\.musicalPeak).max() ?? 0, 0.95, accuracy: 1e-5, "Debe preservar el pico máximo visible sin incluir picos fuera de ventana")
        XCTAssertEqual(groupedBars.map(\.cuePeak).max() ?? 0, 0.88, accuracy: 1e-5)

        // C) Zoom profundo (4 s de 400 s = 200 barras visibles en 800 pt) -> dibuja solo las ~200 barras visibles sin agrupar
        let deepVP = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: duration / 2,
            visibleFrameCount: Int64(4 * Int(sr))
        )
        let deepBars = WaveformBarSampler.visibleBars(
            musicalPeaks: detailMusic,
            cuePeaks: detailCue,
            viewport: deepVP,
            canvasWidth: 800
        )
        XCTAssertEqual(deepBars.count, 200)

        // D) Casos vacíos
        XCTAssertTrue(WaveformBarSampler.visibleBars(musicalPeaks: [], cuePeaks: [], viewport: fullVP, canvasWidth: 800).isEmpty)
        XCTAssertTrue(WaveformBarSampler.visibleBars(musicalPeaks: overviewMusic, cuePeaks: overviewCue, viewport: .empty, canvasWidth: 800).isEmpty)
        XCTAssertTrue(WaveformBarSampler.visibleBars(musicalPeaks: overviewMusic, cuePeaks: overviewCue, viewport: fullVP, canvasWidth: 0).isEmpty)
    }

    // MARK: - 6. Caché de detalle separada sin alterar la de 420 y borrado conjunto

    func testDetailCacheIsSeparateDoesNotAlter420CacheAndRemoveCacheDeletesBoth() async throws {
        // 12 s a 48 kHz -> 600 barras de detalle (20 ms/barra), claramente distinto de 420
        let durationFrames = 12 * 48_000
        let workspaceDir = tempRoot.appendingPathComponent("DetailCacheWorkspace", isDirectory: true)
        let workspace = try SequenceWorkspace(rootURL: workspaceDir)
        let folder = try makeGeneratedSongFolder(named: "CancionDetalle", durationFrames: durationFrames)
        let song = try await workspace.importer.importSong(from: folder, title: "Cancion Detalle")

        let generator = WaveformGenerator(workspaceRootURL: workspace.rootURL)

        // Verificar cálculo de barras de detalle (~20 ms/barra y tope 60 000)
        XCTAssertEqual(generator.detailBinCount(for: song), 600)
        XCTAssertEqual(
            WaveformGenerator.detailBinCount(durationFrames: Int64(30 * 60 * 48_000), sampleRate: 48_000),
            WaveformGenerator.maxDetailBinCount
        )

        // 1) Generar caché estándar de 420 barras y capturar sus bytes exactos
        let overview = await generator.loadOrGenerate(for: song, library: workspace.library)
        let overviewURL = generator.cacheFileURL(for: song.id)
        let detailURL = generator.detailCacheFileURL(for: song.id)

        XCTAssertEqual(overview.binCount, 420)
        XCTAssertTrue(FileManager.default.fileExists(atPath: overviewURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: detailURL.path))
        XCTAssertNotEqual(overviewURL.lastPathComponent, detailURL.lastPathComponent)
        let overviewBytesBefore = try Data(contentsOf: overviewURL)

        // 2) Generar caché de detalle separada
        let detail = await generator.loadOrGenerateDetail(for: song, library: workspace.library)
        let unwrappedDetail = try XCTUnwrap(detail)
        XCTAssertEqual(unwrappedDetail.songID, song.id)
        XCTAssertEqual(unwrappedDetail.durationFrames, song.durationFrames)
        XCTAssertEqual(unwrappedDetail.binCount, 600)
        XCTAssertGreaterThan(unwrappedDetail.musicalPeaks.max() ?? 0, 0.5)
        XCTAssertGreaterThan(unwrappedDetail.cuePeaks.max() ?? 0, 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: detailURL.path))

        // 3) Confirmar que la caché de 420 barras quedó intacta byte a byte
        let overviewBytesAfter = try Data(contentsOf: overviewURL)
        XCTAssertEqual(overviewBytesAfter, overviewBytesBefore, "La caché de 420 barras no debe modificarse al generar la de detalle")

        // 4) Segunda lectura de detalle proviene de caché y coincide exactamente
        let cachedDetail = await generator.loadOrGenerateDetail(for: song, library: workspace.library)
        XCTAssertEqual(cachedDetail, unwrappedDetail)

        // 5) removeCache borra ambos archivos
        generator.removeCache(for: song.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: overviewURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: detailURL.path))
    }

    // MARK: - 7. Cancelación temprana en streaming sin archivo parcial

    func testDetailGenerationCancellationStopsPromptlyAndLeavesNoPartialFile() async throws {
        // 10 s con bloques de 1 024 frames -> ~469 bloques por pista (~938 bloques totales)
        let durationFrames = 10 * 48_000
        let workspaceDir = tempRoot.appendingPathComponent("CancelWorkspace", isDirectory: true)
        let workspace = try SequenceWorkspace(rootURL: workspaceDir)
        let folder = try makeGeneratedSongFolder(named: "CancionCancel", durationFrames: durationFrames)
        let song = try await workspace.importer.importSong(from: folder, title: "Cancion Cancelar")

        let generator = WaveformGenerator(
            workspaceRootURL: workspace.rootURL,
            binCount: 420,
            chunkFrameCapacity: 1_024
        )

        // Generar primero la caché de 420 para confirmar que no se altera al cancelar el detalle
        _ = await generator.loadOrGenerate(for: song, library: workspace.library)
        let overviewURL = generator.cacheFileURL(for: song.id)
        let detailURL = generator.detailCacheFileURL(for: song.id)
        let overviewBytesBefore = try Data(contentsOf: overviewURL)

        // Cancelar tras unas pocas comprobaciones (al leer los primeros bloques)
        let counter = AtomicCancelCounter(cancelAfterCalls: 5)
        let cancelledResult = await generator.loadOrGenerateDetail(
            for: song,
            library: workspace.library,
            shouldCancel: { counter.checkShouldCancel() }
        )

        XCTAssertNil(cancelledResult, "Una generación de detalle cancelada debe devolver nil")
        XCTAssertLessThan(counter.callCount, 20, "Debe detenerse pronto al comprobar cancelación en cada bloque")
        XCTAssertFalse(FileManager.default.fileExists(atPath: detailURL.path), "No debe crearse archivo parcial de detalle al cancelar")

        // Tampoco deben quedar archivos temporales en Waveforms/
        let waveformsDir = overviewURL.deletingLastPathComponent()
        let contents = try FileManager.default.contentsOfDirectory(atPath: waveformsDir.path)
        let leftoverTemps = contents.filter { $0.contains(".tmp") || $0.contains(".detail.") }
        XCTAssertTrue(leftoverTemps.isEmpty, "No deben quedar temporales ni cachés parciales: \(leftoverTemps)")
        XCTAssertEqual(try Data(contentsOf: overviewURL), overviewBytesBefore)

        // Cancelación también mediante cancelación estructurada de Swift Task
        let preCancelledTask = Task {
            await generator.loadOrGenerateDetail(for: song, library: workspace.library)
        }
        preCancelledTask.cancel()
        let taskResult = await preCancelledTask.value
        XCTAssertNil(taskResult)
        XCTAssertFalse(FileManager.default.fileExists(atPath: detailURL.path))
    }
}
