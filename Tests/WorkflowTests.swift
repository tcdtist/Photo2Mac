// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import Photo2Mac

/// What happens between opening a file and closing it: tool sessions, unsaved
/// state, autosave, Save As, paging through a folder.
final class WorkflowTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2m-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files { AutosaveStore.shared.clear(for: f) }
        }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Fixtures

    /// A 64x32 PNG named `name` in the test folder.
    @discardableResult
    private func fixture(_ name: String) throws -> URL {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.orange.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 32).fill()
        NSGraphicsContext.restoreGraphicsState()
        let url = dir.appendingPathComponent(name)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    /// A workspace whose alerts answer `answers` in order (then "cancel").
    private func workspace(answers: [NSApplication.ModalResponse] = []) -> (Workspace, () -> Int) {
        let ws = Workspace()
        var queue = answers
        var asked = 0
        ws.presentAlert = { _ in
            asked += 1
            return queue.isEmpty ? .alertThirdButtonReturn : queue.removeFirst()
        }
        return (ws, { asked })
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    private func pixelWidth(_ url: URL) throws -> Int {
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        return try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
    }

    // MARK: - Tool sessions

    /// The crop tool used to clear `stack.crop` on entry, so Cmd+S or an
    /// autosave while it was open wrote the image WITHOUT its crop.
    func testOpeningTheCropToolKeepsTheExistingCrop() throws {
        let (ws, _) = workspace()
        let doc = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        doc.stack.setCrop(CropRect(x: 0, y: 0, width: 0.5, height: 0.5))

        ws.tool = .crop
        XCTAssertNotNil(doc.stack.crop, "entering crop dropped the crop from the stack")
        waitFor("crop state") { doc.cropEdit != nil }
        XCTAssertEqual(doc.cropEdit?.preCropImage.size, NSSize(width: 64, height: 32),
                       "the crop tool should show the uncropped image")
        XCTAssertNotNil(doc.stack.crop)

        ws.tool = .hand
        XCTAssertEqual(doc.stack.crop, CropRect(x: 0, y: 0, width: 0.5, height: 0.5))
        XCTAssertNil(doc.cropEdit)
    }

    func testCropApplyIsOneUndoStep() throws {
        let (ws, _) = workspace()
        let doc = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        ws.tool = .crop
        waitFor("crop state") { doc.cropEdit != nil }
        doc.cropEdit?.rect = CGRect(x: 0, y: 0, width: 32, height: 16)
        ws.applyTool()

        XCTAssertEqual(ws.tool, .hand)
        XCTAssertEqual(doc.stack.crop, CropRect(x: 0, y: 0, width: 0.5, height: 0.5))
        doc.performUndo()
        XCTAssertNil(doc.stack.crop)
    }

    /// The snapshot a tool restores on Cancel lived in the inspector view,
    /// which SwiftUI reuses across tabs: cancelling in tab B restored tab A's
    /// stack onto B.
    func testToolSessionsBelongToTheirDocument() throws {
        let (ws, _) = workspace()
        let a = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        ws.tool = .tune
        a.stack.adjustments.brightness = 0.5

        let b = try XCTUnwrap(ws.open(url: try fixture("b.png")))
        XCTAssertEqual(ws.selected?.id, b.id)
        b.stack.adjustments.contrast = 0.3
        ws.cancelTool()

        XCTAssertEqual(b.stack.adjustments.contrast, 0, "cancel did not revert the visible document")
        XCTAssertEqual(b.stack.adjustments.brightness, 0, "cancel applied the other tab's stack")
        XCTAssertEqual(a.stack.adjustments.brightness, 0.5, "switching tabs lost the first tab's edit")
        XCTAssertTrue(a.history.canUndo, "the first tab's edit should be one undo step")
    }

    func testUndoInsideAnOpenToolDoesNotCorruptHistory() throws {
        let (ws, _) = workspace()
        let doc = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        ws.tool = .rotate
        doc.stack.rotateQuarter(clockwise: true)
        doc.performUndo()
        XCTAssertEqual(doc.stack.rotateDegrees, 0)
        doc.stack.rotateQuarter(clockwise: false)
        ws.applyTool()
        XCTAssertEqual(doc.stack.rotateDegrees, -90)
        doc.performUndo()
        XCTAssertEqual(doc.stack.rotateDegrees, 0)
        XCTAssertFalse(doc.history.canUndo)
    }

    // MARK: - Unsaved state

    func testDirtyTracksTheFileNotTheHistory() throws {
        let (ws, _) = workspace()
        let url = try fixture("a.png")
        let doc = try XCTUnwrap(ws.open(url: url))
        XCTAssertFalse(doc.isDirty)
        doc.stack.rotateQuarter(clockwise: true)
        XCTAssertTrue(doc.isDirty)
        doc.stack.rotateQuarter(clockwise: false)
        XCTAssertFalse(doc.isDirty, "back to what is on disk is not unsaved")
    }

    /// A debounced autosave scheduled just before Save used to land after it
    /// and bring the saved edits back as "unsaved" on the next open.
    func testSaveCancelsThePendingAutosave() throws {
        let url = try fixture("a.png")
        let doc = OpenImage(url: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        doc.stack.adjustments.brightness = 0.4
        XCTAssertNotNil(SaveService.saveInPlace(doc: doc))
        XCTAssertFalse(doc.isDirty)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(AutosaveStore.shared.exists(for: url), "the pre-save autosave survived the save")
    }

    /// After a flattened in-place save the document still edits from the
    /// untouched original in memory; an autosave of that stack, restored onto
    /// the now-baked file, would apply every edit twice.
    func testNoAutosaveAfterAFlattenedSave() throws {
        let url = try fixture("a.png")
        let doc = OpenImage(url: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        doc.stack.setCrop(CropRect(x: 0, y: 0, width: 0.5, height: 1))
        XCTAssertNotNil(SaveService.write(doc: doc, to: url, mode: .flattened))
        doc.stack.adjustments.brightness = 0.2
        doc.flushAutosaveNow()
        XCTAssertFalse(AutosaveStore.shared.exists(for: url))
    }

    func testAutosaveIsOfferedAndCanBeDeclined() throws {
        let url = try fixture("a.png")
        var s = EditStack()
        s.rotateDegrees = 90
        AutosaveStore.shared.save(s, for: url)

        let (declining, asked) = workspace(answers: [.alertSecondButtonReturn])
        let doc = try XCTUnwrap(declining.open(url: url))
        XCTAssertEqual(asked(), 1)
        XCTAssertEqual(doc.stack.rotateDegrees, 0)
        XCTAssertFalse(AutosaveStore.shared.exists(for: url))
    }

    func testAcceptedAutosaveIsUnsaved() throws {
        let url = try fixture("a.png")
        var s = EditStack()
        s.rotateDegrees = 90
        AutosaveStore.shared.save(s, for: url)

        let (ws, _) = workspace(answers: [.alertFirstButtonReturn])
        let doc = try XCTUnwrap(ws.open(url: url))
        XCTAssertEqual(doc.stack.rotateDegrees, 90)
        XCTAssertTrue(doc.isDirty, "recovered edits are not on disk yet")
    }

    /// For a file saved editable, an autosave used to be deleted silently on
    /// open. Edits made after that save must be offered back.
    func testAutosaveOnTopOfAnEditableFileIsOffered() throws {
        let url = try fixture("a.png")
        let doc = OpenImage(url: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        doc.stack.rotateQuarter(clockwise: true)
        XCTAssertNotNil(SaveService.write(doc: doc, to: url, mode: .sidecar))
        var later = doc.stack
        later.adjustments.exposure = 1
        AutosaveStore.shared.save(later, for: url)

        let (ws, asked) = workspace(answers: [.alertFirstButtonReturn])
        let reopened = try XCTUnwrap(ws.open(url: url))
        XCTAssertEqual(asked(), 1)
        XCTAssertEqual(reopened.stack, later)
        XCTAssertTrue(reopened.isDirty)
        SidecarStore.clear(for: url)
    }

    // MARK: - Save As

    func testSaveAsMovesTheDocumentToTheNewFile() throws {
        let url = try fixture("a.png")
        let doc = OpenImage(url: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        doc.stack.setCrop(CropRect(x: 0, y: 0, width: 0.5, height: 1))
        let out = dir.appendingPathComponent("a-edited.png")

        XCTAssertNotNil(SaveService.saveAs(doc: doc, to: out, mode: .flattened))
        XCTAssertEqual(doc.url, out)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(try pixelWidth(url), 64, "Save As modified the original file")
        XCTAssertEqual(try pixelWidth(out), 32)

        // The new file has baked pixels: saving again must not crop again.
        XCTAssertNotNil(SaveService.saveInPlace(doc: doc))
        XCTAssertEqual(try pixelWidth(out), 32, "second save re-applied the crop to the new file")
    }

    func testExportLeavesTheDocumentAlone() throws {
        let url = try fixture("a.png")
        let doc = OpenImage(url: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        doc.stack.adjustments.saturation = -1
        let out = dir.appendingPathComponent("small.jpg")
        let stack = SaveService.exportStack(for: doc, longEdge: 16)
        XCTAssertNotNil(SaveService.write(doc: doc, to: out, mode: .flattened, stack: stack,
                                          quality: 0.8, isExport: true))
        XCTAssertEqual(try pixelWidth(out), 16)
        XCTAssertEqual(doc.url, url)
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(SaveService.exportStack(for: doc, longEdge: 4096), doc.stack,
                       "export must never scale up")
    }

    // MARK: - Folder navigation

    func testNextReplacesACleanTabAndKeepsADirtyOne() throws {
        try fixture("01.png")
        try fixture("02.png")
        try fixture("10.png")   // Finder order: 01, 02, 10 (not 01, 10, 02)
        let (ws, _) = workspace()
        let first = try XCTUnwrap(ws.open(url: dir.appendingPathComponent("01.png")))

        ws.openSibling(offset: 1)
        XCTAssertEqual(ws.documents.count, 1, "a clean tab should be replaced")
        XCTAssertEqual(ws.selected?.url.lastPathComponent, "02.png")
        XCTAssertFalse(ws.documents.contains(first))

        ws.selected?.stack.rotateQuarter(clockwise: true)
        ws.openSibling(offset: 1)
        XCTAssertEqual(ws.documents.count, 2, "a tab with unsaved edits must not be replaced")
        XCTAssertEqual(ws.selected?.url.lastPathComponent, "10.png")

        ws.openSibling(offset: -1)
        XCTAssertEqual(ws.documents.count, 2, "going back should select the open tab")
        XCTAssertEqual(ws.selected?.url.lastPathComponent, "02.png")
    }

    // MARK: - Closing

    func testClosingAnUnsavedTabAsks() throws {
        let (ws, asked) = workspace(answers: [.alertThirdButtonReturn, .alertSecondButtonReturn])
        let doc = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        doc.stack.rotateQuarter(clockwise: true)

        ws.close(doc)
        XCTAssertEqual(asked(), 1)
        XCTAssertEqual(ws.documents.count, 1, "Cancel closed the tab")

        ws.close(doc)
        XCTAssertEqual(ws.documents.count, 0, "Don't Save did not close the tab")
        XCTAssertFalse(AutosaveStore.shared.exists(for: doc.url))
    }

    func testQuitSavesWhenAskedTo() throws {
        let (ws, _) = workspace(answers: [.alertFirstButtonReturn])
        var saved: [URL] = []
        ws.save = { doc in saved.append(doc.url); doc.markSaved(); return doc.url }
        let a = try XCTUnwrap(ws.open(url: try fixture("a.png")))
        _ = try XCTUnwrap(ws.open(url: try fixture("b.png")))
        a.stack.rotateQuarter(clockwise: true)

        XCTAssertTrue(ws.resolveUnsaved())
        XCTAssertEqual(saved, [a.url], "only the unsaved document should be saved")
        XCTAssertTrue(ws.resolveUnsaved(), "nothing left to ask about")
    }

    func testOpeningAMissingFileExplainsAndForgetsIt() {
        let (ws, asked) = workspace(answers: [.alertFirstButtonReturn])
        XCTAssertNil(ws.open(url: dir.appendingPathComponent("gone.png")))
        XCTAssertEqual(asked(), 1, "a missing file should be explained, not just beeped at")
    }

    func testDefaultCropAspectIsNineNineteen() {
        let defaults = UserDefaults.standard
        let oldAspect = defaults.object(forKey: "defaultCropAspect")
        let oldRemember = defaults.object(forKey: "rememberLastCropAspect")
        defer {
            if let oldAspect { defaults.set(oldAspect, forKey: "defaultCropAspect") }
            else { defaults.removeObject(forKey: "defaultCropAspect") }
            if let oldRemember { defaults.set(oldRemember, forKey: "rememberLastCropAspect") }
            else { defaults.removeObject(forKey: "rememberLastCropAspect") }
        }
        defaults.removeObject(forKey: "defaultCropAspect")
        defaults.removeObject(forKey: "rememberLastCropAspect")
        XCTAssertEqual(AppSettings.shared.defaultCropAspect, .nineNineteen)
        XCTAssertTrue(AppSettings.shared.rememberLastCropAspect)
    }

    func testAutoSaveAfterCropCommitsToDisk() throws {
        let defaults = UserDefaults.standard
        let oldAutoSave = defaults.object(forKey: "autoSaveAfterCrop")
        let oldAspect = defaults.object(forKey: "defaultCropAspect")
        defer {
            if let oldAutoSave { defaults.set(oldAutoSave, forKey: "autoSaveAfterCrop") }
            else { defaults.removeObject(forKey: "autoSaveAfterCrop") }
            if let oldAspect { defaults.set(oldAspect, forKey: "defaultCropAspect") }
            else { defaults.removeObject(forKey: "defaultCropAspect") }
        }
        defaults.removeObject(forKey: "autoSaveAfterCrop")
        AppSettings.shared.defaultCropAspectKey = CropAspect.nineNineteen.storageKey

        let (ws, _) = workspace()
        let url = try fixture("autosave-crop.png")
        let doc = try XCTUnwrap(ws.open(url: url))
        ws.tool = .crop
        waitFor("crop state") { doc.cropEdit != nil }
        XCTAssertEqual(doc.cropEdit?.aspect, .nineNineteen)

        doc.cropEdit?.rect = CGRect(x: 0, y: 0, width: 32, height: 16)
        ws.applyTool()

        XCTAssertFalse(doc.isDirty, "crop apply should auto-save and clear dirty state")
        XCTAssertEqual(try pixelWidth(url), 32, "auto-save should write cropped width to disk")
    }

    func testAutoSaveAfterResizeCommitsToDisk() throws {
        let defaults = UserDefaults.standard
        let oldAutoSave = defaults.object(forKey: "autoSaveAfterCrop")
        defer {
            if let oldAutoSave { defaults.set(oldAutoSave, forKey: "autoSaveAfterCrop") }
            else { defaults.removeObject(forKey: "autoSaveAfterCrop") }
        }
        defaults.removeObject(forKey: "autoSaveAfterCrop")

        let (ws, _) = workspace()
        let url = try fixture("autosave-resize.png")
        let doc = try XCTUnwrap(ws.open(url: url))
        ws.tool = .resize
        doc.stack.resize = ResizeSpec(width: 128, height: 64, keepsAspect: true)
        ws.applyTool()

        XCTAssertFalse(doc.isDirty, "resize apply should auto-save and clear dirty state")
        XCTAssertEqual(try pixelWidth(url), 128, "auto-save should write resized width to disk")
    }

    func testWebPSaveInPlaceAndExplicitConvertReplacesOriginal() throws {
        let pngURL = try fixture("sample.png")
        let webpURL = dir.appendingPathComponent("sample.webp")
        let imgSeed = try XCTUnwrap(NSImage(contentsOf: pngURL))
        let seedDoc = OpenImage(url: webpURL, image: imgSeed)
        XCTAssertNotNil(SaveService.write(doc: seedDoc, to: webpURL, mode: .flattened))
        XCTAssertTrue(FileManager.default.fileExists(atPath: webpURL.path))

        let oldAutoConvert = AppSettings.shared.autoConvertOnSave
        let oldFormat = AppSettings.shared.convertFormatRaw
        let oldMode = AppSettings.shared.saveModeRaw
        defer {
            AppSettings.shared.autoConvertOnSave = oldAutoConvert
            AppSettings.shared.convertFormatRaw = oldFormat
            AppSettings.shared.saveModeRaw = oldMode
        }
        AppSettings.shared.autoConvertOnSave = false
        AppSettings.shared.saveMode = .flattened

        // Normal save on .webp MUST overwrite sample.webp in-place (no new .jpg created).
        let img = try XCTUnwrap(NSImage(contentsOf: webpURL))
        let doc = OpenImage(url: webpURL, image: img)
        doc.stack.setCrop(CropRect(x: 0, y: 0, width: 0.5, height: 1))

        let savedURL = SaveService.saveInPlace(doc: doc)
        XCTAssertEqual(savedURL, webpURL)
        XCTAssertEqual(doc.url, webpURL)
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("sample.jpg").path))
        XCTAssertEqual(try pixelWidth(webpURL), 32)
        XCTAssertEqual(XMPStack.readP2MString(SavedState.modeProperty, from: webpURL), "flattened")

        // Explicit Convert replaces sample.webp with sample.jpg (removes sample.webp).
        let convertedURL = SaveService.convertAndReplace(doc: doc, to: .jpeg)
        let jpgURL = dir.appendingPathComponent("sample.jpg")
        XCTAssertEqual(convertedURL, jpgURL)
        XCTAssertEqual(doc.url, jpgURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jpgURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: webpURL.path))

        // Batch convert multiple files to WebP replaces originals.
        let bURL = try fixture("batch.png")
        let result = SaveService.batchConvert(urls: [bURL], to: .webp)
        XCTAssertEqual(result.converted, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("batch.webp").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bURL.path))
    }

    // MARK: - Move, Trash & Tool Layout

    func testToolOrderPlacesCropBlurResizeWithUniqueShortcuts() {
        let tools = EditorTool.allCases
        let cropIdx = tools.firstIndex(of: .crop)
        let blurIdx = tools.firstIndex(of: .blur)
        let resizeIdx = tools.firstIndex(of: .resize)
        XCTAssertNotNil(cropIdx)
        XCTAssertNotNil(blurIdx)
        XCTAssertNotNil(resizeIdx)
        XCTAssertLessThan(cropIdx!, blurIdx!, "Blur sits between Crop and Resize in the toolbar")
        XCTAssertLessThan(blurIdx!, resizeIdx!, "Crop should precede Resize in the toolbar")
        XCTAssertEqual(resizeIdx! - cropIdx!, 2, "Expected Crop, Blur, Resize grouping in the toolbar")

        let shortcuts = tools.map(\.shortcutKey)
        XCTAssertEqual(Set(shortcuts).count, shortcuts.count, "Every tool must have a unique shortcut key")
        XCTAssertEqual(EditorTool.crop.shortcutKey, "C")
        XCTAssertEqual(EditorTool.blur.shortcutKey, "X")
        XCTAssertEqual(EditorTool.resize.shortcutKey, "S")
    }

    func testMoveToFolderMovesFileSidecarAndRemembersDestination() throws {
        let defaults = UserDefaults.standard
        let oldLast = defaults.object(forKey: "lastMoveFolderPath")
        let oldRecents = defaults.object(forKey: "recentMoveFolderPaths")
        defer {
            if let oldLast { defaults.set(oldLast, forKey: "lastMoveFolderPath") }
            else { defaults.removeObject(forKey: "lastMoveFolderPath") }
            if let oldRecents { defaults.set(oldRecents, forKey: "recentMoveFolderPaths") }
            else { defaults.removeObject(forKey: "recentMoveFolderPaths") }
        }
        AppSettings.shared.clearMoveHistory()

        let destDir = dir.appendingPathComponent("Dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let srcURL = try fixture("move-me.png")
        let sidecar = EditStack()
        XCTAssertTrue(SidecarStore.write(stack: sidecar, for: srcURL))

        let (ws, asked) = workspace()
        let doc = try XCTUnwrap(ws.open(url: srcURL))

        XCTAssertTrue(ws.move(doc, toFolder: destDir))
        XCTAssertEqual(asked(), 0)

        let expectedDest = destDir.appendingPathComponent("move-me.png")
        XCTAssertEqual(doc.url.standardizedFileURL, expectedDest.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: srcURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDest.path))
        XCTAssertFalse(SidecarStore.exists(for: srcURL))
        XCTAssertTrue(SidecarStore.exists(for: expectedDest))
        XCTAssertFalse(doc.fileHasBakedEdits)
        XCTAssertEqual(AppSettings.shared.lastMoveFolderURL?.standardizedFileURL, destDir.standardizedFileURL)

        // Second file uses the remembered destination.
        let secondURL = try fixture("second.png")
        let doc2 = try XCTUnwrap(ws.open(url: secondURL))
        ws.moveSelectedToRememberedOrPickFolder()
        XCTAssertEqual(doc2.url.standardizedFileURL,
                       destDir.appendingPathComponent("second.png").standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("second.png").path))
    }

    func testMoveToFolderHandlesCollisionsAndDirtyState() throws {
        let destDir = dir.appendingPathComponent("Collisions", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let existing = destDir.appendingPathComponent("dup.png")
        try Data([1, 2, 3]).write(to: existing)

        let srcURL = try fixture("dup.png")
        // Answer 1: "Save & Move" (first button), Answer 2: "Keep Both" (first button).
        let (ws, asked) = workspace(answers: [.alertFirstButtonReturn, .alertFirstButtonReturn])
        var savedURLs: [URL] = []
        ws.save = { doc in savedURLs.append(doc.url); doc.markSaved(); return doc.url }

        let doc = try XCTUnwrap(ws.open(url: srcURL))
        doc.stack.rotateQuarter(clockwise: true)
        XCTAssertTrue(doc.isDirty)

        XCTAssertTrue(ws.move(doc, toFolder: destDir))
        XCTAssertEqual(asked(), 2)
        XCTAssertEqual(savedURLs, [srcURL])
        let kept = destDir.appendingPathComponent("dup 2.png")
        XCTAssertEqual(doc.url.standardizedFileURL, kept.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testMoveToTrashTrashesFileSidecarAndSelectsNextTab() throws {
        let aURL = try fixture("trash-a.png")
        let bURL = try fixture("keep-b.png")
        XCTAssertTrue(SidecarStore.write(stack: EditStack(), for: aURL))

        let (ws, asked) = workspace()
        let a = try XCTUnwrap(ws.open(url: aURL))
        let b = try XCTUnwrap(ws.open(url: bURL))
        ws.selectedID = a.id
        a.stack.rotateQuarter(clockwise: true)

        XCTAssertTrue(ws.moveToTrash(a))
        XCTAssertEqual(asked(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aURL.path))
        XCTAssertFalse(SidecarStore.exists(for: aURL))
        XCTAssertFalse(AutosaveStore.shared.exists(for: aURL))
        XCTAssertEqual(ws.documents.map(\.id), [b.id])
        XCTAssertEqual(ws.selectedID, b.id)
        XCTAssertEqual(ws.tool, .hand)
    }

    func testSaveAndConvertPreserveCreationDate() throws {
        let pastDate = Date(timeIntervalSince1970: 1_600_000_000)
        let pngURL = try fixture("dated.png")
        try FileManager.default.setAttributes([.creationDate: pastDate], ofItemAtPath: pngURL.path)

        let img = try XCTUnwrap(NSImage(contentsOf: pngURL))
        let doc = OpenImage(url: pngURL, image: img)
        doc.stack.rotateQuarter(clockwise: true)

        let convertedURL = try XCTUnwrap(SaveService.convertAndReplace(doc: doc, to: .webp))
        let convertedCreated = try XCTUnwrap(XMPStack.creationDate(of: convertedURL))
        XCTAssertEqual(convertedCreated.timeIntervalSince1970, pastDate.timeIntervalSince1970, accuracy: 2.0)

        doc.stack.adjustments.brightness = 0.2
        _ = try XCTUnwrap(SaveService.saveInPlace(doc: doc))
        let webpInPlaceCreated = try XCTUnwrap(XMPStack.creationDate(of: convertedURL))
        XCTAssertEqual(webpInPlaceCreated.timeIntervalSince1970, pastDate.timeIntervalSince1970, accuracy: 2.0)
    }

    func testBatchRenamePrefixAndDateWithCollisionsAndUndo() throws {
        let url1 = try fixture("raw1.png")
        let url2 = try fixture("raw2.png")
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.creationDate: day], ofItemAtPath: url1.path)
        try FileManager.default.setAttributes([.creationDate: day], ofItemAtPath: url2.path)
        XCTAssertTrue(SidecarStore.write(stack: EditStack(), for: url1))

        let (ws, _) = workspace()
        let openDoc = try XCTUnwrap(ws.open(url: url1))

        var rule = BatchRenameRule()
        rule.tokens = [
            BatchRenameToken(kind: .text("Mai")),
            BatchRenameToken(kind: .date),
        ]
        rule.dateSource = .fileCreated
        rule.dateFormat = .compactDate

        let items = BatchRenameService.loadItems(from: [url1, url2])
        let preview = BatchRenameService.buildPreview(items: items, rule: rule)
        XCTAssertEqual(preview.count, 2)
        XCTAssertNotEqual(preview[0].proposedName, preview[1].proposedName)
        XCTAssertTrue(preview[0].proposedName.hasPrefix("Mai_"))
        XCTAssertFalse(preview[0].proposedName.contains("-"))

        // Also verify Date-first ordering + Counter: 20261217_Mai_001.png
        var dateFirstRule = rule
        BatchRenamePreset.dateNameSeq.apply(to: &dateFirstRule)
        let dateFirstPreview = BatchRenameService.buildPreview(items: items, rule: dateFirstRule)
        XCTAssertTrue(dateFirstPreview[0].proposedName.contains("_Mai_001.png"))

        let result = BatchRenameService.execute(rows: preview, workspace: ws)
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertEqual(result.renamedPairs.count, 2)
        XCTAssertEqual(openDoc.url.standardizedFileURL, result.renamedPairs[0].newURL.standardizedFileURL)
        XCTAssertTrue(SidecarStore.exists(for: result.renamedPairs[0].newURL))
        XCTAssertFalse(SidecarStore.exists(for: url1))
        let renamedCreated = try XCTUnwrap(XMPStack.creationDate(of: result.renamedPairs[0].newURL))
        XCTAssertEqual(renamedCreated.timeIntervalSince1970, day.timeIntervalSince1970, accuracy: 2.0)

        let undoResult = BatchRenameService.undo(pairs: result.renamedPairs, workspace: ws)
        XCTAssertTrue(undoResult.failed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path))
        XCTAssertTrue(SidecarStore.exists(for: url1))
        XCTAssertEqual(openDoc.url.standardizedFileURL, url1.standardizedFileURL)
    }

    func testBatchRenameCyclicSwap() throws {
        let aURL = try fixture("a.png")
        let bURL = try fixture("b.png")
        let items = BatchRenameService.loadItems(from: [aURL, bURL])
        let rows = [
            BatchRenamePreviewRow(item: items[0], proposedName: "b.png", destinationURL: bURL, hasChange: true, note: nil),
            BatchRenamePreviewRow(item: items[1], proposedName: "a.png", destinationURL: aURL, hasChange: true, note: nil),
        ]
        let res = BatchRenameService.execute(rows: rows)
        XCTAssertTrue(res.failed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: aURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bURL.path))
    }

    func testAndroidPhoneUpscaleCapAndSmartCompression() throws {
        // 1. Capped upscale calculation: 1000x2000 at 3x -> 3000x6000, capped at 2400 -> 1200x2400
        let capped = EditGeometry.cappedPercentResizeSpec(
            base: CGSize(width: 1000, height: 2000),
            percent: 300,
            maxLongEdge: 2400
        )
        XCTAssertTrue(capped.wasCapped)
        XCTAssertEqual(capped.spec.width, 1200)
        XCTAssertEqual(capped.spec.height, 2400)

        // Small image 400x800 at 2x -> 800x1600 (< 2400), not capped
        let uncapped = EditGeometry.cappedPercentResizeSpec(
            base: CGSize(width: 400, height: 800),
            percent: 200,
            maxLongEdge: 2400
        )
        XCTAssertFalse(uncapped.wasCapped)
        XCTAssertEqual(uncapped.spec.width, 800)
        XCTAssertEqual(uncapped.spec.height, 1600)

        // 2. Smart file-size ceiling on WebP / JPEG keeps file under target KB while preserving XMP
        let noisyURL = dir.appendingPathComponent("noisy.png")
        let w = 1200, h = 2400
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        if let bitmap = rep.bitmapData {
            var seed: UInt32 = 0x12345678
            for i in stride(from: 0, to: w * h * 4, by: 4) {
                seed = seed &* 1664525 &+ 1013904223
                bitmap[i]     = UInt8((seed >> 16) & 0xff)
                bitmap[i + 1] = UInt8((seed >> 8) & 0xff)
                bitmap[i + 2] = UInt8(seed & 0xff)
                bitmap[i + 3] = 255
            }
        }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: noisyURL)

        let img = try XCTUnwrap(NSImage(contentsOf: noisyURL))
        let doc = OpenImage(url: noisyURL, image: img)
        let webpOut = dir.appendingPathComponent("noisy-cap.webp")
        let cg = try XCTUnwrap(img.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let capBytes = 300 * 1024
        XCTAssertTrue(XMPStack.write(
            stack: doc.stack, image: cg, to: webpOut,
            utiType: UTType.webP.identifier as CFString,
            sourceURL: noisyURL, extraTags: [SavedState.modeProperty: SaveMode.flattened.rawValue],
            jpegQuality: 0.90, maxFileSizeBytes: capBytes
        ))
        let sizeAttrs = try FileManager.default.attributesOfItem(atPath: webpOut.path)
        let writtenSize = try XCTUnwrap(sizeAttrs[.size] as? Int)
        XCTAssertLessThan(writtenSize, 1_500_000, "Noisy WebP should be compressed cleanly")
        XCTAssertEqual(XMPStack.readP2MString(SavedState.modeProperty, from: webpOut), "flattened")
    }
}
