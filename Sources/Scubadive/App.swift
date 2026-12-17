import AppKit

@main
@MainActor
enum ScubadiveApp {
    static let delegate = AppDelegate()

    static func main() {
        // A Codex process that exits must not kill the app on the next write.
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
    }
}

/// The menu-bar item: ask for a task by voice or text, show the agent's status, stop it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let agent = Agent()
    private let listener = Listener()
    private var statusItem: NSStatusItem?
    private let statusLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
    private lazy var talkItem = menuItem("Talk", #selector(talk), "t")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Scubadive")

        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(talkItem)
        menu.addItem(menuItem("New task…", #selector(ask), "n"))
        menu.addItem(menuItem("Stop", #selector(stop), "."))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Scubadive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item

        agent.onStatus = { [weak self] in self?.statusLine.title = $0 }
        listener.onText = { [weak self] in self?.statusLine.title = "Heard: \($0)" }
        listener.onHeard = { [weak self] words in
            guard let self else { return }
            talkItem.title = "Talk"
            agent.speaker.muted = false
            if words.isEmpty { statusLine.title = "Heard nothing" } else { agent.start(words) }
        }
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// The first click listens; the task starts after a pause in speech, or at the second click.
    @objc private func talk() {
        guard !listener.isListening else { return listener.finish() }
        agent.speaker.muted = true
        Task {
            do {
                try await listener.start()
                talkItem.title = "Start now"
                statusLine.title = "Listening…"
            } catch {
                agent.speaker.muted = false
                statusLine.title = error.localizedDescription
            }
        }
    }

    @objc private func ask() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "What should Scubadive do?"
        alert.informativeText = "Type the task, or choose Talk to say it. Move the mouse to pause. Press Esc twice to stop."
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
        listener.finish()
        agent.stop("Stopped")
    }
}
