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

    /// Los releases 0.4.0 salieron de código anterior al rediseño: nunca deben ofrecerse como actualización.
    func testOldReleasesAreNotOfferedToTheRedesign() {
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0-build.5", localVersion: "0.5.0", localBuild: "1"))
        XCTAssertFalse(UpdaterService.isRemoteNewer(remoteTag: "v0.4.0-build.99", localVersion: "0.5.0", localBuild: "1"))
        XCTAssertTrue(UpdaterService.isRemoteNewer(remoteTag: "v0.5.0-build.6", localVersion: "0.5.0", localBuild: "1"))
    }

    func testInstallReplacesAppAndKeepsCurrentOneWhenNewIsDamaged() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Prueba d'actualizar \(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appendingPathComponent("Aplicaciones/Secuencias.app", isDirectory: true)
        try makeSignedApp(at: installed, label: "vieja")

        func install(label: String, damaged: Bool) throws -> String {
            let temp = root.appendingPathComponent("temp-\(label)", isDirectory: true)
            let new = temp.appendingPathComponent("Secuencias.app", isDirectory: true)
            try makeSignedApp(at: new, label: label)
            if damaged {
                try "alterado".write(to: new.appendingPathComponent("Contents/Resources/marca.txt"), atomically: true, encoding: .utf8)
            }
            let script = temp.appendingPathComponent("instalar.sh")
            try UpdaterService.installScript(
                pid: 99_999_999,
                installedAppPath: installed.path,
                newAppPath: new.path,
                tempRootPath: temp.path,
                openCommand: "/usr/bin/true"
            ).write(to: script, atomically: true, encoding: .utf8)
            try run("/bin/sh", [script.path])
            XCTAssertFalse(fm.fileExists(atPath: temp.path))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), ["Secuencias.app"])
            return try String(contentsOf: installed.appendingPathComponent("Contents/Resources/marca.txt"), encoding: .utf8)
        }

        XCTAssertEqual(try install(label: "dañada", damaged: true), "vieja")
        XCTAssertEqual(try install(label: "nueva", damaged: false), "nueva")
    }

    func testTwoInstallsAtOnceNeverLoseTheApp() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DosInstalaciones-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appendingPathComponent("Aplicaciones/Secuencias.app", isDirectory: true)
        try makeSignedApp(at: installed, label: "vieja")

        let processes = try (1...3).map { index in
            let temp = root.appendingPathComponent("temp-\(index)", isDirectory: true)
            let new = temp.appendingPathComponent("Secuencias.app", isDirectory: true)
            try makeSignedApp(at: new, label: "nueva")
            let script = temp.appendingPathComponent("instalar.sh")
            try UpdaterService.installScript(
                pid: 99_999_999,
                installedAppPath: installed.path,
                newAppPath: new.path,
                tempRootPath: temp.path,
                openCommand: "/usr/bin/true"
            ).write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path]
            process.standardError = FileHandle.nullDevice
            return process
        }
        try processes.forEach { try $0.run() }
        processes.forEach { $0.waitUntilExit() }

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), ["Secuencias.app"])
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/Resources/marca.txt"), encoding: .utf8), "nueva")
    }

    private func makeSignedApp(at url: URL, label: String) throws {
        let fm = FileManager.default
        let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = url.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("Secuencias").path)
        try label.write(to: resources.appendingPathComponent("marca.txt"), atomically: true, encoding: .utf8)
        let info: [String: Any] = ["CFBundleExecutable": "Secuencias", "CFBundleIdentifier": "com.prueba.actualizador", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
