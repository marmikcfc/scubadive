import AppKit

/// The loop: a changed frame and the person's words go to a vision model; each command line runs as it arrives.
@MainActor
final class Agent {
    var onStatus: (String) -> Void = { _ in }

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
        run = Task { await loop(words) }
    }

    func stop(_ reason: String?) {
        run?.cancel()
        run = nil
        overlay.hide()
        Task { await capture.stop() }
        if let reason { onStatus(reason) }
    }

    private func loop(_ words: String) async {
        let model = ModelClient(config: .load())
        var history: [String] = []
        var seen = 0
        do {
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
                for try await line in model.lines(task: words, history: history, frame: frame.image) {
                    try Task.checkCancellation()
                    // The person's touch wins: the rest of this turn's lines are skipped.
                    if tap.lastPersonInput > turnStart { break }
                    guard let command = Command(line) else { continue }
                    if command == .done {
                        stop("Done: \(words)")
                        return
                    }
                    onStatus(line)
                    await perform(command)
                    history.append(line)
                }
            }
            stop("Stopped after \(maxTurns) turns")
        } catch is CancellationError {
        } catch {
            stop("Stopped: \(error.localizedDescription)")
        }
    }

    private func perform(_ command: Command) async {
        switch command {
        case .move(let point):
            executor.move(to: point)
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
            onStatus("Paused while you use the mouse")
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}

/// One command line from the model.
enum Command: Equatable {
    case move(CGPoint)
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
        case "move":
            guard let point = Self.point(rest) else { return nil }
            self = .move(point)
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
            guard parts.count == 2, let ms = Int(parts[0]), let point = Self.point(parts[1]) else { return nil }
            self = .confirm(ms: ms, point)
        case "done":
            self = .done
        default:
            return nil
        }
    }

    private static func point(_ text: String) -> CGPoint? {
        let numbers = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 2 else { return nil }
        return CGPoint(x: numbers[0], y: numbers[1])
    }
}

/// Splits streamed text into whole lines. A line is released only at its newline or when the stream ends cleanly.
struct LineBuffer {
    private var pending = ""

    mutating func append(_ text: String) -> [String] {
        pending += text
        var lines: [String] = []
        while let newline = pending.firstIndex(of: "\n") {
            lines.append(String(pending[..<newline]))
            pending.removeSubrange(...newline)
        }
        return lines
    }

    mutating func finish() -> String? {
        defer { pending = "" }
        return pending.isEmpty ? nil : pending
    }
}

/// The OpenAI-compatible chat endpoint, set by environment or `defaults write app.scubadive`.
struct ModelConfig {
    var baseURL: String
    var model: String
    var apiKey: String

    static func load() -> ModelConfig {
        let env = ProcessInfo.processInfo.environment
        let defaults = UserDefaults(suiteName: "app.scubadive")
        func value(_ envKey: String, _ key: String, _ fallback: String) -> String {
            env[envKey] ?? defaults?.string(forKey: key) ?? fallback
        }
        return ModelConfig(
            baseURL: value("SCUBADIVE_BASE_URL", "baseURL", "http://127.0.0.1:8080/v1"),
            model: value("SCUBADIVE_MODEL", "model", ""),
            apiKey: value("SCUBADIVE_API_KEY", "apiKey", "")
        )
    }
}

struct ModelClient {
    let config: ModelConfig

    private static let rules = """
        You control a Mac for the person. You see one screenshot of the main display.
        Reply only with command lines, one per line, nothing else:
        move X,Y        move the mouse to pixel X,Y of the screenshot
        click           click where the mouse is
        type TEXT       type TEXT
        scroll DY       scroll by DY pixels (negative is up)
        key COMBO       press keys, such as cmd+space, return, esc
        confirm MS X,Y  before anything that sends, buys or deletes: a countdown of MS milliseconds, then a click at X,Y
        done            the task is finished
        Send a few lines per turn. After them you get a new screenshot.
        """

    /// Streams the model's reply as whole command lines.
    func lines(task: String, history: [String], frame: CGImage) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: try request(task: task, history: history, frame: frame))
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        var body = ""
                        for try await line in bytes.lines { body += line }
                        throw AgentError.http(http.statusCode, String(body.prefix(300)))
                    }
                    var buffer = LineBuffer()
                    for try await event in bytes.lines {
                        guard let text = Self.content(of: event) else { continue }
                        for line in buffer.append(text) { continuation.yield(line) }
                    }
                    // Reached only when the stream ended cleanly, so the last line is whole.
                    if let last = buffer.finish() { continuation.yield(last) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    private func request(task: String, history: [String], frame: CGImage) throws -> URLRequest {
        guard let url = URL(string: config.baseURL)?.appendingPathComponent("chat/completions") else {
            throw AgentError.setup("Bad base URL: \(config.baseURL)")
        }
        guard !config.model.isEmpty else {
            throw AgentError.setup("Set SCUBADIVE_MODEL (see the README).")
        }
        guard let jpeg = frame.jpegBase64 else { throw AgentError.setup("Could not encode the screenshot.") }

        let done = history.isEmpty ? "nothing yet" : history.suffix(30).joined(separator: "\n")
        let text = "Task: \(task)\nScreenshot: \(frame.width)x\(frame.height) pixels.\nDone so far:\n\(done)"
        let body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "max_tokens": 300,
            "messages": [
                ["role": "system", "content": Self.rules],
                ["role": "user", "content": [
                    ["type": "text", "text": text],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg)"]],
                ]],
            ],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty { request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Reads the text from one server-sent event, or from a whole reply when the server does not stream.
    private static func content(of event: String) -> String? {
        let payload = event.hasPrefix("data:") ? event.dropFirst(5).trimmingCharacters(in: .whitespaces) : event
        guard payload != "[DONE]",
              let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first else { return nil }
        let message = (choice["delta"] ?? choice["message"]) as? [String: Any]
        return message?["content"] as? String
    }
}

enum AgentError: LocalizedError {
    case setup(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .setup(let message): message
        case .http(let code, let body): "The model server answered \(code): \(body)"
        }
    }
}
