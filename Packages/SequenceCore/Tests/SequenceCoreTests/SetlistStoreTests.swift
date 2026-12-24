import XCTest
@testable import SequenceCore

final class SetlistStoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = try TestAudioFixtures.makeTemporaryDirectory(prefix: "SetlistStoreTests")
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testCreateRenameDuplicateReorderAndDeleteWithConfirmation() throws {
        let store = try SetlistStore(rootURL: tempRoot)

        let songA = UUID()
        let songB = UUID()
        let songC = UUID()

        var domingo = try store.createSetlist(name: "Culto Domingo")
        XCTAssertEqual(domingo.defaultTransitionMode, .waitAtNext)

        domingo = try store.addSong(songA, toSetlist: domingo.id)
        domingo = try store.addSong(songB, toSetlist: domingo.id, transitionMode: .continueToNext)
        domingo = try store.addSong(songC, toSetlist: domingo.id)

        XCTAssertEqual(domingo.items.map(\.songID), [songA, songB, songC])
        XCTAssertEqual(domingo.items[0].transitionMode, .waitAtNext)
        XCTAssertEqual(domingo.items[1].transitionMode, .continueToNext)
        XCTAssertEqual(domingo.items[2].transitionMode, .waitAtNext)

        // Verificar siguiente canción.
        XCTAssertEqual(domingo.nextItem(after: domingo.items[0].id)?.songID, songB)
        XCTAssertNil(domingo.nextItem(after: domingo.items[2].id))

        // Reordenar canciones dentro del setlist.
        domingo = try store.moveItem(inSetlist: domingo.id, fromIndex: 2, toIndex: 0)
        XCTAssertEqual(domingo.items.map(\.songID), [songC, songA, songB])

        let explicitOrder = [domingo.items[1].id, domingo.items[2].id, domingo.items[0].id]
        domingo = try store.reorderItems(inSetlist: domingo.id, orderedItemIDs: explicitOrder)
        XCTAssertEqual(domingo.items.map(\.songID), [songA, songB, songC])

        // Renombrar.
        domingo = try store.renameSetlist(id: domingo.id, newName: "Domingo Mañana")
        XCTAssertEqual(domingo.name, "Domingo Mañana")

        // Duplicar.
        let copia = try store.duplicateSetlist(id: domingo.id)
        XCTAssertEqual(copia.name, "Domingo Mañana (copia)")
        XCTAssertNotEqual(copia.id, domingo.id)
        XCTAssertEqual(copia.items.map(\.songID), [songA, songB, songC])
        XCTAssertEqual(copia.items.map(\.transitionMode), [.waitAtNext, .continueToNext, .waitAtNext])
        XCTAssertTrue(Set(copia.items.map(\.id)).isDisjoint(with: Set(domingo.items.map(\.id))))

        // Reordenar setlists.
        try store.moveSetlist(fromIndex: 1, toIndex: 0)
        XCTAssertEqual(store.allSetlists().map(\.id), [copia.id, domingo.id])

        // Borrar sin confirmación debe fallar.
        XCTAssertThrowsError(try store.deleteSetlist(id: copia.id, confirmation: nil)) { error in
            XCTAssertEqual(error as? SequenceCoreError, .deleteConfirmationRequired(setlistName: copia.name))
        }

        // Borrar con confirmación de otro setlist debe fallar.
        let wrongConfirmation = try store.prepareDeletion(of: domingo.id)
        XCTAssertThrowsError(try store.deleteSetlist(id: copia.id, confirmation: wrongConfirmation)) { error in
            XCTAssertEqual(error as? SequenceCoreError, .invalidDeleteConfirmation(expectedSetlistID: copia.id))
        }

        // Borrar con confirmación válida debe funcionar.
        let validConfirmation = try store.prepareDeletion(of: copia.id)
        XCTAssertEqual(validConfirmation.itemCount, 3)
        try store.deleteSetlist(id: copia.id, confirmation: validConfirmation)
        XCTAssertEqual(store.allSetlists().map(\.id), [domingo.id])
    }

    func testTransitionModeUpdatesPersistAutomatically() throws {
        let store = try SetlistStore(rootURL: tempRoot)
        let song1 = UUID()
        let song2 = UUID()

        var setlist = try store.createSetlist(name: "Noche de Adoración")
        setlist = try store.addSong(song1, toSetlist: setlist.id)
        setlist = try store.addSong(song2, toSetlist: setlist.id)

        setlist = try store.setTransitionMode(.continueToNext, forItem: setlist.items[0].id, inSetlist: setlist.id)
        XCTAssertEqual(setlist.items[0].transitionMode, .continueToNext)
        XCTAssertEqual(setlist.items[1].transitionMode, .waitAtNext)

        let reloaded = try SetlistStore(rootURL: tempRoot)
        let persisted = try XCTUnwrap(reloaded.setlist(id: setlist.id))
        XCTAssertEqual(persisted.items[0].transitionMode, .continueToNext)
        XCTAssertEqual(persisted.items[1].transitionMode, .waitAtNext)
    }
}
