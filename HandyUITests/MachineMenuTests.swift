import XCTest

/// Long-pressing a machine's pill on Home opens its menu (Update, Publish images, Terminate).
final class MachineMenuTests: XCTestCase {
    func testLongPressOpensMenu() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "list"]
        app.launch()
        let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'us-east-1'")).firstMatch
        let found = pill.waitForExistence(timeout: 10)
        save(app.debugDescription, "menu-tree-before.txt")
        XCTAssertTrue(found, "no us-east-1 pill")
        pill.press(forDuration: 1.2)
        let shown = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Update'")).firstMatch.waitForExistence(timeout: 3)
        save(app.screenshot().pngRepresentation, "menu-longpress.png")
        save(app.debugDescription, "menu-tree-after.txt")
        XCTAssertTrue(shown, "long-pressing the pill showed no Update")
    }
}
