// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import XCTest
import AppKit
import CoreImage
import ImageIO
@testable import Photo2Mac

final class SubjectCutoutTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2m-cutout-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeImage(w: Int, h: Int, draw: (CGContext) -> Void) -> NSImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx)
        return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: w, height: h))
    }

    private func sampleRGBA(_ cg: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let i = (y * w + x) * 4
        return (data[i], data[i + 1], data[i + 2], data[i + 3])
    }

    private func writePNG(_ img: NSImage, to url: URL) throws {
        let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    func testAutoConvertLargeLosslessPreservesPNGForTransparentCutout() throws {
        let settings = AppSettings.shared
        let oldAutoLarge = settings.autoConvertLargeLossless
        let oldAutoConvert = settings.autoConvertOnSave
        let oldFormat = settings.smartLossyFormat
        let oldMode = settings.saveMode
        defer {
            settings.autoConvertLargeLossless = oldAutoLarge
            settings.autoConvertOnSave = oldAutoConvert
            settings.smartLossyFormat = oldFormat
            settings.saveMode = oldMode
        }

        settings.autoConvertLargeLossless = true
        settings.autoConvertOnSave = false
        settings.smartLossyFormat = .jpeg
        settings.saveMode = .flattened

        let bigImg = makeImage(w: 1000, h: 1000) { ctx in
            ctx.setFillColor(red: 0.1, green: 0.2, blue: 0.8, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        }
        let pngURL = tempDir.appendingPathComponent("big-cutout.png")
        try writePNG(bigImg, to: pngURL)

        let doc = OpenImage(url: pngURL, image: bigImg)
        doc.stack.subjectCutout = SubjectCutout()
        let saved = SaveService.saveInPlace(doc: doc)
        XCTAssertEqual(saved?.pathExtension.lowercased(), "png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pngURL.path))

        // Alpha-capable target (WebP) is still allowed.
        settings.smartLossyFormat = .webp
        let docWebP = OpenImage(url: pngURL, image: bigImg)
        docWebP.stack.subjectCutout = SubjectCutout()
        XCTAssertEqual(SaveService.saveInPlace(doc: docWebP)?.pathExtension.lowercased(), "webp")
    }

    func testSuggestedExportURLAvoidsDoubleSuffixAndHandlesUnicodeMultiDot() throws {
        var stack = EditStack()
        stack.subjectCutout = SubjectCutout()

        let existing = tempDir.appendingPathComponent("photo-nobg.png")
        try Data([0]).write(to: existing)
        XCTAssertEqual(
            SaveService.suggestedExportURL(for: existing, stack: stack, extension: "png").lastPathComponent,
            "photo-nobg-2.png"
        )
        XCTAssertEqual(
            SaveService.suggestedExportURL(for: existing, stack: stack, extension: "webp").lastPathComponent,
            "photo-nobg.webp"
        )

        let uni = tempDir.appendingPathComponent("sample.v1.final.png")
        try Data([0]).write(to: uni)
        XCTAssertEqual(
            SaveService.suggestedExportURL(for: uni, stack: stack, extension: "png").lastPathComponent,
            "sample.v1.final-nobg.png"
        )
    }

    func testStrokeOrderAndHighResOutlinePreserveExactExtent() throws {
        let sz = 100
        let imgCI = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: sz, height: sz))
        let mCtx = CGContext(data: nil, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz,
                             space: CGColorSpaceCreateDeviceGray(),
                             bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        mCtx.setFillColor(gray: 0, alpha: 1)
        mCtx.fill(CGRect(x: 0, y: 0, width: sz, height: sz))
        CutoutCompositor.drawStrokes([
            CutoutStroke(erase: false, radius: 0.2, points: []),
            CutoutStroke(erase: false, radius: 0.15, points: [NormPoint(x: 0.5, y: 0.5)]),
            CutoutStroke(erase: true, radius: 0.15, points: [NormPoint(x: 0.5, y: 0.5)]),
            CutoutStroke(erase: false, radius: 0.05, points: [NormPoint(x: 0.5, y: 0.5)]),
            CutoutStroke(erase: false, radius: 0.05, points: [NormPoint(x: -1.0, y: 2.0)])
        ], in: mCtx, width: CGFloat(sz), height: CGFloat(sz))
        let out = try XCTUnwrap(ImageRenderer.makeCGImage(
            CutoutCompositor.composite(imgCI, mask: CIImage(cgImage: mCtx.makeImage()!), cutout: SubjectCutout()),
            sourceSpace: nil
        ))
        XCTAssertGreaterThan(sampleRGBA(out, x: 50, y: 50).a, 240)
        XCTAssertLessThan(sampleRGBA(out, x: 40, y: 50).a, 10)

        let hiW = 1600, hiH = 1200
        let hiCI = CIImage(color: CIColor(red: 0, green: 0, blue: 1, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: hiW, height: hiH))
        let hm = CGContext(data: nil, width: hiW, height: hiH, bitsPerComponent: 8, bytesPerRow: hiW,
                           space: CGColorSpaceCreateDeviceGray(),
                           bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        hm.setFillColor(gray: 0, alpha: 1)
        hm.fill(CGRect(x: 0, y: 0, width: hiW, height: hiH))
        hm.setFillColor(gray: 1, alpha: 1)
        hm.fill(CGRect(x: 600, y: 400, width: 400, height: 400))
        var cutout = SubjectCutout()
        cutout.outline = 0.015
        cutout.shadow = true
        let hiOut = try XCTUnwrap(ImageRenderer.makeCGImage(
            CutoutCompositor.composite(hiCI, mask: CIImage(cgImage: hm.makeImage()!), cutout: cutout),
            sourceSpace: nil
        ))
        XCTAssertEqual(hiOut.width, hiW)
        XCTAssertEqual(hiOut.height, hiH)
        let border = sampleRGBA(hiOut, x: 590, y: 600)
        XCTAssertGreaterThan(border.r, 235)
        XCTAssertGreaterThan(border.g, 235)
        XCTAssertGreaterThan(border.b, 235)
        XCTAssertEqual(sampleRGBA(hiOut, x: 20, y: 20).a, 0)
    }

    func testUnknownBackgroundEnumFallsBackWithoutDroppingStack() throws {
        let json = #"{"crop":{"x":0.1,"y":0.2,"width":0.5,"height":0.5},"subjectCutout":{"background":"future_mode","feather":0.005}}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(EditStack.self, from: json)
        XCTAssertNotNil(decoded.crop)
        XCTAssertEqual(decoded.subjectCutout?.background, .transparent)
        XCTAssertEqual(decoded.subjectCutout?.feather, 0.005)
    }

    func testEnterSubjectToolIsNonMutatingAndQuickExportRefreshesPager() throws {
        let img = makeImage(w: 80, h: 80) { ctx in
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }
        let url = tempDir.appendingPathComponent("item.png")
        try writePNG(img, to: url)

        let doc = OpenImage(url: url, image: img)
        let ws = Workspace()
        ws.documents = [doc]
        ws.selectedID = doc.id

        ws.tool = .subject
        XCTAssertNil(doc.stack.subjectCutout)
        XCTAssertFalse(doc.history.canUndo)
        XCTAssertEqual(ws.currentSiblingPosition()?.total, 1)

        ws.enableCutout()
        let exported = try XCTUnwrap(SaveService.quickExport(doc: doc, workspace: ws))
        XCTAssertEqual(exported.lastPathComponent, "item-nobg.png")
        XCTAssertEqual(ws.currentSiblingPosition()?.total, 2)
        XCTAssertEqual(ws.statusToast?.revealURL?.standardizedFileURL, exported.standardizedFileURL)

        ws.openSibling(offset: -1)
        XCTAssertEqual(ws.selected?.url.standardizedFileURL, exported.standardizedFileURL)
    }

    func testWebPExportPreservesTransparency() throws {
        let img = makeImage(w: 100, h: 100) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 100, height: 100))
            ctx.setFillColor(red: 1, green: 0.2, blue: 0.1, alpha: 1)
            ctx.fill(CGRect(x: 25, y: 25, width: 50, height: 50))
        }
        let srcURL = tempDir.appendingPathComponent("alpha.png")
        let outURL = tempDir.appendingPathComponent("alpha.webp")
        try writePNG(img, to: srcURL)
        let doc = OpenImage(url: srcURL, image: img)
        XCTAssertNotNil(SaveService.write(doc: doc, to: outURL, mode: .flattened, stack: EditStack(), quality: 0.9, isExport: true))
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(sampleRGBA(cg, x: 5, y: 5).a, 0)
        XCTAssertGreaterThan(sampleRGBA(cg, x: 50, y: 50).a, 245)
    }
}
