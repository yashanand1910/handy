import XCTest

// Capture the system-rendered surfaces, not a drawing of the Dynamic Island.
final class ActivityShots: XCTestCase {
    func testLiveActivity() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "livecard"]
        app.launch()
        sleep(5)
        let screen = XCUIScreen.main
        save(screen.screenshot().pngRepresentation, "active.png")
        XCUIDevice.shared.press(.home)
        sleep(3)
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let top = board.coordinate(withNormalizedOffset: .zero)
        let center = top.withOffset(CGVector(dx: board.frame.width / 2, dy: 30))
        save(screen.screenshot().pngRepresentation, "compact.png")
        center.press(forDuration: 1.0)
        sleep(1)
        save(screen.screenshot().pngRepresentation, "expanded.png")
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)).tap()
        sleep(1)
        let edge = top.withOffset(CGVector(dx: 56, dy: 1))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 0, dy: board.frame.height * 0.85)))
        sleep(2)
        save(screen.screenshot().pngRepresentation, "cover.png")
        let allow = board.buttons["Allow"]
        if allow.exists { allow.tap(); sleep(2) }
        save(screen.screenshot().pngRepresentation, "lock.png")
    }
}
