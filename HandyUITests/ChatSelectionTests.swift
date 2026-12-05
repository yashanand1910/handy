import XCTest

/// In a chat, long-pressing a message's text selects it (to copy part of it); long-pressing
/// the bubble around the text opens the message's menu.
final class ChatSelectionTests: XCTestCase {
    func testLongPressTextSelectsAndBubbleOpensMenu() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "chat"]
        app.launch()
        let text = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Nice.'")).firstMatch
        let found = text.waitForExistence(timeout: 10)
        save(app.debugDescription, "select-tree-before.txt")
        XCTAssertTrue(found, "no selectable text in your message")

        text.press(forDuration: 1.2)
        sleep(1)
        save(app.screenshot().pngRepresentation, "select-text.png")
        save(app.debugDescription, "select-tree-text.txt")
        let menuOnText = app.buttons["Copy"].exists && !app.menuItems["Copy"].exists

        app.navigationBars.firstMatch.tap()
        sleep(1)
        // In the bubble's padding, up and left of the text
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: -8, dy: -6)).press(forDuration: 1.2)
        let menu = app.buttons["Copy"].waitForExistence(timeout: 3)
        save(app.screenshot().pngRepresentation, "select-bubble.png")
        save(app.debugDescription, "select-tree-bubble.txt")

        XCTAssertFalse(menuOnText, "long-pressing the text opened the message menu")
        XCTAssertTrue(menu, "long-pressing the bubble showed no Copy")
    }

    /// Into CI's shots folder (TEST_RUNNER_SHOTS), next to the screenshots.
    private func save(_ data: Data, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SHOTS"] else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    private func save(_ text: String, _ name: String) { save(Data(text.utf8), name) }
}
