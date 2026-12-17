import AVFoundation
import Speech

/// Speaks short status lines, and never while the person talks or acts.
@MainActor
final class Speaker {
    /// True while the mic listens; nothing is spoken then.
    var muted = false {
        didSet { if muted { hush() } }
    }
    private let synthesizer = AVSpeechSynthesizer()

    func say(_ text: String) {
        guard !muted else { return }
        hush()
        synthesizer.speak(AVSpeechUtterance(string: text))
    }

    func hush() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

/// Hears one task with Apple Speech, on device when the Mac supports it. The task ends after a 2 s pause.
@MainActor
final class Listener {
    var onText: (String) -> Void = { _ in }
    var onHeard: (String) -> Void = { _ in }
    private(set) var isListening = false

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var text = ""
    private var silence: Task<Void, Never>?

    func start() async throws {
        guard !isListening else { return }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw AgentError.setup("Allow Microphone for Scubadive in System Settings.")
        }
        let status = await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) } }
        guard status == .authorized else { throw AgentError.setup("Allow Speech Recognition for Scubadive in System Settings.") }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            throw AgentError.setup("Speech recognition is not available for this language.")
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0), block: Self.feed(request))
        engine.prepare()
        try engine.start()
        self.request = request
        text = ""
        isListening = true
        recognition = recognizer.recognitionTask(with: request, resultHandler: Self.results { [weak self] words in
            Task { @MainActor in self?.heard(words) }
        })
    }

    // Audio and Speech call these off the main thread, so they are built outside the actor.
    nonisolated private static func feed(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    nonisolated private static func results(_ heard: @escaping @Sendable (String) -> Void) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, _ in if let words = result?.bestTranscription.formattedString { heard(words) } }
    }

    /// Stops the mic and hands over what it heard, which may be empty.
    func finish() {
        guard isListening else { return }
        isListening = false
        silence?.cancel()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        recognition?.cancel()
        onHeard(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func heard(_ words: String) {
        guard isListening else { return }
        text = words
        onText(words)
        silence?.cancel()
        silence = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { finish() }
        }
    }
}
