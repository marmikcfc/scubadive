import AppKit

/// Finds the person's Codex CLI and their ChatGPT sign-in.
enum Codex {
    static let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"

    /// The login shell's PATH: an app opened from Finder does not read `~/.zshrc`, where nvm and friends add codex.
    static let path: String = {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf '<<%s>>' \"$PATH\""]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let login = (try? process.run()).flatMap { _ -> String? in
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard let start = text.range(of: "<<"), let end = text.range(of: ">>", range: start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound])
        }
        return [login, "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", NSHomeDirectory() + "/.local/bin"]
            .compactMap { $0 }.joined(separator: ":")
    }()

    /// `SCUBADIVE_CODEX` wins; otherwise the first `codex` on the login PATH.
    static var binary: String? {
        if let set = ProcessInfo.processInfo.environment["SCUBADIVE_CODEX"] { return set }
        return path.split(separator: ":").map { "\($0)/codex" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Signed in with ChatGPT (`codex login`), so turns use the person's subscription.
    static var isLoggedIn: Bool {
        guard let data = FileManager.default.contents(atPath: home + "/auth.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["auth_mode"] as? String == "chatgpt"
    }

    static var isReady: Bool { binary != nil && isLoggedIn }

    /// Models this account lists in `models_cache.json`; nil when the file is missing or unreadable.
    static var models: Set<String>? {
        guard let data = FileManager.default.contents(atPath: home + "/models_cache.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["models"] as? [[String: Any]] else { return nil }
        let slugs = entries.compactMap { $0["visibility"] as? String == "list" ? $0["slug"] as? String : nil }
        return slugs.isEmpty ? nil : Set(slugs)
    }
}

/// One `codex app-server` per task: a single thread whose turns each carry a screenshot.
/// JSON-RPC over stdio; method names from `codex app-server generate-json-schema` (codex-cli 0.175.0).
@MainActor
final class CodexPlanner: Planner {
    private let model: String
    private let process = Process()
    private let input = Pipe()
    private let frames = FileManager.default.temporaryDirectory.appendingPathComponent("scubadive-\(UUID().uuidString)")
    private var nextID = 0
    private var frameCount = 0
    private var replies: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var threadID: String?
    private var turnID: String?
    private var running = false
    private var turnEnded: CheckedContinuation<Void, Never>?
    private var output: AsyncThrowingStream<String, Error>.Continuation?
    private var buffer = LineBuffer()
    private var exited = false

    init(model: String) throws {
        guard let binary = Codex.binary else { throw AgentError.setup("Install the Codex CLI and run `codex login`.") }
        if let listed = Codex.models, !listed.contains(model) {
            throw AgentError.setup("Codex does not list \(model) for this account. Set SCUBADIVE_MODEL.")
        }
        self.model = model
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["app-server"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": Codex.path]) { $1 }
        process.standardInput = input
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let lines = stdout.fileHandleForReading.bytes.lines
        Task.detached { [weak self] in
            do {
                for try await line in lines { await self?.receive(line) }
            } catch {}
            await self?.end()
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: frames)
    }

    func lines(task: String, history: [String], frame: CGImage) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    try await self.turn(task: task, history: history, frame: frame, to: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    private func turn(task: String, history: [String], frame: CGImage,
                      to continuation: AsyncThrowingStream<String, Error>.Continuation) async throws {
        // A turn the agent walked away from is interrupted, and must end before the next one starts.
        if running, let threadID, let turnID {
            nextID += 1
            try notify(["id": nextID, "method": "turn/interrupt", "params": ["threadId": threadID, "turnId": turnID]])
            await withCheckedContinuation { turnEnded = $0 }
        }
        let thread = try await openThread()
        guard let jpeg = frame.jpeg else { throw AgentError.setup("Could not encode the screenshot.") }
        frameCount += 1
        let file = frames.appendingPathComponent("frame-\(frameCount).jpg")
        try jpeg.write(to: file)

        buffer = LineBuffer()
        output = continuation
        running = true
        let reply: [String: Any]
        do {
            reply = try await request("turn/start", [
                "threadId": thread,
                "effort": "low",
                "input": [
                    ["type": "text", "text": Prompt.turn(task: task, history: history, frame: frame)],
                    ["type": "localImage", "path": file.path],
                ],
            ])
        } catch {
            endTurn()
            throw error
        }
        turnID = (reply["turn"] as? [String: Any])?["id"] as? String
    }

    private func openThread() async throws -> String {
        if let threadID { return threadID }
        _ = try await request("initialize", ["clientInfo": ["name": "scubadive", "version": "1"]])
        try notify(["method": "initialized"])
        let reply = try await request("thread/start", [
            "model": model,
            "approvalPolicy": "never",
            "sandbox": "read-only",
            "cwd": frames.path,
            "ephemeral": true,
            "developerInstructions": Prompt.rules,
        ])
        guard let id = (reply["thread"] as? [String: Any])?["id"] as? String else {
            throw AgentError.setup("Codex did not start a thread.")
        }
        threadID = id
        return id
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        try notify(["id": id, "method": method, "params": params])
        return try await withCheckedThrowingContinuation { replies[id] = $0 }
    }

    private func notify(_ message: [String: Any]) throws {
        guard !exited else { throw AgentError.setup("Codex stopped. Run `codex login` and try again.") }
        var message = message
        message["jsonrpc"] = "2.0"
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
    }

    private func receive(_ line: String) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let id = message["id"] as? Int
        let params = message["params"] as? [String: Any] ?? [:]
        switch (message["method"] as? String, id) {
        case (nil, let id?):
            guard let reply = replies.removeValue(forKey: id) else { return }
            if let error = message["error"] as? [String: Any] {
                reply.resume(throwing: AgentError.setup("Codex: \(error["message"] as? String ?? "error")"))
            } else {
                reply.resume(returning: message["result"] as? [String: Any] ?? [:])
            }
        case (_?, let id?):
            // The planner never approves tools or answers questions.
            try? notify(["id": id, "error": ["code": -32601, "message": "Scubadive does not handle this."]])
        case ("item/agentMessage/delta", nil):
            for line in buffer.append(params["delta"] as? String ?? "") { output?.yield(line) }
        case ("turn/completed", nil):
            let turn = params["turn"] as? [String: Any] ?? [:]
            if turn["status"] as? String == "failed" {
                let error = (turn["error"] as? [String: Any])?["message"] as? String ?? "the turn failed"
                output?.finish(throwing: AgentError.setup("Codex: \(error)"))
            } else {
                if let last = buffer.finish() { output?.yield(last) }
                output?.finish()
            }
            endTurn()
        default:
            break
        }
    }

    private func endTurn() {
        output = nil
        running = false
        turnID = nil
        turnEnded?.resume()
        turnEnded = nil
    }

    private func end() {
        exited = true
        let error = AgentError.setup("Codex stopped. Run `codex login` and try again.")
        replies.values.forEach { $0.resume(throwing: error) }
        replies = [:]
        output?.finish(throwing: error)
        endTurn()
    }
}
