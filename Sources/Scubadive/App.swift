import AppKit

@main
@MainActor
enum ScubadiveApp {
    static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
    }
}

/// The menu-bar item: ask for a task, show the agent's status, stop it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let agent = Agent()
    private var statusItem: NSStatusItem?
    private let statusLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Scubadive")

        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(menuItem("New task…", #selector(ask), "n"))
        menu.addItem(menuItem("Stop", #selector(stop), "."))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Scubadive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item

        agent.onStatus = { [weak self] in self?.statusLine.title = $0 }
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func ask() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "What should Scubadive do?"
        alert.informativeText = "Type the task, or press Fn twice to dictate it. Move the mouse to pause. Press Esc twice to stop."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "open Notes and start a new note"
        alert.accessoryView = field
        alert.addButton(withTitle: "Start")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let task = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return }
        agent.start(task)
    }

    @objc private func stop() {
        agent.stop("Stopped")
    }
}
