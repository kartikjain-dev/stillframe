import XCTest
import AppKit
import Carbon
@testable import Stillframe

/// Regression coverage for library persistence, file safety, capture arguments,
/// recording size limits and stitching failure modes.
final class RegressionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StillframeTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func solidImage(width: Int = 120, height: Int = 80) -> NSImage {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        memset(bitmap.bitmapData!, 255, bitmap.bytesPerRow * height)
        let image = NSImage(size: NSSize(width: width, height: height)); image.addRepresentation(bitmap)
        return image
    }

    /// Rows repeat every `period` pixels, so several vertical shifts match equally well.
    private func stripes(width: Int = 160, height: Int = 320, period: Int = 20, offset: Int = 0) -> CGImage {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let pixels = bitmap.bitmapData!
        for y in 0..<height { for x in 0..<width {
            let value = UInt8(((y + offset) % period) * 255 / max(1, period - 1))
            let index = y * bitmap.bytesPerRow + x * 4
            pixels[index] = value; pixels[index + 1] = value; pixels[index + 2] = value; pixels[index + 3] = 255
        } }
        return bitmap.cgImage!
    }

    // MARK: Library persistence

    @MainActor func testCorruptHistoryIsKeptAsideAndNotOverwrittenByTheNextCapture() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: root.appendingPathComponent("history.json"))

        let store = CaptureStore(root: root)
        let message = try XCTUnwrap(store.error)
        XCTAssertTrue(message.contains("history.corrupt-"), message)
        XCTAssertTrue(store.items.isEmpty)

        XCTAssertTrue(store.add(image: solidImage(), title: "After recovery"))
        let backups = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("history.corrupt-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backups[0])), corrupt)

        let reopened = CaptureStore(root: root)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.items.map(\.title), ["After recovery"])
    }

    @MainActor func testCorruptHistoryThatCannotBeMovedAsideIsNotOverwritten() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manifest = root.appendingPathComponent("history.json")
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: manifest)

        // A read-only folder makes the move aside fail; restore write access before the next capture.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        let store = CaptureStore(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let message = try XCTUnwrap(store.error)
        XCTAssertTrue(message.contains("could not be moved aside"), message)

        XCTAssertTrue(message.contains("leave the library when you quit"), message)

        // The capture still works for this session and its file is kept, but the user is told it is not remembered.
        XCTAssertTrue(store.add(image: solidImage(), title: "After failed recovery"))
        XCTAssertEqual(try Data(contentsOf: manifest), corrupt, "The unreadable history was overwritten")
        let saveMessage = try XCTUnwrap(store.error)
        XCTAssertTrue(saveMessage.contains("was not saved") && saveMessage.contains("leave the library when you quit"), saveMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: try XCTUnwrap(store.selected)).path))
    }

    @MainActor func testLibraryEntriesCannotNameStillframesOwnFiles() throws {
        for reserved in ["history.json", "preferences.json", "History.JSON", "history.corrupt-1234.json", "../history.json"] {
            XCTAssertEqual(CaptureStore.libraryFilename(reserved), ".stillframe-invalid-filename", reserved)
        }

        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage(), title: "Real capture"))
        let settings = try JSONEncoder().encode(store.preferences)
        try settings.write(to: root.appendingPathComponent("preferences.json"))
        for reserved in ["history.json", "preferences.json"] {
            let hostile = CaptureItem(title: "Edited by hand", filename: reserved)
            // Saving after the delete rewrites history.json, so check where the entry points directly.
            XCTAssertNotEqual(store.url(for: hostile).standardizedFileURL,
                              root.appendingPathComponent(reserved).standardizedFileURL, reserved)
            store.items.append(hostile); store.select(hostile.id)
            store.removeSelected()
            XCTAssertNil(store.error, reserved)
        }
        XCTAssertEqual(CaptureStore(root: root).items.map(\.title), ["Real capture"],
                       "Deleting a hand-edited entry removed the capture history")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("preferences.json")), settings,
                       "Deleting a hand-edited entry removed Stillframe's settings")
    }

    @MainActor func testDanglingSymlinkIsRemovedWithItsEntry() throws {
        let store = CaptureStore(root: root)
        let link = root.appendingPathComponent("dangling.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("missing-\(UUID().uuidString).png"))
        let item = CaptureItem(title: "Dangling", filename: link.lastPathComponent)
        store.items = [item]; store.select(item.id)
        store.removeSelected()
        XCTAssertNil(store.error)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "The dangling link was left behind")
        XCTAssertTrue(store.items.isEmpty)
    }

    @MainActor func testSettingsAndHistoryLoadFailuresAreBothReported() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: root.appendingPathComponent("preferences.json"))
        try Data("bad".utf8).write(to: root.appendingPathComponent("history.json"))
        let message = try XCTUnwrap(CaptureStore(root: root).error)
        XCTAssertTrue(message.contains("Could not load settings"), message)
        XCTAssertTrue(message.contains("Could not load capture history"), message)
    }

    @MainActor func testCaptureWhoseFileWasRemovedExternallyCanStillBeDeleted() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let item = try XCTUnwrap(store.selected)
        try FileManager.default.removeItem(at: store.url(for: item))

        store.removeSelected()
        XCTAssertNil(store.error)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(CaptureStore(root: root).items.isEmpty)
    }

    @MainActor func testLibraryFilenamesCannotEscapeTheLibraryFolder() throws {
        XCTAssertEqual(CaptureStore.libraryFilename("ABC.png"), "ABC.png")
        XCTAssertEqual(CaptureStore.libraryFilename("../../etc/passwd"), "passwd")
        for unsafe in ["", ".", "..", "/", "nested/.."] {
            XCTAssertEqual(CaptureStore.libraryFilename(unsafe), ".stillframe-invalid-filename", unsafe)
        }

        let store = CaptureStore(root: root)
        let outside = root.deletingLastPathComponent().appendingPathComponent("stillframe-outside-\(UUID().uuidString).png")
        try Data("keep me".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let hostile = CaptureItem(title: "Edited by hand", filename: "../\(outside.lastPathComponent)")
        XCTAssertEqual(store.url(for: hostile).deletingLastPathComponent().standardizedFileURL, root.standardizedFileURL)

        store.items = [hostile]; store.select(hostile.id)
        store.removeSelected()
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path), "A file outside the library was deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "The library folder was deleted")
        XCTAssertTrue(store.items.isEmpty)
    }

    @MainActor func testRenameTrimsWhitespaceAndIgnoresBlankTitles() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage(), title: "Original"))
        store.rename("  Release notes \n")
        XCTAssertEqual(store.selected?.title, "Release notes")
        store.rename("   ")
        XCTAssertEqual(store.selected?.title, "Release notes")
        XCTAssertEqual(CaptureStore(root: root).items.first?.title, "Release notes")
    }

    @MainActor func testLibrarySearchIsCaseInsensitiveAndFiltersByKind() {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage(), title: "Invoice draft"))
        store.addVideo(root.appendingPathComponent("demo.mp4"))
        XCTAssertEqual(store.visibleItems.count, 2)
        store.filter = "image"; XCTAssertEqual(store.visibleItems.map(\.title), ["Invoice draft"])
        store.filter = "video"; XCTAssertEqual(store.visibleItems.map(\.title), ["Screen recording"])
        store.filter = "all"; store.search = "INVOICE"
        XCTAssertEqual(store.visibleItems.map(\.title), ["Invoice draft"])
        store.search = "missing"; XCTAssertTrue(store.visibleItems.isEmpty)
    }

    @MainActor func testVideoSelectionHasNoRenderedImageOrScrollingSeed() {
        let store = CaptureStore(root: root)
        store.addVideo(root.appendingPathComponent("demo.mp4"))
        XCTAssertEqual(store.selected?.kind, "video")
        XCTAssertNil(store.rendered)
        XCTAssertNil(store.scrollingSeed)
    }

    // MARK: screencapture arguments

    func testScreenCaptureArgumentsForEachMode() {
        let output = URL(fileURLWithPath: "/tmp/out.png")
        let region = CGRect(x: 10.6, y: 20, width: 300, height: 200)
        XCTAssertEqual(ScreenCaptureTool.arguments(mode: .area, region: region, includeCursor: true, windowShadow: false, output: output),
                       ["-x", "-t", "png", "-R10,20,300,200", "/tmp/out.png"])
        XCTAssertEqual(ScreenCaptureTool.arguments(mode: .screen, region: nil, includeCursor: true, windowShadow: true, output: output),
                       ["-x", "-t", "png", "-m", "-C", "/tmp/out.png"])
        XCTAssertEqual(ScreenCaptureTool.arguments(mode: .screen, region: nil, includeCursor: false, windowShadow: true, output: output),
                       ["-x", "-t", "png", "-m", "/tmp/out.png"])
        XCTAssertEqual(ScreenCaptureTool.arguments(mode: .window, region: nil, includeCursor: true, windowShadow: false, output: output),
                       ["-x", "-t", "png", "-i", "-w", "-o", "/tmp/out.png"])
        XCTAssertEqual(ScreenCaptureTool.arguments(mode: .window, region: nil, includeCursor: false, windowShadow: true, output: output),
                       ["-x", "-t", "png", "-i", "-w", "/tmp/out.png"])
        XCTAssertEqual(ScreenCaptureTool.regionCaptureArguments(region, output: output), ["-x", "-R10,20,300,200", "/tmp/out.png"])
        XCTAssertEqual(CaptureMode.allCases.map(\.itemTitle), ["Area capture", "Window capture", "Fullscreen capture"])
    }

    // MARK: Recording configuration

    func testRecordingSizeStaysEvenWithinLimitAndKeepsAspectRatio() {
        let cases: [((Int, Int, Int), (Int, Int))] = [
            ((5120, 2880, 3840), (3840, 2160)),
            ((1920, 1080, 3840), (1920, 1080)),
            ((3024, 1964, 1920), (1662, 1080)),
            ((1001, 601, 3840), (1000, 600)),
            ((3440, 1440, 1920), (1920, 802)),
        ]
        for ((width, height, limit), expected) in cases {
            let size = Recorder.outputSize(displayWidth: width, displayHeight: height, maxWidth: limit)
            XCTAssertEqual(size.width, expected.0, "\(width)x\(height) @ \(limit)")
            XCTAssertEqual(size.height, expected.1, "\(width)x\(height) @ \(limit)")
            XCTAssertEqual(size.width % 2, 0); XCTAssertEqual(size.height % 2, 0)
        }
        let degenerate = Recorder.outputSize(displayWidth: 0, displayHeight: 0, maxWidth: 3840)
        XCTAssertEqual(degenerate.width, 2); XCTAssertEqual(degenerate.height, 2)
        XCTAssertEqual([15, 30, 60, 24, 0].map(Recorder.frameRate), [15, 30, 60, 30, 30])
    }

    // MARK: Stitching failure modes

    func testStitcherReportsNoMovementMismatchedFramesAndTinyFrames() {
        let frame = stripes(offset: 0)
        XCTAssertThrowsError(try ScrollStitcher.verticalShift(previous: frame, next: frame)) {
            guard case StitchError.noMovement = $0 else { return XCTFail("Expected noMovement, got \($0)") }
        }
        XCTAssertThrowsError(try ScrollStitcher.verticalShift(previous: frame, next: stripes(height: 300))) {
            guard case StitchError.dimensions = $0 else { return XCTFail("Expected dimensions, got \($0)") }
        }
        XCTAssertThrowsError(try ScrollStitcher.verticalShift(previous: stripes(height: 24), next: stripes(height: 24, offset: 5))) {
            guard case StitchError.noOverlap = $0 else { return XCTFail("Expected noOverlap, got \($0)") }
        }
    }

    func testStitcherRejectsRepeatingContentAsAmbiguous() {
        XCTAssertThrowsError(try ScrollStitcher.verticalShift(previous: stripes(offset: 0), next: stripes(offset: 90))) {
            guard case StitchError.ambiguous = $0 else { return XCTFail("Expected ambiguous, got \($0)") }
        }
    }

    func testEveryUserFacingErrorHasAMessage() {
        let stitch: [StitchError] = [.dimensions, .noMovement, .noOverlap, .ambiguous, .tooLarge, .invalidImage]
        let media: [MediaExportError] = [.invalidRange, .unsupported, .gifTooLong, .invalidGIFSettings, .overwriteSource]
        for message in stitch.map(\.errorDescription) + media.map(\.errorDescription) {
            XCTAssertFalse(message?.isEmpty ?? true)
        }
    }

    // MARK: Undo and redo when the image cannot be written

    private struct WriteFailure: LocalizedError { var errorDescription: String? { "The disk is full." } }

    /// Everything a failed undo or redo must leave alone. History depth is checked by walking it after recovery.
    @MainActor private func assertFailedRestoreChangesNothing(_ store: CaptureStore, _ step: () -> Void,
                                                              file: StaticString = #filePath, line: UInt = #line) throws {
        let items = store.items, image = store.image, revision = store.revision
        let canUndo = store.canUndo, canRedo = store.canRedo
        let stored = try Data(contentsOf: store.url(for: try XCTUnwrap(store.selected)))
        let manifest = try Data(contentsOf: root.appendingPathComponent("history.json"))
        let write = store.writeImage
        var attempts = 0
        store.writeImage = { _, _ in attempts += 1; throw WriteFailure() }
        defer { store.writeImage = write }
        for _ in 0..<2 {
            store.error = nil
            step()
            XCTAssertEqual(store.error, "The disk is full.", file: file, line: line)
            XCTAssertEqual(store.canUndo, canUndo, "Undo history changed", file: file, line: line)
            XCTAssertEqual(store.canRedo, canRedo, "Redo history changed", file: file, line: line)
        }
        XCTAssertEqual(attempts, 2, "A failed step was consumed", file: file, line: line)
        XCTAssertEqual(store.items, items, file: file, line: line)
        XCTAssertTrue(store.image === image, "The shown image changed", file: file, line: line)
        XCTAssertEqual(store.revision, revision, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: store.url(for: try XCTUnwrap(store.selected))), stored, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("history.json")), manifest, file: file, line: line)
        store.error = nil
    }

    private func mark(at x: Double) -> Mark {
        Mark(tool: .rectangle, points: [.init(x: x, y: 0.1), .init(x: x + 0.2, y: 0.5)])
    }

    private func halfCrop() -> Mark { Mark(tool: .crop, points: [.init(x: 0, y: 0), .init(x: 0.5, y: 1)]) }

    @MainActor private func width(_ store: CaptureStore) -> Int? { store.image.flatMap(ImageRenderer.bitmap)?.pixelsWide }

    @MainActor private func storedWidth(_ store: CaptureStore) throws -> Int? {
        NSBitmapImageRep(data: try Data(contentsOf: store.url(for: try XCTUnwrap(store.selected))))?.pixelsWide
    }

    /// Two crops and one undo: both histories hold a step that changes the image.
    @MainActor private func storeWithBothHistories() throws -> CaptureStore {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(halfCrop()); store.commit(halfCrop()); store.undo()
        XCTAssertEqual(width(store), 60)
        return store
    }

    @MainActor func testFailedUndoKeepsBothHistoriesAndSucceedsOnRetry() throws {
        let store = try storeWithBothHistories()

        try assertFailedRestoreChangesNothing(store) { store.undo() }

        store.undo()
        XCTAssertNil(store.error)
        XCTAssertEqual(width(store), 120); XCTAssertFalse(store.canUndo)
        store.redo(); XCTAssertEqual(width(store), 60)
        store.redo(); XCTAssertEqual(width(store), 30)
        XCTAssertFalse(store.canRedo)
    }

    @MainActor func testFailedRedoKeepsBothHistoriesAndSucceedsOnRetry() throws {
        let store = try storeWithBothHistories()

        try assertFailedRestoreChangesNothing(store) { store.redo() }

        store.redo()
        XCTAssertNil(store.error)
        XCTAssertEqual(width(store), 30); XCTAssertFalse(store.canRedo)
        store.undo(); XCTAssertEqual(width(store), 60)
        store.undo(); XCTAssertEqual(width(store), 120)
        XCTAssertFalse(store.canUndo)
    }

    @MainActor func testFailedUndoAndRedoOfACropKeepImageAndCaptureRect() throws {
        let store = CaptureStore(root: root)
        let rect = CGRect(x: 5, y: 6, width: 120, height: 80)
        XCTAssertTrue(store.add(image: solidImage(), captureRect: rect))
        store.commit(Mark(tool: .crop, points: [.init(x: 0, y: 0), .init(x: 0.5, y: 1)]))
        XCTAssertEqual(width(store), 60)

        try assertFailedRestoreChangesNothing(store) { store.undo() }
        XCTAssertNil(store.selected?.captureRect)
        store.undo()
        XCTAssertEqual(width(store), 120); XCTAssertEqual(try storedWidth(store), 120)
        XCTAssertEqual(store.selected?.captureRect, rect)

        try assertFailedRestoreChangesNothing(store) { store.redo() }
        XCTAssertEqual(store.selected?.captureRect, rect)
        store.redo()
        XCTAssertEqual(width(store), 60); XCTAssertEqual(try storedWidth(store), 60)
        XCTAssertNil(store.selected?.captureRect)
        XCTAssertNil(store.error)
    }

    /// Fails the real write rather than the test writer, so the default writer must leave the old file whole.
    @MainActor func testUndoInAReadOnlyLibraryKeepsTheImageAndSucceedsOnceWritable() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(Mark(tool: .crop, points: [.init(x: 0, y: 0), .init(x: 0.5, y: 1)]))
        let file = store.url(for: try XCTUnwrap(store.selected))
        let cropped = try Data(contentsOf: file)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        store.undo()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.canUndo); XCTAssertFalse(store.canRedo)
        XCTAssertEqual(try Data(contentsOf: file), cropped)

        store.error = nil
        store.undo()
        XCTAssertNil(store.error)
        XCTAssertEqual(try storedWidth(store), 120)
        XCTAssertFalse(store.canUndo); XCTAssertTrue(store.canRedo)
    }

    /// A mark leaves the image alone, so the step applies for this session, as adding the mark does.
    @MainActor func testUndoAndRedoStillMoveWhenOnlyTheHistoryCannotBeSaved() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let added = mark(at: 0.1)
        store.commit(added)
        // A folder where history.json belongs makes saving it fail while image writes still work.
        let manifest = root.appendingPathComponent("history.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)

        store.undo()
        XCTAssertEqual(store.selected?.marks, [])
        XCTAssertFalse(store.canUndo); XCTAssertTrue(store.canRedo)
        XCTAssertTrue(try XCTUnwrap(store.error).hasPrefix("Could not save capture history"))
        store.error = nil
        store.redo()
        XCTAssertEqual(store.selected?.marks, [added])
        XCTAssertTrue(store.canUndo); XCTAssertFalse(store.canRedo)
        XCTAssertTrue(try XCTUnwrap(store.error).hasPrefix("Could not save capture history"))
    }

    // MARK: Image and history.json change together

    private func libraryImages() throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".png") }
        return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: root.appendingPathComponent($0))) })
    }

    /// Runs a step while history.json cannot be saved but image files still can, then checks
    /// that nothing moved, both now and for a relaunch.
    @MainActor private func assertUnsavedImageChangeIsDropped(_ store: CaptureStore, _ step: () -> Void,
                                                             file: StaticString = #filePath, line: UInt = #line) throws {
        let items = store.items, image = store.image, revision = store.revision
        let canUndo = store.canUndo, canRedo = store.canRedo
        let images = try libraryImages()
        let manifest = root.appendingPathComponent("history.json")
        let saved = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        store.error = nil
        step()
        try FileManager.default.removeItem(at: manifest)
        try saved.write(to: manifest)

        XCTAssertTrue(store.error?.hasPrefix("Could not save capture history") == true, "\(store.error ?? "no error")", file: file, line: line)
        XCTAssertEqual(store.items, items, file: file, line: line)
        XCTAssertTrue(store.image === image, "The shown image changed", file: file, line: line)
        XCTAssertEqual(store.revision, revision, file: file, line: line)
        XCTAssertEqual(store.canUndo, canUndo, "Undo history changed", file: file, line: line)
        XCTAssertEqual(store.canRedo, canRedo, "Redo history changed", file: file, line: line)
        XCTAssertEqual(try libraryImages(), images, "Image files changed", file: file, line: line)
        XCTAssertEqual(CaptureStore(root: root).items, items, file: file, line: line)
        store.error = nil
    }

    @MainActor func testCropIsDroppedWhenHistoryCannotBeSaved() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage(), captureRect: CGRect(x: 1, y: 2, width: 120, height: 80)))
        store.commit(Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)]))

        try assertUnsavedImageChangeIsDropped(store) { store.commit(halfCrop()) }

        store.commit(halfCrop())
        XCTAssertNil(store.error)
        XCTAssertEqual(width(store), 60)
        XCTAssertEqual(try libraryImages().count, 1, "The replaced image was left behind")
        let reopened = CaptureStore(root: root); reopened.select(reopened.items.first?.id)
        XCTAssertEqual(reopened.items, store.items)
        XCTAssertEqual(width(reopened), 60)
    }

    @MainActor func testUndoAndRedoOfACropAreKeptWhenHistoryCannotBeSaved() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let redaction = Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)])
        store.commit(redaction); store.commit(halfCrop())

        try assertUnsavedImageChangeIsDropped(store) { store.undo() }
        store.undo()
        XCTAssertEqual(width(store), 120)
        XCTAssertEqual(store.selected?.marks, [redaction])

        try assertUnsavedImageChangeIsDropped(store) { store.redo() }
        store.redo()
        XCTAssertNil(store.error)
        XCTAssertEqual(width(store), 60); XCTAssertEqual(try storedWidth(store), 60)
        XCTAssertEqual(try libraryImages().count, 1)
    }

    @MainActor func testStepsThatKeepThePixelsDoNotWriteTheImage() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let added = mark(at: 0.1)
        // A crop and its undo first: the image is then one that came back from history.
        store.commit(halfCrop()); store.undo()
        store.commit(added); store.toggleBackground(); store.setBackdrop(BackdropSettings(padding: 20))
        var attempts = 0
        store.writeImage = { _, _ in attempts += 1; throw WriteFailure() }

        store.undo(); store.undo(); store.undo()
        XCTAssertEqual(store.selected?.marks, []); XCTAssertEqual(store.selected?.background, false)
        store.redo(); store.redo(); store.redo()
        XCTAssertEqual(store.selected?.marks, [added]); XCTAssertEqual(store.selected?.backdropSettings?.padding, 20)
        XCTAssertEqual(attempts, 0)
        XCTAssertNil(store.error)
    }

    /// Redaction: an edit must not leave a second file holding the earlier pixels.
    @MainActor func testCropWhileHistoryIsBlockedAppliesAndLeavesNoCopies() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("history.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        let store = CaptureStore(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertTrue(store.add(image: solidImage()))

        store.commit(halfCrop())
        XCTAssertEqual(width(store), 60); XCTAssertEqual(try storedWidth(store), 60)
        store.undo(); XCTAssertEqual(try storedWidth(store), 120)
        store.redo(); XCTAssertEqual(try storedWidth(store), 60)
        XCTAssertEqual(try libraryImages().count, 1)
        store.removeSelected()
        XCTAssertEqual(try libraryImages().count, 0)
    }

    /// Blocked history still takes the save-marks-first path when undoing a crop that had marks.
    @MainActor func testUndoOfAMarkedCropWhileHistoryIsBlocked() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("history.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        let store = CaptureStore(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)]))
        store.commit(halfCrop())

        let write = store.writeImage
        store.writeImage = { _, _ in throw WriteFailure() }
        store.undo()
        XCTAssertEqual(store.error, "The disk is full.")
        XCTAssertEqual(width(store), 60); XCTAssertEqual(store.selected?.marks, [])

        store.writeImage = write
        store.undo()
        XCTAssertEqual(width(store), 120); XCTAssertEqual(try storedWidth(store), 120)
        XCTAssertEqual(store.selected?.marks.count, 1)
    }

    /// The old image would show what a never-saved redaction covers, so the cropped one stays.
    @MainActor func testCropStaysAppliedWhenTheRedactionWasNeverSaved() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let manifest = root.appendingPathComponent("history.json")
        let saved = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        store.commit(Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)]))

        store.commit(halfCrop())
        XCTAssertEqual(width(store), 60); XCTAssertEqual(try storedWidth(store), 60)
        XCTAssertEqual(store.selected?.marks, []); XCTAssertTrue(store.canUndo)
        XCTAssertTrue(try XCTUnwrap(store.error).hasPrefix("The image changed but capture history was not saved. Stillframe kept the new image"))

        // As after quitting now: the old history over an image that has the redaction in it.
        try FileManager.default.removeItem(at: manifest)
        try saved.write(to: manifest)
        let reopened = CaptureStore(root: root); reopened.select(reopened.items.first?.id)
        XCTAssertEqual(width(reopened), 60)
    }

    /// The file already holds the cropped pixels, so the entry has to follow it.
    @MainActor func testCropStaysAppliedWhenTheOldImageCannotBePutBack() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(mark(at: 0.1))
        let manifest = root.appendingPathComponent("history.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        let write = store.writeImage
        var writes = 0
        store.writeImage = { data, url in
            writes += 1
            if writes > 1 { throw WriteFailure() }
            try write(data, url)
        }

        store.commit(halfCrop())
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(store.error, "The image changed but capture history was not saved. Stillframe could not put the old image back: The disk is full. Changes since the last save, including redactions, will be lost if you quit before a save succeeds.")
        XCTAssertEqual(width(store), 60); XCTAssertEqual(try storedWidth(store), 60)
        XCTAssertEqual(store.selected?.marks, [])
        XCTAssertTrue(store.canUndo)

        // The next save that works records the entry that matches the file.
        try FileManager.default.removeItem(at: manifest)
        store.rename("Saved later")
        XCTAssertEqual(CaptureStore(root: root).items, store.items)
    }

    @MainActor func testCropIsRefusedWhenTheOldImageCannotBeRead() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let file = store.url(for: try XCTUnwrap(store.selected))
        let images = try libraryImages()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        var writes = 0
        store.writeImage = { _, _ in writes += 1 }

        store.commit(halfCrop())
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(store.canUndo)
        XCTAssertEqual(try libraryImages(), images)
    }

    /// An image removed outside Stillframe must not come back uncropped when the step is dropped.
    @MainActor func testDroppedUndoDoesNotLeaveAnImageThatWasMissing() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(halfCrop())
        try FileManager.default.removeItem(at: store.url(for: try XCTUnwrap(store.selected)))

        try assertUnsavedImageChangeIsDropped(store) { store.undo() }
    }

    /// Undoing a crop writes uncropped pixels, so the redaction must already be in history.json by then.
    @MainActor func testUndoOfACropSavesTheRedactionBeforeTheUncroppedImage() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let redaction = Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)])
        store.commit(redaction); store.commit(halfCrop())
        let write = store.writeImage
        var savedMarks: [[Mark]] = []
        store.writeImage = { [root = root!] data, url in
            let history = try Data(contentsOf: root.appendingPathComponent("history.json"))
            savedMarks.append(try JSONDecoder().decode([CaptureItem].self, from: history)[0].marks)
            try write(data, url)
        }

        store.undo()
        // Redoing writes the cropped image, which has the redaction in it, before the marks are cleared.
        store.redo()
        XCTAssertEqual(savedMarks, [[redaction], [redaction]])
        XCTAssertEqual(CaptureStore(root: root).items, store.items)
    }

    @MainActor func testUndoOfACropPutsHistoryBackWhenTheImageCannotBeWritten() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(mark(at: 0.1)); store.commit(halfCrop())
        let items = store.items
        store.writeImage = { _, _ in throw WriteFailure() }

        store.undo()
        XCTAssertEqual(store.error, "The disk is full.")
        XCTAssertEqual(store.items, items)
        XCTAssertEqual(CaptureStore(root: root).items, items)
        XCTAssertEqual(width(store), 60); XCTAssertTrue(store.canUndo)
    }

    @MainActor func testUndoOfACropSaysSoWhenHistoryCannotBePutBack() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.commit(mark(at: 0.1)); store.commit(halfCrop())
        let items = store.items, images = try libraryImages()
        let manifest = root.appendingPathComponent("history.json")
        store.writeImage = { _, _ in
            try FileManager.default.removeItem(at: manifest)
            try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
            throw WriteFailure()
        }

        store.undo()
        XCTAssertTrue(try XCTUnwrap(store.error).hasPrefix("The image could not be saved, and capture history could not be put back"))
        XCTAssertEqual(store.items, items)
        XCTAssertEqual(try libraryImages(), images)
        XCTAssertTrue(store.canUndo)
    }

    @MainActor func testUnsavedHistoryErrorSaysRedactionsWillBeLost() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let manifest = root.appendingPathComponent("history.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)

        store.commit(Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)]))
        XCTAssertTrue(try XCTUnwrap(store.error).hasSuffix("Changes since the last save, including redactions, will be lost if you quit before a save succeeds."))
    }

    @MainActor func testSaveBeforeQuitReportsWhatWouldBeLost() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        let manifest = root.appendingPathComponent("history.json")
        let saved = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        XCTAssertTrue(store.saveBeforeQuit(), "Nothing has changed, so nothing would be lost")

        store.commit(Mark(tool: .redact, points: [.init(x: 0, y: 0), .init(x: 0.25, y: 0.5)]))
        store.error = nil
        XCTAssertFalse(store.saveBeforeQuit())
        XCTAssertNotNil(store.error)

        // Once the file can be written again, quitting saves the redaction.
        try FileManager.default.removeItem(at: manifest)
        try saved.write(to: manifest)
        XCTAssertTrue(store.saveBeforeQuit())
        XCTAssertEqual(CaptureStore(root: root).items, store.items)
        XCTAssertTrue(CaptureStore(root: root).saveBeforeQuit())
    }

    @MainActor func testPrivacySettingsAreOfferedForCaptureErrorsOnly() throws {
        let store = CaptureStore(root: root)
        XCTAssertTrue(store.add(image: solidImage()))
        store.reportCaptureError("Screen capture failed.")
        XCTAssertTrue(store.errorOffersPrivacySettings)

        // A file that cannot be saved replaces the message, and the offer goes with it.
        let manifest = root.appendingPathComponent("history.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        store.toggleBackground()
        XCTAssertTrue(try XCTUnwrap(store.error).hasPrefix("Could not save capture history"))
        XCTAssertFalse(store.errorOffersPrivacySettings)
    }

    // MARK: Rendering and shortcuts

    func testBackdropPaddingIsClampedToSupportedRange() {
        let size = NSSize(width: 400, height: 200)
        XCTAssertEqual(ImageRenderer.padding(for: size, settings: BackdropSettings(padding: 10)), 20)
        XCTAssertEqual(ImageRenderer.padding(for: size, settings: BackdropSettings(padding: 80)), 50)
        XCTAssertEqual(ImageRenderer.padding(for: size, settings: BackdropSettings(padding: -5)), 0)
        XCTAssertEqual(ImageRenderer.padding(for: NSSize(width: 100, height: 100), settings: nil), 24)
        let unpadded = ImageRenderer.bitmap(ImageRenderer.render(solidImage(), marks: [], background: true, settings: BackdropSettings(padding: 0)))
        XCTAssertEqual(unpadded?.pixelsWide, 120); XCTAssertEqual(unpadded?.pixelsHigh, 80)
    }

    func testShortcutPresentationAndValidationEdgeCases() {
        let defaults = ShortcutBinding.defaults
        XCTAssertEqual(defaults.map(\.title), ["Capture area", "Capture screen", "Start / stop recording", "Scroll & Capture", "Finish scrolling capture"])
        XCTAssertEqual(defaults[4].label, "⌃⇧⌘Return")
        XCTAssertEqual(defaults[0].eventModifiers, [.control, .shift, .command])
        var disabled = defaults[0]; disabled.enabled = false
        XCTAssertEqual(disabled.label, "Off")
        var unknown = defaults[0]; unknown.keyCode = 999
        XCTAssertEqual(unknown.key, "?"); XCTAssertEqual(unknown.menuKey, "")
        XCTAssertNotNil(ShortcutBinding.validationError(Array(defaults.prefix(4))), "Every action must be configured")
        XCTAssertNotNil(ShortcutBinding.validationError(defaults + [defaults[0]]), "Duplicate action IDs must be rejected")
        var forwardDelete = defaults; forwardDelete[0].keyCode = 117; forwardDelete[0].modifiers = 0
        XCTAssertNotNil(ShortcutBinding.validationError(forwardDelete), "Forward Delete is not a function key")
    }
}
