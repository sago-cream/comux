import XCTest
@testable import Comux

final class AutoUpdateTests: XCTestCase {
    func testVersionComparisonHandlesBasicSemver() {
        XCTAssertLessThan(AutoUpdateVersion("0.1.9"), AutoUpdateVersion("0.2.0"))
        XCTAssertLessThan(AutoUpdateVersion("v1.9.0"), AutoUpdateVersion("1.10.0"))
        XCTAssertEqual(AutoUpdateVersion("1.2.0"), AutoUpdateVersion("v1.2.0"))
    }

    func testVersionComparisonTreatsPrereleaseAsOlderThanRelease() {
        XCTAssertLessThan(AutoUpdateVersion("1.0.0-beta.2"), AutoUpdateVersion("1.0.0-beta.11"))
        XCTAssertLessThan(AutoUpdateVersion("1.0.0-beta.11"), AutoUpdateVersion("1.0.0"))
    }

    func testCaskParserExtractsSHA256() {
        let cask = """
        cask "comux" do
          version "0.2.0"
          sha256 "ABCDEF1234"
        end
        """

        XCTAssertEqual(AutoUpdateCaskParser.extractSHA256(from: cask), "abcdef1234")
    }

    func testUpdateMenuPresentationHighlightsOnlyAvailableUpdates() {
        XCTAssertEqual(AutoUpdateStatus.idle.menuTitle, "Latest Version Installed")
        XCTAssertTrue(AutoUpdateStatus.idle.isMenuRowDimmed)

        let candidate = AutoUpdateCandidate(
            version: "1.2.3",
            pageURL: URL(string: "https://example.com/release")!,
            archiveURL: URL(string: "https://example.com/comux.zip")!,
            expectedSHA256: "abc123"
        )
        let availableStatus = AutoUpdateStatus.updateAvailable(candidate)

        XCTAssertEqual(availableStatus.menuTitle, "Update Available")
        XCTAssertFalse(availableStatus.isMenuRowDimmed)
    }

    func testDestinationIsRereadAfterExternalUpgrade() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: app) }
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = app.appendingPathComponent("Contents/Info.plist")
        func write(_ version: String, _ id: String = "dev.hsi.comux.app") throws {
            try PropertyListEncoder().encode(["CFBundleIdentifier": id, "CFBundleShortVersionString": version])
                .write(to: info, options: .atomic)
        }
        try write("0.7.1")
        try GitHubReleaseUpdateClient.checkDestination(app, runningVersion: "0.7.1")
        let backup = URL(fileURLWithPath: app.path + ".previous-comux-update")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: backup) }
        XCTAssertThrowsError(try GitHubReleaseUpdateClient.checkDestination(app, runningVersion: "0.7.1"))
        try FileManager.default.removeItem(at: backup)
        try write("0.7.4")
        XCTAssertThrowsError(try GitHubReleaseUpdateClient.checkDestination(app, runningVersion: "0.7.1"))
        try write("0.7.1", "unrelated.app")
        XCTAssertThrowsError(try GitHubReleaseUpdateClient.checkDestination(app, runningVersion: "0.7.1"))
    }
}
