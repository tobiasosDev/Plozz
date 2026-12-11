import XCTest
import UIKit

/// Opt-in, simulator-only visual capture of Home Showcase and Series/Season
/// detail on the standard and legacy (A8 / A10X) hardware tiers from the same
/// build. Enable with `TEST_RUNNER_PLOZZ_HARDWARE_TIER_CAPTURE=1`; set
/// `TEST_RUNNER_PLOZZ_CAPTURE_DIR` to also write the PNGs to a directory.
/// Screenshots are for visual review, not performance evidence.
@MainActor
final class HardwareTierCaptureTests: XCTestCase {
    private static let tiers = ["standard", "legacy"]

    func testCaptureHomeShowcaseOnBothTiers() throws {
        try requireCapture()
        // Both page backgrounds: the Showcase rows sit over hero artwork either way.
        for background in ["gradient", "flat"] {
            for tier in Self.tiers {
                let app = launch(tier: tier, arguments: [
                    "--production-home-fixture", "--pinned-home", "--cached-home-hero",
                    "--hero-showcase-home", "--distinct-home-artwork"
                ] + (background == "flat" ? ["--gradient-off"] : []))
                defer { app.terminate() }
                XCTAssertTrue(app.staticTexts["Production Home ready"].waitForExistence(timeout: 30))
                settle()
                capture(app, name: "home-showcase-\(background)-\(tier)")
                // Into the rows: the Showcase viewport edge (mask vs. clip) is visible here.
                XCUIRemote.shared.press(.down)
                settle()
                capture(app, name: "home-showcase-rows-\(background)-\(tier)")
            }
        }
    }

    func testCaptureSeriesAndSeasonDetailOnBothTiers() throws {
        try requireCapture()
        for tier in Self.tiers {
            let app = launch(tier: tier, arguments: ["--episode-breadcrumb-fixture", "--series-navigation"])
            defer { app.terminate() }
            XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 30))
            settle()
            capture(app, name: "series-detail-\(tier)")
            // Down into the season bar and episode rail.
            XCUIRemote.shared.press(.down)
            settle()
            capture(app, name: "season-detail-\(tier)")
        }
    }

    private func requireCapture() throws {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLOZZ_HARDWARE_TIER_CAPTURE"] == "1")
        continueAfterFailure = false
        #else
        throw XCTSkip("Runs only in an isolated simulator.")
        #endif
    }

    private func launch(tier: String, arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.thatcube.Plozz.FocusHost")
        app.launchArguments = arguments + ["-PlozzHardwareTier", tier]
        app.launch()
        return app
    }

    private func settle() {
        // Lets entrance and recede animations finish; capture only, no assertion.
        Thread.sleep(forTimeInterval: 3)
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["PLOZZ_CAPTURE_DIR"], !directory.isEmpty {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? screenshot.pngRepresentation.write(to: url)
        }
    }
}
