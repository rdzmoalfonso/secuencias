import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas completas de Entrega 3B Parte 1:
/// - Rutas por pista (A1, A2, 16 destinos, mono/estéreo, estéreo->mono/2, compartida, Sin salida, inexistente, sin chasquidos, precarga con rutas distintas)
/// - Rutas predeterminadas C1/C4 (1, 2, 3, 4, 6, 8, 9, 10, 18, 20 salidas) y detección de superposición C3
/// - Plantillas por dispositivo (A6: canción nueva, existente intacta, dispositivos distintos, conflictos)
/// - Migración v1 -> v2 (A7, C2, E8: coincidencia exacta de audio <= 1e-6, copia de seguridad, interrumpida, repetida, archivo dañado, otro dispositivo distinto)
/// - Gain (-12..+12 dB), Fader (-∞..+6 dB), combinado (+18 dB), Maestro por dispositivo y Medidores atómicos post-fader + clip (E2..E7)
/// - Rendimiento: 16 pistas estéreo con medidores activos vs apagados, 0 underruns (E4)
/// - Ajuste remoto G (8 de 16 conexiones simultáneas del mismo equipo + ociosas sin bloquear) y transición E11
final class PerTrackConsoleAndMigrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "PerTrackConsoleTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - C4: Rutas predeterminadas para 1, 2, 3, 4, 6, 8, 9, 10, 18 y 20 salidas

    func testDefaultRoutingForAllRequiredChannelCounts_C4() {
        let musicCategories: [TrackCategory] = [
            .drums, .percussion, .bass, .loops,
            .piano, .keys, .pads, .guitars,
            .vocals, .effects, .strings, .brass, .other
        ]

        // 1 salida: todo en 1
        for cat in TrackCategory.allCases {
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: 1), .mono(channel: 1))
        }

        // 2 salidas: 1 Click y Guía, 2 música
        XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.click, outputChannelCount: 2), .mono(channel: 1))
        XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.guide, outputChannelCount: 2), .mono(channel: 1))
        for cat in musicCategories {
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: 2), .mono(channel: 2))
        }

        // 3 salidas: 1 Click y Guía, 2–3 música en estéreo
        XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.click, outputChannelCount: 3), .mono(channel: 1))
        XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.guide, outputChannelCount: 3), .mono(channel: 1))
        for cat in musicCategories {
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: 3), .stereo(leftChannel: 2, rightChannel: 3))
        }

        // 4, 6, 8, 9 salidas: 1 Click, 2 Guía, 3–4 toda la música; NUNCA >= 5
        for count in [4, 6, 8, 9] {
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.click, outputChannelCount: count), .mono(channel: 1), "count=\(count)")
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.guide, outputChannelCount: count), .mono(channel: 2), "count=\(count)")
            for cat in musicCategories {
                let assigned = DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count)
                XCTAssertEqual(assigned, .stereo(leftChannel: 3, rightChannel: 4), "cat=\(cat) count=\(count)")
                XCTAssertTrue(assigned.referencedChannels.allSatisfy { $0 <= 4 }, "Nunca asignar >= 5 con \(count) salidas")
            }
        }

        // 10, 18, 20 salidas: 1 Click, 2 Guía, 3–4 bat/perc, 5–6 bajo/loops, 7–8 teclas/pads/guit, 9–10 voces/fx/demás; NUNCA > 10
        for count in [10, 18, 20] {
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.click, outputChannelCount: count), .mono(channel: 1))
            XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: TrackCategory.guide, outputChannelCount: count), .mono(channel: 2))
            for cat in [TrackCategory.drums, .percussion] {
                XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count), .stereo(leftChannel: 3, rightChannel: 4))
            }
            for cat in [TrackCategory.bass, .loops] {
                XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count), .stereo(leftChannel: 5, rightChannel: 6))
            }
            for cat in [TrackCategory.piano, .keys, .pads, .guitars] {
                XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count), .stereo(leftChannel: 7, rightChannel: 8))
            }
            for cat in [TrackCategory.vocals, .effects, .strings, .brass, .other] {
                XCTAssertEqual(DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count), .stereo(leftChannel: 9, rightChannel: 10))
            }
            for cat in TrackCategory.allCases {
                let assigned = DefaultRoutingFactory.defaultAssignment(for: cat, outputChannelCount: count)
                XCTAssertTrue(assigned.referencedChannels.allSatisfy { $0 <= 10 }, "Nunca asignar > 10 con \(count) salidas")
            }
        }

        // Con más de 2 salidas, Click y Guía nunca comparten salida con música.
        for count in [3, 4, 6, 8, 9, 10, 18, 20] {
            let cueChannels = Set(
                [TrackCategory.click, .guide].flatMap {
                    DefaultRoutingFactory.defaultAssignment(for: $0, outputChannelCount: count).referencedChannels
                }
            )
            let musicChannels = Set(
                musicCategories.flatMap {
                    DefaultRoutingFactory.defaultAssignment(for: $0, outputChannelCount: count).referencedChannels
                }
            )
            XCTAssertTrue(cueChannels.isDisjoint(with: musicChannels), "Click/Guía no deben compartir salida con música con \(count) salidas")
        }
    }

    // MARK: - C3 + Nombres de canal en dispositivo simulado

    func testCueMusicOverlapDetectionAndSimulatedChannelNames() {
        let miniFuse = AudioOutputDeviceInfo(
            uid: "minifuse-4",
            name: "MiniFuse 4",
            outputChannelCount: 6,
            channelNames: ["Out 1", "Out 2", "Aux L", "Aux R", "Loopback 1", "Loopback 2"]
        )
        let simBackend = SimulatedAudioOutputBackend(
            uid: miniFuse.uid,
            name: miniFuse.name,
            outputChannelCount: miniFuse.outputChannelCount,
            channelNames: miniFuse.channelNames
        )
        let dev = simBackend.availableDevices().first!
        XCTAssertEqual(OutputChannelAssignment.mono(channel: 3).formattedLabel(for: dev), "3 Aux L")
        XCTAssertEqual(OutputChannelAssignment.stereo(leftChannel: 3, rightChannel: 4).formattedLabel(for: dev), "3–4 Aux")
        XCTAssertEqual(OutputChannelAssignment.stereo(leftChannel: 5, rightChannel: 6).formattedLabel(for: dev), "5–6 Loopback")
        XCTAssertEqual(OutputChannelAssignment.unassigned.formattedLabel(for: dev), "Sin salida")

        let tClick = Track(name: "Click", originalFileName: "c.wav", originalFormat: .wav, relativeAudioPath: "c.wav", category: .click, channelCount: 1, frameCount: 4_800)
        let tGuide = Track(name: "Guía", originalFileName: "g.wav", originalFormat: .wav, relativeAudioPath: "g.wav", category: .guide, channelCount: 1, frameCount: 4_800)
        let tPiano = Track(name: "Piano", originalFileName: "p.wav", originalFormat: .wav, relativeAudioPath: "p.wav", category: .piano, channelCount: 2, frameCount: 4_800)
        let tracks = [tClick, tGuide, tPiano]

        // 1 salida predeterminada -> sin aviso
        let r1: [UUID: OutputChannelAssignment] = [tClick.id: .mono(channel: 1), tGuide.id: .mono(channel: 1), tPiano.id: .mono(channel: 1)]
        XCTAssertNil(DefaultRoutingFactory.detectCueMusicOverlap(tracks: tracks, routes: r1, outputChannelCount: 1))

        // 2 salidas predeterminada -> sin aviso
        let r2Default: [UUID: OutputChannelAssignment] = [tClick.id: .mono(channel: 1), tGuide.id: .mono(channel: 1), tPiano.id: .mono(channel: 2)]
        XCTAssertNil(DefaultRoutingFactory.detectCueMusicOverlap(tracks: tracks, routes: r2Default, outputChannelCount: 2))

        // 2 salidas modificada (música en 1–2) -> CON aviso
        let r2Overlap: [UUID: OutputChannelAssignment] = [tClick.id: .mono(channel: 1), tGuide.id: .mono(channel: 1), tPiano.id: .stereo(leftChannel: 1, rightChannel: 2)]
        let overlap2 = DefaultRoutingFactory.detectCueMusicOverlap(tracks: tracks, routes: r2Overlap, outputChannelCount: 2)
        XCTAssertEqual(overlap2?.sharedChannels, [1])

        // 6 salidas (MiniFuse 4: Click 1, Guía 2, música 1–2) -> CON aviso y recomendación 1, 2, 3–4
        let r6Overlap: [UUID: OutputChannelAssignment] = [tClick.id: .mono(channel: 1), tGuide.id: .mono(channel: 2), tPiano.id: .stereo(leftChannel: 1, rightChannel: 2)]
        let overlap6 = DefaultRoutingFactory.detectCueMusicOverlap(tracks: tracks, routes: r6Overlap, outputChannelCount: 6)
        XCTAssertEqual(overlap6?.sharedChannels, [1, 2])
        XCTAssertEqual(overlap6?.recommendedChanges.first(where: { $0.trackID == tPiano.id })?.recommendedAssignment, .stereo(leftChannel: 3, rightChannel: 4))
    }

    // MARK: - A1 y A2 con 16 destinos distintos, 20 saltos, 0 fuga y todas las modalidades de ruta

    func testPerTrack16DistinctDestinationsAlignmentAfter20SeeksAndZeroLeak_A1_A2() throws {
        let totalFrames: Int64 = 240_000 // 5 s
        let initialImpulse: Int64 = 350
        let seekTargets: [Int64] = [
            10_000, 75_000, 4_000, 140_000, 32_700,
            190_000, 65_600, 210_000, 1_000, 165_000,
            120_000, 225_000, 8_500, 155_000, 180_000,
            52_000, 130_000, 95_000, 200_000, 20_000
        ]
        var impulses = Set<Int64>([initialImpulse])
        for target in seekTargets { impulses.insert(target + 400) }

        // 16 pistas estéreo asignadas a 16 destinos mono distintos (salidas 1..16, sin límite de 6 buses!)
        var tracks: [Track] = []
        var urls: [UUID: URL] = [:]
        var routes: [UUID: OutputChannelAssignment] = [:]

        for idx in 0..<16 {
            let fileURL = tempDir.appendingPathComponent("pt16_\(idx).wav")
            let amp = Float(0.20 + Double(idx) * 0.02)
            try writeImpulseStereoWAV48k(to: fileURL, totalFrames: totalFrames, impulseFrames: impulses, leftAmp: amp, rightAmp: amp)
            let track = Track(
                name: "Inst \(idx + 1)",
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: idx == 0 ? .click : (idx == 1 ? .guide : .keys),
                channelCount: 2,
                frameCount: totalFrames
            )
            tracks.append(track)
            urls[track.id] = fileURL
            routes[track.id] = .mono(channel: idx + 1)
        }

        let song = Song(title: "16 Destinos", sourceFolderName: "16Dest", durationFrames: totalFrames, tracks: tracks)
        let backend = SimulatedAudioOutputBackend(uid: "sim-16", name: "Sim 16", outputChannelCount: 16)
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 32_768, rampDurationMs: 5.0, diskChunkFrames: 8_192)
        )

        _ = try engine.selectOutputDevice(uid: "sim-16")
        try engine.loadSong(song, audioURLResolver: { urls[$0.id]! })
        let val = try engine.applySongTrackRoutes(routes)
        XCTAssertTrue(val.isValid)
        try engine.play()

        // 1) A1 + A2 al iniciar: cada uno de los 16 canales recibe su impulso exacto en la misma muestra (0 skew)
        let initOut = backend.renderTotalFrames(1_024, blockSize: 256)
        var peakIndices: [Int] = []
        for ch in 0..<16 {
            let expectedAmp = Float(0.20 + Double(ch) * 0.02)
            let idx = peakIndex(in: initOut[ch])
            peakIndices.append(idx)
            XCTAssertEqual(initOut[ch][idx], expectedAmp, accuracy: 1e-4, "Canal \(ch + 1)")
            XCTAssertEqual(initOut[ch][idx - 1], 0.0, accuracy: 1e-6)
            XCTAssertEqual(initOut[ch][idx + 1], 0.0, accuracy: 1e-6)
        }
        XCTAssertEqual(Set(peakIndices).count, 1, "Las 16 pistas deben coincidir en exactamente 0 muestras")

        // 2) 20 saltos
        for (i, target) in seekTargets.enumerated() {
            XCTAssertTrue(engine.seek(toFrame: target, waitForPrefillTimeoutMs: 2_000), "Salto \(i + 1)")
            let cap = backend.renderTotalFrames(1_536, blockSize: 256)
            var stepIndices: [Int] = []
            for ch in 0..<16 {
                let expectedAmp = Float(0.20 + Double(ch) * 0.02)
                let idx = peakIndex(in: cap[ch])
                stepIndices.append(idx)
                XCTAssertEqual(cap[ch][idx], expectedAmp, accuracy: 1e-4)
            }
            XCTAssertEqual(Set(stepIndices).count, 1, "Desfase tras salto \(i + 1)")
            XCTAssertEqual(Set(engine.activeTrackTimelineFrames()).count, 1)
        }
        XCTAssertEqual(engine.diagnostics().underrunCount, 0)

        // 3) A2 aislamiento individual: silenciar todas excepto pista 11 -> cero fuga en los otros 15 canales
        engine.setTrackSolo(true, trackID: tracks[10].id)
        XCTAssertTrue(engine.seek(toFrame: 0, waitForPrefillTimeoutMs: 2_000))
        let isoOut = backend.renderTotalFrames(1_024, blockSize: 256)
        for ch in 0..<16 {
            let pk = isoOut[ch].map { abs($0) }.max() ?? 0
            if ch == 10 {
                XCTAssertEqual(pk, Float(0.20 + 10.0 * 0.02), accuracy: 1e-4)
            } else {
                XCTAssertEqual(pk, 0.0, accuracy: 1e-7, "Cero fuga al canal \(ch + 1)")
            }
        }
    }

    // MARK: - Modalidades de ruta: mono/estéreo, estéreo->mono/2, compartida, Sin salida, inexistente, asignación múltiple, fade con Click/Guía en cualquier salida

    func testAllRouteModesSharedUnassignedInvalidBatchAssignAndFadeCueAnywhere() throws {
        let frames: Int64 = 48_000
        let urlStereo = tempDir.appendingPathComponent("stereo.wav")
        let urlMono = tempDir.appendingPathComponent("mono.wav")
        let urlClick = tempDir.appendingPathComponent("click.wav")
        let urlGuide = tempDir.appendingPathComponent("guide.wav")
        let urlOther = tempDir.appendingPathComponent("other.wav")

        try writeStereoConstantWAV48k(to: urlStereo, totalFrames: frames, leftValue: 0.60, rightValue: 0.20)
        try writeMonoConstantWAV48k(to: urlMono, totalFrames: frames, value: 0.30)
        try writeMonoConstantWAV48k(to: urlClick, totalFrames: frames, value: 0.40)
        try writeMonoConstantWAV48k(to: urlGuide, totalFrames: frames, value: 0.35)
        try writeStereoConstantWAV48k(to: urlOther, totalFrames: frames, leftValue: 0.25, rightValue: 0.15)

        let tStereo = Track(name: "Synth", originalFileName: "stereo.wav", originalFormat: .wav, relativeAudioPath: "stereo.wav", category: .keys, channelCount: 2, frameCount: frames)
        let tMono = Track(name: "Bajo", originalFileName: "mono.wav", originalFormat: .wav, relativeAudioPath: "mono.wav", category: .bass, channelCount: 1, frameCount: frames)
        let tClick = Track(name: "Click", originalFileName: "click.wav", originalFormat: .wav, relativeAudioPath: "click.wav", category: .click, channelCount: 1, frameCount: frames)
        let tGuide = Track(name: "Guía", originalFileName: "guide.wav", originalFormat: .wav, relativeAudioPath: "guide.wav", category: .guide, channelCount: 1, frameCount: frames)
        let tOther = Track(name: "FX", originalFileName: "other.wav", originalFormat: .wav, relativeAudioPath: "other.wav", category: .effects, channelCount: 2, frameCount: frames)

        let song = Song(title: "Modos", sourceFolderName: "Modos", durationFrames: frames, tracks: [tStereo, tMono, tClick, tGuide, tOther])
        let urls: [UUID: URL] = [tStereo.id: urlStereo, tMono.id: urlMono, tClick.id: urlClick, tGuide.id: urlGuide, tOther.id: urlOther]

        let backend = SimulatedAudioOutputBackend(uid: "sim-8ch", name: "Sim 8ch", outputChannelCount: 8)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-8ch")
        try engine.loadSong(song, audioURLResolver: { urls[$0.id]! })

        // Configurar todos los casos a la vez:
        // - tStereo (estéreo 0.6/0.2) -> mono salida 1: debe dar (0.6 + 0.2) * 0.5 = 0.40
        // - tMono (mono 0.3) -> par estéreo 2–3: debe dar 0.30 en canal 2 y 0.30 en canal 3
        // - tClick -> mono salida 7 (cualquier salida!)
        // - tGuide -> mono salida 8 (cualquier salida!)
        // - tOther -> .unassigned ("Sin salida") -> silencio total
        let routes: [UUID: OutputChannelAssignment] = [
            tStereo.id: .mono(channel: 1),
            tMono.id: .stereo(leftChannel: 2, rightChannel: 3),
            tClick.id: .mono(channel: 7),
            tGuide.id: .mono(channel: 8),
            tOther.id: .unassigned
        ]
        let val = try engine.applySongTrackRoutes(routes)
        XCTAssertTrue(val.isValid)

        try engine.play()
        let out1 = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(out1[0][512], 0.40, accuracy: 1e-4, "Estéreo a mono = (L+R)*0.5")
        XCTAssertEqual(out1[1][512], 0.30, accuracy: 1e-4, "Mono a estéreo L")
        XCTAssertEqual(out1[2][512], 0.30, accuracy: 1e-4, "Mono a estéreo R")
        XCTAssertEqual(out1[3][512], 0.0, accuracy: 1e-7)
        XCTAssertEqual(out1[4][512], 0.0, accuracy: 1e-7)
        XCTAssertEqual(out1[5][512], 0.0, accuracy: 1e-7)
        XCTAssertEqual(out1[6][512], 0.40, accuracy: 1e-4, "Click en salida 7")
        XCTAssertEqual(out1[7][512], 0.35, accuracy: 1e-4, "Guía en salida 8")

        // Asignación múltiple (A3): mandar tStereo y tOther juntos a salida 5–6 (compartida!)
        let batchVal = try engine.setTrackOutputs(.stereo(leftChannel: 5, rightChannel: 6), forTrackIDs: [tStereo.id, tOther.id])
        XCTAssertTrue(batchVal.isValid)
        let out2 = backend.renderTotalFrames(1_024, blockSize: 256)
        // En salida 5 (L): 0.60 + 0.25 = 0.85; en salida 6 (R): 0.20 + 0.15 = 0.35; salida 1 ahora en 0
        XCTAssertEqual(out2[0][800], 0.0, accuracy: 1e-6)
        XCTAssertEqual(out2[4][800], 0.85, accuracy: 1e-4)
        XCTAssertEqual(out2[5][800], 0.35, accuracy: 1e-4)

        // Salida inexistente (A8): mandar tOther a par 9–10 en dispositivo de 8 canales -> aviso + silencio, nunca a otro canal!
        let invVal = try engine.setTrackOutputs(.stereo(leftChannel: 9, rightChannel: 10), forTrackIDs: [tOther.id])
        XCTAssertFalse(invVal.isValid)
        XCTAssertEqual(invVal.invalidTracks.map(\.trackID), [tOther.id])
        let out3 = backend.renderTotalFrames(1_024, blockSize: 256)
        // En salida 5-6 solo queda tStereo (0.60 / 0.20) y ningún otro canal recibe tOther
        XCTAssertEqual(out3[4][800], 0.60, accuracy: 1e-4)
        XCTAssertEqual(out3[5][800], 0.20, accuracy: 1e-4)

        // Fade musical con Click en 7 y Guía en 8: Click y Guía NO bajan, la música baja a 0!
        engine.triggerMusicalFadeOut(durationSeconds: 0.05)
        let fadeOut = backend.renderTotalFrames(3_584, blockSize: 256)
        XCTAssertEqual(fadeOut[6].last ?? 0, 0.40, accuracy: 1e-4, "Click en salida 7 no baja con fade")
        XCTAssertEqual(fadeOut[7].last ?? 0, 0.35, accuracy: 1e-4, "Guía en salida 8 no baja con fade")
        XCTAssertEqual(fadeOut[4].last ?? 1, 0.0, accuracy: 1e-5, "Música en 5 baja a 0")
        XCTAssertEqual(fadeOut[1].last ?? 1, 0.0, accuracy: 1e-5, "Música en 2 baja a 0")
    }

    // MARK: - A9: Precarga con rutas y volúmenes distintos en paso continuo desde la primera muestra

    func testPreloadedSongUsesItsOwnRoutesAndVolumesFromFirstSampleInContinuousTransition_A9() throws {
        let frames1: Int64 = 2_400
        let frames2: Int64 = 4_800
        let url1 = tempDir.appendingPathComponent("s1.wav")
        let url2 = tempDir.appendingPathComponent("s2.wav")
        try writeStereoConstantWAV48k(to: url1, totalFrames: frames1, leftValue: 0.40, rightValue: 0.40)
        try writeStereoConstantWAV48k(to: url2, totalFrames: frames2, leftValue: 0.50, rightValue: 0.50)

        let t1 = Track(name: "Piano 1", originalFileName: "s1.wav", originalFormat: .wav, relativeAudioPath: "s1.wav", category: .piano, channelCount: 2, frameCount: frames1, volume: 0.5)
        let t2 = Track(name: "Piano 2", originalFileName: "s2.wav", originalFormat: .wav, relativeAudioPath: "s2.wav", category: .piano, channelCount: 2, frameCount: frames2, volume: 1.0, gainDB: 6.0)
        let song1 = Song(title: "Song 1", sourceFolderName: "S1", durationFrames: frames1, tracks: [t1])
        let song2 = Song(title: "Song 2", sourceFolderName: "S2", durationFrames: frames2, tracks: [t2])

        let routingStore = try RoutingStore(rootURL: tempDir.appendingPathComponent("PreloadRoutes"))
        let dev = AudioOutputDeviceInfo(uid: "sim-10", name: "Sim 10", outputChannelCount: 10)
        // Canción 1 -> salidas 3–4; Canción 2 -> salidas 9–10!
        try routingStore.setSongRoutes([t1.id: .stereo(leftChannel: 3, rightChannel: 4)], forSongID: song1.id, device: dev)
        try routingStore.setSongRoutes([t2.id: .stereo(leftChannel: 9, rightChannel: 10)], forSongID: song2.id, device: dev)

        let backend = SimulatedAudioOutputBackend(devices: [dev])
        let engine = AudioEngine(backend: backend, routingStore: routingStore, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: dev.uid)

        let urlMap: [UUID: URL] = [t1.id: url1, t2.id: url2]
        try engine.loadSong(song1, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .continueToNext)
        try engine.preloadNextSong(song2, audioURLResolver: { urlMap[$0.id]! }, transitionMode: .waitAtNext)
        try engine.play()

        let out = backend.renderTotalFrames(4_096, blockSize: 256)
        // Durante canción 1 (muestra 1000): ch 3-4 = 0.40 * 0.5 = 0.20; ch 9-10 = 0.0
        XCTAssertEqual(out[2][1_000], 0.20, accuracy: 1e-4)
        XCTAssertEqual(out[8][1_000], 0.0, accuracy: 1e-7)

        // Desde la primera muestra de canción 2 (tras muestra 2400): ch 3-4 = 0.0 absoluto, ch 9-10 suena con su volumen (+6 dB => ~0.9976)!
        let s2LeakOnOldCh = out[2][2_401..<4_000].map { abs($0) }.max() ?? 1.0
        XCTAssertEqual(s2LeakOnOldCh, 0.0, accuracy: 1e-7, "La canción precargada nunca debe filtrarse a la ruta de la canción 1")
        let expectedS2 = 0.50 * MixerGainBounds.linearGain(fromDecibels: 6.0)
        XCTAssertEqual(out[8][3_000], expectedS2, accuracy: 1e-3, "Canción 2 debe usar sus propias rutas y ganancia desde el inicio")
        XCTAssertEqual(out[9][3_000], expectedS2, accuracy: 1e-3)
    }

    // MARK: - A6: Plantillas por dispositivo (canción nueva, existente intacta, dispositivos distintos, conflictos)

    func testDeviceTemplateNewSongExistingIntactDifferentDevicesAndConflicts_A6() throws {
        let store = try RoutingStore(rootURL: tempDir.appendingPathComponent("Templates"))
        let devA = AudioOutputDeviceInfo(uid: "dev-a", name: "Interfaz A", outputChannelCount: 10)
        let devB = AudioOutputDeviceInfo(uid: "dev-b", name: "Interfaz B", outputChannelCount: 6)

        let tClick = Track(name: "Click", originalFileName: "c.wav", originalFormat: .wav, relativeAudioPath: "c.wav", category: .click, channelCount: 1, frameCount: 4_800)
        let tGtr1 = Track(name: "Guitarra 1", originalFileName: "g1.wav", originalFormat: .wav, relativeAudioPath: "g1.wav", category: .guitars, channelCount: 2, frameCount: 4_800)
        let tGtr2 = Track(name: "Guitarra 2", originalFileName: "g2.wav", originalFormat: .wav, relativeAudioPath: "g2.wav", category: .guitars, channelCount: 2, frameCount: 4_800)
        let songSource = Song(title: "Base", sourceFolderName: "Base", durationFrames: 4_800, tracks: [tClick, tGtr1, tGtr2])

        // Canción existente con rutas propias en devA
        let eClick = Track(name: "Click E", originalFileName: "c.wav", originalFormat: .wav, relativeAudioPath: "c.wav", category: .click, channelCount: 1, frameCount: 4_800)
        let eGtr = Track(name: "Gtr E", originalFileName: "g.wav", originalFormat: .wav, relativeAudioPath: "g.wav", category: .guitars, channelCount: 2, frameCount: 4_800)
        let existingSong = Song(title: "Existente", sourceFolderName: "Ex", durationFrames: 4_800, tracks: [eClick, eGtr])
        try store.setSongRoutes([eClick.id: .mono(channel: 9), eGtr.id: .mono(channel: 10)], forSongID: existingSong.id, device: devA)

        // En songSource, las 2 guitarras tienen salidas distintas -> conflicto detectado!
        try store.setSongRoutes([
            tClick.id: .mono(channel: 2),
            tGtr1.id: .stereo(leftChannel: 3, rightChannel: 4),
            tGtr2.id: .stereo(leftChannel: 5, rightChannel: 6)
        ], forSongID: songSource.id, device: devA)

        let conflicts = store.analyzeTemplateConflicts(for: songSource, device: devA)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.category, .guitars)
        XCTAssertEqual(conflicts.first?.options.count, 2)

        // Guardar plantilla eligiendo 5–6 para guitarras en devA
        _ = try store.saveDeviceTemplate(from: songSource, device: devA, resolvedConflicts: [.guitars: .stereo(leftChannel: 5, rightChannel: 6)])

        // 1) Canción NUEVA en devA toma las salidas de la plantilla
        let nClick = Track(name: "Click N", originalFileName: "c.wav", originalFormat: .wav, relativeAudioPath: "c.wav", category: .click, channelCount: 1, frameCount: 4_800)
        let nGtr = Track(name: "Gtr N", originalFileName: "g.wav", originalFormat: .wav, relativeAudioPath: "g.wav", category: .guitars, channelCount: 2, frameCount: 4_800)
        let newSong = Song(title: "Nueva", sourceFolderName: "Nueva", durationFrames: 4_800, tracks: [nClick, nGtr])

        let newRoutesDevA = store.resolvedRoutes(for: newSong, device: devA)
        XCTAssertEqual(newRoutesDevA[nClick.id], .mono(channel: 2))
        XCTAssertEqual(newRoutesDevA[nGtr.id], .stereo(leftChannel: 5, rightChannel: 6))

        // 2) Canción EXISTENTE con rutas en devA quedó intacta!
        let existingRoutesDevA = store.resolvedRoutes(for: existingSong, device: devA)
        XCTAssertEqual(existingRoutesDevA[eClick.id], .mono(channel: 9))
        XCTAssertEqual(existingRoutesDevA[eGtr.id], .mono(channel: 10))

        // 3) Dispositivo distinto (devB, 6 canales) sin plantilla usa predeterminadas de C1 (Click=1, Gtr=3–4)
        let newRoutesDevB = store.resolvedRoutes(for: newSong, device: devB)
        XCTAssertEqual(newRoutesDevB[nClick.id], .mono(channel: 1))
        XCTAssertEqual(newRoutesDevB[nGtr.id], .stereo(leftChannel: 3, rightChannel: 4))
    }

    // MARK: - A7, C2, E8: Migración v1 -> v2 (audio coincide <= 1e-6, backup, interrumpida, repetida, dañada, otro dispositivo distinto)

    func testMigrationAudioIdentityWithin1e6BackupInterruptionRepeatDamagedAndDifferentDeviceWarning() throws {
        let wsRoot = tempDir.appendingPathComponent("MigWS", isDirectory: true)
        let songsDir = wsRoot.appendingPathComponent("Songs", isDirectory: true)
        try FileManager.default.createDirectory(at: songsDir, withIntermediateDirectories: true)

        let frames: Int64 = 4_800
        let songID = UUID()
        let songFolder = songsDir.appendingPathComponent(songID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)

        let clickRel = "Songs/\(songID.uuidString)/click.wav"
        let guideRel = "Songs/\(songID.uuidString)/guide.wav"
        let drumsRel = "Songs/\(songID.uuidString)/drums.wav"
        let keysRel = "Songs/\(songID.uuidString)/keys.wav"
        let bassRel = "Songs/\(songID.uuidString)/bass.wav"

        try writeMonoConstantWAV48k(to: wsRoot.appendingPathComponent(clickRel), totalFrames: frames, value: 0.25)
        try writeMonoConstantWAV48k(to: wsRoot.appendingPathComponent(guideRel), totalFrames: frames, value: 0.20)
        try writeStereoConstantWAV48k(to: wsRoot.appendingPathComponent(drumsRel), totalFrames: frames, leftValue: 0.12, rightValue: 0.08)
        try writeStereoConstantWAV48k(to: wsRoot.appendingPathComponent(keysRel), totalFrames: frames, leftValue: 0.15, rightValue: 0.10)
        try writeStereoConstantWAV48k(to: wsRoot.appendingPathComponent(bassRel), totalFrames: frames, leftValue: 0.30, rightValue: 0.30)

        // Escenario MiniFuse 4 (C2) + volúmenes y mutes de grupo (E8):
        // - Click: track vol 0.8, bus vol 0.9 -> salida 1 (mono), ganancia 0.72
        // - Guía: track vol 1.0, bus vol 1.0 -> salida 2 (mono), ganancia 1.0
        // - Batería: track vol 1.5, bus vol 1.5 -> salida 1–2 (estéreo!), ganancia 2.25 (> +6 dB -> fader +6 dB + gain compensatorio!)
        // - Teclas: track vol 0.7, bus vol 0.6 -> salida 1–2 (estéreo!), ganancia 0.42
        // - Bajo: track vol 1.0, bus MUTED (isMuted: true) -> salida 1–2, debe quedar en 0.0!
        let tClick = Track(name: "Click", originalFileName: "click.wav", originalFormat: .wav, relativeAudioPath: clickRel, category: .click, busID: .click, channelCount: 1, frameCount: frames, volume: 0.8)
        let tGuide = Track(name: "Guía", originalFileName: "guide.wav", originalFormat: .wav, relativeAudioPath: guideRel, category: .guide, busID: .guide, channelCount: 1, frameCount: frames, volume: 1.0)
        let tDrums = Track(name: "Batería", originalFileName: "drums.wav", originalFormat: .wav, relativeAudioPath: drumsRel, category: .drums, busID: .drumsAndPercussion, channelCount: 2, frameCount: frames, volume: 1.5)
        let tKeys = Track(name: "Teclas", originalFileName: "keys.wav", originalFormat: .wav, relativeAudioPath: keysRel, category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: frames, volume: 0.7)
        let tBass = Track(name: "Bajo", originalFileName: "bass.wav", originalFormat: .wav, relativeAudioPath: bassRel, category: .bass, busID: .bassAndLoops, channelCount: 2, frameCount: frames, volume: 1.0)
        let song = Song(id: songID, title: "MiniFuse Culto", sourceFolderName: "MF", durationFrames: frames, tracks: [tClick, tGuide, tDrums, tKeys, tBass])

        let miniFuseProfile = DeviceRoutingProfile(
            deviceUID: "arturia-minifuse4",
            deviceName: "MiniFuse 4",
            lastKnownOutputChannelCount: 6,
            buses: [
                BusMixState(busID: .click, volume: 0.9, isMuted: false, outputAssignment: .mono(channel: 1)),
                BusMixState(busID: .guide, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 2)),
                BusMixState(busID: .drumsAndPercussion, volume: 1.5, isMuted: false, outputAssignment: .stereo(leftChannel: 1, rightChannel: 2)),
                BusMixState(busID: .bassAndLoops, volume: 1.0, isMuted: true, outputAssignment: .stereo(leftChannel: 1, rightChannel: 2)),
                BusMixState(busID: .keysPadsAndGuitars, volume: 0.6, isMuted: false, outputAssignment: .stereo(leftChannel: 1, rightChannel: 2)),
                BusMixState(busID: .vocalsEffectsAndOther, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 1, rightChannel: 2))
            ]
        )
        let otherDeviceProfile = DeviceRoutingProfile(
            deviceUID: "umc-1820",
            deviceName: "UMC1820",
            lastKnownOutputChannelCount: 18,
            buses: [
                BusMixState(busID: .click, volume: 0.5, isMuted: false, outputAssignment: .mono(channel: 1)),
                BusMixState(busID: .guide, volume: 1.0, isMuted: false, outputAssignment: .mono(channel: 2)),
                BusMixState(busID: .drumsAndPercussion, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 3, rightChannel: 4)),
                BusMixState(busID: .bassAndLoops, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 5, rightChannel: 6)),
                BusMixState(busID: .keysPadsAndGuitars, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 7, rightChannel: 8)),
                BusMixState(busID: .vocalsEffectsAndOther, volume: 1.0, isMuted: false, outputAssignment: .stereo(leftChannel: 9, rightChannel: 10))
            ]
        )

        struct V1LibraryDoc: Codable { var schemaVersion: Int; var songs: [Song] }
        let v1Lib = V1LibraryDoc(schemaVersion: 1, songs: [song])
        let v1Routing = LegacyRoutingDocumentV1(
            schemaVersion: 1,
            lastSelectedDeviceUID: miniFuseProfile.deviceUID,
            profilesByDeviceUID: [
                miniFuseProfile.deviceUID: miniFuseProfile,
                otherDeviceProfile.deviceUID: otherDeviceProfile
            ]
        )

        try AtomicFileStore.writeJSON(v1Lib, to: wsRoot.appendingPathComponent("library.json"))
        try AtomicFileStore.writeJSON(v1Routing, to: wsRoot.appendingPathComponent("routing.json"))

        // Referencia exacta de audio v1 por canal en MiniFuse 4 (6 canales):
        // Canal 1 (índice 0): Click (0.25 * 0.8 * 0.9 = 0.18) + Drums L (0.12 * 1.5 * 1.5 = 0.27) + Keys L (0.15 * 0.7 * 0.6 = 0.063) + Bass L (muted = 0) = 0.513
        // Canal 2 (índice 1): Guide (0.20 * 1.0 * 1.0 = 0.20) + Drums R (0.08 * 1.5 * 1.5 = 0.18) + Keys R (0.10 * 0.7 * 0.6 = 0.042) + Bass R (muted = 0) = 0.422
        // Canales 3..6 (índices 2..5): 0.0
        let expectedV1ChannelSamples: [Float] = [
            0.25 * 0.8 * 0.9 + 0.12 * 1.5 * 1.5 + 0.15 * 0.7 * 0.6,
            0.20 * 1.0 * 1.0 + 0.08 * 1.5 * 1.5 + 0.10 * 0.7 * 0.6,
            0.0, 0.0, 0.0, 0.0
        ]

        // 1) Abrir SequenceWorkspace dispara migración automática
        let workspace = try SequenceWorkspace(rootURL: wsRoot)
        XCTAssertTrue(workspace.migrationReport.didMigrate)
        XCTAssertEqual(workspace.migrationReport.migratedSongCount, 1)
        XCTAssertEqual(workspace.migrationReport.migratedDeviceCount, 2)
        XCTAssertEqual(workspace.migrationReport.devicesWithDifferentBusMix, ["UMC1820"])
        XCTAssertTrue(workspace.migrationReport.warningsES.contains { $0.contains("UMC1820") })

        // Verificar copia de seguridad intacta
        let backupDir = try XCTUnwrap(workspace.migrationReport.backupDirectoryURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("library.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("routing.json").path))

        // Verificar compensación por GAIN en Batería (2.25 > +6 dB) y mute en Bajo
        let migratedSong = try XCTUnwrap(workspace.library.song(id: songID))
        let migratedDrums = try XCTUnwrap(migratedSong.tracks.first(where: { $0.id == tDrums.id }))
        XCTAssertEqual(migratedDrums.volume, MixerGainBounds.maximum, accuracy: 1e-6)
        XCTAssertGreaterThan(migratedDrums.gainDB, 1.0)
        XCTAssertEqual(migratedDrums.combinedLinearGain, 2.25, accuracy: 1e-6)
        let migratedBass = try XCTUnwrap(migratedSong.tracks.first(where: { $0.id == tBass.id }))
        XCTAssertTrue(migratedBass.isMuted)

        // Verificar audio renderizado en MiniFuse 4: coincide con v1 dentro de tolerancia 1e-6!
        let miniFuseDev = AudioOutputDeviceInfo(uid: miniFuseProfile.deviceUID, name: miniFuseProfile.deviceName, outputChannelCount: 6)
        let backend = SimulatedAudioOutputBackend(devices: [miniFuseDev])
        let engine = AudioEngine(backend: backend, routingStore: workspace.routing, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: miniFuseDev.uid)
        try engine.loadSong(migratedSong, library: workspace.library)
        try engine.play()

        let rendered = backend.renderTotalFrames(1_024, blockSize: 256)
        for ch in 0..<6 {
            XCTAssertEqual(rendered[ch][512], expectedV1ChannelSamples[ch], accuracy: 1e-6, "Canal \(ch + 1) tras migrar debe coincidir con v1 dentro de 1e-6")
        }

        // Verificar que las salidas de MiniFuse 4 quedaron también como plantilla para canciones nuevas (C2 / A7)
        let brandNewPiano = Track(name: "Nuevo Piano", originalFileName: "x.wav", originalFormat: .wav, relativeAudioPath: "x.wav", category: .piano, channelCount: 2, frameCount: 4_800)
        let brandNewSong = Song(title: "Nueva", sourceFolderName: "N", durationFrames: 4_800, tracks: [brandNewPiano])
        XCTAssertEqual(workspace.routing.resolvedRoutes(for: brandNewSong, device: miniFuseDev)[brandNewPiano.id], .stereo(leftChannel: 1, rightChannel: 2))

        // 2) Migración REPETIDA: debe ser no-op y no duplicar volúmenes
        let repeatReport = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)
        XCTAssertFalse(repeatReport.didMigrate)
        let reopenedLib = try LibraryStore(rootURL: wsRoot)
        let repeatedDrums = try XCTUnwrap(reopenedLib.song(id: songID)?.tracks.first(where: { $0.id == tDrums.id }))
        XCTAssertEqual(repeatedDrums.combinedLinearGain, 2.25, accuracy: 1e-6, "Repetir migración nunca debe duplicar volúmenes")

        // 3) Migración INTERRUMPIDA: simular que el marcador falta y `library.json` quedó en v1 mientras `routing.json` ya está en v2
        let markerURL = backupDir.appendingPathComponent(".migration-v2-complete")
        try FileManager.default.removeItem(at: markerURL)
        try AtomicFileStore.writeJSON(v1Lib, to: wsRoot.appendingPathComponent("library.json"))

        let recoveredReport = try WorkspaceMigrator.migrateIfNeeded(in: wsRoot)
        XCTAssertTrue(recoveredReport.didMigrate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
        let recoveredLib = try LibraryStore(rootURL: wsRoot)
        let recoveredDrums = try XCTUnwrap(recoveredLib.song(id: songID)?.tracks.first(where: { $0.id == tDrums.id }))
        XCTAssertEqual(recoveredDrums.combinedLinearGain, 2.25, accuracy: 1e-6, "Recuperación tras interrupción debe producir resultado idéntico")

        // 4) Archivo DAÑADO: se avisa y se conserva sin borrar ni sobrescribir
        let damagedRoot = tempDir.appendingPathComponent("DamagedWS", isDirectory: true)
        try FileManager.default.createDirectory(at: damagedRoot, withIntermediateDirectories: true)
        let corruptBytes = Data("{ CORRUPT ROUTING JSON".utf8)
        let corruptRoutingURL = damagedRoot.appendingPathComponent("routing.json")
        try corruptBytes.write(to: corruptRoutingURL)

        let damagedReport = try WorkspaceMigrator.migrateIfNeeded(in: damagedRoot)
        XCTAssertFalse(damagedReport.didMigrate)
        XCTAssertEqual(damagedReport.damagedFiles, ["routing.json"])
        XCTAssertFalse(damagedReport.warningsES.isEmpty)
        XCTAssertEqual(try Data(contentsOf: corruptRoutingURL), corruptBytes, "El archivo dañado debe conservarse intacto")

        // Abrir SequenceWorkspace con routing.json dañado también avisa y conserva el archivo
        let damagedWS = try SequenceWorkspace(rootURL: damagedRoot)
        XCTAssertTrue(damagedWS.migrationReport.damagedFiles.contains("routing.json"))
        XCTAssertEqual(try Data(contentsOf: corruptRoutingURL), corruptBytes)
    }

    // MARK: - Gain, fader, maestro (+18 dB combinado, -∞ silencio) y Medidores post-fader + clip (E2..E7)

    func testGainFaderMasterExactDecibelsInfinitySilenceAndPostFaderMetersWithClip() throws {
        let frames: Int64 = 24_000
        let url = tempDir.appendingPathComponent("meter_test.wav")
        // Señal constante de 0.25 (-12.04 dBFS)
        try writeStereoConstantWAV48k(to: url, totalFrames: frames, leftValue: 0.25, rightValue: 0.25)

        let track = Track(name: "Piano", originalFileName: "meter_test.wav", originalFormat: .wav, relativeAudioPath: "meter_test.wav", category: .piano, channelCount: 2, frameCount: frames)
        let song = Song(title: "Meter", sourceFolderName: "M", durationFrames: frames, tracks: [track])

        let backend = SimulatedAudioOutputBackend(uid: "sim-m", name: "Sim M", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-m")
        try engine.loadSong(song, audioURLResolver: { _ in url })
        engine.setMeteringEnabled(true)
        try engine.play()

        // 1) Unity (0 dB gain, 0 dB fader, 0 dB master) -> 0.25
        let outUnity = backend.renderTotalFrames(512, blockSize: 256)
        let meterUnity = engine.consumeMeters()
        XCTAssertEqual(outUnity[6][400], 0.25, accuracy: 1e-4)
        XCTAssertEqual(meterUnity.trackPeaks.first ?? -1, 0.25, accuracy: 1e-3)
        XCTAssertEqual(meterUnity.masterPeak, 0.25, accuracy: 1e-3)
        XCTAssertEqual(meterUnity.trackClipped.first, false)
        XCTAssertFalse(meterUnity.masterClipped)

        // 2) Gain +12 dB y Fader +6 dB (= +18 dB combinado = ~7.943x) -> 0.25 * 7.94328 = 1.9858 (dispara clip!)
        engine.setTrackGainDB(12.0, trackID: track.id)
        engine.setTrackVolume(MixerGainBounds.maximum, trackID: track.id)
        // Renderizar suficiente audio para atravesar la rampa suave desde 1.0 hasta 7.943 (~1666 muestras) y medir en estado estable.
        _ = backend.renderTotalFrames(2_048, blockSize: 256)
        _ = engine.consumeMeters()
        let outMax = backend.renderTotalFrames(512, blockSize: 256)
        let meterMax = engine.consumeMeters()
        let expected18dB = 0.25 * MixerGainBounds.maxCombinedTrackLinear
        XCTAssertEqual(outMax[6][400], expected18dB, accuracy: 5e-3, "El motor debe soportar hasta +18 dB combinados sin limitar antes")
        XCTAssertEqual(meterMax.trackPeaks.first ?? 0, expected18dB, accuracy: 5e-3)
        XCTAssertEqual(meterMax.trackClipped.first, true, "Debe activar indicador de saturación al superar 0 dBFS (1.0)")
        XCTAssertTrue(meterMax.masterClipped)

        // Bajar fader a -∞ (0.0) incluso con GAIN en +12 dB -> silencio exacto!
        engine.setTrackVolume(0.0, trackID: track.id)
        let outInf = backend.renderTotalFrames(2_560, blockSize: 256)
        _ = engine.consumeMeters() // descartar rampa de bajada
        // Apagar indicador de saturación una vez que la señal ya bajó a silencio
        engine.clearTrackClip(trackIndex: 0)
        engine.clearMasterClip()
        let outSilent = backend.renderTotalFrames(512, blockSize: 256)
        let meterSilent = engine.consumeMeters()
        XCTAssertEqual(outInf[6].last ?? 1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(outSilent[6].map { abs($0) }.max() ?? 1, 0.0, accuracy: 1e-7, "-∞ debe ser silencio absoluto")
        XCTAssertEqual(meterSilent.trackPeaks.first ?? 1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(meterSilent.masterPeak, 0.0, accuracy: 1e-6)
        XCTAssertEqual(meterSilent.trackClipped.first, false)
        XCTAssertFalse(meterSilent.masterClipped)

        // 3) Fader maestro a -6 dB (~0.5012) con pista a 0 dB / 0 dB -> salida 0.25 * 0.5012 ≈ 0.1253
        engine.setTrackGainDB(0.0, trackID: track.id)
        engine.setTrackVolume(1.0, trackID: track.id)
        let minus6 = MixerGainBounds.linearGain(fromDecibels: -6.0)
        try engine.setMasterVolume(minus6)
        let outMaster = backend.renderTotalFrames(1_024, blockSize: 256)
        _ = engine.consumeMeters()
        let outMasterSteady = backend.renderTotalFrames(512, blockSize: 256)
        let meterMaster = engine.consumeMeters()
        XCTAssertEqual(outMaster[6].last ?? 0, 0.25 * minus6, accuracy: 1e-3)
        XCTAssertEqual(outMasterSteady[6][256], 0.25 * minus6, accuracy: 1e-3)
        XCTAssertEqual(meterMaster.trackPeaks.first ?? 0, 0.25, accuracy: 1e-3, "Medidor de pista es post-fader de pista")
        XCTAssertEqual(meterMaster.masterPeak, 0.25 * minus6, accuracy: 1e-3, "Medidor maestro es post-fader maestro")
    }

    // MARK: - Rendimiento E4: 16 pistas estéreo con medidores activos vs apagados, 0 underruns

    func testPerformance16StereoTracksMetersOnVsOffZeroUnderruns() throws {
        let totalFrames: Int64 = 192_000 // 4 segundos a 48 kHz
        var tracks: [Track] = []
        var urls: [UUID: URL] = [:]
        var routes: [UUID: OutputChannelAssignment] = [:]

        for idx in 0..<16 {
            let fileURL = tempDir.appendingPathComponent("perf_\(idx).wav")
            try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, leftValue: 0.04, rightValue: 0.03)
            let track = Track(
                name: "Perf \(idx + 1)",
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: idx == 0 ? .click : (idx == 1 ? .guide : .keys),
                channelCount: 2,
                frameCount: totalFrames
            )
            tracks.append(track)
            urls[track.id] = fileURL
            let pairStart = ((idx % 8) * 2) + 1
            routes[track.id] = .stereo(leftChannel: pairStart, rightChannel: pairStart + 1)
        }

        let song = Song(title: "Perf 16", sourceFolderName: "Perf", durationFrames: totalFrames, tracks: tracks)
        let backend = SimulatedAudioOutputBackend(uid: "sim-perf16", name: "Sim Perf 16", outputChannelCount: 16)
        let engine = AudioEngine(
            backend: backend,
            sleepController: MockSleepPreventionController(),
            configuration: AudioEngineConfiguration(ringBufferFrames: 65_536, rampDurationMs: 5.0, diskChunkFrames: 16_384)
        )
        _ = try engine.selectOutputDevice(uid: "sim-perf16")
        try engine.loadSong(song, audioURLResolver: { urls[$0.id]! })
        _ = try engine.applySongTrackRoutes(routes)
        try engine.play()

        let blocksToMeasure = 300 // 300 * 256 = 76 800 muestras = 1.6 s de audio a 48 kHz (budget por bloque = 5 333 µs)
        let blockFrames = 256
        let budgetUsPerBlock = (Double(blockFrames) / 48_000.0) * 1_000_000.0 // 5333.33 µs

        func measure(metersEnabled: Bool) -> (avgUs: Double, maxUs: Double, cpuPct: Double, underruns: UInt64) {
            engine.setMeteringEnabled(metersEnabled)
            XCTAssertTrue(engine.seek(toFrame: 0, waitForPrefillTimeoutMs: 2_000))
            // Calentamiento (10 bloques)
            for _ in 0..<10 { _ = backend.renderNextBlock(frameCount: blockFrames) }
            engine.resetDiagnostics()

            var sumUs: Double = 0.0
            for b in 0..<blocksToMeasure {
                _ = backend.renderNextBlock(frameCount: blockFrames)
                let d = engine.diagnostics()
                sumUs += d.lastCallbackDurationMicroseconds
                if metersEnabled && (b % 6 == 0) {
                    _ = engine.consumeMeters() // simular UI leyendo a ~30 fps
                }
                if (b + 1) % 16 == 0 {
                    usleep(1_000) // dar paso al hilo lector para no pedir más rápido que el disco
                }
            }
            let finalDiag = engine.diagnostics()
            let avg = sumUs / Double(blocksToMeasure)
            let cpu = (avg / budgetUsPerBlock) * 100.0
            return (avg, finalDiag.maxCallbackDurationMicroseconds, cpu, finalDiag.underrunCount)
        }

        let offStats = measure(metersEnabled: false)
        let onStats = measure(metersEnabled: true)

        print(String(
            format: "PERF_16_STEREO | MEDIDORES_OFF: avg=%.2f us, max=%.2f us, cpu=%.3f%%, underruns=%llu | MEDIDORES_ON: avg=%.2f us, max=%.2f us, cpu=%.3f%%, underruns=%llu",
            offStats.avgUs, offStats.maxUs, offStats.cpuPct, offStats.underruns,
            onStats.avgUs, onStats.maxUs, onStats.cpuPct, onStats.underruns
        ))

        XCTAssertEqual(offStats.underruns, 0, "Cero underruns con medidores apagados")
        XCTAssertEqual(onStats.underruns, 0, "Cero underruns con medidores activos")
        XCTAssertLessThan(onStats.avgUs, budgetUsPerBlock * 0.5, "El callback debe quedar muy por debajo del presupuesto de 5333 µs")
    }

    // MARK: - G: 8 conexiones simultáneas del mismo equipo de 16 globales + ociosas no bloquean

    func testRemoteAllows8SimultaneousRequestsFromSameAddressAndIdleConnectionsDoNotBlock_G() async throws {
        let defaultConfig = RemoteServerConfiguration()
        XCTAssertEqual(defaultConfig.maxConcurrentConnections, 16)
        XCTAssertEqual(defaultConfig.maxConnectionsPerRemoteAddress, 8)

        // 1) Tabla de admisión: 8 peticiones activas simultáneas de la misma IP se admiten todas
        var table = RemoteConnectionAdmissionTable(
            maxConcurrentConnections: defaultConfig.maxConcurrentConnections,
            maxConnectionsPerRemoteAddress: defaultConfig.maxConnectionsPerRemoteAddress
        )
        var activeIDs: [UUID] = []
        for _ in 0..<8 {
            let id = UUID()
            let decision = table.admit(id: id, remoteAddress: "192.168.1.42")
            XCTAssertEqual(decision, .accepted(evictedIDs: []))
            table.markHandlingRequest(id: id)
            activeIDs.append(id)
        }
        XCTAssertEqual(table.count, 8)

        // Un segundo equipo puede abrir hasta 8 conexiones más hasta completar las 16 globales
        var secondClientIdleIDs: [UUID] = []
        for _ in 0..<8 {
            let id = UUID()
            let decision = table.admit(id: id, remoteAddress: "192.168.1.99")
            XCTAssertEqual(decision, .accepted(evictedIDs: []))
            secondClientIdleIDs.append(id)
        }
        XCTAssertEqual(table.count, 16)

        // Las conexiones ociosas del segundo equipo NO bloquean a un tercer equipo: expulsa la ociosa más antigua
        let thirdClientID = UUID()
        let thirdDecision = table.admit(id: thirdClientID, remoteAddress: "192.168.1.105")
        XCTAssertEqual(thirdDecision, .accepted(evictedIDs: [secondClientIdleIDs[0]]))
        XCTAssertEqual(table.count, 16)

        // 2) En el enrutador: 8 órdenes simultáneas del mismo equipo se atienden todas (200 OK)
        final class FastBridge: RemoteControlBridge, @unchecked Sendable {
            func remoteStateSnapshot(forSession sessionID: UUID) async -> RemoteStateSnapshot { RemoteStateSnapshot() }
            func executeRemoteCommand(_ action: RemoteCommandAction, sessionID: UUID) async -> RemoteCommandExecutionOutcome {
                try? await Task.sleep(nanoseconds: 25_000_000)
                return .executed(messageES: "OK")
            }
            func clearPendingConfirmation(forSession sessionID: UUID) async {}
            func clearAllPendingConfirmations() async {}
        }

        let bridge = FastBridge()
        let router = RemoteControlRouter(
            configuration: RemoteServerConfiguration(port: 8080, bindLoopbackOnly: true),
            bridge: bridge,
            listeningPort: 8080
        )
        let code = router.regeneratePairingCode()
        let pairBody = try JSONSerialization.data(withJSONObject: ["code": code.code, "deviceName": "iPad"])
        let pairResp = await router.handle(RemoteHTTPRequest(
            method: "POST",
            rawTarget: "/api/pair",
            headers: ["host": "127.0.0.1:8080", "origin": "http://127.0.0.1:8080", "content-type": "application/json"],
            body: pairBody,
            remoteAddress: "192.168.1.42"
        ))
        let pairJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: pairResp.body) as? [String: Any])
        let token = try XCTUnwrap(pairJSON["token"] as? String)

        let statuses: [Int] = await withTaskGroup(of: Int.self) { group in
            for i in 0..<8 {
                group.addTask {
                    let body = try! JSONSerialization.data(withJSONObject: ["commandId": "sim-8-\(i)", "action": "returnToStart"])
                    let req = RemoteHTTPRequest(
                        method: "POST",
                        rawTarget: "/api/command",
                        headers: [
                            "host": "127.0.0.1:8080",
                            "origin": "http://127.0.0.1:8080",
                            "authorization": "Bearer \(token)",
                            "content-type": "application/json"
                        ],
                        body: body,
                        remoteAddress: "192.168.1.42"
                    )
                    let resp = await router.handle(req)
                    return resp.statusCode
                }
            }
            var results: [Int] = []
            for await s in group { results.append(s) }
            return results
        }
        XCTAssertEqual(statuses.count, 8)
        XCTAssertTrue(statuses.allSatisfy { $0 == 200 }, "Las 8 peticiones simultáneas del mismo equipo deben atenderse todas: \(statuses)")

        // 3) Verificar que la página web limita a 3 las peticiones simultáneas de volumen (G),
        //    reemplaza los buses por la consola por pista + maestro y quita setBusVolume (F1/F2)
        let html = RemoteWebClientHTML.document
        XCTAssertTrue(html.contains("MAX_CONCURRENT_VOLUME_REQUESTS = 3"))
        XCTAssertTrue(html.contains(#"id="mixerSection""#))
        XCTAssertFalse(html.contains("busVolumeSection"))
        XCTAssertFalse(html.contains("setBusVolume"))
    }

    // MARK: - Helpers WAV

    private func peakIndex(in samples: [Float]) -> Int {
        var bestIdx = -1
        var bestVal: Float = 0.0
        for (i, s) in samples.enumerated() {
            if abs(s) > bestVal {
                bestVal = abs(s)
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func writeStereoConstantWAV48k(to url: URL, totalFrames: Int64, leftValue: Float, rightValue: Float) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 8_192
        var buffer = Array(repeating: Float(0.0), count: chunkFrames * 2)
        for i in 0..<chunkFrames {
            buffer[i * 2] = leftValue
            buffer[i * 2 + 1] = rightValue
        }
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeMonoConstantWAV48k(to url: URL, totalFrames: Int64, value: Float) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 1)
        let chunkFrames = 8_192
        let buffer = Array(repeating: value, count: chunkFrames)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }

    private func writeImpulseStereoWAV48k(to url: URL, totalFrames: Int64, impulseFrames: Set<Int64>, leftAmp: Float, rightAmp: Float) throws {
        let writer = try PCM48kWAVWriter(url: url, channelCount: 2)
        let chunkFrames = 16_384
        var buffer = Array(repeating: Float(0.0), count: chunkFrames * 2)
        var written: Int64 = 0
        while written < totalFrames {
            let n = Int(min(Int64(chunkFrames), totalFrames - written))
            for i in 0..<(n * 2) { buffer[i] = 0.0 }
            for frame in 0..<n {
                let absFrame = written + Int64(frame)
                if impulseFrames.contains(absFrame) {
                    buffer[frame * 2] = leftAmp
                    buffer[frame * 2 + 1] = rightAmp
                }
            }
            try buffer.withUnsafeBufferPointer { ptr in
                try writer.write(samples: ptr, frameCount: n)
            }
            written += Int64(n)
        }
        try writer.finalize()
    }
}
