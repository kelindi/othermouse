import AVFoundation
import CoreMedia
import TCUProtocol
@preconcurrency import ScreenCaptureKit

/// System-audio recording with ScreenCaptureKit into a 24 kHz stereo 16-bit WAV.
public actor AudioRecorder {
    public static let shared = AudioRecorder()
    public static let sampleRate = 24_000

    private var stream: SCStream?
    private var sink: AudioSink?
    private var url: URL?
    private var autoStop: Task<Void, Never>?

    public init() {}

    public func start(maxDurationMilliseconds: Int?) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ServiceError(.permissionsNotGranted, "Other Mouse needs Accessibility and Screen Recording permission. Grant them in System Settings > Privacy & Security, then try again.")
        }
        await finish()  // a new start replaces an unfinished recording
        let ms = min(max(maxDurationMilliseconds ?? 60_000, 100), 300_000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).wav")

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw ServiceError(.unknownError, "No display to record audio from.") }
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.sampleRate = Self.sampleRate
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true
        // Video is mandatory for an SCStream; keep it as cheap as possible.
        cfg.width = 2; cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let sink = try AudioSink(url: url)
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: nil)
        try s.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue)
        try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        try await s.startCapture()
        stream = s; self.sink = sink; self.url = url
        autoStop = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            if !Task.isCancelled { await self?.finish() }
        }
    }

    /// Stops (if still running) and returns the file of the last recording.
    public func stop() async throws -> URL {
        await finish()
        guard let url else { throw ServiceError(.unknownError, "No audio recording was started.") }
        self.url = nil
        return url
    }

    private func finish() async {
        autoStop?.cancel(); autoStop = nil
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        sink?.close()
        sink = nil
    }
}

private final class AudioSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "tcu.audio")
    private var file: AVAudioFile?
    private let lock = NSLock()

    init(url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioRecorder.sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func close() { queue.sync { lock.withLock { file = nil } } }  // releasing AVAudioFile finalizes the header

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let desc = sb.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: desc)
        lock.withLock {
            guard let file else { return }
            try? sb.withAudioBufferList { abl, _ in
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: abl.unsafePointer) else { return }
                if format.sampleRate == file.processingFormat.sampleRate,
                   format.channelCount == file.processingFormat.channelCount {
                    try? file.write(from: pcm)
                }
            }
        }
    }
}
