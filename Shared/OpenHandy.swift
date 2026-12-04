import AppIntents

/// Opens Handy. Behind the "Open Handy" control (lock screen, Control Center, Action button).
struct OpenHandyIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Handy"
    static let description = IntentDescription("Opens your Claude sessions.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult { .result() }
}
