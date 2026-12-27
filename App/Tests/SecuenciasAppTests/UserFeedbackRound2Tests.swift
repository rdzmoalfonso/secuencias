import AVFoundation
import Foundation
import SequenceCore
import XCTest
@testable import SecuenciasAppCore

/// Ajustes pedidos el 26 de diciembre tras usar la app.
@MainActor
final class UserFeedbackRound2Tests: XCTestCase {

    private func resolver(snap: Bool = true) -> BeatTimelineResolver {
        // Click cada 40 000 muestras (72 BPM) que termina antes que la canción.
        let beats = (0..<10).map { Int64(2_898 + $0 * 40_000) }
        let grid = SongBeatGrid(source: .detectedFromClick, snapToBeatEnabled: snap, beatFrames: beats)
        return BeatTimelineResolver(beatGrid: grid, defaultTimeSignature: TimeSignature(numerator: 4, denominator: 4), fallbackTempoBPM: nil, durationFrames: 600_000)
    }

    func testCuePlacedAfterLastClickStaysWhereItWasPut() {
        let r = resolver()
        let last: Int64 = 2_898 + 9 * 40_000
        XCTAssertEqual(r.snapIfEnabled(last + 40_000), last + 40_000, "Un tiempo después del último golpe no debe regresar")
        XCTAssertEqual(r.snapIfEnabled(last + 87_123), last + 87_123)
        XCTAssertEqual(r.snapIfEnabled(last + 5_000), last, "Pegado al último golpe sí se ajusta")
        XCTAssertEqual(r.snapIfEnabled(43_500), 42_898, "Dentro del click se sigue ajustando")
        XCTAssertEqual(resolver(snap: false).snapIfEnabled(43_500), 43_500)
    }

    func testWheelZoomsVerticallyAndPansHorizontally() {
        func act(_ x: CGFloat, _ y: CGFloat, shift: Bool = false, cmd: Bool = false) -> WaveformScrollAction? {
            WaveformScrollAction.resolve(deltaX: x, deltaY: y, shiftPressed: shift, commandPressed: cmd)
        }
        XCTAssertEqual(act(0, 1), .zoom)
        XCTAssertEqual(act(9, 2), .pan)
        XCTAssertEqual(act(2, -9), .zoom)
        XCTAssertEqual(act(0, 1, shift: true), .pan)
        XCTAssertEqual(act(9, 2, cmd: true), .zoom)
        XCTAssertNil(act(0, 0))
        XCTAssertGreaterThan(WaveformScrollAction.zoomFactor(deltaY: 1, isPrecise: false), 1)
        XCTAssertLessThan(WaveformScrollAction.zoomFactor(deltaY: -1, isPrecise: false), 1)
        XCTAssertEqual(WaveformScrollAction.zoomFactor(deltaY: 500, isPrecise: false), 2)
    }

    func testRetiredCuesAreHiddenButStillResolve() {
        let ids = Set(UniversalCuePreset.selectableCues.map(\.id))
        XCTAssertFalse(ids.contains("vamp"))
        XCTAssertFalse(ids.contains("otra-vez"))
        XCTAssertTrue(ids.contains("repetir") && ids.contains("sube"))
        XCTAssertEqual(ids.count, 28)
        XCTAssertTrue(ids.isSuperset(of: [
            "verso", "verso-2", "verso-3", "verso-4", "coro", "coro-2", "coro-3", "coro-4", "puente", "puente-2", "puente-3"
        ]))
        XCTAssertTrue(ids.isDisjoint(with: ["verso-1", "coro-1", "puente-1"]))
        XCTAssertEqual(UniversalCuePreset.definition(forID: "verso-1")?.displayName, "Verso")
        for cue in UniversalCuePreset.selectableCues {
            XCTAssertNil(cue.displayName.rangeOfCharacter(from: .decimalDigits), "Un número hablado se confunde con el conteo")
        }
        XCTAssertNotNil(UniversalCuePreset.definition(forID: "vamp"), "Las canciones que ya la usan deben seguir sonando")
        XCTAssertNotNil(UniversalCuePreset.definition(forID: "otra-vez"))
    }

    func testSilentRecordingIsRejected() {
        XCTAssertNil(CueEditorSheet.usableRecording(from: []))
        XCTAssertNil(CueEditorSheet.usableRecording(from: Array(repeating: 0, count: 48_000)))
        let voice = (0..<24_000).map { Float(sin(Double($0) * 0.05)) * 0.4 }
        XCTAssertNotNil(CueEditorSheet.usableRecording(from: Array(repeating: 0, count: 24_000) + voice))
    }

    private func makeStore() async throws -> (AppSessionStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Ajustes-\(UUID().uuidString)")
        let config = AppLaunchConfiguration(useSimulatedAudio: true, simulatedChannelCount: 10, dataDirectoryURL: dir)
        let ws = try SequenceWorkspace(rootURL: dir)
        let backend = SimulatedAudioOutputBackend(devices: config.makeSimulatedDevices())
        let engine = AudioEngine(backend: backend, routingStore: ws.routing, sleepController: MockSleepPreventionController())
        let store = AppSessionStore(
            launchConfiguration: config, workspace: ws, engine: engine,
            simulatedBackend: backend, enableSimulatedRealtimeClock: false
        )
        await store.startSession()
        return (store, dir)
    }

    func testMasterMuteKeepsFaderAndIsNeverSaved() async throws {
        let (store, dir) = try await makeStore()
        defer { store.stopPollingAndShutdown(); try? FileManager.default.removeItem(at: dir) }
        await store.setMasterVolumeImmediately(0.7)
        await store.setMasterMuted(true)
        let engine = store.engineController.engine
        XCTAssertTrue(engine.isMasterMuted())
        await store.refreshEnginePoll()
        XCTAssertEqual(store.masterVolume, 0.7, accuracy: 0.001, "El fader no debe moverse")

        await store.setMasterVolumeImmediately(0.5)
        XCTAssertTrue(engine.isMasterMuted(), "Mover el fader no debe quitar el silencio")
        let uid = try XCTUnwrap(store.engineState.activeDevice?.uid)
        _ = try engine.selectOutputDevice(uid: uid)
        XCTAssertTrue(engine.isMasterMuted(), "Reconectar la interfaz no debe quitar el silencio")

        await store.setMasterMuted(false)
        XCTAssertFalse(engine.isMasterMuted())
        let reopened = try SequenceWorkspace(rootURL: dir)
        XCTAssertEqual(reopened.routing.masterVolume(forDeviceUID: uid), 0.5, accuracy: 0.001)
    }

    func testRecordedPhraseIsSavedAsRecorded() async throws {
        let (store, dir) = try await makeStore()
        defer { store.stopPollingAndShutdown(); try? FileManager.default.removeItem(at: dir) }
        let phrase = try XCTUnwrap(store.createCustomCuePhrase(name: "Verso"))
        XCTAssertFalse(phrase.isRecorded)
        let voice = (0..<24_000).map { Float(sin(Double($0) * 0.05)) * 0.4 }
        let saved = await store.saveCustomPhraseRecording(phraseID: phrase.id, samples48kMono: voice, golpeMs: 10)
        XCTAssertTrue(saved)
        XCTAssertEqual(store.voiceLibrary.customPhrase(id: phrase.id)?.isRecorded, true)
    }

    // MARK: - Micrófono en interfaces de varias entradas

    private func buffer(channels: Int, voiceOn channel: Int, amplitude: Float = 0.4) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buf.frameLength = 4_800
        for ch in 0..<channels {
            for i in 0..<4_800 {
                buf.floatChannelData![ch][i] = (ch == channel ? amplitude : 0.001) * Float(sin(Double(i) * 0.05))
            }
        }
        return buf
    }

    func testVoiceIsCapturedFromAnyInputOfAMultichannelInterface() throws {
        for channels in [1, 2, 6, 18] {
            for voice in 0..<channels {
                let storage = CueVoiceCaptureStorage()
                let tap = CueVoiceAudioCallbacks.makeCaptureTapBlock(storage: storage)
                tap(try buffer(channels: channels, voiceOn: voice), AVAudioTime(sampleTime: 0, atRate: 48_000))
                XCTAssertEqual(storage.consumeLevel(channel: nil), 0.4, accuracy: 0.01)
                XCTAssertEqual(storage.consumeLevel(channel: nil), 0)
                let take = try XCTUnwrap(storage.drain(channel: nil))
                XCTAssertEqual(take.channel, voice, "\(channels) entradas")
                XCTAssertNotNil(CueEditorSheet.usableRecording(from: take.samples))
            }
        }
    }

    func testFixedInputIsRespectedAndSilentInputIsExplained() throws {
        let storage = CueVoiceCaptureStorage()
        storage.append(try buffer(channels: 6, voiceOn: 4))
        let take = try XCTUnwrap(storage.drain(channel: 1))
        XCTAssertEqual(take.channel, 1)
        XCTAssertNil(CueEditorSheet.usableRecording(from: take.samples))
        let message = CueEditorSheet.silentTakeMessage(
            CueVoiceTake(samples: [], deviceName: "MiniFuse 4", inputNumber: 2, inputCount: 6), isAutomatic: false
        )
        XCTAssertTrue(message.contains("«MiniFuse 4», entrada 2"))
    }

    func testDisconnectedSavedInputFallsBackToDefault() {
        let a = AudioInputDeviceInfo(uid: "a", name: "A", sampleRate: 48_000, channelCount: 6)
        let b = AudioInputDeviceInfo(uid: "b", name: "B", sampleRate: 48_000, channelCount: 1)
        XCTAssertEqual(CueInputSelection.resolve(uid: "ya-no", defaultUID: "b", in: [a, b])?.uid, "b")
        XCTAssertEqual(CueInputSelection.resolve(uid: "a", defaultUID: "b", in: [a, b])?.uid, "a")
        XCTAssertEqual(CueInputSelection.channelIndex(inputNumber: 6, device: a), 5)
        XCTAssertNil(CueInputSelection.channelIndex(inputNumber: 2, device: b))
        XCTAssertNil(CueInputSelection.channelIndex(inputNumber: 0, device: a))
    }

    // MARK: - Menú de una indicación propia

    func testRenameKeepsRecordingAndDeleteRemovesPhraseAudioAndCues() async throws {
        let (store, dir) = try await makeStore()
        defer { store.stopPollingAndShutdown(); try? FileManager.default.removeItem(at: dir) }
        let phrase = try XCTUnwrap(store.createCustomCuePhrase(name: "Verso"))
        let voice = (0..<24_000).map { Float(sin(Double($0) * 0.05)) * 0.4 }
        await store.saveCustomPhraseRecording(phraseID: phrase.id, samples48kMono: voice, golpeMs: 10)

        let renamed = await store.renameCustomPhrase(id: phrase.id, to: "Verso 2")
        XCTAssertTrue(renamed)
        let after = try XCTUnwrap(store.voiceLibrary.customPhrase(id: phrase.id))
        XCTAssertEqual(after.name, "Verso 2")
        XCTAssertTrue(after.isRecorded)
        let audio = store.workspace.cues.resolveRelativeURL(try XCTUnwrap(after.relativeAudioPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))

        let blank = await store.renameCustomPhrase(id: phrase.id, to: "   ")
        XCTAssertFalse(blank, "Un nombre vacío no debe reemplazar al actual")

        let deleted = await store.deleteCustomPhrase(id: phrase.id)
        XCTAssertTrue(deleted)
        XCTAssertNil(store.voiceLibrary.customPhrase(id: phrase.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(CustomPhraseMenu.deleteMessage(songTitles: ["Uno"]).contains("«Uno»"))
    }
}
