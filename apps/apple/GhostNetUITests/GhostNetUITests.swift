import XCTest

/// Drives the Phase 1 vertical slice end to end in the Simulator: create a
/// text post, see it in the list, force-quit and relaunch, confirm the post
/// (and identity) survived — i.e. that BLE discovery → Rust core → SQLite →
/// SwiftUI actually persists across process lifetime, not just in memory.
/// See CLAUDE.md milestone 1 acceptance criteria.
final class GhostNetUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testCreatePostAndPersistAcrossRelaunch() throws {
        let postText = "hello from XCUITest \(UUID().uuidString.prefix(8))"

        let app = XCUIApplication()
        app.launch()

        let identityLabel = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Identity:'")).firstMatch
        XCTAssertTrue(identityLabel.waitForExistence(timeout: 5), "identity label should appear once the Rust core opens")
        let identityText = identityLabel.label
        XCTAssertFalse(identityText.contains("pending"), "identity should come from the real UniFFI core, not the old placeholder")

        let textField = app.textFields["postTextField"]
        XCTAssertTrue(textField.waitForExistence(timeout: 5))
        textField.tap()
        textField.typeText(postText)

        let postButton = app.buttons["postButton"]
        XCTAssertTrue(postButton.isEnabled)
        postButton.tap()

        let postCell = app.staticTexts[postText]
        XCTAssertTrue(postCell.waitForExistence(timeout: 5), "newly created post should appear in the feed list")

        // Force-quit and relaunch — proves SQLite persistence, not just
        // in-memory state.
        app.terminate()
        app.launch()

        let identityLabelAfterRelaunch = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Identity:'")).firstMatch
        XCTAssertTrue(identityLabelAfterRelaunch.waitForExistence(timeout: 5))
        XCTAssertEqual(identityLabelAfterRelaunch.label, identityText, "identity keypair must survive relaunch (loaded from SQLite, not regenerated)")

        let postCellAfterRelaunch = app.staticTexts[postText]
        XCTAssertTrue(postCellAfterRelaunch.waitForExistence(timeout: 5), "post must still be in the feed after force-quit and relaunch")
    }
}
