import CoreGraphics
import Foundation

/// Listens to the person's mouse and keys. Their input pauses the agent; Esc twice within a second stops it.
final class InputTap {
    private(set) var lastPersonInput = Date.distantPast
    var onStop: () -> Void = {}

    private var port: CFMachPort?
    private var lastEscape = Date.distantPast

    func start() throws {
        guard port == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, info in
                if let info { Unmanaged<InputTap>.fromOpaque(info).takeUnretainedValue().handle(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            throw AgentError.setup("Allow Accessibility for Scubadive in System Settings, then start again.")
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        self.port = port
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Executor.marker else { return }
        let now = Date()
        lastPersonInput = now
        guard type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 53 else { return }
        if now.timeIntervalSince(lastEscape) < 1 { onStop() }
        lastEscape = now
    }
}
