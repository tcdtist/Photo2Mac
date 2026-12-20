// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import XCTest
@testable import Photo2Mac

/// End-to-end integration tests covering Photo2Mac's combined editing
/// workflows: crop aspect preservation, non-destructive blur/censor masks,
/// pipeline composition, save-skip guardrails, and cached folder navigation.
final class FeatureIntegrationTests: XCTestCase {

    // MARK: - Helpers

    private func makeTestImage(width: Int, height: Int, striped: Bool = false) -> NSImage {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.2, green: 0.4, blue: 0.8, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        if striped {
            NSColor.white.setFill()
            for x in stride(from: 0, to: width, by: 20) {
                NSRect(x: x, y: 0, width: 10, height: height).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: width, height: height))
        img.addRepresentation(rep)
        return ImageRenderer.pixelSized(img)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Photo2MacTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJPEG(_ image: NSImage, to url: URL, quality: CGFloat = 0.9) throws {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode JPEG"])
        }
        try data.write(to: url)
    }

    private func avgPixelDiff(_ a: NSImage, _ b: NSImage) -> Double {
        guard let cgA = a.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cgB = b.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cgA.width == cgB.width, cgA.height == cgB.height,
              let dA = cgA.dataProvider?.data, let dB = cgB.dataProvider?.data,
              let pA = CFDataGetBytePtr(dA), let pB = CFDataGetBytePtr(dB) else {
            return -1
        }
        let len = min(CFDataGetLength(dA), CFDataGetLength(dB))
        guard len > 0 else { return 0 }
        var sum: Double = 0
        for i in stride(from: 0, to: len, by: 4) {
            sum += abs(Double(pA[i]) - Double(pB[i]))
        }
        return sum / Double(max(1, len / 4))
    }

    // MARK: - 1. Crop aspect inference preserves 9:19

    func testInferredAspectPreservesNineNineteen() {
        let img = makeTestImage(width: 1000, height: 1000)
        let state = CropEditState(
            preCropImage: img,
            initialCrop: CropRect(x: 0.25, y: 0.0, width: 9.0 / 19.0, height: 1.0)
        )
        let inferred = state.inferredAspect(preferred: .nineNineteen)
        XCTAssertEqual(inferred, .nineNineteen)
        let before = state.rect
        state.setAspectWithoutResizing(inferred)
        XCTAssertEqual(state.rect, before)
    }

    // MARK: - 2. Crop aspect inference matches standard preset over original

    func testInferredAspectMatchesStandardPreset() {
        let img = makeTestImage(width: 1000, height: 1200)
        let state = CropEditState(
            preCropImage: img,
            initialCrop: CropRect(x: 0.1, y: 0.1, width: 0.6, height: 0.5) // 600x600 = 1:1
        )
        XCTAssertEqual(state.inferredAspect(preferred: .original), .square)
    }

    // MARK: - 3. Crop aspect inference falls back to .free for arbitrary ratio

    func testInferredAspectFallsBackToFreeForCustomRatio() {
        let img = makeTestImage(width: 1000, height: 1000)
        let state = CropEditState(
            preCropImage: img,
            initialCrop: CropRect(x: 0.1, y: 0.1, width: 0.73, height: 0.37)
        )
        XCTAssertEqual(state.inferredAspect(preferred: .nineNineteen), .free)
    }

    // MARK: - 4. EditStack backward compatibility without blurRegions

    func testEditStackBackwardCompatibilityDecode() throws {
        let legacyJSON = #"{"rotateDegrees":90,"flipHorizontal":false,"flipVertical":false,"adjustments":{}}"#
        let decoded = try JSONDecoder().decode(EditStack.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.rotateDegrees, 90)
        XCTAssertTrue(decoded.blurRegions.isEmpty)
        XCTAssertFalse(decoded.isNeutral)
    }

    // MARK: - 5. EditStack round-trip preserves blurRegions

    func testEditStackBlurRoundTrip() throws {
        var stack = EditStack()
        stack.blurRegions = [
            BlurRegion(shape: .rect, x: 0.1, y: 0.2, width: 0.3, height: 0.15, radius: 28),
            BlurRegion(shape: .ellipse, x: 0.5, y: 0.5, width: 0.2, height: 0.2, radius: 18),
        ]
        XCTAssertFalse(stack.isNeutral)
        let data = try JSONEncoder().encode(stack)
        let decoded = try JSONDecoder().decode(EditStack.self, from: data)
        XCTAssertEqual(decoded.blurRegions.count, 2)
        XCTAssertEqual(decoded.blurRegions[0].shape, .rect)
        XCTAssertEqual(decoded.blurRegions[1].shape, .ellipse)
        XCTAssertEqual(decoded.blurRegions[0].radius, 28)
    }

    // MARK: - 6. Blur rectangle actually modifies pixels

    func testBlurRectModifiesImagePixels() {
        let src = makeTestImage(width: 240, height: 240, striped: true)
        var stack = EditStack()
        stack.blurRegions = [BlurRegion(shape: .rect, x: 0.2, y: 0.2, width: 0.6, height: 0.6, radius: 20)]
        let out = ImageRenderer.render(original: src, stack: stack)
        XCTAssertEqual(Int(out.size.width), 240)
        XCTAssertEqual(Int(out.size.height), 240)
        XCTAssertGreaterThan(avgPixelDiff(src, out), 1.0)
    }

    // MARK: - 7. Blur ellipse actually modifies pixels

    func testBlurEllipseModifiesImagePixels() {
        let src = makeTestImage(width: 240, height: 240, striped: true)
        var stack = EditStack()
        stack.blurRegions = [BlurRegion(shape: .ellipse, x: 0.15, y: 0.15, width: 0.7, height: 0.7, radius: 24)]
        let out = ImageRenderer.render(original: src, stack: stack)
        XCTAssertGreaterThan(avgPixelDiff(src, out), 1.0)
    }

    // MARK: - 8. Combined pipeline: rotate + crop + blur + resize

    func testCombinedPipelineRotateCropBlurResize() {
        let src = makeTestImage(width: 400, height: 300, striped: true)
        var stack = EditStack()
        stack.rotateQuarter(clockwise: true) // -> 300x400
        stack.setCrop(CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)) // -> 240x320
        stack.blurRegions = [BlurRegion(shape: .rect, x: 0.2, y: 0.2, width: 0.5, height: 0.4, radius: 16)]
        stack.resize = ResizeSpec(width: 480, height: 640, keepsAspect: true)
        let out = ImageRenderer.render(original: src, stack: stack)
        XCTAssertEqual(Int(out.size.width), 480)
        XCTAssertEqual(Int(out.size.height), 640)
    }

    // MARK: - 9. Multiple blur regions + Undo/Redo

    func testBlurUndoRedoWorkflow() {
        let src = makeTestImage(width: 200, height: 200)
        let doc = OpenImage(url: URL(fileURLWithPath: "/tmp/blur-undo.jpg"), image: src)
        doc.commitChange {
            doc.stack.blurRegions.append(BlurRegion(shape: .rect, x: 0.1, y: 0.1, width: 0.3, height: 0.3))
        }
        doc.commitChange {
            doc.stack.blurRegions.append(BlurRegion(shape: .ellipse, x: 0.5, y: 0.5, width: 0.3, height: 0.3))
        }
        XCTAssertEqual(doc.stack.blurRegions.count, 2)
        doc.performUndo()
        XCTAssertEqual(doc.stack.blurRegions.count, 1)
        doc.performRedo()
        XCTAssertEqual(doc.stack.blurRegions.count, 2)
    }

    // MARK: - 10. SaveService skips redundant re-encoding on clean JPEG

    func testConvertAndReplaceSkipsCleanMatchingFormat() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jpgURL = dir.appendingPathComponent("sample.jpg")
        try writeJPEG(makeTestImage(width: 120, height: 120), to: jpgURL)
        let originalBytes = try Data(contentsOf: jpgURL)
        let doc = OpenImage(url: jpgURL, image: NSImage(contentsOf: jpgURL)!)
        XCTAssertFalse(doc.isDirty)
        let result = SaveService.convertAndReplace(doc: doc, to: .jpeg, quality: 0.5)
        XCTAssertEqual(result?.standardizedFileURL, jpgURL.standardizedFileURL)
        let afterBytes = try Data(contentsOf: jpgURL)
        XCTAssertEqual(afterBytes, originalBytes)
    }

    // MARK: - 11. Workspace sibling position & folder cache navigation

    func testFolderPagerPositionAndNavigation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f1 = dir.appendingPathComponent("a.jpg")
        let f2 = dir.appendingPathComponent("b.jpg")
        let f3 = dir.appendingPathComponent("c.jpg")
        for u in [f1, f2, f3] {
            try writeJPEG(makeTestImage(width: 64, height: 64), to: u)
        }
        let ws = Workspace()
        ws.open(url: f1)
        let p1 = ws.currentSiblingPosition()
        XCTAssertEqual(p1?.index, 1)
        XCTAssertEqual(p1?.total, 3)

        ws.openSibling(offset: 1)
        let p2 = ws.currentSiblingPosition()
        XCTAssertEqual(p2?.index, 2)
        XCTAssertEqual(p2?.total, 3)
        XCTAssertEqual(ws.documents.count, 1) // replaces clean tab instead of piling up
    }

    // MARK: - 12. BatchConvert skips clean matching-format files

    func testBatchConvertSkipsCleanMatchingFormatFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jpgURL = dir.appendingPathComponent("keep.jpg")
        try writeJPEG(makeTestImage(width: 100, height: 100), to: jpgURL)
        let beforeBytes = try Data(contentsOf: jpgURL)
        let result = SaveService.batchConvert(urls: [jpgURL], to: .jpeg, quality: 0.5)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.converted, 0)
        let afterBytes = try Data(contentsOf: jpgURL)
        XCTAssertEqual(afterBytes, beforeBytes)
    }
}
