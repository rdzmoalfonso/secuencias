@testable import SecuenciasAppCore
import XCTest

final class UpdaterServiceTests: XCTestCase {
    func testCIBuildTagComparison() {
        XCTAssertTrue(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0-build.5", localVersion: "0.4.0", localBuild: "4"))
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0-build.4", localVersion: "0.4.0", localBuild: "4"))
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0-build.3", localVersion: "0.4.0", localBuild: "4"))
    }

    func testSemanticVersionComparison() {
        XCTAssertTrue(UpdaterService.isRemoteNewer(remoteTag: "v0.4.1", localVersion: "0.4.0", localBuild: "99"))
        XCTAssertTrue(UpdaterService.isRemoteNewer(remoteTag: "v0.5.0-build.1", localVersion: "0.4.9", localBuild: "99"))
        XCTAssertTrue(UpdaterService.isRemoteNewer(remoteTag: "v1.0.0", localVersion: "0.9.9", localBuild: "99"))
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0", localVersion: "0.4.0", localBuild: "4"))
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.3.9", localVersion: "0.4.0", localBuild: "1"))
    }
}
