import AppKit
import CoreGraphics
import Foundation
@testable import SecuenciasAppCore
import SequenceCore
import SwiftUI
import XCTest

/// Pruebas del Encargo 2:
/// - Alineación sub-pixel entre la máscara de la onda verde reproducida y el cabezal blanco
///   (sin zoom, con zoom, con recorte inicial/final, saltos y arrastre).
/// - Clasificación estructural vs. auxiliar estrictamente por identificador (no por nombre).
/// - Estabilidad de `CuePlaybackHighlight` entre sondeos de 50 ms dentro de la misma sección.
/// - Función pura `CueMarkerLayout.computeStrip` para 0, 3, 30 y 60 indicaciones (incluyendo
///   múltiples indicaciones en el mismo instante): 1 fila -> 2 filas -> abreviación -> grupos «+N»,
///   sin agrupar jamás actual ni próxima, sin solapamientos ni pérdidas.
/// - Encaje visual de `MainLiveView` / `WaveformTimelineView` en Edición y En vivo a 1120×700 y 1440×790.
@MainActor
final class RedesignWaveformTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        let baseTmp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        tempRoot = URL(fileURLWithPath: baseTmp, isDirectory: true)
            .appendingPathComponent("RedesignWaveformTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    // MARK: - Helpers de validación de invariantes

    private func assertStripInvariants(
        _ result: CueStripLayoutResult,
        inputs: [CueStripLayoutInput],
        containerWidth: CGFloat,
        context: String
    ) {
        XCTAssertLessThanOrEqual(result.rowCount, CueMarkerLayout.maxStripRows, "[\(context)] Nunca más de 2 filas")

        let expectedIDs = Set(inputs.map(\.id))
        let representedIDs = result.allRepresentedCueIDs
        XCTAssertEqual(representedIDs, expectedIDs, "[\(context)] Todas las indicaciones deben aparecer como etiqueta o en un grupo «+N»")
        XCTAssertEqual(result.totalRepresentedCount, inputs.count, "[\(context)] Ninguna indicación puede duplicarse ni perderse")

        let inputsByID = Dictionary(uniqueKeysWithValues: inputs.map { ($0.id, $0) })

        // Actual y próxima jamás pueden quedar dentro de un grupo.
        for group in result.groups {
            XCTAssertGreaterThan(group.count, 0, "[\(context)] Un grupo «+N» nunca puede estar vacío")
            for member in group.members {
                XCTAssertFalse(member.isCurrent, "[\(context)] La indicación actual jamás se agrupa")
                XCTAssertFalse(member.isNext, "[\(context)] La próxima indicación jamás se agrupa")
                XCTAssertEqual(
                    member.anchorX,
                    inputsByID[member.id]?.anchorX ?? -1,
                    accuracy: 1e-6,
                    "[\(context)] El tiempo/ancla de una indicación agrupada nunca debe alterarse"
                )
            }
        }

        for input in inputs where input.isCurrent || input.isNext {
            XCTAssertTrue(
                result.pills.contains(where: { $0.id == input.id }),
                "[\(context)] Actual y próxima deben aparecer siempre como etiqueta individual"
            )
        }

        // Conservar anchorX exacto y texto completo para tooltip en todas las etiquetas.
        for pill in result.pills {
            let orig = inputsByID[pill.id]
            XCTAssertNotNil(orig, "[\(context)] Etiqueta desconocida")
            if let orig {
                XCTAssertEqual(pill.anchorX, orig.anchorX, accuracy: 1e-6, "[\(context)] anchorX nunca debe alterarse")
                XCTAssertEqual(pill.fullLabel, orig.fullLabel, "[\(context)] fullLabel debe conservarse para la ayuda")
                XCTAssertEqual(pill.role, orig.role)
                XCTAssertEqual(pill.isSelected, orig.isSelected)
                XCTAssertEqual(pill.hasWarning, orig.hasWarning)
                XCTAssertEqual(pill.isMissingRecording, orig.isMissingRecording)
            }
            XCTAssertTrue(pill.row == 0 || pill.row == 1, "[\(context)] Fila válida 0 ó 1")
        }

        // Todos los rectángulos (etiquetas y grupos «+N») deben caber dentro de la franja y nunca encimarse.
        let rects = result.allRects
        for rect in rects {
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "[\(context)] Rectángulo fuera por la izquierda: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, containerWidth + 1e-3, "[\(context)] Rectángulo fuera por la derecha: \(rect)")
            XCTAssertGreaterThanOrEqual(rect.minY, 0, "[\(context)] Rectángulo fuera por arriba: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxY, result.stripHeight + 1e-3, "[\(context)] Rectángulo fuera por abajo: \(rect)")
        }

        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                XCTAssertFalse(
                    rects[i].intersects(rects[j]),
                    "[\(context)] Solapamiento detectado entre \(rects[i]) y \(rects[j])"
                )
            }
        }
    }

    // MARK: - 1. Geometría sub-pixel de cabezal y máscara verde (zoom, recorte, salto y arrastre)

    func testPlayheadAndPlayedWaveformMaskCoincideSubPixelAcrossZoomTrimSeekAndDrag() {
        let sr = 48_000.0
        let duration = Int64(240 * Int(sr)) // 4:00
        let width: CGFloat = 973.5 // Ancho fraccionario a propósito para probar sub-pixel

        // A) Sin zoom, sin recorte
        let fullVP = WaveformViewport.full(durationFrames: duration, sampleRate: sr)
        for frame in [Int64(0), Int64(123_456), duration / 3, duration / 2 + 777, duration] {
            let geo = WaveformPlayheadGeometry.compute(
                durationFrames: duration,
                trimStartFrame: 0,
                trimEndFrame: duration,
                viewport: fullVP,
                width: width,
                currentFrame: frame,
                dragNormalizedPosition: nil
            )
            XCTAssertTrue(geo.isPlayheadVisible)
            XCTAssertEqual(geo.playedLeft, 0, accuracy: 1e-9)
            XCTAssertEqual(geo.playedRight, geo.playheadX, accuracy: 1e-9, "El corte verde/gris debe coincidir al sub-pixel con el cabezal")
            XCTAssertEqual(geo.playedWidth, geo.playheadX, accuracy: 1e-9)
        }

        // B) Con recorte inicial (20 s) y final (210 s)
        let trimStart = Int64(20 * Int(sr))
        let trimEnd = Int64(210 * Int(sr))
        let trimStartX = fullVP.x(forFrame: trimStart, width: width)
        let trimEndX = fullVP.x(forFrame: trimEnd, width: width)

        // Antes del recorte inicial: nada pintado en verde
        let beforeTrim = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: fullVP,
            width: width,
            currentFrame: Int64(5 * Int(sr)),
            dragNormalizedPosition: nil
        )
        XCTAssertEqual(beforeTrim.playedWidth, 0, accuracy: 1e-9)

        // Dentro del tramo activo: empieza exactamente en trimStartX y corta exactamente en playheadX
        let insideTrim = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: fullVP,
            width: width,
            currentFrame: Int64(95.37 * sr),
            dragNormalizedPosition: nil
        )
        XCTAssertEqual(insideTrim.playedLeft, trimStartX, accuracy: 1e-9)
        XCTAssertEqual(insideTrim.playedRight, insideTrim.playheadX, accuracy: 1e-9)
        XCTAssertEqual(insideTrim.playedWidth, insideTrim.playheadX - trimStartX, accuracy: 1e-9)

        // Después del recorte final: la máscara verde se detiene en trimEndX
        let afterTrimEnd = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: fullVP,
            width: width,
            currentFrame: Int64(230 * Int(sr)),
            dragNormalizedPosition: nil
        )
        XCTAssertEqual(afterTrimEnd.playedRight, trimEndX, accuracy: 1e-9)

        // C) Con zoom (ventana de 60 s a 120 s)
        let zoomedVP = WaveformViewport(
            durationFrames: duration,
            sampleRate: sr,
            visibleStartFrame: Int64(60 * Int(sr)),
            visibleFrameCount: Int64(60 * Int(sr))
        )

        // Cabezal dentro de la ventana con zoom (t = 87.123 s)
        let zoomInside = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: zoomedVP,
            width: width,
            currentFrame: Int64(87.123 * sr),
            dragNormalizedPosition: nil
        )
        XCTAssertTrue(zoomInside.isPlayheadVisible)
        XCTAssertEqual(zoomInside.playedLeft, 0, accuracy: 1e-9, "trimStart queda a la izquierda de la ventana visible")
        XCTAssertEqual(zoomInside.playedRight, zoomInside.playheadX, accuracy: 1e-9)

        // Cabezal a la derecha de la ventana con zoom -> toda la ventana visible ya se reprodujo
        let zoomHeadRight = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: zoomedVP,
            width: width,
            currentFrame: Int64(150 * Int(sr)),
            dragNormalizedPosition: nil
        )
        XCTAssertFalse(zoomHeadRight.isPlayheadVisible)
        XCTAssertEqual(zoomHeadRight.playedLeft, 0, accuracy: 1e-9)
        XCTAssertEqual(zoomHeadRight.playedRight, width, accuracy: 1e-9)

        // Cabezal a la izquierda de la ventana con zoom -> toda la ventana visible está pendiente (gris)
        let zoomHeadLeft = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: zoomedVP,
            width: width,
            currentFrame: Int64(40 * Int(sr)),
            dragNormalizedPosition: nil
        )
        XCTAssertFalse(zoomHeadLeft.isPlayheadVisible)
        XCTAssertEqual(zoomHeadLeft.playedWidth, 0, accuracy: 1e-9)

        // D) Durante arrastre (dragNormalizedPosition prevalece y se acota a [trimStart, trimEnd])
        let dragging = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: zoomedVP,
            width: width,
            currentFrame: Int64(70 * Int(sr)),
            dragNormalizedPosition: 0.42
        )
        let expectedDragFrame = Int64((0.42 * Double(duration)).rounded())
        XCTAssertEqual(dragging.playheadFrame, expectedDragFrame)
        XCTAssertTrue(dragging.isPlayheadVisible)
        XCTAssertEqual(dragging.playedRight, dragging.playheadX, accuracy: 1e-9)

        // Arrastre antes del recorte inicial se acota a trimStartFrame
        let draggingBeforeTrim = WaveformPlayheadGeometry.compute(
            durationFrames: duration,
            trimStartFrame: trimStart,
            trimEndFrame: trimEnd,
            viewport: fullVP,
            width: width,
            currentFrame: Int64(70 * Int(sr)),
            dragNormalizedPosition: 0.01
        )
        XCTAssertEqual(draggingBeforeTrim.playheadFrame, trimStart)
        XCTAssertEqual(draggingBeforeTrim.playedWidth, 0, accuracy: 1e-9)

        // E) Duración 0 o ancho 0: sin NaN ni fallos
        XCTAssertEqual(
            WaveformPlayheadGeometry.compute(
                durationFrames: 0,
                trimStartFrame: 0,
                trimEndFrame: 0,
                viewport: .empty,
                width: 800,
                currentFrame: 0,
                dragNormalizedPosition: nil
            ),
            .empty
        )
    }

    // MARK: - 2. Clasificación estructural vs. auxiliar por identificador (no por nombre)

    func testCueVisualRoleClassifiesStrictlyByIdentifier() {
        let structuralIDs = [
            "intro", "verso", "precoro", "coro", "puente",
            "instrumental", "solo", "interludio", "final",
            "verso-1", "verso-2", "verso-3", "verso-4",
            "coro-1", "coro-2", "coro-3", "coro-4",
            "puente-1", "puente-2", "puente-3", "puente-4",
            "intro-2", "final-2", "CORO", "Puente-2"
        ]
        for id in structuralIDs {
            XCTAssertEqual(
                CueVisualRole.classify(phrase: .universal(id: id)),
                .structural,
                "«\(id)» debe clasificarse como estructural"
            )
        }

        let auxiliaryIDs = [
            "suave", "sube", "corte", "todos", "acapella",
            "repetir", "ultima-vez", "otra-vez", "vamp",
            "entra-bateria", "sale-bateria", "entra-banda",
            "solo-voces", // No debe confundirse con "solo"
            "coro-5", "verso-final"
        ]
        for id in auxiliaryIDs {
            XCTAssertEqual(
                CueVisualRole.classify(phrase: .universal(id: id)),
                .auxiliary,
                "«\(id)» debe clasificarse como auxiliar"
            )
        }

        // Propias y «Solo conteo» son siempre auxiliares (aunque el usuario llame «Coro» a una propia).
        XCTAssertEqual(CueVisualRole.classify(phrase: .custom(phraseID: UUID())), .auxiliary)
        XCTAssertEqual(CueVisualRole.classify(phrase: .countOnly), .auxiliary)
    }

    // MARK: - 3. Estabilidad de CuePlaybackHighlight entre sondeos de 50 ms

    func testCuePlaybackHighlightChangesOnlyWhenCrossingACue() {
        let sr = 48_000.0
        let intro = CueEvent(targetFrame: Int64(10.0 * sr), phrase: .universal(id: "intro"))
        let verso = CueEvent(targetFrame: Int64(30.0 * sr), phrase: .universal(id: "verso"))
        let coro = CueEvent(targetFrame: Int64(60.0 * sr), phrase: .universal(id: "coro"))
        let cues = [coro, intro, verso] // Desordenados a propósito

        XCTAssertEqual(CuePlaybackHighlight.compute(cues: [], currentFrame: 0, sampleRate: sr), .empty)

        // Antes de la primera indicación
        let beforeFirst = CuePlaybackHighlight.compute(cues: cues, currentFrame: Int64(2.0 * sr), sampleRate: sr)
        XCTAssertNil(beforeFirst.currentCueID)
        XCTAssertEqual(beforeFirst.nextCueID, intro.id)
        XCTAssertTrue(beforeFirst.pastCueIDs.isEmpty)

        // Durante 20 sondeos de 50 ms dentro de Verso (31.00 s .. 31.95 s): la instantánea es idéntica.
        let baseInVerso = CuePlaybackHighlight.compute(cues: cues, currentFrame: Int64(31.0 * sr), sampleRate: sr)
        XCTAssertEqual(baseInVerso.currentCueID, verso.id)
        XCTAssertEqual(baseInVerso.nextCueID, coro.id)
        XCTAssertEqual(baseInVerso.pastCueIDs, [intro.id])

        for step in 1...19 {
            let t = 31.0 + Double(step) * 0.05
            let poll = CuePlaybackHighlight.compute(cues: cues, currentFrame: Int64(t * sr), sampleRate: sr)
            XCTAssertEqual(poll, baseInVerso, "No debe cambiar en sondeos intermedios (t = \(t))")
        }

        // Al cruzar Coro (incluyendo la tolerancia de 20 ms): sí cambia.
        let atCoro = CuePlaybackHighlight.compute(cues: cues, currentFrame: Int64(59.99 * sr), sampleRate: sr)
        XCTAssertNotEqual(atCoro, baseInVerso)
        XCTAssertEqual(atCoro.currentCueID, coro.id)
        XCTAssertNil(atCoro.nextCueID)
        XCTAssertEqual(atCoro.pastCueIDs, [intro.id, verso.id])
    }

    // MARK: - 4. Función pura CueMarkerLayout.computeStrip: 0, 3, 30 y 60 indicaciones + mismo punto

    func testComputeStripZeroAndThreeCues() {
        // 0 indicaciones
        let empty = CueMarkerLayout.computeStrip(inputs: [], containerWidth: 900)
        XCTAssertEqual(empty, .empty)
        XCTAssertEqual(empty.rowCount, 0)
        XCTAssertEqual(empty.stripHeight, 0)

        // 3 indicaciones bien separadas -> 1 fila, nombres completos, sin grupos
        let introID = UUID()
        let coroID = UUID()
        let finalID = UUID()
        let threeInputs = [
            CueStripLayoutInput(id: introID, anchorX: 90, fullLabel: "Intro", role: .structural, isPast: true),
            CueStripLayoutInput(id: coroID, anchorX: 420, fullLabel: "Segundo coro", role: .structural, isCurrent: true),
            CueStripLayoutInput(id: finalID, anchorX: 810, fullLabel: "Final", role: .structural, isNext: true)
        ]

        let threeResult = CueMarkerLayout.computeStrip(inputs: threeInputs, containerWidth: 960)
        XCTAssertEqual(threeResult.rowCount, 1)
        XCTAssertEqual(threeResult.stripHeight, CueMarkerLayout.singleRowStripHeight)
        XCTAssertTrue(threeResult.groups.isEmpty)
        XCTAssertEqual(threeResult.pills.count, 3)
        XCTAssertTrue(threeResult.pills.allSatisfy { !$0.isAbbreviated })
        assertStripInvariants(threeResult, inputs: threeInputs, containerWidth: 960, context: "3 indicaciones")
    }

    func testComputeStripThirtyCuesWithMixedRolesWarningsAndSamePoint() {
        let names = [
            ("Intro", CueVisualRole.structural),
            ("Verso", .structural),
            ("Suave", .auxiliary),
            ("Precoro", .structural),
            ("Entra batería", .auxiliary),
            ("Coro", .structural),
            ("Sube", .auxiliary),
            ("Interludio", .structural),
            ("Segundo verso", .structural),
            ("Segundo puente", .structural)
        ]

        var inputs: [CueStripLayoutInput] = []
        for i in 0..<30 {
            let spec = names[i % names.count]
            // Incluir un punto compartido por 3 indicaciones (i = 10, 11, 12 en x = 350)
            let x: CGFloat = (10...12).contains(i) ? 350 : CGFloat(25 + i * 31)
            inputs.append(
                CueStripLayoutInput(
                    id: UUID(),
                    anchorX: x,
                    fullLabel: spec.0,
                    role: spec.1,
                    isCurrent: i == 11,
                    isNext: i == 12,
                    isPast: i < 11,
                    isSelected: i == 5,
                    hasWarning: i == 4 || i == 11,
                    isMissingRecording: i == 6 || i == 12
                )
            )
        }

        for width in [CGFloat(720), CGFloat(1000), CGFloat(1400)] {
            let result = CueMarkerLayout.computeStrip(inputs: inputs, containerWidth: width)
            XCTAssertGreaterThanOrEqual(result.rowCount, 1)
            XCTAssertLessThanOrEqual(result.rowCount, 2)
            assertStripInvariants(result, inputs: inputs, containerWidth: width, context: "30 indicaciones @ \(Int(width))pt")
        }
    }

    func testComputeStripSixtyCuesIncludingMultipleAtSamePointAndNarrowWidths() {
        let sampleLabels = [
            "Instrumental", "Segundo puente", "Entra batería", "Tercer coro",
            "Última vez", "Solo voces", "Interludio", "Cuarto verso",
            "Acapella", "Conteo (2 compases)", "Suave", "Final"
        ]

        var inputs: [CueStripLayoutInput] = []
        for i in 0..<60 {
            let x: CGFloat
            if (0...5).contains(i) {
                x = 180 // 6 indicaciones en exactamente el mismo punto (incluyendo actual y próxima)
            } else if (20...24).contains(i) {
                x = 450 // 5 indicaciones en exactamente el mismo punto
            } else if (55...59).contains(i) {
                x = 890 // 5 indicaciones juntas cerca del borde derecho
            } else {
                x = CGFloat(12 + i * 15)
            }
            let isCurrent = (i == 2)
            let isNext = (i == 3)
            inputs.append(
                CueStripLayoutInput(
                    id: UUID(),
                    anchorX: x,
                    fullLabel: sampleLabels[i % sampleLabels.count],
                    role: (i % 2 == 0) ? .structural : .auxiliary,
                    isCurrent: isCurrent,
                    isNext: isNext,
                    isPast: i < 2,
                    isSelected: i == 22,
                    hasWarning: i % 9 == 0,
                    isMissingRecording: i % 11 == 0
                )
            )
        }

        for width in [CGFloat(260), CGFloat(600), CGFloat(900), CGFloat(1280)] {
            let result = CueMarkerLayout.computeStrip(inputs: inputs, containerWidth: width)
            XCTAssertEqual(result.rowCount, 2, "60 indicaciones deben ocupar las 2 filas máximas (@ \(Int(width))pt)")
            XCTAssertFalse(result.groups.isEmpty, "60 indicaciones en \(Int(width))pt deben formar al menos un grupo «+N»")
            assertStripInvariants(result, inputs: inputs, containerWidth: width, context: "60 indicaciones @ \(Int(width))pt")
        }
    }

    func testComputeStripAllCuesStackedAtExactSamePointLeftCenterAndRight() {
        let width: CGFloat = 800
        for anchorX in [CGFloat(0), width * 0.5, width] {
            var inputs: [CueStripLayoutInput] = []
            for i in 0..<8 {
                inputs.append(
                    CueStripLayoutInput(
                        id: UUID(),
                        anchorX: anchorX,
                        fullLabel: "Indicación larga \(i + 1)",
                        role: i < 3 ? .structural : .auxiliary,
                        isCurrent: i == 0,
                        isNext: i == 1,
                        isPast: false,
                        isSelected: i == 4,
                        hasWarning: i == 5,
                        isMissingRecording: i == 6
                    )
                )
            }

            let result = CueMarkerLayout.computeStrip(inputs: inputs, containerWidth: width)
            assertStripInvariants(result, inputs: inputs, containerWidth: width, context: "8 apiladas en x=\(Int(anchorX))")
            XCTAssertFalse(result.groups.isEmpty, "Las 6 sobrantes en el mismo punto deben agruparse en «+N»")
        }
    }

    func testAbbreviationAndRowHeightInvarianceToPlaybackHighlight() {
        XCTAssertEqual(CueMarkerLayout.abbreviateLabel("Instrumental"), "Inst.")
        XCTAssertEqual(CueMarkerLayout.abbreviateLabel("Segundo puente"), "2º Pte")
        XCTAssertEqual(CueMarkerLayout.abbreviateLabel("Entra batería"), "Ent. Bat.")
        XCTAssertEqual(CueMarkerLayout.abbreviateLabel("Coro"), "Coro")
        XCTAssertLessThan(
            CueMarkerLayout.abbreviateLabel("Espontáneo congregacional").count,
            "Espontáneo congregacional".count
        )

        // El alto requerido de la franja no debe cambiar al mover actual/próxima entre indicaciones.
        let ids = (0..<12).map { _ in UUID() }
        func makeInputs(currentIdx: Int, nextIdx: Int) -> [CueStripLayoutInput] {
            ids.enumerated().map { idx, id in
                CueStripLayoutInput(
                    id: id,
                    anchorX: CGFloat(40 + idx * 80),
                    fullLabel: idx % 2 == 0 ? "Segundo puente" : "Entra batería",
                    role: idx % 2 == 0 ? .structural : .auxiliary,
                    isCurrent: idx == currentIdx,
                    isNext: idx == nextIdx,
                    isPast: idx < currentIdx
                )
            }
        }

        let h1 = CueMarkerLayout.requiredStripHeight(inputs: makeInputs(currentIdx: 0, nextIdx: 1), containerWidth: 960)
        let h2 = CueMarkerLayout.requiredStripHeight(inputs: makeInputs(currentIdx: 5, nextIdx: 6), containerWidth: 960)
        let h3 = CueMarkerLayout.requiredStripHeight(inputs: makeInputs(currentIdx: 11, nextIdx: -1), containerWidth: 960)
        XCTAssertEqual(h1, h2)
        XCTAssertEqual(h2, h3)
    }

    // MARK: - 5. Integración visual: MainLiveView con franja de indicaciones en Edición y En vivo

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

    private func makeSimulatedStore(packDir: URL) throws -> AppSessionStore {
        let dataDir = tempRoot.appendingPathComponent("WaveformIntegration", isDirectory: true)
        let config = AppLaunchConfiguration(
            useSimulatedAudio: true,
            simulatedChannelCount: 18,
            dataDirectoryURL: dataDir
        )
        let workspace = try SequenceWorkspace(rootURL: dataDir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        return AppSessionStore(
            launchConfiguration: config,
            workspace: workspace,
            engine: engine,
            simulatedBackend: backend,
            enableSimulatedRealtimeClock: false,
            universalCuePackDirectoryURL: packDir
        )
    }

    func testMainLiveViewWithCueStripFitsInEditAndLiveModesAt1120x700And1440x790() async throws {
        _ = NSApplication.shared
        let packDir = try makeSyntheticUniversalPackDir()
        let store = try makeSimulatedStore(packDir: packDir)
        defer { store.stopPollingAndShutdown() }
        await store.startSession()

        let folder = tempRoot.appendingPathComponent("Src/Mesias", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let samples = (0..<48_000).map { Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double($0) / 48_000.0)) }
        for name in ["Guide.wav", "Click.wav", "Piano.wav", "Drums.wav"] {
            try CueAudioIO.writeMonoFloat48kAtomic(samples: samples, to: folder.appendingPathComponent(name))
        }

        await store.importSongFolders([folder], addToActiveSetlist: false)
        _ = await store.createSetlist(name: "Test")
        let song = try XCTUnwrap(store.songs.first)
        await store.addSongToActiveSetlist(song.id)

        // Agregar indicaciones estructurales, auxiliares y una sin grabar.
        _ = await store.addCue(atFrame: 0, phrase: .universal(id: "intro"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 12_000, phrase: .universal(id: "suave"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 24_000, phrase: .universal(id: "instrumental"), leadIn: .bars(0), countIn: .none)
        _ = await store.addCue(atFrame: 36_000, phrase: .universal(id: "puente"), leadIn: .bars(0), countIn: .none)
        let missing = try XCTUnwrap(store.createCustomCuePhrase(name: "Espontáneo"))
        _ = await store.addCue(atFrame: 42_000, phrase: .custom(phraseID: missing.id), leadIn: .bars(0), countIn: .none)
        await store.waitForPendingCueRender()
        await store.acknowledgeRoutingReview()
        for alert in store.alerts where alert.isDismissible {
            store.dismissAlert(alert)
        }
        await store.refreshEnginePoll()

        func measureFittingHeight(width: CGFloat, height: CGFloat) -> CGFloat {
            let root = MainLiveView(
                store: store,
                layoutSizeOverride: CGSize(width: width, height: height),
                enforceWindowMinimumFrame: false
            )
            .preferredColorScheme(.dark)
            let hosting = NSHostingView(rootView: root)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let wConstraint = hosting.widthAnchor.constraint(equalToConstant: width)
            wConstraint.isActive = true
            hosting.layoutSubtreeIfNeeded()
            let fit = hosting.fittingSize.height
            wConstraint.isActive = false
            return fit
        }

        // Modo edición
        XCTAssertLessThanOrEqual(measureFittingHeight(width: 1120, height: 700), 700.0)
        XCTAssertLessThanOrEqual(measureFittingHeight(width: 1440, height: 790), 790.0)

        // Modo en vivo (sin cueActionsToolbar, más espacio para onda y faders)
        await store.setLiveMode(true)
        XCTAssertLessThanOrEqual(measureFittingHeight(width: 1120, height: 700), 700.0)
        XCTAssertLessThanOrEqual(measureFittingHeight(width: 1440, height: 790), 790.0)
    }
}
