import AppKit

// ssh starts the app a second time to ask for a password. That copy answers and goes, before anything else.
AskPass.answerIfAsked()

// No storyboard: everything is made in code.
MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    // A check or a picture shows nothing, so it takes no place in the Dock either.
    application.setActivationPolicy(App.isHeadless ? .accessory : .regular)
    withExtendedLifetime(delegate) { application.run() }
}
