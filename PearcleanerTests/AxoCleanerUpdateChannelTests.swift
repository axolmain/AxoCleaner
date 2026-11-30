import Foundation
import Sparkle
import XCTest
@testable import Pearcleaner

final class AxoCleanerUpdateChannelTests: XCTestCase {
    func testStableIgnoresBetaReleases() throws {
        let releases = try [release("5.6.3-beta.2", prerelease: true), release("5.6.2")]

        XCTAssertEqual(AxoCleanerUpdateChannel.stable.preferredRelease(in: releases)?.tagName, "5.6.2")
        XCTAssertEqual(AxoCleanerUpdateChannel.stable.sparkleChannels, [])
        XCTAssertEqual(AxoCleanerUpdateChannel.stable.releasesURL.path, "/repos/axolmain/AxoCleaner/releases/latest")
        XCTAssertEqual(AxoCleanerUpdateChannel.beta.releasesURL.path, "/repos/axolmain/AxoCleaner/releases")
    }

    func testBetaChoosesHighestVersionAndCanReturnToStable() throws {
        let releases = try [
            release("5.6.3-beta.10", prerelease: true),
            release("5.6.3-beta.2", prerelease: true),
            release("5.6.2")
        ]
        let beta = AxoCleanerUpdateChannel.beta.preferredRelease(in: releases)

        XCTAssertEqual(beta?.tagName, "5.6.3-beta.10")
        XCTAssertEqual(beta?.appcastURL?.absoluteString,
                       "https://github.com/axolmain/AxoCleaner/releases/download/5.6.3-beta.10/appcast.xml")
        XCTAssertEqual(AxoCleanerUpdateChannel.beta.sparkleChannels, ["beta"])

        let promoted = try release("5.6.3")
        XCTAssertEqual(AxoCleanerUpdateChannel.beta.preferredRelease(in: releases + [promoted])?.tagName, "5.6.3")
    }

    func testBetaRejectsDraftsWrongChannelsAndMissingAppcasts() throws {
        let releases = try [
            release("6.0.0-beta.3", prerelease: true, draft: true),
            release("6.0.0-beta.2", prerelease: true, appcastState: "open"),
            release("6.0.0-beta.1", prerelease: true, appcastState: nil),
            release("6.0.0-rc.1", prerelease: true),
            release("6.0.0-beta.4"),
            release("6.0.0-beta.5/../../other", prerelease: true),
            release("5.6.3-beta.2", prerelease: true)
        ]
        XCTAssertEqual(AxoCleanerUpdateChannel.beta.preferredRelease(in: releases)?.tagName, "5.6.3-beta.2")
    }

    func testInstalledBetaKeepsItsReleaseTagAndComparesWithinTheSameMarketingVersion() {
        let installed = AxoCleanerUpdateChannel.installedVersion(marketingVersion: "5.6.3", releaseTag: "5.6.3-beta.2")
        XCTAssertEqual(installed, "5.6.3-beta.2")
        XCTAssertEqual(UpdateVersionComparator.compare(installed: installed, available: "5.6.3-beta.3"), .orderedAscending)
        XCTAssertEqual(UpdateVersionComparator.compare(installed: installed, available: "5.6.3-beta.1"), .orderedDescending)
        XCTAssertEqual(AxoCleanerUpdateChannel.installedVersion(marketingVersion: "5.6.3", releaseTag: "5.6.2-beta.1"), "5.6.3")
        XCTAssertEqual(AxoCleanerUpdateChannel.installedVersion(marketingVersion: "5.6.3", releaseTag: nil), "5.6.3")
    }

    @MainActor
    func testSparkleUsesTheSelectedBetaFeedAndRestoresTheStableFeed() throws {
        let delegate = AxoCleanerSparkleDelegate()
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil
        )
        let updater = controller.updater
        let stableFeed = try XCTUnwrap(updater.feedURL)
        XCTAssertEqual(stableFeed.path, "/axolmain/AxoCleaner/releases/latest/download/appcast.xml")

        delegate.channel = .beta
        delegate.betaFeed = try release("5.6.3-beta.2", prerelease: true).appcastURL
        XCTAssertEqual(updater.feedURL?.path, "/axolmain/AxoCleaner/releases/download/5.6.3-beta.2/appcast.xml")
        XCTAssertEqual(delegate.allowedChannels(for: updater), ["beta"])

        delegate.channel = .stable
        XCTAssertEqual(updater.feedURL, stableFeed)
        XCTAssertEqual(delegate.allowedChannels(for: updater), [])
    }

    private func release(
        _ tag: String, prerelease: Bool = false, draft: Bool = false, appcastState: String? = "uploaded"
    ) throws -> AxoCleanerRelease {
        let raw: [String: Any] = [
            "id": 1,
            "tag_name": tag,
            "html_url": "https://github.com/axolmain/AxoCleaner/releases",
            "published_at": "2026-11-25T00:00:00Z",
            "draft": draft,
            "prerelease": prerelease,
            "assets": appcastState.map {
                [["name": "appcast.xml", "state": $0, "browser_download_url": "https://example.invalid/appcast.xml"]]
            } ?? []
        ]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AxoCleanerRelease.self, from: JSONSerialization.data(withJSONObject: raw))
    }
}
