import XCTest

extension XCTestCase {
    /// Into CI's shots folder (TEST_RUNNER_SHOTS): screenshots and accessibility trees.
    func save(_ data: Data, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SHOTS"] else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    func save(_ text: String, _ name: String) { save(Data(text.utf8), name) }
}
