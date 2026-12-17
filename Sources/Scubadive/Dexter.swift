import AppKit

/// Dexter-1, served by `brain/` on this Mac: turns a target description and a frame into a point on that frame.
enum Dexter {
    static let url = URL(string: ProcessInfo.processInfo.environment["SCUBADIVE_DEXTER_URL"] ?? "http://127.0.0.1:8765/point")!

    /// The frame pixel Dexter would click for `target`, or nil when it finds nothing to click.
    static func point(_ target: String, frame: CGImage) async throws -> CGPoint? {
        guard let jpeg = frame.jpeg else { throw AgentError.setup("Could not encode the screenshot.") }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let mouse = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let body: [String: Any] = [
            "instruction": target,
            "jpeg": jpeg.base64EncodedString(),
            "cursor": [(mouse.x - bounds.minX) / bounds.width, (mouse.y - bounds.minY) / bounds.height],
        ]
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            throw AgentError.setup("Dexter is not running. Start it from brain/ (see the README).")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw AgentError.http(http.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = json["x"] as? Double, let y = json["y"] as? Double else {
            throw AgentError.setup("Dexter sent an answer without a point.")
        }
        // Dexter clicks only when the cursor is on a target, so no click means no target.
        guard json["click"] as? Bool == true, json["status"] as? String != "impossible" else { return nil }
        return CGPoint(x: x * Double(frame.width), y: y * Double(frame.height))
    }
}
