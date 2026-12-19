import XCTest
@testable import Stillframe

/// The recorder's busy state must always end. Footage already written is kept; an empty file is not left behind.
@MainActor
final class RecorderStateTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private final class Events { var errors: [String] = []; var finished: [URL] = [] }

    private func busyRecorder(file name: String, content: String, recording: Bool) throws -> (Recorder, URL, Events) {
        let file = folder.appendingPathComponent(name)
        try Data(content.utf8).write(to: file)
        let recorder = Recorder(), events = Events()
        recorder.destination = file
        recorder.isBusy = true
        recorder.isRecording = recording
        recorder.startTimeout = .milliseconds(20); recorder.stopTimeout = .milliseconds(20)
        recorder.onError = { events.errors.append($0) }
        recorder.onFinish = { events.finished.append($0) }
        return (recorder, file, events)
    }
    private func waitPastTimeout() async throws { try await Task.sleep(for: .milliseconds(300)) }

    func testStartThatMacOSNeverConfirmsEndsAndDeletesItsEmptyFile() async throws {
        let (recorder, file, events) = try busyRecorder(file: "start.mp4", content: "", recording: false)
        recorder.armWatchdog(stopping: false)
        try await waitPastTimeout()
        XCTAssertFalse(recorder.isBusy)
        XCTAssertNil(recorder.destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(events.errors.count, 1)
        XCTAssertTrue(events.finished.isEmpty)
    }

    func testStopThatMacOSNeverConfirmsEndsAndKeepsTheRecording() async throws {
        let (recorder, file, events) = try busyRecorder(file: "stop.mp4", content: "frames", recording: true)
        recorder.armWatchdog(stopping: true)
        try await waitPastTimeout()
        XCTAssertFalse(recorder.isBusy)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(events.finished, [file])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(events.errors.count, 1)
    }

    func testConfirmedStartCancelsTheTimeout() async throws {
        let (recorder, file, events) = try busyRecorder(file: "confirmed.mp4", content: "", recording: false)
        recorder.armWatchdog(stopping: false)
        recorder.confirmStarted()
        try await waitPastTimeout()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(recorder.isBusy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(events.errors.isEmpty)
    }

    func testATimeoutFromAnEarlierStepCannotEndALaterOne() async throws {
        let (recorder, file, events) = try busyRecorder(file: "later.mp4", content: "frames", recording: false)
        recorder.armWatchdog(stopping: false)
        recorder.reset() // e.g. the recording finished normally
        recorder.destination = file; recorder.isBusy = true // and a later start or stop is under way
        try await waitPastTimeout()
        XCTAssertTrue(recorder.isBusy)
        XCTAssertTrue(events.errors.isEmpty)
        XCTAssertTrue(events.finished.isEmpty)
        recorder.reset()
    }

    func testFailureKeepsWrittenFootageAndDeletesAnEmptyFile() throws {
        let (failing, footage, kept) = try busyRecorder(file: "footage.mp4", content: "frames", recording: true)
        failing.end(failure: "Display disconnected.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: footage.path))
        XCTAssertEqual(kept.finished, [footage])
        XCTAssertEqual(kept.errors.count, 1)
        XCTAssertFalse(failing.isBusy)

        let (empty, nothing, dropped) = try busyRecorder(file: "empty.mp4", content: "", recording: true)
        empty.end(failure: "Nothing written.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: nothing.path))
        XCTAssertTrue(dropped.finished.isEmpty)
        XCTAssertEqual(dropped.errors, ["Nothing written."])

        // A start that never began recording leaves nothing behind, even if a header was written.
        let (unstarted, header, none) = try busyRecorder(file: "header.mp4", content: "ftyp", recording: false)
        unstarted.end(failure: "Could not start.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: header.path))
        XCTAssertTrue(none.finished.isEmpty)
    }
}
