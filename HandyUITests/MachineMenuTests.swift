import XCTest

/// Long-pressing a machine's pill on Home opens its menu (Update, Rebuild images, Terminate).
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

    /// Into CI's shots folder (TEST_RUNNER_SHOTS), next to the screenshots.
    private func save(_ data: Data, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SHOTS"] else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    private func save(_ text: String, _ name: String) { save(Data(text.utf8), name) }
}
