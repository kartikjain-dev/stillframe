import AppKit
import XCTest
@testable import Stillframe

/// Drives ScrollFrameLoop with a fake page: `scroll` moves a window over a tall pattern,
/// `capture` returns the visible slice.
@MainActor
final class ScrollFrameLoopTests: XCTestCase {
    private struct Failure: Error {}

    @MainActor private final class Page {
        let source: CGImage
        let height = 320, step = 200
        var top = 0
        var limit: Int
        /// Captures still to return from mid-scroll before the page comes to rest.
        var inMotion = 0
        /// Captures still to return before the page reacts to a scroll at all.
        var lateStart = 0
        var captures = 0, scrolls = 0, waits = 0
        var failAtCapture: Int?
        var keepGoing = true
        var stopAfterFrames: Int?
        var frames = 0
        var targetLost = false, windowChanged = false

        init(pageHeight: Int = 1400) {
            let width = 160
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: pageHeight, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let pixels = bitmap.bitmapData!
            for y in 0..<pageHeight { for x in 0..<width {
                let offset = y * bitmap.bytesPerRow + x * 4
                pixels[offset] = UInt8((y * 37 + x * 31 + y * x * 7) % 251)
                pixels[offset + 1] = UInt8((y * 13 + x * 19) % 253)
                pixels[offset + 2] = UInt8((y * 29 + x * 11) % 255)
                pixels[offset + 3] = 255
            } }
            source = bitmap.cgImage!
            limit = pageHeight - height
        }
        func slice(at y: Int) -> CGImage { source.cropping(to: CGRect(x: 0, y: y, width: source.width, height: height))! }

        func loop() -> ScrollFrameLoop {
            ScrollFrameLoop(
                scroll: {
                    if self.targetLost { return false }
                    self.scrolls += 1
                    self.top = min(self.limit, self.top + self.step)
                    return true
                },
                capture: {
                    self.captures += 1
                    if self.captures == self.failAtCapture { throw Failure() }
                    if self.lateStart > 0 {
                        self.lateStart -= 1
                        return self.slice(at: max(0, self.top - self.step))
                    }
                    if self.inMotion > 0 {
                        defer { self.inMotion -= 1 }
                        return self.slice(at: max(0, self.top - 50 * self.inMotion))
                    }
                    return self.slice(at: self.top)
                },
                targetUnchanged: { !self.windowChanged },
                keepGoing: { self.keepGoing },
                wait: { self.waits += 1 })
        }

        func run(scrolling: Bool = true, toEnd: Bool) async throws -> (ScrollFrameLoop.Exit, CGImage?) {
            var result: CGImage? = slice(at: 0)
            let exit = try await loop().run(from: result, scrolling: scrolling, toEnd: toEnd, overlap: { _ in nil }) { joined, _ in
                result = joined
                self.frames += 1
                if let stop = self.stopAfterFrames, self.frames >= stop { self.keepGoing = false }
            }
            return (exit, result)
        }
    }

    func testCaptureToEndStopsWhenStopScrollingIsPressed() async throws {
        let page = Page()
        page.stopAfterFrames = 2
        let (exit, result) = try await page.run(toEnd: true)
        XCTAssertEqual(exit, .done)
        XCTAssertEqual(page.frames, 2)
        XCTAssertEqual(result?.height, 320 + 2 * 200)
    }

    func testCaptureToEndEndsWithNoMovementAtTheBottomAndKeepsEveryFrame() async throws {
        let page = Page(pageHeight: 920) // bottom reached after 3 scrolls (0 → 200 → 400 → 600)
        var stitched: CGImage?
        do {
            _ = try await page.loop().run(from: page.slice(at: 0), scrolling: true, toEnd: true, overlap: { _ in nil }) { joined, _ in
                stitched = joined; page.frames += 1
            }
            XCTFail("Expected noMovement at the bottom of the page")
        } catch StitchError.noMovement {}
        XCTAssertEqual(page.frames, 3)
        XCTAssertEqual(stitched?.height, 920)
        // At the bottom it keeps checking for movement before giving up.
        XCTAssertEqual(page.waits, 3 + 8)
    }

    func testCaptureErrorKeepsFramesAddedBeforeIt() async throws {
        let page = Page()
        page.failAtCapture = 5 // two frames each take a capture plus one settle check
        var stitched: CGImage?
        do {
            _ = try await page.loop().run(from: page.slice(at: 0), scrolling: true, toEnd: true, overlap: { _ in nil }) { joined, _ in
                stitched = joined; page.frames += 1
            }
            XCTFail("Expected the capture failure to be thrown")
        } catch is Failure {}
        XCTAssertEqual(page.frames, 2)
        XCTAssertEqual(stitched?.height, 720)
    }

    func testLostOrChangedTargetWindowEndsWithoutAddingAFrame() async throws {
        let lost = Page(); lost.targetLost = true
        let (lostExit, _) = try await lost.run(toEnd: true)
        XCTAssertEqual(lostExit, .targetLost)
        XCTAssertEqual(lost.frames, 0)
        XCTAssertEqual(lost.captures, 0)

        let changed = Page(); changed.windowChanged = true
        let (changedExit, _) = try await changed.run(toEnd: false)
        XCTAssertEqual(changedExit, .windowChanged)
        XCTAssertEqual(changed.frames, 0)
    }

    func testScrollWaitsForThePageToStopMovingBeforeStitching() async throws {
        let page = Page()
        page.inMotion = 2
        let (exit, result) = try await page.run(toEnd: false)
        XCTAssertEqual(exit, .done)
        XCTAssertEqual(page.frames, 1)
        // Two mid-scroll captures, then two matching captures at rest.
        XCTAssertEqual(page.captures, 4)
        XCTAssertEqual(page.waits, 3)
        XCTAssertEqual(result?.height, 520)
    }

    func testAPageThatStartsScrollingLateIsNotMistakenForTheBottom() async throws {
        let page = Page()
        page.lateStart = 2
        let (exit, result) = try await page.run(toEnd: false)
        XCTAssertEqual(exit, .done)
        XCTAssertEqual(page.frames, 1)
        // Two captures still showing the old content, then two matching captures after the scroll.
        XCTAssertEqual(page.captures, 4)
        XCTAssertEqual(result?.height, 520)
    }

    func testAddCurrentFrameDoesNotScrollOrWait() async throws {
        let page = Page()
        page.top = 200
        let (exit, result) = try await page.run(scrolling: false, toEnd: false)
        XCTAssertEqual(exit, .done)
        XCTAssertEqual(page.scrolls, 0)
        XCTAssertEqual(page.waits, 0)
        XCTAssertEqual(result?.height, 520)
    }

    func testIsUnchangedDetectsIdenticalAndMovedFrames() {
        let page = Page()
        XCTAssertTrue(ScrollStitcher.isUnchanged(page.slice(at: 100), page.slice(at: 100)))
        XCTAssertFalse(ScrollStitcher.isUnchanged(page.slice(at: 100), page.slice(at: 200)))
        XCTAssertFalse(ScrollStitcher.isUnchanged(page.slice(at: 0), page.source))
    }
}
