import Foundation
import XCTest
@testable import SequenceCore

/// Pruebas de mezcla por pista y por bus, ruteo multicanal discreto (A2), persistencia por interfaz y tono de prueba (R4).
final class BusRoutingAndMixingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestAudioFixtures.makeTemporaryDirectory(prefix: "BusRoutingTests")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// A2: Cada bus llega únicamente a sus canales asignados en una salida simulada de 10 canales.
    func testEachBusReachesOnlyAssignedChannelsInTenChannelOutput_A2() throws {
        let totalFrames: Int64 = 24_000
        let specs: [(bus: BusID, category: TrackCategory, leftVal: Float, rightVal: Float, expectedChannels: [Int])] = [
            (.click, .click, 0.40, 0.40, [0]),                       // Salida 1 (mono)
            (.guide, .guide, 0.35, 0.35, [1]),                       // Salida 2 (mono)
            (.drumsAndPercussion, .drums, 0.30, 0.20, [2, 3]),       // Salidas 3-4 (estéreo)
            (.bassAndLoops, .bass, 0.28, 0.18, [4, 5]),              // Salidas 5-6 (estéreo)
            (.keysPadsAndGuitars, .keys, 0.26, 0.16, [6, 7]),        // Salidas 7-8 (estéreo)
            (.vocalsEffectsAndOther, .vocals, 0.24, 0.14, [8, 9])    // Salidas 9-10 (estéreo)
        ]

        let backend = SimulatedAudioOutputBackend(
            uid: "sim-10ch",
            name: "Interfaz 10 Salidas",
            outputChannelCount: 10
        )
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        let report = try engine.selectOutputDevice(uid: "sim-10ch")
        XCTAssertTrue(report.validation.isValid)

        // 1) Probar cada bus aislado uno por uno para verificar cero fuga a los otros canales.
        for spec in specs {
            let fileURL = tempDir.appendingPathComponent("bus_\(spec.bus.rawValue).wav")
            try writeStereoConstantWAV48k(
                to: fileURL,
                totalFrames: totalFrames,
                leftValue: spec.leftVal,
                rightValue: spec.rightVal
            )
            let track = Track(
                name: spec.bus.displayNameES,
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: spec.category,
                busID: spec.bus,
                channelCount: 2,
                frameCount: totalFrames
            )
            let song = Song(
                title: "Aislamiento \(spec.bus.displayNameES)",
                sourceFolderName: "A2",
                durationFrames: totalFrames,
                tracks: [track]
            )

            try engine.loadSong(song, audioURLResolver: { _ in fileURL })
            try engine.play()

            let output = backend.renderTotalFrames(1_024, blockSize: 256)
            XCTAssertEqual(output.count, 10)

            // Evaluar muestra 512 (después de la rampa inicial de 240 muestras).
            for ch in 0..<10 {
                let sample = output[ch][512]
                if spec.expectedChannels.contains(ch) {
                    if spec.expectedChannels.count == 1 {
                        let expectedMono = (spec.leftVal + spec.rightVal) * 0.5
                        XCTAssertEqual(sample, expectedMono, accuracy: 1e-4, "Bus \(spec.bus) debe llegar a salida \(ch + 1)")
                    } else if ch == spec.expectedChannels[0] {
                        XCTAssertEqual(sample, spec.leftVal, accuracy: 1e-4, "Canal izquierdo de bus \(spec.bus) en salida \(ch + 1)")
                    } else {
                        XCTAssertEqual(sample, spec.rightVal, accuracy: 1e-4, "Canal derecho de bus \(spec.bus) en salida \(ch + 1)")
                    }
                } else {
                    let peak = output[ch].map { abs($0) }.max() ?? 0.0
                    XCTAssertEqual(
                        peak,
                        0.0,
                        accuracy: 1e-7,
                        "Bus \(spec.bus) no debe filtrarse al canal \(ch + 1) (pico=\(peak))"
                    )
                }
            }
            engine.stop(immediate: true)
        }

        // 2) Probar los 6 buses simultáneamente en una misma canción: sin mezcla automática a estéreo.
        var allTracks: [Track] = []
        var urlsByID: [UUID: URL] = [:]
        for spec in specs {
            let fileURL = tempDir.appendingPathComponent("bus_\(spec.bus.rawValue).wav")
            let track = Track(
                name: spec.bus.displayNameES,
                originalFileName: fileURL.lastPathComponent,
                originalFormat: .wav,
                relativeAudioPath: fileURL.lastPathComponent,
                category: spec.category,
                busID: spec.bus,
                channelCount: 2,
                frameCount: totalFrames
            )
            allTracks.append(track)
            urlsByID[track.id] = fileURL
        }

        let fullSong = Song(title: "Todos los buses", sourceFolderName: "A2Full", durationFrames: totalFrames, tracks: allTracks)
        try engine.loadSong(fullSong, audioURLResolver: { urlsByID[$0.id]! })
        try engine.play()

        let multiOut = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(multiOut[0][512], 0.40, accuracy: 1e-4)
        XCTAssertEqual(multiOut[1][512], 0.35, accuracy: 1e-4)
        XCTAssertEqual(multiOut[2][512], 0.30, accuracy: 1e-4)
        XCTAssertEqual(multiOut[3][512], 0.20, accuracy: 1e-4)
        XCTAssertEqual(multiOut[4][512], 0.28, accuracy: 1e-4)
        XCTAssertEqual(multiOut[5][512], 0.18, accuracy: 1e-4)
        XCTAssertEqual(multiOut[6][512], 0.26, accuracy: 1e-4)
        XCTAssertEqual(multiOut[7][512], 0.16, accuracy: 1e-4)
        XCTAssertEqual(multiOut[8][512], 0.24, accuracy: 1e-4)
        XCTAssertEqual(multiOut[9][512], 0.14, accuracy: 1e-4)
    }

    /// R4: Con 2 salidas, click y guía salen a la izquierda (1) y las pistas a la derecha (2).
    func testTwoOutputDefaultRoutesClickAndGuideLeftAndTracksRight() throws {
        let totalFrames: Int64 = 12_000
        let clickURL = tempDir.appendingPathComponent("click.wav")
        let guideURL = tempDir.appendingPathComponent("guide.wav")
        let drumsURL = tempDir.appendingPathComponent("drums.wav")
        let keysURL = tempDir.appendingPathComponent("keys.wav")

        try writeMonoConstantWAV48k(to: clickURL, totalFrames: totalFrames, value: 0.20)
        try writeMonoConstantWAV48k(to: guideURL, totalFrames: totalFrames, value: 0.15)
        try writeStereoConstantWAV48k(to: drumsURL, totalFrames: totalFrames, leftValue: 0.30, rightValue: 0.30)
        try writeStereoConstantWAV48k(to: keysURL, totalFrames: totalFrames, leftValue: 0.10, rightValue: 0.10)

        let tracks = [
            Track(name: "Click", originalFileName: "click.wav", originalFormat: .wav, relativeAudioPath: "click.wav", category: .click, busID: .click, channelCount: 1, frameCount: totalFrames),
            Track(name: "Guía", originalFileName: "guide.wav", originalFormat: .wav, relativeAudioPath: "guide.wav", category: .guide, busID: .guide, channelCount: 1, frameCount: totalFrames),
            Track(name: "Batería", originalFileName: "drums.wav", originalFormat: .wav, relativeAudioPath: "drums.wav", category: .drums, busID: .drumsAndPercussion, channelCount: 2, frameCount: totalFrames),
            Track(name: "Teclas", originalFileName: "keys.wav", originalFormat: .wav, relativeAudioPath: "keys.wav", category: .keys, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        ]
        let urls = [clickURL, guideURL, drumsURL, keysURL]
        let urlMap = Dictionary(uniqueKeysWithValues: zip(tracks.map(\.id), urls))
        let song = Song(title: "Stereo Split", sourceFolderName: "2ch", durationFrames: totalFrames, tracks: tracks)

        let backend = SimulatedAudioOutputBackend(uid: "sim-2ch", name: "Interfaz 2 Salidas", outputChannelCount: 2)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-2ch")
        try engine.loadSong(song, audioURLResolver: { urlMap[$0.id]! })
        try engine.play()

        let out = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(out.count, 2)
        // Izquierda (canal 1): Click (0.20) + Guía (0.15) = 0.35
        XCTAssertEqual(out[0][512], 0.35, accuracy: 1e-4)
        // Derecha (canal 2): Batería (0.30) + Teclas (0.10) = 0.40
        XCTAssertEqual(out[1][512], 0.40, accuracy: 1e-4)
    }

    /// R4 / UMC1820 / 32 canales: elegir cualquier canal disponible sin asumir que todos son analógicos (canales > 10 y hasta 32).
    func testArbitraryChannelRoutingOn20ChannelUMC1820And32ChannelInterface() throws {
        let totalFrames: Int64 = 12_000
        let fileURL = tempDir.appendingPathComponent("synth.wav")
        try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, leftValue: 0.42, rightValue: 0.21)

        let track = Track(
            name: "Synth",
            originalFileName: "synth.wav",
            originalFormat: .wav,
            relativeAudioPath: "synth.wav",
            category: .keys,
            busID: .keysPadsAndGuitars,
            channelCount: 2,
            frameCount: totalFrames
        )
        let song = Song(title: "Multicanal 32", sourceFolderName: "32ch", durationFrames: totalFrames, tracks: [track])

        let umc20 = AudioOutputDeviceInfo(
            uid: "usb-umc1820-sim",
            name: "UMC1820 Simulada",
            manufacturer: "Genérica",
            outputChannelCount: 20,
            channelNames: (1...20).map { $0 <= 10 ? "Line Out \($0)" : ($0 <= 12 ? "S/PDIF \($0 - 10)" : "ADAT \($0 - 12)") }
        )
        let console32 = AudioOutputDeviceInfo(
            uid: "usb-console-32ch",
            name: "Consola 32 Canales",
            outputChannelCount: 32
        )

        let backend = SimulatedAudioOutputBackend(devices: [umc20, console32])
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())

        // Probar canales 19-20 (ADAT 7-8) en la interfaz de 20 canales (ruta por pista).
        _ = try engine.selectOutputDevice(uid: umc20.uid)
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })
        let validation20 = try engine.setTrackOutputs(.stereo(leftChannel: 19, rightChannel: 20), forTrackIDs: [track.id])
        XCTAssertTrue(validation20.isValid)

        try engine.play()
        let out20 = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(out20.count, 20)
        XCTAssertEqual(out20[18][512], 0.42, accuracy: 1e-4)
        XCTAssertEqual(out20[19][512], 0.21, accuracy: 1e-4)
        for ch in 0..<18 {
            XCTAssertEqual(out20[ch].map { abs($0) }.max() ?? 0, 0.0, accuracy: 1e-7)
        }

        // Probar canales 31-32 en una interfaz de 32 canales (ruta por pista).
        _ = try engine.selectOutputDevice(uid: console32.uid)
        let validation32 = try engine.setTrackOutputs(.stereo(leftChannel: 31, rightChannel: 32), forTrackIDs: [track.id])
        XCTAssertTrue(validation32.isValid)

        try engine.play()
        let out32 = backend.renderTotalFrames(1_024, blockSize: 256)
        XCTAssertEqual(out32.count, 32)
        XCTAssertEqual(out32[30][512], 0.42, accuracy: 1e-4)
        XCTAssertEqual(out32[31][512], 0.21, accuracy: 1e-4)
        for ch in 0..<30 {
            XCTAssertEqual(out32[ch].map { abs($0) }.max() ?? 0, 0.0, accuracy: 1e-7)
        }
    }

    /// R4: Volumen, mute, solo y bus por pista; volumen y mute por bus; persistencia atómica de mezcla.
    func testTrackAndBusMixControlsAndPersistence() throws {
        let workspace = try SequenceWorkspace(rootURL: tempDir.appendingPathComponent("Workspace"))
        let totalFrames: Int64 = 16_000
        let urlA = tempDir.appendingPathComponent("a.wav")
        let urlB = tempDir.appendingPathComponent("b.wav")
        try writeStereoConstantWAV48k(to: urlA, totalFrames: totalFrames, leftValue: 0.4, rightValue: 0.4)
        try writeStereoConstantWAV48k(to: urlB, totalFrames: totalFrames, leftValue: 0.2, rightValue: 0.2)

        let trackA = Track(name: "Piano", originalFileName: "a.wav", originalFormat: .wav, relativeAudioPath: "a.wav", category: .piano, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let trackB = Track(name: "Guitarra", originalFileName: "b.wav", originalFormat: .wav, relativeAudioPath: "b.wav", category: .guitars, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "Mezcla", sourceFolderName: "Mix", durationFrames: totalFrames, tracks: [trackA, trackB])
        try workspace.library.addSong(song)

        // Verificar persistencia atómica de mezcla de pista en LibraryStore.
        let persisted = try workspace.library.updateTrackMix(
            songID: song.id,
            trackID: trackA.id,
            volume: 0.75,
            isMuted: false,
            isSolo: true,
            busID: .vocalsEffectsAndOther
        )
        XCTAssertEqual(persisted.tracks[0].volume, 0.75, accuracy: 1e-5)
        XCTAssertTrue(persisted.tracks[0].isSolo)
        XCTAssertEqual(persisted.tracks[0].busID, .vocalsEffectsAndOther)

        let reopenedWorkspace = try SequenceWorkspace(rootURL: workspace.rootURL)
        let reloadedSong = try XCTUnwrap(reopenedWorkspace.library.song(id: song.id))
        XCTAssertEqual(reloadedSong.tracks[0].volume, 0.75, accuracy: 1e-5)
        XCTAssertTrue(reloadedSong.tracks[0].isSolo)
        XCTAssertEqual(reloadedSong.tracks[0].busID, .vocalsEffectsAndOther)

        // Probar controles en vivo en AudioEngine.
        let backend = SimulatedAudioOutputBackend(uid: "sim-mix", name: "Sim Mix", outputChannelCount: 10)
        let engine = AudioEngine(
            backend: backend,
            routingStore: workspace.routing,
            sleepController: MockSleepPreventionController()
        )
        _ = try engine.selectOutputDevice(uid: "sim-mix")
        try engine.loadSong(song, audioURLResolver: { $0.id == trackA.id ? urlA : urlB })
        try engine.play()

        // Ambas pistas en bus keysPadsAndGuitars (salidas 7-8 -> índices 6-7): 0.4 + 0.2 = 0.6
        var out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][400], 0.6, accuracy: 1e-4)

        // Solo en trackB -> solo suena 0.2
        engine.setTrackSolo(true, trackID: trackB.id)
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][400], 0.2, accuracy: 1e-4)

        // Quitar solo, bajar volumen de trackA a 0.5 -> 0.4*0.5 + 0.2 = 0.4
        engine.setTrackSolo(false, trackID: trackB.id)
        engine.setTrackVolume(0.5, trackID: trackA.id)
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][400], 0.4, accuracy: 1e-4)

        // Reasignar trackB directamente a salidas 5-6 (índices 4-5; con rampa 240 baja + 240 sube = 480 muestras)
        _ = try engine.setTrackOutputs(.stereo(leftChannel: 5, rightChannel: 6), forTrackIDs: [trackB.id])
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][500], 0.2, accuracy: 1e-4)
        XCTAssertEqual(out[4][500], 0.2, accuracy: 1e-4)

        // Fader maestro a 0.5 -> afecta todas las salidas (ch 7 = 0.1, ch 5 = 0.1)
        try engine.setMasterVolume(0.5)
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][400], 0.1, accuracy: 1e-4)
        XCTAssertEqual(out[4][400], 0.1, accuracy: 1e-4)

        // Mute del maestro -> todas las salidas en silencio sin perder el nivel del fader, aunque se mueva entretanto
        engine.setMasterMuted(true)
        try engine.setMasterVolume(0.25)
        try engine.setMasterVolume(0.5)
        out = backend.renderTotalFrames(512, blockSize: 256)
        for channel in out { XCTAssertEqual(channel[500], 0.0, accuracy: 1e-6) }
        XCTAssertEqual(engine.currentMasterVolume(), 0.5, accuracy: 1e-6)
        engine.setMasterMuted(false)
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[6][500], 0.1, accuracy: 1e-4)

        // Mute de trackB -> salida 5 en 0.0 mientras trackA sigue en salida 7
        engine.setTrackMuted(true, trackID: trackB.id)
        out = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertEqual(out[4][400], 0.0, accuracy: 1e-5)
        XCTAssertEqual(out[6][400], 0.1, accuracy: 1e-4)
    }

    /// R4 / A6 / A8: La ruta se guarda por canción y dispositivo; al cambiar de interfaz pide revisar la ruta
    /// y avisa si una pista apunta a una salida que no existe (dejándola en silencio).
    func testRoutingPersistsPerDeviceAndWarnsOnMissingOutputs() throws {
        let storeRoot = tempDir.appendingPathComponent("RoutingStore")
        let routingStore = try RoutingStore(rootURL: storeRoot)

        let totalFrames: Int64 = 12_000
        let urlClick = tempDir.appendingPathComponent("r_click.wav")
        let urlKeys = tempDir.appendingPathComponent("r_keys.wav")
        let urlVocals = tempDir.appendingPathComponent("r_vocals.wav")
        try writeMonoConstantWAV48k(to: urlClick, totalFrames: totalFrames, value: 0.4)
        try writeStereoConstantWAV48k(to: urlKeys, totalFrames: totalFrames, leftValue: 0.3, rightValue: 0.3)
        try writeStereoConstantWAV48k(to: urlVocals, totalFrames: totalFrames, leftValue: 0.25, rightValue: 0.25)

        let tClick = Track(name: "Click", originalFileName: "r_click.wav", originalFormat: .wav, relativeAudioPath: "r_click.wav", category: .click, channelCount: 1, frameCount: totalFrames)
        let tKeys = Track(name: "Teclas", originalFileName: "r_keys.wav", originalFormat: .wav, relativeAudioPath: "r_keys.wav", category: .keys, channelCount: 2, frameCount: totalFrames)
        let tVocals = Track(name: "Voces", originalFileName: "r_vocals.wav", originalFormat: .wav, relativeAudioPath: "r_vocals.wav", category: .vocals, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "Persistencia", sourceFolderName: "Persist", durationFrames: totalFrames, tracks: [tClick, tKeys, tVocals])
        let urls: [UUID: URL] = [tClick.id: urlClick, tKeys.id: urlKeys, tVocals.id: urlVocals]

        let dev10 = AudioOutputDeviceInfo(uid: "dev-10", name: "Interfaz Culto 10ch", outputChannelCount: 10)
        let dev2 = AudioOutputDeviceInfo(uid: "dev-2", name: "Interfaz Ensayo 2ch", outputChannelCount: 2)
        let backend = SimulatedAudioOutputBackend(devices: [dev10, dev2])
        let engine = AudioEngine(
            backend: backend,
            routingStore: routingStore,
            sleepController: MockSleepPreventionController()
        )

        // Seleccionar interfaz 10ch, cargar canción y personalizar click -> salida 10 (mono).
        _ = try engine.selectOutputDevice(uid: dev10.uid)
        try engine.loadSong(song, audioURLResolver: { urls[$0.id]! })
        let valCustom = try engine.setTrackOutputs(.mono(channel: 10), forTrackIDs: [tClick.id])
        XCTAssertTrue(valCustom.isValid)
        engine.acknowledgeRoutingReview()
        XCTAssertFalse(engine.snapshot().requiresRoutingReview)

        // Cambiar a interfaz 2ch -> DEBE pedir revisar la ruta y aplicar predeterminados de 2 salidas a la canción.
        let switchReport = try engine.selectOutputDevice(uid: dev2.uid)
        XCTAssertTrue(switchReport.requiresRoutingReview)
        XCTAssertEqual(switchReport.previousDeviceUID, dev10.uid)
        XCTAssertTrue(switchReport.messagesES.contains { $0.contains("Revisa la ruta") })
        let routesDev2 = engine.activeTrackRoutes()
        XCTAssertEqual(routesDev2[tClick.id], .mono(channel: 1))
        XCTAssertEqual(routesDev2[tKeys.id], .mono(channel: 2))

        // Reabrir RoutingStore desde disco y comprobar que dev-10 conservó click -> salida 10.
        let reloadedStore = try RoutingStore(rootURL: storeRoot)
        let savedDev10Routes = reloadedStore.resolvedRoutes(for: song, device: dev10)
        XCTAssertEqual(savedDev10Routes[tClick.id], .mono(channel: 10))

        // Si dev-10 ahora reporta solo 6 salidas, validar debe advertir de las pistas que apuntan a 7-8, 9-10 y 10.
        let shrunkDev10 = AudioOutputDeviceInfo(uid: dev10.uid, name: dev10.name, outputChannelCount: 6)
        backend.addOrUpdateDevice(shrunkDev10)
        let shrunkReport = try engine.selectOutputDevice(uid: dev10.uid)
        XCTAssertFalse(shrunkReport.validation.isValid)
        XCTAssertTrue(shrunkReport.requiresRoutingReview)
        let invalidTrackIDs = Set(shrunkReport.validation.invalidTracks.map(\.trackID))
        XCTAssertTrue(invalidTrackIDs.contains(tClick.id))
        XCTAssertTrue(invalidTrackIDs.contains(tKeys.id))
        XCTAssertTrue(invalidTrackIDs.contains(tVocals.id))
        XCTAssertTrue(shrunkReport.validation.warningsES.allSatisfy { $0.contains("no existe") })
    }

    /// R4: Botón de prueba envía tono de bajo nivel solo a la salida elegida y está desactivado durante la reproducción.
    func testLowLevelTestToneRoutesToChosenChannelAndIsDisabledDuringPlayback() throws {
        let totalFrames: Int64 = 12_000
        let fileURL = tempDir.appendingPathComponent("song.wav")
        try writeStereoConstantWAV48k(to: fileURL, totalFrames: totalFrames, leftValue: 0.25, rightValue: 0.25)
        let track = Track(name: "Pad", originalFileName: "song.wav", originalFormat: .wav, relativeAudioPath: "song.wav", category: .pads, busID: .keysPadsAndGuitars, channelCount: 2, frameCount: totalFrames)
        let song = Song(title: "Test Tone Song", sourceFolderName: "TT", durationFrames: totalFrames, tracks: [track])

        let backend = SimulatedAudioOutputBackend(uid: "sim-tt", name: "Sim TT", outputChannelCount: 10)
        let engine = AudioEngine(backend: backend, sleepController: MockSleepPreventionController())
        _ = try engine.selectOutputDevice(uid: "sim-tt")
        try engine.loadSong(song, audioURLResolver: { _ in fileURL })

        // Enviar tono de prueba a la salida 7 (índice 6).
        try engine.startTestTone(channel: 7, frequencyHz: 1_000, amplitude: 0.1)
        XCTAssertTrue(engine.snapshot().isTestToneActive)

        let toneOut = backend.renderTotalFrames(1_024, blockSize: 256)
        let targetPeak = toneOut[6].map { abs($0) }.max() ?? 0.0
        XCTAssertGreaterThan(targetPeak, 0.05, "La salida elegida debe recibir el tono de prueba")
        XCTAssertLessThanOrEqual(targetPeak, 0.11, "El tono de prueba debe ser de bajo nivel")

        for ch in 0..<10 where ch != 6 {
            let otherPeak = toneOut[ch].map { abs($0) }.max() ?? 0.0
            XCTAssertEqual(otherPeak, 0.0, accuracy: 1e-7, "Ninguna otra salida debe recibir el tono de prueba")
        }

        // Al iniciar reproducción, el tono de prueba se desactiva y volver a pedirlo lanza error claro.
        try engine.play()
        _ = backend.renderTotalFrames(512, blockSize: 256)
        XCTAssertFalse(engine.snapshot().canPlayTestTone)
        XCTAssertThrowsError(try engine.startTestTone(channel: 7)) { error in
            XCTAssertEqual(error as? SequenceCoreError, .testToneUnavailableDuringPlayback)
        }

        // Canal fuera de rango lanza error claro.
        engine.stop(immediate: true)
        _ = backend.renderTotalFrames(256, blockSize: 256)
        XCTAssertThrowsError(try engine.startTestTone(channel: 11)) { error in
            XCTAssertEqual(error as? SequenceCoreError, .invalidOutputChannel(channel: 11, availableChannels: 10))
        }
    }

    // MARK: - Helpers

    private func writeStereoConstantWAV48k(
        to url: URL,
        totalFrames: Int64,
        leftValue: Float,
        rightValue: Float
    ) throws {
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

    private func writeMonoConstantWAV48k(
        to url: URL,
        totalFrames: Int64,
        value: Float
    ) throws {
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
}
