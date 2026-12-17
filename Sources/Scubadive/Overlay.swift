import AppKit

/// A click-through window over the main screen that draws the agent's cursor and the confirm countdown.
@MainActor
final class Overlay {
    private let view = OverlayView()
    private lazy var window: NSWindow = {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.contentView = view
        return window
    }()

    func show() {
        // The first screen holds the menu bar and shares CGEvent's top-left origin.
        guard let screen = NSScreen.screens.first else { return }
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
    }

    func hide() {
        view.cursor = nil
        view.secondsLeft = nil
        window.orderOut(nil)
    }

    func cursor(at point: CGPoint) {
        view.cursor = point
        view.needsDisplay = true
    }

    func countdown(_ secondsLeft: Int?) {
        view.secondsLeft = secondsLeft
        view.needsDisplay = true
    }
}

private final class OverlayView: NSView {
    var cursor: CGPoint?
    var secondsLeft: Int?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let cursor else { return }
        let dot = NSBezierPath(ovalIn: NSRect(x: cursor.x - 9, y: cursor.y - 9, width: 18, height: 18))
        NSColor.systemTeal.withAlphaComponent(0.85).setFill()
        dot.fill()
        NSColor.white.setStroke()
        dot.lineWidth = 2
        dot.stroke()

        guard let secondsLeft else { return }
        let ring = NSBezierPath(ovalIn: NSRect(x: cursor.x - 34, y: cursor.y - 34, width: 68, height: 68))
        NSColor.systemOrange.setStroke()
        ring.lineWidth = 4
        ring.stroke()
        let label = "\(secondsLeft)  move the mouse or press Esc to cancel" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.black.withAlphaComponent(0.7),
        ]
        label.draw(at: CGPoint(x: cursor.x + 40, y: cursor.y - 10), withAttributes: attributes)
    }
}
