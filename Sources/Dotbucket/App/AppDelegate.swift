import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate?
    private(set) var browsers: [BrowserWindowController] = []
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        // What was fetched only to be looked at does not outlive the run that fetched it.
        try? FileManager.default.removeItem(at: App.previews)
        if DebugTools.runIfAsked() { return }
        NSApp.mainMenu = MainMenu.make()
        newWindow()
        if !App.isHeadless { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Opens a window on the connection used last; with no connection saved yet, on the form for the first.
    @discardableResult
    @objc func newWindow() -> BrowserWindowController {
        let browser = BrowserWindowController()
        browser.onClose = { [weak self] closed in
            // Let the window finish closing before the last hold on it goes.
            DispatchQueue.main.async { self?.browsers.removeAll { $0 === closed } }
        }
        if let front = browsers.last?.window, !App.isHeadless {
            let origin = front.frame.origin
            browser.window?.setFrameOrigin(NSPoint(x: origin.x + 26, y: origin.y - 26))
        }
        browsers.append(browser)
        browser.show()
        let store = ConnectionStore.shared
        if store.connections.isEmpty {
            browser.addConnection()
        } else if Preferences.shared.lastConnection == "" {
            // The last thing done was Disconnect: the window waits to be told which connection to open.
        } else if let last = store.connection(Preferences.shared.lastConnection) ?? store.connections.first {
            browser.open(last)
        }
        return browser
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { newWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Text typed and not saved is asked about first, in the window that holds it.
        if !quitting, let browser = browsers.first(where: { $0.viewer?.isDirty == true }), let viewer = browser.viewer {
            browser.window?.makeKeyAndOrderFront(nil)
            viewer.ifSettled {
                viewer.close()
                NSApp.terminate(nil)
            }
            return .terminateCancel
        }
        guard !quitting, !TransferManager.shared.active.isEmpty else { return .terminateNow }
        Task {
            let browser = browsers.first { $0.window?.isKeyWindow == true } ?? browsers.last ?? newWindow()
            browser.window?.makeKeyAndOrderFront(nil)
            let count = TransferManager.shared.active.count
            let prompt = Prompt(title: count == 1 ? "A transfer is still going." : "\(count) transfers are still going.", message: "Quitting stops them. Half-sent uploads are cleared off the server.", buttons: ["Quit", "Cancel"], destructive: true)
            guard await browser.ask(prompt) == 0 else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            quitting = true
            await TransferManager.shared.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: App.previews)
    }
}
