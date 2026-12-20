// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import Foundation
import CoreGraphics
import AppKit
import CoreImage

struct CustomAspectPreset: Codable, Hashable, Identifiable {
    let width: Double
    let height: Double

    var id: String { storageKey }

    var label: String {
        "\(CropAspect.formatDimension(width)):\(CropAspect.formatDimension(height))"
    }

    var storageKey: String {
        "custom:\(CropAspect.formatDimension(width)):\(CropAspect.formatDimension(height))"
    }

    var cropAspect: CropAspect {
        .custom(width: width, height: height)
    }
}

enum CropAspect: Hashable, Identifiable {
    // Order matters: this is the order shown in the picker.
    case original, square, fourThree, threeFour, threeTwo, twoThree
    case sixteenNine, nineSixteen, nineNineteen
    case custom(width: Double, height: Double)
    case free

    static let builtInCases: [CropAspect] = [
        .original, .square, .fourThree, .threeFour, .threeTwo, .twoThree,
        .sixteenNine, .nineSixteen, .nineNineteen, .free
    ]

    var id: String { storageKey }

    var storageKey: String {
        switch self {
        case .original: return "original"
        case .square: return "square"
        case .fourThree: return "fourThree"
        case .threeFour: return "threeFour"
        case .threeTwo: return "threeTwo"
        case .twoThree: return "twoThree"
        case .sixteenNine: return "sixteenNine"
        case .nineSixteen: return "nineSixteen"
        case .nineNineteen: return "nineNineteen"
        case .custom(let w, let h):
            return "custom:\(Self.formatDimension(w)):\(Self.formatDimension(h))"
        case .free: return "free"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "original": self = .original
        case "square": self = .square
        case "fourThree": self = .fourThree
        case "threeFour": self = .threeFour
        case "threeTwo": self = .threeTwo
        case "twoThree": self = .twoThree
        case "sixteenNine": self = .sixteenNine
        case "nineSixteen": self = .nineSixteen
        case "nineNineteen": self = .nineNineteen
        case "free": self = .free
        default:
            let parts = storageKey.split(separator: ":")
            guard parts.count == 3, parts[0] == "custom",
                  let w = Double(parts[1]), let h = Double(parts[2]),
                  w > 0, h > 0, w.isFinite, h.isFinite else {
                return nil
            }
            self = .fromDimensions(width: w, height: h) ?? .custom(width: w, height: h)
        }
    }

    static func formatDimension(_ value: Double) -> String {
        let rounded = (value * 1000).rounded() / 1000
        if abs(rounded.rounded() - rounded) < 0.0001 {
            return String(Int(rounded.rounded()))
        }
        var s = String(format: "%.3f", rounded)
        while s.contains(".") && (s.hasSuffix("0") || s.hasSuffix(".")) {
            s.removeLast()
        }
        return s
    }

    /// Returns a built-in case when dimensions match one exactly, or `.custom`.
    static func fromDimensions(width: Double, height: Double) -> CropAspect? {
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        let w = (width * 1000).rounded() / 1000
        let h = (height * 1000).rounded() / 1000
        let key = "\(formatDimension(w)):\(formatDimension(h))"
        switch key {
        case "1:1": return .square
        case "4:3": return .fourThree
        case "3:4": return .threeFour
        case "3:2": return .threeTwo
        case "2:3": return .twoThree
        case "16:9": return .sixteenNine
        case "9:16": return .nineSixteen
        case "9:19": return .nineNineteen
        default: return .custom(width: w, height: h)
        }
    }

    /// Width / height dimension pair for numeric presets and custom ratios.
    var dimensions: (width: Double, height: Double)? {
        switch self {
        case .original, .free: return nil
        case .square: return (1, 1)
        case .fourThree: return (4, 3)
        case .threeFour: return (3, 4)
        case .threeTwo: return (3, 2)
        case .twoThree: return (2, 3)
        case .sixteenNine: return (16, 9)
        case .nineSixteen: return (9, 16)
        case .nineNineteen: return (9, 19)
        case .custom(let w, let h): return (w, h)
        }
    }

    var label: String {
        switch self {
        case .free: return t("Liber")
        case .original: return t("Original")
        case .square: return "1:1"
        case .fourThree: return "4:3"
        case .threeFour: return "3:4"
        case .threeTwo: return "3:2"
        case .twoThree: return "2:3"
        case .sixteenNine: return "16:9"
        case .nineSixteen: return "9:16"
        case .nineNineteen: return "9:19"
        case .custom(let w, let h):
            return "\(Self.formatDimension(w)):\(Self.formatDimension(h))"
        }
    }

    /// Returns the width / height ratio. nil if free.
    /// .original is resolved at the call site (uses the image's own ratio).
    func ratio(imageSize: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .threeFour: return 3.0 / 4.0
        case .threeTwo: return 3.0 / 2.0
        case .twoThree: return 2.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        case .nineSixteen: return 9.0 / 16.0
        case .nineNineteen: return 9.0 / 19.0
        case .custom(let w, let h): return (w > 0 && h > 0) ? CGFloat(w / h) : nil
        }
    }
}

/// Live state of the crop tool while user is dragging handles.
/// `rect` is in IMAGE PIXEL coordinates of the IMAGE SHOWN WHILE EDITING —
/// which has flip + rotate + adjustments applied (so cropping happens on what
/// the user sees after orientation changes), but neither the crop nor the
/// final resize.
///
/// The document's stack is NOT touched while the tool is open: it keeps its
/// current crop until Apply, so saving or autosaving mid-crop writes the crop
/// the user already has instead of silently dropping it.
final class CropEditState: ObservableObject {
    @Published var rect: CGRect
    private var suppressApplyAspect = false
    @Published var aspect: CropAspect = .original {
        didSet {
            if !suppressApplyAspect && aspect != oldValue {
                applyAspect()
            }
        }
    }

    /// Assign `aspect` without modifying `rect` (used when reopening Crop on
    /// an image that already has a crop).
    func setAspectWithoutResizing(_ newAspect: CropAspect) {
        suppressApplyAspect = true
        aspect = newAspect
        suppressApplyAspect = false
    }

    /// Infer the closest matching aspect preset for `rect` so dragging a
    /// handle preserves the existing crop ratio instead of snapping to `.original`.
    func inferredAspect(preferred: CropAspect?) -> CropAspect {
        guard rect.height > 0, rect.width > 0 else { return preferred ?? .original }
        let currentRatio = rect.width / rect.height
        let tolerance: CGFloat = 0.02

        func matches(_ candidate: CropAspect) -> Bool {
            guard let r = candidate.ratio(imageSize: imageSize), r > 0 else { return false }
            return abs(currentRatio - r) / r <= tolerance
        }

        if let preferred, preferred != .free, preferred != .original, matches(preferred) {
            return preferred
        }
        let standard: [CropAspect] = [
            .nineNineteen, .nineSixteen, .twoThree, .threeFour, .square,
            .fourThree, .threeTwo, .sixteenNine
        ]
        if let found = standard.first(where: matches) {
            return found
        }
        for preset in AppSettings.shared.customCropAspects {
            let custom = CropAspect.custom(width: preset.width, height: preset.height)
            if matches(custom) { return custom }
        }
        if matches(.original) {
            return .original
        }
        return .free
    }
    /// The crop in effect when the tool was opened, as it maps onto the
    /// current rotation; nil when the image was not cropped.
    let initialCrop: CropRect?
    /// Size of the image shown while editing (post-rotate / post-flip).
    let imageSize: CGSize
    /// Image to display behind the crop overlay.
    let preCropImage: NSImage

    init(preCropImage: NSImage, initialCrop: CropRect?) {
        let size = preCropImage.size
        self.preCropImage = preCropImage
        self.imageSize = size
        self.initialCrop = initialCrop
        if let c = initialCrop {
            self.rect = CGRect(x: c.x * size.width,
                               y: c.y * size.height,
                               width: c.width * size.width,
                               height: c.height * size.height)
        } else {
            self.rect = CGRect(origin: .zero, size: size)
        }
    }

    /// Render what the crop tool shows for `stack`. Slow for large photos;
    /// call it off the main thread.
    static func make(stack: EditStack, original: NSImage, sourceCI: CIImage?) -> CropEditState {
        var without = stack
        without.crop = nil
        without.resize = nil
        let pre = ImageRenderer.render(original: original, sourceCI: sourceCI, stack: without)
        let initial = EditGeometry.effectiveCrop(for: stack, sourceSize: original.size)
        return CropEditState(preCropImage: pre, initialCrop: initial)
    }

    /// True when the rect covers the whole image, i.e. applying it means
    /// "no crop".
    var coversWholeImage: Bool {
        let n = normalized
        return abs(n.x) < 0.001 && abs(n.y) < 0.001
            && abs(n.width - 1) < 0.001 && abs(n.height - 1) < 0.001
    }

    /// Whether the rect differs from the crop the tool was opened with.
    var hasChanges: Bool {
        let n = normalized
        let base = initialCrop ?? CropRect(x: 0, y: 0, width: 1, height: 1)
        let eps = 0.001
        return abs(n.x - base.x) > eps || abs(n.y - base.y) > eps
            || abs(n.width - base.width) > eps || abs(n.height - base.height) > eps
    }

    /// Normalized to image (0...1).
    var normalized: CropRect {
        CropRect(x: rect.minX / imageSize.width,
                 y: rect.minY / imageSize.height,
                 width: rect.width / imageSize.width,
                 height: rect.height / imageSize.height)
    }

    /// Adjust current rect to match new aspect (called when user changes the
    /// picker selection). Keep the rect centered on its current center.
    private func applyAspect() {
        guard let r = aspect.ratio(imageSize: imageSize), r > 0 else { return }
        let cx = rect.midX
        let cy = rect.midY
        // Start from current size, pick the dimension that lets us stay inside
        // the image bounds.
        var w = rect.width
        var h = w / r
        if h > rect.height {
            h = rect.height
            w = h * r
        }
        // Clamp to image bounds.
        let maxW = min(imageSize.width, w)
        let maxH = min(imageSize.height, h)
        if maxW / r <= maxH {
            w = maxW
            h = w / r
        } else {
            h = maxH
            w = h * r
        }
        var newRect = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        // Shift inside image bounds if needed.
        if newRect.minX < 0 { newRect.origin.x = 0 }
        if newRect.minY < 0 { newRect.origin.y = 0 }
        if newRect.maxX > imageSize.width { newRect.origin.x = imageSize.width - newRect.width }
        if newRect.maxY > imageSize.height { newRect.origin.y = imageSize.height - newRect.height }
        rect = newRect
    }
}

enum CropHandle {
    case topLeft, topMid, topRight
    case midLeft,           midRight
    case bottomLeft, bottomMid, bottomRight
    case interior

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomLeft, .bottomRight: return true
        default: return false
        }
    }
}
