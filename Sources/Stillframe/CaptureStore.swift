import AppKit
import SwiftUI
import Vision
import UniformTypeIdentifiers

@MainActor
final class CaptureStore: ObservableObject {
    @Published private(set) var preferences = AppPreferences()
    @Published var items: [CaptureItem] = []
    @Published var selectedID: UUID?
    @Published var image: NSImage? { didSet { pixelsID = UUID() } }
    @Published var tool: MarkTool = .arrow
    @Published var ink: Ink = .orange
    @Published var stroke: Double = 4
    @Published var text = "Note"
    @Published var isCapturing = false
    @Published var isRecognizing = false
    @Published var error: String? { didSet { errorOffersPrivacySettings = false } }
    /// Only capture and recording errors can be fixed by a screen permission; see `reportCaptureError`.
    private(set) var errorOffersPrivacySettings = false
    @Published var notice: String?
    @Published var revision = 0
    @Published var delay = 0
    @Published var systemAudio = false
    @Published var search = ""
    @Published var filter = "all"
    let root: URL
    let pasteboard: NSPasteboard
    /// Changes with `image`; restoring brings the old value back, so steps that share pixels match.
    private var pixelsID = UUID()
    private var regionPicker: RegionPicker?
    private var undoStack: [EditSnapshot] = []
    private var redoStack: [EditSnapshot] = []
    /// Set when an unreadable history.json could not be moved aside: writing would destroy it.
    private var historyWriteBlocked = false
    /// Writes the image files behind crop, undo and redo. Tests replace it to fail on demand.
    var writeImage: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    var onCapture: (() -> Void)?
    var onBeforeCapture: (() -> Void)?
    var onShow: (() -> Void)?

    init(root: URL? = nil, pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Stillframe", isDirectory: true)
        var problems: [String] = []
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
            let settings = self.root.appendingPathComponent("preferences.json")
            if FileManager.default.fileExists(atPath: settings.path) {
                preferences = try JSONDecoder().decode(AppPreferences.self, from: Data(contentsOf: settings))
                preferences.migrateShortcuts()
                delay = preferences.captureDelay; systemAudio = preferences.recordSystemAudio
            }
        } catch { problems.append("Could not load settings; using defaults: \(error.localizedDescription)") }
        let manifest = self.root.appendingPathComponent("history.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            do { items = try JSONDecoder().decode([CaptureItem].self, from: Data(contentsOf: manifest)); savedItems = items }
            catch {
                // The next save would overwrite the unreadable manifest, so keep it aside for recovery.
                let backup = self.root.appendingPathComponent("history.corrupt-\(UUID().uuidString).json")
                let kept = (try? FileManager.default.moveItem(at: manifest, to: backup)) != nil
                historyWriteBlocked = !kept
                problems.append("Could not load capture history: \(error.localizedDescription)"
                    + (kept ? " The unreadable file was kept as \(backup.lastPathComponent)."
                            : " It could not be moved aside, so Stillframe will not save history over it. " + Self.blockedHistoryAdvice))
            }
        }
        if !problems.isEmpty { self.error = problems.joined(separator: "\n\n") }
    }

    var selected: CaptureItem? { items.first { $0.id == selectedID } }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var visibleItems: [CaptureItem] {
        items.filter { (filter == "all" || $0.kind == filter) && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)) }
    }
    var rendered: NSImage? {
        guard let image, let selected, selected.kind == "image" else { return nil }
        return ImageRenderer.render(image, marks: selected.marks, background: selected.background, settings: selected.backdropSettings)
    }
    var scrollingSeed: NSImage? {
        guard let image, let selected, selected.kind == "image",
              let data = ImageRenderer.png(ImageRenderer.render(image, marks: selected.marks)) else { return nil }
        // Existing annotations/redactions become pixels; a decorative backdrop is excluded.
        return NSImage(data: data)
    }
    /// Library files always live directly inside `root`, even if history.json was edited by hand,
    /// and never name Stillframe's own bookkeeping files.
    func url(for item: CaptureItem) -> URL { root.appendingPathComponent(Self.libraryFilename(item.filename)) }
    nonisolated static func libraryFilename(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
        let reserved = ["", ".", "..", "/", "history.json", "preferences.json"].contains(last.lowercased())
            || last.lowercased().hasPrefix("history.corrupt-")
        return reserved ? ".stillframe-invalid-filename" : last
    }
    func makeURL(extension ext: String) -> URL { root.appendingPathComponent("\(UUID().uuidString).\(ext)") }

    func select(_ id: UUID?) {
        guard selectedID != id else { return }
        selectedID = id
        image = selected.flatMap { $0.kind == "image" ? NSImage(contentsOf: url(for: $0)) : nil }
        undoStack.removeAll(); redoStack.removeAll(); revision += 1
    }
    /// While history is blocked, captures, recordings and edits are kept only for this session.
    static let blockedHistoryAdvice = "Captures and recordings are still saved as files in the Stillframe folder, but they and any edits leave the library when you quit. Move or repair history.json, then reopen Stillframe."
    /// The entries history.json is known to hold.
    private var savedItems: [CaptureItem] = []
    private static let unsavedAdvice = "Changes since the last save, including redactions, will be lost if you quit before a save succeeds."
    /// False when history.json was not written, with `error` saying why.
    @discardableResult
    func persist() -> Bool {
        guard !historyWriteBlocked else {
            error = "Capture history was not saved, to keep the unreadable history.json. " + Self.blockedHistoryAdvice
            return false
        }
        do { try JSONEncoder().encode(items).write(to: root.appendingPathComponent("history.json"), options: .atomic) }
        catch { self.error = "Could not save capture history: \(error.localizedDescription) \(Self.unsavedAdvice)"; return false }
        savedItems = items
        return true
    }
    /// Saves anything history.json is missing. False when it still cannot, so quitting would lose it.
    func saveBeforeQuit() -> Bool { items == savedItems || persist() }
    @discardableResult
    func add(image: NSImage, title: String = "Screenshot", captureRect: CGRect? = nil) -> Bool {
        guard let data = ImageRenderer.png(image) else { error = "This image could not be decoded."; return false }
        let file = makeURL(extension: "png")
        do {
            try data.write(to: file, options: .atomic)
            let item = CaptureItem(title: title, filename: file.lastPathComponent, backdropSettings: preferences.backdrop, captureRect: captureRect)
            items.insert(item, at: 0); select(item.id); persist()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func addVideo(_ url: URL) {
        let item = CaptureItem(title: "Screen recording", filename: url.lastPathComponent, kind: "video")
        items.insert(item, at: 0); select(item.id); persist(); onShow?()
    }
    func importImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .bmp]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url) {
            _ = add(image: image, title: url.deletingPathExtension().lastPathComponent)
        }
    }
    func pasteImage() {
        guard let images = pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage], let image = images.first else {
            notice = "Copy an image, then choose Paste Image."; return
        }
        _ = add(image: image, title: "Pasted image")
    }
    func capture(_ mode: CaptureMode) {
        guard !isCapturing else { return }
        isCapturing = true
        Task {
            guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                reportCaptureError("Allow Stillframe in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen Stillframe.")
                isCapturing = false; return
            }
            onBeforeCapture?()
            NSApp.hide(nil)
            try? await Task.sleep(for: .milliseconds(350 + delay * 1000))
            var capturedRect: CGRect?
            if mode == .area {
                capturedRect = await withCheckedContinuation { continuation in
                    let picker = RegionPicker(); regionPicker = picker
                    picker.choose { rect in continuation.resume(returning: rect) }
                }
                regionPicker = nil
                guard capturedRect != nil else { isCapturing = false; onShow?(); return }
                NSApp.hide(nil)
                try? await Task.sleep(for: .milliseconds(150))
            } else if mode == .screen { capturedRect = CGDisplayBounds(CGMainDisplayID()) }
            let file = makeURL(extension: "png")
            let args = ScreenCaptureTool.arguments(mode: mode, region: capturedRect, includeCursor: preferences.includeCursor, windowShadow: preferences.windowShadow, output: file)
            do {
                let code = try await ScreenCaptureTool.run(args)
                if let result = NSImage(contentsOf: file) {
                    let item = CaptureItem(title: mode.itemTitle, filename: file.lastPathComponent, backdropSettings: preferences.backdrop, captureRect: capturedRect)
                    items.insert(item, at: 0); select(item.id); image = result; persist()
                    NSApp.unhide(nil); didCapture()
                } else {
                    try? FileManager.default.removeItem(at: file)
                    if code != 0 && mode == .screen { reportCaptureError("Screen capture failed. Check Stillframe’s Screen Recording permission in System Settings.") }
                    onShow?()
                }
            } catch { reportCaptureError(error.localizedDescription); onShow?() }
            isCapturing = false
        }
    }
    func reportCaptureError(_ message: String) { error = message; errorOffersPrivacySettings = true }
    private func snapshot() -> EditSnapshot? {
        guard let image, let selected, let data = ImageRenderer.png(image) else { return nil }
        return EditSnapshot(imageData: data, pixelsID: pixelsID, marks: selected.marks, background: selected.background, backdropSettings: selected.backdropSettings, captureRect: selected.captureRect)
    }
    /// Overwrites an entry's image and saves history.json with it. If the second of the two cannot be saved,
    /// the first goes back, so image and metadata change together. While saving history is blocked the
    /// change still applies, for this session. False means neither changed.
    ///
    /// A crop bakes the marks into the pixels and clears them. A change that brings marks back (undoing a
    /// crop) saves them before writing the uncropped pixels, so stopping in between cannot lose a redaction.
    /// Otherwise the pixels, which carry the redaction, go first, and stay if history.json has never held
    /// one of those redactions: the old pixels would show what it covers.
    private func replaceImage(at index: Int, with data: Data, changes: (inout CaptureItem) -> Void) -> Bool {
        let previous = items[index]
        let file = url(for: previous)
        var next = previous
        changes(&next)
        if !next.marks.isEmpty { return saveHistory(next, at: index, thenWrite: data) }
        var original: Data?
        do {
            if FileManager.default.fileExists(atPath: file.path) { original = try Data(contentsOf: file) }
            try writeImage(data, file)
        } catch { self.error = error.localizedDescription; return false }
        items[index] = next
        if persist() || historyWriteBlocked { return true }
        let saved = savedItems.first { $0.id == previous.id }
        if previous.marks.contains(where: { $0.tool == .redact && saved?.marks.contains($0) != true }) {
            self.error = "The image changed but capture history was not saved. Stillframe kept the new image, because history does not have your latest redaction and the old image would show what it covers. \(Self.unsavedAdvice)"
            return true
        }
        do {
            if let original { try writeImage(original, file) } else { try FileManager.default.removeItem(at: file) }
        } catch {
            // The file holds the new pixels, so keep the edit that matches it; a later save records both.
            self.error = "The image changed but capture history was not saved. Stillframe could not put the old image back: \(error.localizedDescription) \(Self.unsavedAdvice)"
            return true
        }
        items[index] = previous
        return false
    }
    private func saveHistory(_ item: CaptureItem, at index: Int, thenWrite data: Data) -> Bool {
        let previous = items[index]
        items[index] = item
        guard persist() || historyWriteBlocked else { items[index] = previous; return false }
        do { try writeImage(data, url(for: previous)); return true }
        catch {
            items[index] = previous
            if persist() || historyWriteBlocked { self.error = error.localizedDescription }
            else { self.error = "The image could not be saved, and capture history could not be put back: \(error.localizedDescription) Until a save succeeds, this capture may reopen with marks in the wrong places. \(Self.unsavedAdvice)" }
            return false
        }
    }
    func commit(_ mark: Mark) {
        guard let index = items.firstIndex(where: { $0.id == selectedID }), let snapshot = snapshot() else { return }
        if mark.tool == .crop {
            guard let image, let first = mark.points.first, let last = mark.points.last,
                  let cropped = ImageRenderer.crop(ImageRenderer.render(image, marks: items[index].marks), from: first, to: last),
                  let data = ImageRenderer.png(cropped),
                  replaceImage(at: index, with: data, changes: { $0.marks = []; $0.captureRect = nil }) else { return }
            self.image = cropped
        } else { items[index].marks.append(mark); persist() }
        undoStack.append(snapshot); redoStack.removeAll(); revision += 1
    }
    func toggleBackground() {
        guard let index = items.firstIndex(where: { $0.id == selectedID }), let snapshot = snapshot() else { return }
        undoStack.append(snapshot); redoStack.removeAll(); items[index].background.toggle(); revision += 1; persist()
    }
    /// False means nothing changed, so the caller keeps its history and the step can be retried.
    private func restore(_ snapshot: EditSnapshot) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == selectedID }) else { return false }
        let apply = { (item: inout CaptureItem) in
            item.marks = snapshot.marks; item.background = snapshot.background
            item.backdropSettings = snapshot.backdropSettings; item.captureRect = snapshot.captureRect
        }
        if snapshot.pixelsID == pixelsID { apply(&items[index]); persist() }
        else {
            guard let restored = NSImage(data: snapshot.imageData),
                  replaceImage(at: index, with: snapshot.imageData, changes: apply) else { return false }
            image = restored; pixelsID = snapshot.pixelsID
        }
        revision += 1
        return true
    }
    func undo() {
        guard let current = snapshot(), let previous = undoStack.last, restore(previous) else { return }
        undoStack.removeLast(); redoStack.append(current)
    }
    func redo() {
        guard let current = snapshot(), let next = redoStack.last, restore(next) else { return }
        redoStack.removeLast(); undoStack.append(current)
    }
    func copyImage() {
        notice = writeImageToClipboard() ? "Screenshot copied to clipboard" : "Couldn’t copy the image. Use Export to save a file."
    }
    /// Above this many pixels only PNG goes on the clipboard: a TIFF of a long scrolling
    /// capture can be hundreds of megabytes.
    static let clipboardTIFFPixelLimit = 25_000_000
    private func writeImageToClipboard() -> Bool {
        // Render and encode once, and clear the clipboard only when the data is ready,
        // so a failed render or encode leaves what was already there.
        guard let rendered, let bitmap = ImageRenderer.bitmap(rendered),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        let item = NSPasteboardItem()
        // TIFF first, as NSImage itself writes it, for apps that take the first image type.
        if bitmap.pixelsWide * bitmap.pixelsHigh <= Self.clipboardTIFFPixelLimit,
           let tiff = bitmap.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        guard item.setData(png, forType: .png) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
    func export() {
        guard let selected else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = selected.kind == "video" ? [.mpeg4Movie] : (preferences.imageFormat == "jpg" ? [.jpeg, .png] : [.png, .jpeg])
        panel.nameFieldStringValue = selected.title + (selected.kind == "video" ? ".mp4" : "." + preferences.imageFormat)
        guard panel.runModal() == .OK, let target = panel.url else { return }
        // Exporting over the library's own file would replace the original (and, for images, flatten its edits).
        if target.standardizedFileURL.resolvingSymlinksInPath() == url(for: selected).standardizedFileURL.resolvingSymlinksInPath() {
            error = MediaExportError.overwriteSource.errorDescription; return
        }
        do {
            if selected.kind == "video" {
                // Data.write(.atomic) supports replacing an existing file selected in NSSavePanel.
                try Data(contentsOf: url(for: selected), options: .mappedIfSafe).write(to: target, options: .atomic)
            } else {
                guard let rendered, let bitmap = ImageRenderer.bitmap(rendered),
                      let data = bitmap.representation(using: target.pathExtension.lowercased() == "jpg" || target.pathExtension.lowercased() == "jpeg" ? .jpeg : .png, properties: [.compressionFactor: 0.95]) else { return }
                try data.write(to: target, options: .atomic)
            }
            notice = "Saved \(target.lastPathComponent)"
        } catch { self.error = error.localizedDescription }
    }
    func copyText() {
        guard !isRecognizing, let rendered, let cg = ImageRenderer.bitmap(rendered)?.cgImage else { return }
        isRecognizing = true
        Task {
            do {
                let recognized = try await Task.detached(priority: .userInitiated) {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate; request.usesLanguageCorrection = true
                    try VNImageRequestHandler(cgImage: cg).perform([request])
                    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                }.value
                if recognized.isEmpty { notice = "No text found in this image" }
                else { pasteboard.clearContents(); pasteboard.setString(recognized, forType: .string); notice = "Recognized text copied" }
            } catch { self.error = "Text recognition failed: \(error.localizedDescription)" }
            isRecognizing = false
        }
    }
    func removeSelected() {
        guard let selected else { return }
        let file = url(for: selected)
        // A file already removed outside Stillframe must not leave an undeletable library entry.
        // attributesOfItem does not follow symlinks, so a dangling link is still removed.
        if (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil {
            do { try FileManager.default.removeItem(at: file) }
            catch { self.error = error.localizedDescription; return }
        }
        items.removeAll { $0.id == selected.id }; select(items.first?.id); persist()
    }
    func savePreferences(_ value: AppPreferences) throws {
        try JSONEncoder().encode(value).write(to: root.appendingPathComponent("preferences.json"), options: .atomic)
        preferences = value; delay = value.captureDelay; systemAudio = value.recordSystemAudio
    }
    func setBackdrop(_ settings: BackdropSettings) {
        guard let index = items.firstIndex(where: { $0.id == selectedID }), let snapshot = snapshot() else { return }
        undoStack.append(snapshot); redoStack.removeAll()
        items[index].backdropSettings = settings; items[index].background = true
        revision += 1; persist()
    }
    func didCapture() {
        notice = writeImageToClipboard()
            ? "Screenshot copied to clipboard"
            : "Screenshot saved to the library. Couldn’t copy it to the clipboard."
        if preferences.openEditorAfterCapture { onShow?() } else { onCapture?() }
    }
    func rename(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = items.firstIndex(where: { $0.id == selectedID }), !trimmed.isEmpty else { return }
        items[index].title = trimmed; persist()
    }
}
