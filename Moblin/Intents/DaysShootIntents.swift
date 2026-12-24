import AppIntents

struct DaysScriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Read a script"
    static let description: IntentDescription? = IntentDescription("Opens the scripts and the front camera.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DaysShoot.shared.open("script", model: model, entry: "shortcut")
        return .result()
    }

    @Dependency
    private var model: Model
}

struct DaysReactionIntent: AppIntent {
    static let title: LocalizedStringResource = "React to my screen"
    static let description: IntentDescription? = IntentDescription("Starts a take and offers to record the screen.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DaysShoot.shared.open("reaction", model: model, entry: "shortcut")
        return .result()
    }

    @Dependency
    private var model: Model
}
