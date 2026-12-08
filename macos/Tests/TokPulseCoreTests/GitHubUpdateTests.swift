import Foundation
import XCTest
@testable import TokPulseCore

final class GitHubUpdateTests: XCTestCase {
    private func release(prerelease: Bool = false, state: String = "uploaded") -> Data {
        Data("""
        {"tag_name":"v0.10.0","draft":false,"prerelease":\(prerelease),
         "assets":[{"id":1,"size":500,"name":"TOKPULSE-0.10.0-macOS-universal.dmg","state":"\(state)"},
                   {"id":2,"size":200,"name":"SHA256SUMS.txt","state":"uploaded"}]}
        """.utf8)
    }

    func testOffersNewerStableVersionWithUniversalInstaller() throws {
        let update = try XCTUnwrap(GitHubUpdate.update(in: release(), after: "0.9.9"))
        XCTAssertEqual(update.version, "0.10.0")
        XCTAssertEqual(update.downloadURL.lastPathComponent, "TOKPULSE-0.10.0-macOS-universal.dmg")
        XCTAssertEqual(update.downloadURL.host, "github.com")
    }

    func testSkipsOlderOrPreviewReleasesAndRequiresUploadedInstaller() throws {
        XCTAssertNil(try GitHubUpdate.update(in: release(), after: "0.10.0"))
        XCTAssertNil(try GitHubUpdate.update(in: release(), after: "0.11.0"))
        XCTAssertNil(try GitHubUpdate.update(in: release(prerelease: true), after: "0.9.9"))
        XCTAssertThrowsError(try GitHubUpdate.update(in: release(state: "new"), after: "0.9.9"))
    }

    func testRequiresChecksumAssetBeforeOfferingAutomaticInstall() throws {
        let noManifest = Data(#"{"tag_name":"v0.10.0","draft":false,"prerelease":false,"assets":[{"id":1,"size":500,"name":"TOKPULSE-0.10.0-macOS-universal.dmg","state":"uploaded"}]}"#.utf8)
        XCTAssertThrowsError(try GitHubUpdate.update(in: noManifest, after: "0.9.9"))
        XCTAssertTrue(try XCTUnwrap(GitHubUpdate.update(in: release(), after: "0.9.9", requiresAuthentication: true)).requiresAuthentication)
    }
}
