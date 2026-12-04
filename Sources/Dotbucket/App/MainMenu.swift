import AppKit

/// The menu bar. Its items go to whichever window is in front, which says which of them make sense just then.
@MainActor
enum MainMenu {
    private static func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    private static func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }

    static func make() -> NSMenu {
        let main = NSMenu()
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let back = String(UnicodeScalar(NSBackspaceCharacter)!)
        typealias B = BrowserWindowController

        main.addItem(menu(App.name, [
            item("About \(App.name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(AppDelegate.checkForUpdates)),
            .separator(),
            item("Settings…", #selector(B.showSettings), ","),
            .separator(),
            item("Hide \(App.name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(App.name)", #selector(NSApplication.terminate(_:)), "q"),
        ]))

        main.addItem(menu("File", [
            item("New Window", #selector(AppDelegate.newWindow), "n"),
            item("New Connection…", #selector(B.addConnection), "n", [.command, .option]),
            item("Disconnect", #selector(B.disconnect), "e"),
            item("New Folder", #selector(B.newFolder), "n", [.command, .shift]),
            .separator(),
            item("Open", #selector(B.openSelected), down),
            item("Quick Look", #selector(B.preview), "y"),
            item("Save", #selector(B.saveViewer), "s"),
            .separator(),
            item("Upload…", #selector(B.pickUpload), "u"),
            item("Download", #selector(B.downloadSelected), "d", [.command, .shift]),
            item("Share Link…", #selector(B.share), "l", [.command, .shift]),
            .separator(),
            item("Rename…", #selector(B.renameSelected)),
            item("Move to…", #selector(B.moveSelected), "m", [.command, .shift]),
            item("Delete…", #selector(B.deleteSelected), back),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ]))

        main.addItem(menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Find Next", #selector(B.findNext), "g"),
            item("Find Previous", #selector(B.findPrevious), "g", [.command, .shift]),
            .separator(),
            item("Copy Path", #selector(B.copyPath), "c", [.command, .option]),
            item("Copy URL", #selector(B.copyAddress)),
        ]))

        main.addItem(menu("View", [
            item("Show Details", #selector(B.toggleDetails), "i"),
            item("Show Transfers", #selector(B.toggleTransfers), "t", [.command, .option]),
            .separator(),
            item("Filter", #selector(B.focusFilter), "f"),
            item("Reload", #selector(B.reload), "r"),
            item("Load More", #selector(B.loadMore)),
            item("Load All", #selector(B.loadAll)),
            item("Stop Loading", #selector(B.stopLoading), "."),
        ]))

        main.addItem(menu("Go", [
            item("Back", #selector(B.goBack), "["),
            item("Forward", #selector(B.goForward), "]"),
            item("Up", #selector(B.goUp), up),
            item("Home", #selector(B.goHome), "h", [.command, .shift]),
            .separator(),
            item("Go to…", #selector(B.goTo), "l"),
            item("Open Bucket…", #selector(B.openBucket), "o", [.command, .shift]),
            item("Pin Folder", #selector(B.togglePin), "p", [.command, .shift]),
        ]))

        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        main.addItem(window)
        NSApp.windowsMenu = window.submenu
        return main
    }
}
