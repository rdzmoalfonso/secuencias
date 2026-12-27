import Foundation
import XCTest
@testable import SequenceCore

final class ConsolePresentationOrderTests: XCTestCase {

    private func makeTrack(
        id: UUID = UUID(),
        name: String,
        category: TrackCategory
    ) -> Track {
        Track(
            id: id,
            name: name,
            originalFileName: "\(name).wav",
            originalFormat: .wav,
            relativeAudioPath: "Audio/\(name).wav",
            category: category,
            busID: category.defaultBusID,
            channelCount: 2,
            sampleRate: LibraryAudioFormat.sampleRate,
            frameCount: 48_000,
            originalFrameCountAt48k: 48_000
        )
    }

    func testOrdersMultipleGuidesThenIndicacionesThenMultipleClicksThenOthersStably() {
        let songID = UUID()
        let cueID = CueTrackSupport.trackID(forSongID: songID)

        let bass = makeTrack(name: "Bass", category: .bass)
        let click1 = makeTrack(name: "Click Principal", category: .click)
        let drums = makeTrack(name: "Drums", category: .drums)
        let guide1 = makeTrack(name: "Guía 1", category: .guide)
        let piano = makeTrack(name: "Piano", category: .piano)
        let click2 = makeTrack(name: "Click Doble", category: .click)
        let vocals = makeTrack(name: "Voces", category: .vocals)
        let guide2 = makeTrack(name: "Guía 2", category: .guide)
        let cue = makeTrack(id: cueID, name: CueTrackSupport.displayName, category: .guide)

        let input = [bass, click1, drums, guide1, piano, click2, vocals, guide2, cue]
        let ordered = CueTrackSupport.orderedForConsolePresentation(input, songID: songID)

        XCTAssertEqual(
            ordered.map(\.id),
            [guide1.id, guide2.id, cue.id, click1.id, click2.id, bass.id, drums.id, piano.id, vocals.id]
        )
        // La entrada original no se altera.
        XCTAssertEqual(
            input.map(\.id),
            [bass.id, click1.id, drums.id, guide1.id, piano.id, click2.id, vocals.id, guide2.id, cue.id]
        )
    }

    func testIdentifiesIndicacionesByDeterministicIDNeverByNameOrCategory() {
        let songID = UUID()
        let cueID = CueTrackSupport.trackID(forSongID: songID)

        // Pistas importadas que se llaman «Indicaciones» NO son el canal generado.
        let importedNamedGuide = makeTrack(name: "Indicaciones", category: .guide)
        let importedNamedVocals = makeTrack(name: "Indicaciones", category: .vocals)
        let importedGuideOther = makeTrack(name: "Guía Director", category: .guide)
        let click = makeTrack(name: "Click", category: .click)
        let drums = makeTrack(name: "Drums", category: .drums)
        // El canal generado se identifica por ID incluso si su nombre o categoría fueran distintos.
        let generatedCue = makeTrack(id: cueID, name: "Nombre Alterno", category: .other)

        let input = [drums, importedNamedVocals, click, importedNamedGuide, generatedCue, importedGuideOther]
        let ordered = CueTrackSupport.orderedForConsolePresentation(input, songID: songID)

        XCTAssertEqual(
            ordered.map(\.id),
            [
                importedNamedGuide.id,
                importedGuideOther.id,
                generatedCue.id,
                click.id,
                drums.id,
                importedNamedVocals.id
            ]
        )
    }

    func testOmitsMissingGroupsWithoutGaps() {
        let songID = UUID()
        let cueID = CueTrackSupport.trackID(forSongID: songID)

        let drums = makeTrack(name: "Drums", category: .drums)
        let bass = makeTrack(name: "Bass", category: .bass)
        let keys = makeTrack(name: "Keys", category: .keys)
        let guide = makeTrack(name: "Guide", category: .guide)
        let click = makeTrack(name: "Click", category: .click)
        let cue = makeTrack(id: cueID, name: CueTrackSupport.displayName, category: .guide)

        // Sin guía importada
        XCTAssertEqual(
            CueTrackSupport.orderedForConsolePresentation([drums, click, bass, cue], songID: songID).map(\.id),
            [cue.id, click.id, drums.id, bass.id]
        )

        // Sin click
        XCTAssertEqual(
            CueTrackSupport.orderedForConsolePresentation([drums, guide, bass, cue], songID: songID).map(\.id),
            [guide.id, cue.id, drums.id, bass.id]
        )

        // Sin Indicaciones
        XCTAssertEqual(
            CueTrackSupport.orderedForConsolePresentation([drums, click, bass, guide, keys], songID: songID).map(\.id),
            [guide.id, click.id, drums.id, bass.id, keys.id]
        )

        // Sin guía, sin Indicaciones y sin click: conserva el orden estable del resto
        XCTAssertEqual(
            CueTrackSupport.orderedForConsolePresentation([keys, drums, bass], songID: songID).map(\.id),
            [keys.id, drums.id, bass.id]
        )

        // Lista vacía
        XCTAssertTrue(CueTrackSupport.orderedForConsolePresentation([], songID: songID).isEmpty)
    }
}
