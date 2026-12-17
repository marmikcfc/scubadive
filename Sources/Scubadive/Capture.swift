import AppKit
import CoreImage
import ScreenCaptureKit

/// Watches the main display with ScreenCaptureKit and keeps the newest changed frame, two a second at most.
final class Capture: NSObject, SCStreamOutput, @unchecked Sendable {
    static let width = 1280

    private let queue = DispatchQueue(label: "scubadive.capture")
    private let context = CIContext()
    private let lock = NSLock()
    private var stream: SCStream?
    private var latest: CGImage?
    private var version = 0

    func start() async throws {
        guard stream == nil else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw AgentError.setup("No display to capture. Allow Screen Recording in System Settings.")
        }
        // The agent's own cursor and countdown stay out of what the model sees.
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.width = Self.width
        config.height = Self.width * display.height / display.width
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }

    /// Waits for a frame newer than `seen`; after `timeout` it returns the newest frame it has.
    func frame(newerThan seen: Int, timeout: TimeInterval = 3) async -> (image: CGImage, version: Int)? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let (image, current) = lock.withLock { (latest, version) }
            if let image, current > seen || Date() >= deadline { return (image, current) }
            if Date() >= deadline { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // ScreenCaptureKit marks a frame complete only when the screen changed; idle frames are dropped here.
        guard type == .screen,
              let infos = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = infos.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sampleBuffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let frame = context.createCGImage(image, from: image.extent) else { return }
        lock.withLock {
            latest = frame
            version += 1
        }
    }
}

extension CGImage {
    var jpegBase64: String? {
        NSBitmapImageRep(cgImage: self)
            .representation(using: .jpeg, properties: [.compressionFactor: 0.6])?
            .base64EncodedString()
    }
}
