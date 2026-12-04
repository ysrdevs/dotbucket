import AppKit

/// Ways to check the app and look at it without touching it by hand.
///
///     DOTBUCKET_HOME=<scratch> Dotbucket --self-test s3
///     DOTBUCKET_HOME=<scratch> DOTBUCKET_DEMO=browse DOTBUCKET_CAPTURE=<png> Dotbucket
///
/// They refuse to run without DOTBUCKET_HOME, so they can never touch real connections or settings.
@MainActor
enum DebugTools {
    static func runIfAsked() -> Bool {
        let arguments = CommandLine.arguments
        // Asks GitHub which version is newest and says so in one line. Installs nothing, remembers nothing.
        if arguments.contains("--update-check") {
            Task { @MainActor in
                print(await UpdateSelfTest.answer())
                exit(0)
            }
            return true
        }
        let wantsTest = arguments.firstIndex(of: "--self-test").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        let demo = App.environment["DOTBUCKET_DEMO"]
        guard wantsTest != nil || demo != nil else { return false }
        guard App.scratchHome != nil else {
            print("Set DOTBUCKET_HOME to a scratch folder first.")
            exit(2)
        }
        if let wantsTest {
            Task { @MainActor in
                let failed = await SelfTest.run(wantsTest)
                exit(failed == 0 ? 0 : 1)
            }
        } else if let demo {
            Task { @MainActor in
                await Demo.run(demo, capture: App.environment["DOTBUCKET_CAPTURE"])
            }
        }
        return true
    }
}
