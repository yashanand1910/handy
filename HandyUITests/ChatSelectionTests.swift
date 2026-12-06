import XCTest

/// In a chat, long-pressing a message's words selects them (to copy part of it); long-pressing
/// anywhere else in the message (the bubble around the text, past the end of a short line)
/// opens the message's menu.
final class ChatSelectionTests: XCTestCase {
    func testLongPressTextSelectsAndBubbleOpensMenu() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "chat"]
        app.launch()
        let text = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Nice.'")).firstMatch
        let found = text.waitForExistence(timeout: 10)
        save(app.debugDescription, "select-tree-before.txt")
        XCTAssertTrue(found, "no selectable text in your message")

        // On its first line's words
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.1)).press(forDuration: 1.2)
        sleep(1)
        save(app.screenshot().pngRepresentation, "select-text.png")
        save(app.debugDescription, "select-tree-text.txt")
        // The message menu's Copy (the code card's own Copy button has no identifier)
        let menuOnText = app.buttons["doc.on.doc"].exists

        app.navigationBars.firstMatch.tap()
        sleep(1)
        // In the bubble's left padding, beside the first line (clear of the rounded corner)
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: -7, dy: 11)).press(forDuration: 1.2)
        let menu = app.buttons["doc.on.doc"].waitForExistence(timeout: 3)
        sleep(1)
        save(app.screenshot().pngRepresentation, "select-bubble.png")
        save(app.debugDescription, "select-tree-bubble.txt")


        // Past the end of the short last line of Claude's reply: inside its text, but not on words
        app.navigationBars.firstMatch.tap()
        sleep(1)
        let reply = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Done:'")).firstMatch
        XCTAssertTrue(reply.exists, "no selectable text in Claude's reply")
        reply.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.9)).press(forDuration: 1.2)
        let menuBeside = app.buttons["doc.on.doc"].waitForExistence(timeout: 3)
        sleep(1)
        save(app.screenshot().pngRepresentation, "select-beside.png")

        XCTAssertFalse(menuOnText, "long-pressing the text opened the message menu")
        XCTAssertTrue(menu, "long-pressing the bubble showed no Copy")
        XCTAssertTrue(menuBeside, "long-pressing beside the words of a reply showed no Copy")
    }
}
