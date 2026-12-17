import AppKit

/// Turns the task, the lines run so far and a screenshot into command lines, streamed one whole line at a time.
@MainActor
protocol Planner {
    func lines(task: String, history: [String], frame: CGImage) -> AsyncThrowingStream<String, Error>
    func close()
}

extension Planner {
    func close() {}
}

/// Settings from the environment or `defaults write app.scubadive`; the environment wins.
struct PlannerConfig {
    var planner: String
    var baseURL: String
    var model: String
    var apiKey: String

    static func load() -> PlannerConfig {
        let env = ProcessInfo.processInfo.environment
        let defaults = UserDefaults(suiteName: "app.scubadive")
        func value(_ envKey: String, _ key: String, _ fallback: String) -> String {
            env[envKey] ?? defaults?.string(forKey: key) ?? fallback
        }
        let planner = value("SCUBADIVE_PLANNER", "planner", Codex.isReady ? "codex" : "http")
        return PlannerConfig(
            planner: planner,
            baseURL: value("SCUBADIVE_BASE_URL", "baseURL", "http://127.0.0.1:8080/v1"),
            model: value("SCUBADIVE_MODEL", "model", planner == "codex" ? "gpt-6.1-terra" : ""),
            apiKey: value("SCUBADIVE_API_KEY", "apiKey", "")
        )
    }

    @MainActor
    func makePlanner() throws -> any Planner {
        switch planner {
        case "codex": try CodexPlanner(model: model)
        case "http": HTTPPlanner(config: self)
        default: throw AgentError.setup("SCUBADIVE_PLANNER must be codex or http, not \(planner).")
        }
    }
}

enum Prompt {
    static let rules = """
        You control a Mac for the person. You see one screenshot of the main display.
        Reply only with command lines, one per line, nothing else:
        say TEXT        tell the person what you do now, in under 8 words
        point TEXT      move the mouse onto what TEXT describes, such as: the Downloads folder in the sidebar
        move X,Y        move the mouse to pixel X,Y of the screenshot, only when point cannot find it
        click           click where the mouse is
        type TEXT       type TEXT
        scroll DY       scroll by DY pixels (negative is up)
        key COMBO       press keys, such as cmd+space, return, esc
        confirm MS X,Y  before anything that sends, buys or deletes: a countdown of MS milliseconds, then a click at X,Y
        done            the task is finished
        Start each turn with one say line. Send a few lines per turn. After them you get a new screenshot.
        """

    static func turn(task: String, history: [String], frame: CGImage) -> String {
        let done = history.isEmpty ? "nothing yet" : history.suffix(30).joined(separator: "\n")
        return "Task: \(task)\nScreenshot: \(frame.width)x\(frame.height) pixels.\nDone so far:\n\(done)"
    }
}

/// Any OpenAI-compatible chat endpoint that takes images.
struct HTTPPlanner: Planner {
    let config: PlannerConfig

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
        guard let jpeg = frame.jpeg else { throw AgentError.setup("Could not encode the screenshot.") }

        let body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "max_tokens": 300,
            "messages": [
                ["role": "system", "content": Prompt.rules],
                ["role": "user", "content": [
                    ["type": "text", "text": Prompt.turn(task: task, history: history, frame: frame)],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]],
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
