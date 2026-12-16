import AppKit

enum DockPresence {
    static let key = "showInDock"

    static func policy(_ visible: Bool) -> NSApplication.ActivationPolicy {
        visible ? .regular : .accessory
    }

    @MainActor private static var quitItem: NSMenuItem?

    /// ⌘Q quits only an app that is in the Dock, as other apps do: from the menu bar app's window
    /// it would stop the recorder for good by accident (Quit writes the user-quit marker).
    @MainActor private static func shortcuts(_ visible: Bool) {
        quitItem?.keyEquivalent = visible ? "q" : ""
    }

    /// The Settings switch: the Dock icon on or off now. The window it was flipped in stays in front
    /// (switching the policy can deactivate the app, and a new .regular app shows no menu bar until activated).
    @MainActor static func set(_ visible: Bool) -> Bool {
        let window = NSApp.keyWindow
        guard NSApp.setActivationPolicy(policy(visible)) else { return false }
        shortcuts(visible)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    @MainActor static func install(on app: NSApplication, controller: AppController) {
        UserDefaults.standard.register(defaults: [key: false])
        app.setActivationPolicy(policy(UserDefaults.standard.bool(forKey: key)))
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        let main = menu("Call Recorder")
        main.addItem(withTitle: "Settings…", action: #selector(AppController.showSettings), keyEquivalent: ",").target = controller
        main.addItem(.separator())
        main.addItem(withTitle: "Hide Call Recorder", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        quitItem = main.addItem(withTitle: "Quit Call Recorder", action: #selector(AppController.quit), keyEquivalent: "")
        quitItem?.target = controller
        shortcuts(UserDefaults.standard.bool(forKey: key))
        let file = menu("File")
        file.addItem(withTitle: "Open Call Recorder", action: #selector(AppController.showWelcome), keyEquivalent: "o").target = controller
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = menu("Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                     ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let window = menu("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        app.windowsMenu = window
        app.mainMenu = bar
    }
}

extension AppController {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
