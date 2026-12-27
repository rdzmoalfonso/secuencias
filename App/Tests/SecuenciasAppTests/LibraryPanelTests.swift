import XCTest
@testable import SecuenciasAppCore

final class LibraryPanelTests: XCTestCase {
    func testPanelAlwaysFitsInsideTheWindow() {
        for available in [CGSize(width: 1120, height: 640), CGSize(width: 2560, height: 1380), CGSize(width: 300, height: 200)] {
            let size = LibraryPanelOverlay.panelSize(in: available)
            XCTAssertLessThanOrEqual(size.width + LibraryPanelOverlay.margin * 2, available.width)
            XCTAssertLessThanOrEqual(size.height + LibraryPanelOverlay.margin * 2, available.height)
        }
        XCTAssertEqual(LibraryPanelOverlay.panelSize(in: CGSize(width: 1120, height: 640)), LibraryPanelOverlay.idealSize)
    }
}
