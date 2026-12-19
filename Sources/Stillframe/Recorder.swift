import AppKit
import ScreenCaptureKit
import AVFoundation

@MainActor
final class Recorder: NSObject, ObservableObject, SCRecordingOutputDelegate, SCStreamDelegate {
    @Published var isRecording = false
    @Published var isBusy = false
    @Published var startedAt: Date?
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    /// The file being recorded, inside the library folder.
    var destination: URL?
    /// How long a start or stop may wait for macOS before the recorder gives up on it.
    var startTimeout: Duration = .seconds(15)
    var stopTimeout: Duration = .seconds(60)
    private var watchdog: Task<Void, Never>?
    /// Changes whenever the recorder resets, so a start that was given up on cannot carry on.
    private var generation = 0
    var onFinish: ((URL) -> Void)?
    var onError: ((String) -> Void)?

    func start(to url: URL, systemAudio: Bool, fps: Int = 30, maxWidth: Int = 3840) async {
        guard !isBusy, !isRecording else { return }
        isBusy = true
        let mine = generation
        do {
            // This can wait on the first-run permission prompt, so the timeout starts after it.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard generation == mine else { return }
            armWatchdog(stopping: false)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                throw NSError(domain: "Stillframe", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display is available."])
            }
            let excluded = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            let config = SCStreamConfiguration()
            let size = Self.outputSize(displayWidth: display.width, displayHeight: display.height, maxWidth: maxWidth)
            config.width = size.width
            config.height = size.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: Self.frameRate(fps))
            config.showsCursor = true
            config.capturesAudio = systemAudio
            config.excludesCurrentProcessAudio = true
            let settings = SCRecordingOutputConfiguration()
            settings.outputURL = url
            settings.outputFileType = .mp4
            settings.videoCodecType = .h264
            let recording = SCRecordingOutput(configuration: settings, delegate: self)
            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            try capture.addRecordingOutput(recording)
            destination = url; output = recording; stream = capture
            try await capture.startCapture()
            // A timeout during startCapture already reported the failure: stop this late stream.
            guard generation == mine else {
                try? await capture.stopCapture(); try? FileManager.default.removeItem(at: url); return
            }
            // Remain busy until the recording delegate confirms that writing started.
        } catch {
            guard generation == mine else { return }
            end(failure: "Could not start recording. Allow Stillframe in System Settings → Privacy & Security → Screen & System Audio Recording.\n\n\(error.localizedDescription)")
        }
    }

    func stop() async {
        guard let stream, !isBusy else { return }
        isBusy = true
        armWatchdog(stopping: true)
        let mine = generation
        do { try await stream.stopCapture() }
        catch {
            guard generation == mine else { return }
            end(failure: "The recording could not be stopped cleanly: \(error.localizedDescription)")
            try? await stream.stopCapture()
        }
    }

    /// Gives up on a start or stop that macOS never confirms, so the recorder cannot stay busy for good.
    func armWatchdog(stopping: Bool) {
        watchdog?.cancel()
        let timeout = stopping ? stopTimeout : startTimeout
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.isBusy else { return }
            self.watchdog = nil
            let active = self.stream
            self.end(failure: stopping
                ? "macOS did not confirm that the recording finished saving."
                : "Recording did not start. Check Stillframe’s Screen & System Audio Recording permission in System Settings, then try again.")
            try? await active?.stopCapture()
        }
    }

    /// Ends a recording that failed or was never confirmed. Once recording had started, footage
    /// already written is kept and added to the library, since it may be all the user has;
    /// otherwise the file is deleted so nothing is left behind.
    func end(failure message: String) {
        let url = destination
        let kept = isRecording && (url.map(Self.hasContent) ?? false)
        if let url, !kept { try? FileManager.default.removeItem(at: url) }
        reset()
        if kept, let url {
            onFinish?(url)
            onError?(message + "\n\nWhat was recorded was added to the library, but it may be incomplete.")
        } else { onError?(message) }
    }
    nonisolated static func hasContent(_ url: URL) -> Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) > 0
    }

    func confirmStarted() {
        watchdog?.cancel(); watchdog = nil
        isRecording = true; isBusy = false; startedAt = Date()
    }

    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard self.output === recordingOutput else { return }
            self.confirmStarted()
        }
    }
    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard self.output === recordingOutput else { return }
            let url = self.destination
            self.reset()
            if let url { self.onFinish?(url) }
        }
    }
    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            guard self.output === recordingOutput else { return }
            // Stop first, so the file is as complete as it can be before it reaches the library.
            try? await self.stream?.stopCapture()
            guard self.output === recordingOutput else { return }
            self.end(failure: error.localizedDescription)
        }
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.end(failure: error.localizedDescription)
        }
    }
    /// Even dimensions within the 16:9 box of `maxWidth` (H.264 limits), preserving the display aspect ratio.
    nonisolated static func outputSize(displayWidth: Int, displayHeight: Int, maxWidth: Int) -> (width: Int, height: Int) {
        guard displayWidth > 0, displayHeight > 0, maxWidth > 0 else { return (2, 2) }
        let scale = min(1, Double(maxWidth) / Double(displayWidth), Double(maxWidth) * 9 / 16 / Double(displayHeight))
        return (max(2, Int(Double(displayWidth) * scale) / 2 * 2), max(2, Int(Double(displayHeight) * scale) / 2 * 2))
    }
    /// Only the frame rates offered in Settings are honoured; anything else falls back to 30 fps.
    nonisolated static func frameRate(_ fps: Int) -> Int32 { Int32([15, 30, 60].contains(fps) ? fps : 30) }

    func reset() {
        watchdog?.cancel(); watchdog = nil; generation += 1
        stream = nil; output = nil; destination = nil
        isRecording = false; isBusy = false; startedAt = nil
    }
}
