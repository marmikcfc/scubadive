import AppKit

/// The loop: a changed frame and the person's words go to the planner; each command line runs as it arrives.
@MainActor
final class Agent {
    var onStatus: (String) -> Void = { _ in }
    let speaker = Speaker()

    private let capture = Capture()
    private let executor = Executor()
    private let overlay = Overlay()
    private let tap = InputTap()
    private var run: Task<Void, Never>?

    private let maxTurns = 40
    private let idleBeforeResume: TimeInterval = 2

    init() {
        tap.onStop = { [weak self] in
            Task { @MainActor in self?.stop("Stopped: Esc twice") }
        }
    }

    func start(_ words: String) {
        stop(nil)
        speaker.say("On it.")
        run = Task { await loop(words) }
    }

    /// Ends the task; `spoken` is said only when a task was running.
    func stop(_ reason: String?, spoken: String = "Stopped.") {
        if run != nil, reason != nil { speaker.say(spoken) }
        run?.cancel()
        run = nil
        overlay.hide()
        Task { await capture.stop() }
        if let reason { onStatus(reason) }
    }

    private func loop(_ words: String) async {
        var history: [String] = []
        var seen = 0
        do {
            let planner = try PlannerConfig.load().makePlanner()
            defer { planner.close() }
            try tap.start()
            overlay.show()
            try await capture.start()
            for _ in 0..<maxTurns {
                try await waitWhilePersonActs()
                guard let frame = await capture.frame(newerThan: seen) else {
                    throw AgentError.setup("No screen frames. Allow Screen Recording in System Settings.")
                }
                seen = frame.version
                executor.imageSize = CGSize(width: frame.image.width, height: frame.image.height)
                onStatus("Looking…")

                let turnStart = Date()
                for try await line in planner.lines(task: words, history: history, frame: frame.image) {
                    try Task.checkCancellation()
                    // The person's touch wins: the rest of this turn's lines are skipped.
                    if tap.lastPersonInput > turnStart {
                        speaker.hush()
                        break
                    }
                    guard let command = Command(line) else { continue }
                    if command == .done {
                        stop("Done: \(words)", spoken: "Done.")
                        return
                    }
                    onStatus(line)
                    let ran = try await perform(command)
                    history.append(ran ? line : "\(line) (not found)")
                    // A target Dexter cannot find ends the turn, so the planner sees the screen again.
                    if !ran { break }
                }
            }
            stop("Stopped after \(maxTurns) turns")
        } catch is CancellationError {
        } catch {
            stop("Stopped: \(error.localizedDescription)")
        }
    }

    /// Runs one command; false when `point` finds no target.
    private func perform(_ command: Command) async throws -> Bool {
        switch command {
        case .say(let text):
            speaker.say(text)
        case .move(let point):
            executor.move(to: point)
            overlay.cursor(at: executor.point)
        case .point(let target):
            guard let frame = await capture.frame(newerThan: 0),
                  let spot = try await Dexter.point(target, frame: frame.image) else { return false }
            executor.move(to: spot)
            overlay.cursor(at: executor.point)
        case .click:
            executor.click()
        case .type(let text):
            executor.type(text)
        case .scroll(let dy):
            executor.scroll(dy)
        case .key(let combo):
            if !executor.key(combo) { onStatus("Unknown key: \(combo)") }
        case .confirm(let ms, let point):
            executor.move(to: point)
            overlay.cursor(at: executor.point)
            await confirmThenClick(ms: ms)
        case .done:
            break
        }
        try? await Task.sleep(for: .milliseconds(150))
        return true
    }

    /// Counts down on the overlay and clicks only if the person did not touch the mouse or keys meanwhile.
    private func confirmThenClick(ms: Int) async {
        let start = Date()
        let end = start.addingTimeInterval(Double(ms) / 1000)
        while Date() < end {
            if tap.lastPersonInput > start || Task.isCancelled {
                overlay.countdown(nil)
                return
            }
            overlay.countdown(Int(end.timeIntervalSinceNow.rounded(.up)))
            try? await Task.sleep(for: .milliseconds(100))
        }
        overlay.countdown(nil)
        executor.click()
    }

    private func waitWhilePersonActs() async throws {
        while Date().timeIntervalSince(tap.lastPersonInput) < idleBeforeResume {
            speaker.hush()
            onStatus("Paused while you use the mouse")
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}

/// One command line from the model.
enum Command: Equatable {
    case say(String)
    case move(CGPoint)
    case point(String)
    case click
    case type(String)
    case scroll(Int32)
    case key(String)
    case confirm(ms: Int, CGPoint)
    case done

    init?(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        let verb = line.prefix { !$0.isWhitespace }.lowercased()
        let rest = line.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
        switch verb {
        case "say":
            guard !rest.isEmpty else { return nil }
            self = .say(rest)
        case "move":
            guard let point = Self.coordinates(rest) else { return nil }
            self = .move(point)
        case "point":
            guard !rest.isEmpty else { return nil }
            self = .point(rest)
        case "click":
            self = .click
        case "type":
            guard !rest.isEmpty else { return nil }
            self = .type(rest)
        case "scroll":
            guard let dy = Int32(rest) else { return nil }
            self = .scroll(dy)
        case "key":
            guard !rest.isEmpty else { return nil }
            self = .key(rest)
        case "confirm":
            let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let ms = Int(parts[0]), let point = Self.coordinates(parts[1]) else { return nil }
            self = .confirm(ms: ms, point)
        case "done":
            self = .done
        default:
            return nil
        }
    }

    private static func coordinates(_ text: String) -> CGPoint? {
        let numbers = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 2 else { return nil }
        return CGPoint(x: numbers[0], y: numbers[1])
    }
}
