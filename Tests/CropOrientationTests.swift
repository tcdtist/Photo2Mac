// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import XCTest
import AppKit
@testable import Photo2Mac

/// Which pixels a crop actually keeps.
///
/// The crop rect travels from a FLIPPED NSView (y grows downward, so y=0 is the
/// top of the image) through `CropEditState.normalized`, into `EditStack.crop`,
/// and is finally applied by `ImageRenderer` against a `CIImage`, whose origin
/// is at the BOTTOM. If nothing flips y along the way, cropping the top half
/// yields the bottom half.
///
/// The existing crop test uses a solid-colour fixture and a crop that is
/// symmetric on both axes, so it cannot see this.
final class CropOrientationTests: XCTestCase {

    /// 64x64: top half red, bottom half blue.
    private func makeTopRedBottomBlue() throws -> NSImage {
        let size = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0),
            let ctx = NSGraphicsContext(bitmapImageRep: rep)
        else { throw XCTSkip("no bitmap context") }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        // Context origin is bottom-left: the visual TOP half is the high-y half.
        NSColor.blue.setFill()
        NSRect(x: 0, y: 0, width: size, height: size / 2).fill()
        NSColor.red.setFill()
        NSRect(x: 0, y: size / 2, width: size, height: size / 2).fill()
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(rep)
        return img
    }

    /// Dominant colour of a rendered image, sampled at its centre.
    private func centreColour(_ image: NSImage) throws -> (r: Int, g: Int, b: Int) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { throw XCTSkip("no cgImage") }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let c = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?
            .usingColorSpace(.deviceRGB)
        else { throw XCTSkip("no colour") }
        return (Int((c.redComponent * 255).rounded()),
                Int((c.greenComponent * 255).rounded()),
                Int((c.blueComponent * 255).rounded()))
    }

    /// The user drags a crop over the visually TOP half of the image.
    /// In the flipped canvas that is y = 0 ..< height/2, which
    /// `CropEditState.normalized` turns into CropRect(y: 0, height: 0.5).
    /// The rendered result must be the RED half.
    func testCroppingTheTopHalfKeepsTheTopHalf() throws {
        let img = try makeTopRedBottomBlue()

        // Sanity: the fixture really is red on top.
        let whole = try centreColourOfHalf(img, top: true)
        XCTAssertTrue(whole.r > 180 && whole.b < 90,
                      "fixture should be red in its top half, got \(whole)")

        var stack = EditStack()
        stack = applyingCrop(stack, CropRect(x: 0, y: 0, width: 1, height: 0.5))

        let out = ImageRenderer.render(original: img,
                                       sourceCI: ImageRenderer.makeCIImage(from: img),
                                       stack: stack)
        let c = try centreColour(out)
        XCTAssertTrue(c.r > 180 && c.b < 90,
                      "cropping the top half returned \(c) — expected red (the top half). "
                      + "A blue result means the crop is vertically mirrored.")
    }

    /// Mirror of the above so a sign flip cannot make both pass.
    func testCroppingTheBottomHalfKeepsTheBottomHalf() throws {
        let img = try makeTopRedBottomBlue()

        var stack = EditStack()
        stack = applyingCrop(stack, CropRect(x: 0, y: 0.5, width: 1, height: 0.5))

        let out = ImageRenderer.render(original: img,
                                       sourceCI: ImageRenderer.makeCIImage(from: img),
                                       stack: stack)
        let c = try centreColour(out)
        XCTAssertTrue(c.b > 180 && c.r < 90,
                      "cropping the bottom half returned \(c) — expected blue (the bottom half).")
    }

    func testNineNineteenAspectRatioAndApplyAspect() throws {
        XCTAssertEqual(CropAspect.nineNineteen.label, "9:19")
        let expected = CGFloat(9.0 / 19.0)
        let computed = try XCTUnwrap(CropAspect.nineNineteen.ratio(imageSize: CGSize(width: 1000, height: 1000)))
        XCTAssertEqual(computed, expected, accuracy: 0.0001)

        let img = try makeTopRedBottomBlue()
        let state = CropEditState(preCropImage: img, initialCrop: nil)
        state.aspect = .nineNineteen

        XCTAssertEqual(state.rect.width / state.rect.height, expected, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(state.rect.minX, 0)
        XCTAssertGreaterThanOrEqual(state.rect.minY, 0)
        XCTAssertLessThanOrEqual(state.rect.maxX, img.size.width + 0.001)
        XCTAssertLessThanOrEqual(state.rect.maxY, img.size.height + 0.001)
    }

    func testCustomAspectRatioAndLocalPersistence() throws {
        // Custom non-built-in aspect ratio (e.g. 9:19.5 smartphone screen).
        let custom = CropAspect.fromDimensions(width: 9, height: 19.5)
        XCTAssertEqual(custom, .custom(width: 9, height: 19.5))
        XCTAssertEqual(custom?.label, "9:19.5")
        let key = try XCTUnwrap(custom?.storageKey)
        XCTAssertEqual(key, "custom:9:19.5")
        XCTAssertEqual(CropAspect(storageKey: key), custom)

        let expectedRatio = CGFloat(9.0 / 19.5)
        let img = try makeTopRedBottomBlue()
        let state = CropEditState(preCropImage: img, initialCrop: nil)
        state.aspect = try XCTUnwrap(custom)
        XCTAssertEqual(state.rect.width / state.rect.height, expectedRatio, accuracy: 0.001)

        // Matching built-in dimensions resolves cleanly to the built-in case.
        XCTAssertEqual(CropAspect.fromDimensions(width: 9, height: 19), .nineNineteen)
        XCTAssertNil(CropAspect.fromDimensions(width: 0, height: 19))

        // Persist and remove custom preset via AppSettings (restoring prior defaults afterwards).
        let settings = AppSettings.shared
        let oldJSON = settings.customCropAspectsJSON
        let oldDefault = settings.defaultCropAspectKey
        defer {
            settings.customCropAspectsJSON = oldJSON
            settings.defaultCropAspectKey = oldDefault
        }

        settings.customCropAspectsJSON = "[]"
        let saved = settings.saveCustomCropAspect(width: 9, height: 19.5)
        XCTAssertEqual(saved, .custom(width: 9, height: 19.5))
        XCTAssertEqual(settings.customCropAspects.map(\.label), ["9:19.5"])
        XCTAssertEqual(settings.defaultCropAspect, .custom(width: 9, height: 19.5))

        // Saving the same ratio again does not duplicate it.
        settings.saveCustomCropAspect(width: 9, height: 19.5)
        XCTAssertEqual(settings.customCropAspects.count, 1)

        if let first = settings.customCropAspects.first {
            settings.removeCustomCropAspect(first)
        }
        XCTAssertTrue(settings.customCropAspects.isEmpty)
        XCTAssertEqual(settings.defaultCropAspect, .original)
    }

    // MARK: - helpers

    private func applyingCrop(_ stack: EditStack, _ crop: CropRect) -> EditStack {
        var s = stack
        s.crop = crop
        return s
    }

    private func centreColourOfHalf(_ image: NSImage, top: Bool) throws -> (r: Int, g: Int, b: Int) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { throw XCTSkip("no cgImage") }
        let rep = NSBitmapImageRep(cgImage: cg)
        // NSBitmapImageRep.colorAt uses y=0 at the TOP.
        let y = top ? rep.pixelsHigh / 4 : (rep.pixelsHigh * 3) / 4
        guard let c = rep.colorAt(x: rep.pixelsWide / 2, y: y)?
            .usingColorSpace(.deviceRGB)
        else { throw XCTSkip("no colour") }
        return (Int((c.redComponent * 255).rounded()),
                Int((c.greenComponent * 255).rounded()),
                Int((c.blueComponent * 255).rounded()))
    }
}
