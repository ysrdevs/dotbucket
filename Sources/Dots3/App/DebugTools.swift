import AppKit

/// Ways to check the app and look at it without touching it by hand.
///
///     DOTS3_HOME=<scratch> Dots3 --self-test s3
///     DOTS3_HOME=<scratch> DOTS3_DEMO=browse DOTS3_CAPTURE=<png> Dots3
///
/// They refuse to run without DOTS3_HOME, so they can never touch real connections or settings.
@MainActor
enum DebugTools {
    static func runIfAsked() -> Bool {
        let arguments = CommandLine.arguments
        let wantsTest = arguments.firstIndex(of: "--self-test").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        let demo = App.environment["DOTS3_DEMO"]
        guard wantsTest != nil || demo != nil else { return false }
        guard App.scratchHome != nil else {
            print("Set DOTS3_HOME to a scratch folder first.")
            exit(2)
        }
        if let wantsTest {
            Task { @MainActor in
                let failed = await SelfTest.run(wantsTest)
                exit(failed == 0 ? 0 : 1)
            }
        } else if let demo {
            Task { @MainActor in
                await Demo.run(demo, capture: App.environment["DOTS3_CAPTURE"])
            }
        }
        return true
    }
}
