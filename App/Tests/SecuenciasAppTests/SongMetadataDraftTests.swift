import SequenceCore
import XCTest
@testable import SecuenciasAppCore

final class SongMetadataDraftTests: XCTestCase {
    private func song() -> Song {
        // Recorte y tempo que el texto no puede representar exactos.
        Song(
            title: "Mesías", sourceFolderName: "Mesias", tempoBPM: 71.96, musicalKey: MusicalKey("G#"),
            durationFrames: 23_843_521, trimStartFrame: 1_237, trimEndFrame: 23_843_521, tracks: []
        )
    }

    func testSavingWithoutChangesKeepsExactValues() throws {
        let song = song()
        let update = try SongMetadataDraft(song: song).makeUpdate(for: song).get()
        XCTAssertEqual(update.trimStartFrame, 1_237)
        XCTAssertEqual(update.trimEndFrame, 23_843_521)
        XCTAssertNil(update.tempoBPM)
        XCTAssertNil(update.musicalKey)
        XCTAssertNil(update.author)
    }

    func testTimeTextAndParsing() {
        XCTAssertEqual(SongMetadataDraft.timeText(496.74), "08:16.74")
        XCTAssertEqual(SongMetadataDraft.timeText(59.999), "01:00.00")
        XCTAssertEqual(SongMetadataDraft.seconds(from: "08:16.74")!, 496.74, accuracy: 0.0001)
        XCTAssertEqual(SongMetadataDraft.seconds(from: " 8:16,74 ")!, 496.74, accuracy: 0.0001)
        XCTAssertEqual(SongMetadataDraft.seconds(from: "75.5")!, 75.5, accuracy: 0.0001)
        XCTAssertEqual(SongMetadataDraft.seconds(from: "1:02:03")!, 3_723, accuracy: 0.0001)
        for bad in ["", "abc", "1:75", "1:", "-3", "1.5:20", "1:2:3:4", "1e3", "nan"] {
            XCTAssertNil(SongMetadataDraft.seconds(from: bad), bad)
        }
    }

    func testEditsClearsAndReset() throws {
        let song = song()
        var draft = SongMetadataDraft(song: song)
        draft.author = "  Autor "
        draft.tempo = "72,5"
        draft.musicalKey = ""
        draft.trimStart = "00:10.00"
        var update = try draft.makeUpdate(for: song).get()
        XCTAssertEqual(update.author, .some("Autor"))
        XCTAssertEqual(update.tempoBPM, .some(72.5))
        XCTAssertEqual(update.musicalKey, .some(nil))
        XCTAssertEqual(update.trimStartFrame, 480_000)

        draft.tempo = ""
        draft.resetTrim(of: song)
        XCTAssertTrue(draft.usesFullLength(of: song))
        update = try draft.makeUpdate(for: song).get()
        XCTAssertEqual(update.tempoBPM, .some(nil))
        XCTAssertEqual(update.trimStartFrame, 0)
        XCTAssertEqual(update.trimEndFrame, song.durationFrames)
    }

    func testInvalidValuesExplainTheProblem() {
        let song = song()
        let cases: [(inout SongMetadataDraft) -> Void] = [
            { $0.title = "  " }, { $0.tempo = "500" }, { $0.tempo = "rápido" },
            { $0.trimStart = "x" }, { $0.trimEnd = "00:00.00" }
        ]
        for change in cases {
            var draft = SongMetadataDraft(song: song)
            change(&draft)
            guard case .failure(let error) = draft.makeUpdate(for: song) else { XCTFail("Debió rechazarse"); continue }
            XCTAssertFalse(error.message.isEmpty)
        }
    }
}
