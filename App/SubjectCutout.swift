// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import UniformTypeIdentifiers

// MARK: - Model

/// Normalized point (0...1), origin top-left, over the image after flip,
/// rotate and crop — the same space as `BlurRegion`.
public struct NormPoint: Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public enum CutoutBackground: String, Codable, Equatable, CaseIterable, Identifiable {
    case transparent, color, blur
    public var id: String { rawValue }
}

public struct CutoutColor: Codable, Equatable {
    public var r: Double
    public var g: Double
    public var b: Double
    public init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
    public static let white = CutoutColor(r: 1, g: 1, b: 1)
}

/// A manual refinement stroke: paints the subject mask in (add) or out (erase).
public struct CutoutStroke: Codable, Equatable, Identifiable {
    public var id: UUID
    public var erase: Bool
    /// Brush radius as a fraction of the image's long edge.
    public var radius: Double
    public var points: [NormPoint]

    public init(id: UUID = UUID(), erase: Bool, radius: Double, points: [NormPoint]) {
        self.id = id; self.erase = erase; self.radius = radius; self.points = points
    }
}

/// Non-destructive "lift subject" / background removal. Subjects are found
/// on-device by Apple Vision (`VNGenerateForegroundInstanceMaskRequest`), the
/// same engine as "Lift Subject from Background" in Photos.
///
/// Sizes (feather, outline, background blur) are fractions of the image's
/// long edge, so the look survives a later resize.
public struct SubjectCutout: Codable, Equatable {
    /// True: every subject Vision finds. False: only those under `picks`.
    public var allSubjects: Bool = true
    /// One point per chosen subject. Points, not Vision instance indices, so
    /// the choice is stable across Vision versions and re-runs.
    public var picks: [NormPoint] = []
    public var strokes: [CutoutStroke] = []
    public var background: CutoutBackground = .transparent
    public var color: CutoutColor = .white
    public var backgroundBlur: Double = 0.012
    public var feather: Double = 0
    public var outline: Double = 0
    public var shadow: Bool = false

    public init() {}

    /// The result has transparent pixels.
    public var needsAlpha: Bool { background == .transparent }

    private enum CodingKeys: String, CodingKey {
        case allSubjects, picks, strokes, background, color, backgroundBlur, feather, outline, shadow
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allSubjects = try c.decodeIfPresent(Bool.self, forKey: .allSubjects) ?? true
        picks = try c.decodeIfPresent([NormPoint].self, forKey: .picks) ?? []
        strokes = try c.decodeIfPresent([CutoutStroke].self, forKey: .strokes) ?? []
        background = (try? c.decodeIfPresent(CutoutBackground.self, forKey: .background)) ?? .transparent
        color = try c.decodeIfPresent(CutoutColor.self, forKey: .color) ?? .white
        backgroundBlur = try c.decodeIfPresent(Double.self, forKey: .backgroundBlur) ?? 0.012
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0
        outline = try c.decodeIfPresent(Double.self, forKey: .outline) ?? 0
        shadow = try c.decodeIfPresent(Bool.self, forKey: .shadow) ?? false
    }

    /// Identity of the parts that shape the mask (not the look around it).
    var maskSignature: String {
        var s = allSubjects ? "all" : picks.map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: ";")
        s += "|" + strokes.map { st in
            "\(st.erase ? "e" : "a")\(String(format: "%.4f", st.radius)):" +
            st.points.map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: ";")
        }.joined(separator: "/")
        return s
    }

    /// Identity of everything that affects the trimmed sticker (excludes background fill).
    var stickerSignature: String {
        maskSignature + String(format: "|f%.5f|o%.5f|s%d", feather, outline, shadow ? 1 : 0)
    }
}

// MARK: - Vision analysis

/// One Vision run over one geometry state of one image.
final class SubjectAnalysis {
    let key: String
    /// Size of the image Vision saw (downscaled from the geometry stage).
    let workSize: CGSize
    let instanceCount: Int
    /// Low-resolution label map (0 = background, 1...n = subject), top row first.
    let labels: [UInt8]
    let labelWidth: Int
    let labelHeight: Int

    private let observation: VNInstanceMaskObservation?
    private let handler: VNImageRequestHandler
    private let lock = NSLock()
    private var softMaskCache: [IndexSet: CGImage] = [:]

    init(key: String, workSize: CGSize, observation: VNInstanceMaskObservation?, handler: VNImageRequestHandler) {
        self.key = key
        self.workSize = workSize
        self.observation = observation
        self.handler = handler
        if let obs = observation {
            instanceCount = obs.allInstances.count
            let buf = obs.instanceMask
            CVPixelBufferLockBaseAddress(buf, .readOnly)
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            var out = [UInt8](repeating: 0, count: w * h)
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let p = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<h {
                    for x in 0..<w { out[y * w + x] = p[y * bpr + x] }
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, .readOnly)
            labels = out; labelWidth = w; labelHeight = h
        } else {
            instanceCount = 0
            labels = []; labelWidth = 0; labelHeight = 0
        }
    }

    var allInstances: IndexSet { observation?.allInstances ?? IndexSet() }

    /// Subject label under a normalized point, 0 for background. Looks a few
    /// cells around the point so a click on a thin edge still counts.
    func label(at p: NormPoint) -> Int {
        guard labelWidth > 0, labelHeight > 0 else { return 0 }
        let cx = Int((p.x * Double(labelWidth)).rounded(.down))
        let cy = Int((p.y * Double(labelHeight)).rounded(.down))
        func at(_ x: Int, _ y: Int) -> Int {
            guard x >= 0, y >= 0, x < labelWidth, y < labelHeight else { return 0 }
            return Int(labels[y * labelWidth + x])
        }
        let direct = at(cx, cy)
        if direct != 0 { return direct }
        for r in 1...3 {
            for dy in -r...r {
                for dx in -r...r where abs(dx) == r || abs(dy) == r {
                    let v = at(cx + dx, cy + dy)
                    if v != 0 { return v }
                }
            }
        }
        return 0
    }

    /// A point that lies on `label`: the label cell nearest its centroid.
    func anchor(for label: Int) -> NormPoint? {
        guard labelWidth > 0 else { return nil }
        var sx = 0.0, sy = 0.0, n = 0.0
        for y in 0..<labelHeight {
            for x in 0..<labelWidth where Int(labels[y * labelWidth + x]) == label {
                sx += Double(x); sy += Double(y); n += 1
            }
        }
        guard n > 0 else { return nil }
        let mx = sx / n, my = sy / n
        var best: (Int, Int)? = nil
        var bestD = Double.infinity
        for y in 0..<labelHeight {
            for x in 0..<labelWidth where Int(labels[y * labelWidth + x]) == label {
                let d = (Double(x) - mx) * (Double(x) - mx) + (Double(y) - my) * (Double(y) - my)
                if d < bestD { bestD = d; best = (x, y) }
            }
        }
        guard let b = best else { return nil }
        return NormPoint(x: (Double(b.0) + 0.5) / Double(labelWidth),
                         y: (Double(b.1) + 0.5) / Double(labelHeight))
    }

    /// The instance set a cutout selects.
    func instances(for cutout: SubjectCutout) -> IndexSet {
        if cutout.allSubjects { return allInstances }
        var set = IndexSet()
        for p in cutout.picks {
            let l = label(at: p)
            if l != 0 { set.insert(l) }
        }
        return set
    }

    /// Soft (anti-aliased) mask for `instances` at `workSize`, 8-bit gray.
    func softMask(for instances: IndexSet) -> CGImage? {
        guard let obs = observation, !instances.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let cached = softMaskCache[instances] { return cached }
        guard let buf = try? obs.generateScaledMaskForImage(forInstances: instances, from: handler) else {
            return nil
        }
        let ci = CIImage(cvPixelBuffer: buf)
        let gray = CGColorSpaceCreateDeviceGray()
        guard let cg = ImageRenderer.sharedContext.createCGImage(ci, from: ci.extent, format: .L8, colorSpace: gray) else {
            return nil
        }
        if softMaskCache.count > 8 { softMaskCache.removeAll() }
        softMaskCache[instances] = cg
        return cg
    }

    /// Tinted overlay per subject for hover highlighting, at label-map size.
    func tintImages(color: NSColor) -> [Int: CGImage] {
        guard labelWidth > 0, instanceCount > 0 else { return [:] }
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = UInt8(rgb.redComponent * 255), g = UInt8(rgb.greenComponent * 255), b = UInt8(rgb.blueComponent * 255)
        var out: [Int: CGImage] = [:]
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        for label in allInstances {
            var px = [UInt8](repeating: 0, count: labelWidth * labelHeight * 4)
            for i in 0..<(labelWidth * labelHeight) where Int(labels[i]) == label {
                // Premultiplied RGBA at 100% — the canvas sets the opacity.
                px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b; px[i * 4 + 3] = 255
            }
            let data = Data(px) as CFData
            guard let provider = CGDataProvider(data: data),
                  let img = CGImage(width: labelWidth, height: labelHeight,
                                    bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: labelWidth * 4, space: cs,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil,
                                    shouldInterpolate: true, intent: .defaultIntent) else { continue }
            out[label] = img
        }
        return out
    }
}

/// Runs Vision once per (image, geometry) and remembers the result. Renders
/// for every slider tick hit this cache, so Vision only runs again when the
/// image or its geometry changes.
enum SubjectSegmenter {
    /// Long edge of the image handed to Vision. Its masks are upsampled with
    /// soft edges; more pixels only cost memory (the float mask is 4 B/px).
    static let workLongEdge: CGFloat = 2560

    private static let lock = NSLock()
    private static var cache: [(source: AnyObject, analysis: SubjectAnalysis)] = []
    private static let maxEntries = 4

    /// Vision availability on this Mac (Apple Silicon / macOS 14+).
    static var isSupported: Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    static func cachedAnalysis(key: String) -> SubjectAnalysis? {
        lock.lock(); defer { lock.unlock() }
        return cache.first(where: { $0.analysis.key == key })?.analysis
    }

    /// Analyse `geo` (the geometry stage of the pipeline). `source` is the
    /// object whose identity is part of `key`; it is retained with the entry
    /// so its address cannot be reused by another image while cached.
    static func analysis(for geo: CIImage, key: String, source: AnyObject) -> SubjectAnalysis? {
        lock.lock()
        defer { lock.unlock() }
        if let idx = cache.firstIndex(where: { $0.analysis.key == key }) {
            let hit = cache.remove(at: idx)
            cache.append(hit)
            return hit.analysis
        }
        guard let made = compute(geo: geo, key: key) else { return nil }
        cache.append((source, made))
        if cache.count > maxEntries { cache.removeFirst(cache.count - maxEntries) }
        return made
    }

    private static func compute(geo: CIImage, key: String) -> SubjectAnalysis? {
        let ext = geo.extent
        guard ext.width >= 2, ext.height >= 2, ext.width.isFinite, ext.height.isFinite else { return nil }
        let origin = geo.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        let scale = min(1, workLongEdge / max(ext.width, ext.height))
        let workSize = CGSize(width: max(1, (ext.width * scale).rounded()),
                              height: max(1, (ext.height * scale).rounded()))
        var work = origin
        if scale < 1 {
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = origin.clampedToExtent()
            f.scale = Float(workSize.height / ext.height)
            f.aspectRatio = Float((workSize.width / ext.width) / (workSize.height / ext.height))
            work = f.outputImage ?? origin
        }
        work = work.cropped(to: CGRect(origin: .zero, size: workSize))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = ImageRenderer.sharedContext.createCGImage(work, from: CGRect(origin: .zero, size: workSize),
                                                                 format: .RGBA8, colorSpace: srgb) else {
            return nil
        }
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        do {
            try handler.perform([request])
        } catch {
            NSLog("Photo2Mac: subject detection failed: \(error.localizedDescription)")
            return SubjectAnalysis(key: key, workSize: workSize, observation: nil, handler: handler)
        }
        return SubjectAnalysis(key: key, workSize: workSize, observation: request.results?.first, handler: handler)
    }
}

// MARK: - Compositing

enum CutoutCompositor {
    private static let lock = NSLock()
    private static var maskCache: [String: CIImage] = [:]

    /// The final subject mask at `workSize`: Vision's soft mask plus the
    /// user's brush strokes, white = keep. Nil when Vision is unavailable.
    static func workMask(analysis: SubjectAnalysis, cutout: SubjectCutout) -> CIImage? {
        let cacheKey = analysis.key + "#" + cutout.maskSignature
        lock.lock()
        if let hit = maskCache[cacheKey] { lock.unlock(); return hit }
        lock.unlock()

        let w = Int(analysis.workSize.width), h = Int(analysis.workSize.height)
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if let soft = analysis.softMask(for: analysis.instances(for: cutout)) {
            ctx.interpolationQuality = .high
            ctx.draw(soft, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        drawStrokes(cutout.strokes, in: ctx, width: CGFloat(w), height: CGFloat(h))
        guard let cg = ctx.makeImage() else { return nil }
        let mask = CIImage(cgImage: cg)

        lock.lock()
        if maskCache.count > 16 { maskCache.removeAll() }
        maskCache[cacheKey] = mask
        lock.unlock()
        return mask
    }

    static func drawStrokes(_ strokes: [CutoutStroke], in ctx: CGContext, width w: CGFloat, height h: CGFloat) {
        let long = max(w, h)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for stroke in strokes where !stroke.points.isEmpty {
            let radius = max(0.5, CGFloat(stroke.radius) * long)
            ctx.setStrokeColor(gray: stroke.erase ? 0 : 1, alpha: 1)
            ctx.setFillColor(gray: stroke.erase ? 0 : 1, alpha: 1)
            ctx.setLineWidth(radius * 2)
            // CGContext is y-up; NormPoint is y-down.
            let pts = stroke.points.map { CGPoint(x: CGFloat($0.x) * w, y: (1 - CGFloat($0.y)) * h) }
            if pts.count == 1 {
                ctx.fillEllipse(in: CGRect(x: pts[0].x - radius, y: pts[0].y - radius,
                                           width: radius * 2, height: radius * 2))
            } else {
                ctx.beginPath()
                ctx.addLines(between: pts)
                ctx.strokePath()
            }
        }
    }

    /// Composite `image` (adjusted pixels) through `mask` (any size; it is
    /// stretched over `image`). Pure Core Image, no Vision — unit-testable.
    static func composite(_ image: CIImage, mask workMask: CIImage, cutout: SubjectCutout) -> CIImage {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }
        let me = workMask.extent
        guard me.width > 0, me.height > 0 else { return image }
        let long = max(ext.width, ext.height)
        let workLong = max(me.width, me.height)
        let toImage = CGAffineTransform(translationX: -me.minX, y: -me.minY)
            .concatenating(CGAffineTransform(scaleX: ext.width / me.width, y: ext.height / me.height))
            .concatenating(CGAffineTransform(translationX: ext.minX, y: ext.minY))

        func upscale(_ m: CIImage) -> CIImage {
            m.clampedToExtent().transformed(by: toImage).cropped(to: ext)
        }
        // Work-resolution pixels for a fraction of the long edge.
        func workPx(_ fraction: Double) -> CGFloat { CGFloat(fraction) * workLong }

        var mask = workMask
        if cutout.feather > 0.00001 {
            mask = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(workPx(cutout.feather))).cropped(to: me)
        }
        let subjectMask = upscale(mask)

        // Background.
        var result: CIImage
        switch cutout.background {
        case .transparent:
            result = CIImage(color: .clear).cropped(to: ext)
        case .color:
            let c = cutout.color
            result = CIImage(color: CIColor(red: c.r, green: c.g, blue: c.b)).cropped(to: ext)
        case .blur:
            let r = max(1.0, Double(cutout.backgroundBlur) * Double(long))
            result = image.clampedToExtent().applyingGaussianBlur(sigma: r).cropped(to: ext)
        }

        // Sticker outline / shadow are built from a dilated mask.
        // Run dilation at ≤1024 px long edge so thick borders stay fast on GPU.
        let needOutline = workPx(cutout.outline) >= 0.5
        let fxScale = (needOutline || cutout.shadow) ? min(1.0, 1024.0 / workLong) : 1.0
        let fxLong = workLong * fxScale
        let fxExtent = CGRect(x: me.minX * fxScale, y: me.minY * fxScale,
                              width: max(1, (me.width * fxScale).rounded()),
                              height: max(1, (me.height * fxScale).rounded()))
        let fxMask: CIImage = fxScale < 0.999
            ? mask.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: fxScale, y: fxScale))
                .cropped(to: fxExtent)
            : mask
        let fxToImage = CGAffineTransform(translationX: -fxExtent.minX, y: -fxExtent.minY)
            .concatenating(CGAffineTransform(scaleX: ext.width / fxExtent.width, y: ext.height / fxExtent.height))
            .concatenating(CGAffineTransform(translationX: ext.minX, y: ext.minY))
        func upscaleFX(_ m: CIImage) -> CIImage {
            m.clampedToExtent().transformed(by: fxToImage).cropped(to: ext)
        }

        let outlinePx = CGFloat(cutout.outline) * fxLong
        var outlineMask: CIImage? = nil
        if needOutline, outlinePx >= 0.5 {
            let dil = CIFilter.morphologyMaximum()
            dil.inputImage = fxMask.clampedToExtent()
            dil.radius = Float(outlinePx)
            if let d = dil.outputImage {
                outlineMask = d.applyingGaussianBlur(sigma: 0.7).cropped(to: fxExtent)
            }
        }
        if cutout.shadow {
            let base = outlineMask ?? fxMask
            let soft = base.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(2, fxLong * 0.008)))
                .transformed(by: CGAffineTransform(translationX: 0, y: -fxLong * 0.006))
                .cropped(to: fxExtent)
            let shadowMask = upscaleFX(soft)
            let shade = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.45)).cropped(to: ext)
            result = blend(shade, over: result, mask: shadowMask)
        }
        if let om = outlineMask {
            let white = CIImage(color: .white).cropped(to: ext)
            result = blend(white, over: result, mask: upscaleFX(om))
        }
        return blend(image, over: result, mask: subjectMask)
    }

    /// Composite a potentially transparent CGImage onto solid white for formats
    /// without an alpha channel (JPEG, BMP).
    static func flattenOverWhite(_ cg: CGImage) -> CGImage? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        let cs = (cg.colorSpace?.model == .rgb ? cg.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithMask()
        f.inputImage = top
        f.backgroundImage = bottom
        f.maskImage = mask
        return f.outputImage?.cropped(to: bottom.extent) ?? bottom
    }
}

// MARK: - Stickers

enum StickerMaker {
    /// The stack a sticker is rendered from: same subject choice and outline,
    /// always on a transparent background.
    static func stickerStack(from stack: EditStack) -> EditStack {
        var s = stack
        var c = s.subjectCutout ?? SubjectCutout()
        c.background = .transparent
        s.subjectCutout = c
        return s
    }

    /// Render the sticker from a snapshot and trim it to the visible subject plus a margin.
    static func render(original: NSImage, sourceCI: CIImage?, stack: EditStack) -> CGImage? {
        let s = stickerStack(from: stack)
        let img = ImageRenderer.render(original: original, sourceCI: sourceCI, stack: s)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return trimmed(cg)
    }

    /// Render the sticker and trim it to the visible subject plus a margin.
    static func render(doc: OpenImage) -> CGImage? {
        render(original: doc.originalImage, sourceCI: doc.sourceCIImage, stack: doc.stack)
    }

    /// Crop to pixels with visible alpha, keeping a 3% margin. Nil when the
    /// image is fully transparent.
    static func trimmed(_ cg: CGImage) -> CGImage? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            let row = y * w * 4
            for x in 0..<w where data[row + x * 4 + 3] > 8 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let pad = Int(Double(max(maxX - minX, maxY - minY)) * 0.03)
        // Bitmap rows are top-first, matching CGImage.cropping coordinates.
        let r = CGRect(x: max(0, minX - pad), y: max(0, minY - pad),
                       width: min(w, maxX + pad + 1) - max(0, minX - pad),
                       height: min(h, maxY + pad + 1) - max(0, minY - pad))
        return cg.cropping(to: r) ?? cg
    }

    static func pngData(_ cg: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .png, properties: [:])
    }

    /// Put the sticker on the clipboard as PNG (keeps transparency) and TIFF.
    @discardableResult
    static func copyToPasteboard(_ cg: CGImage) -> Bool {
        guard let png = pngData(cg) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.png, .tiff], owner: nil)
        pb.setData(png, forType: .png)
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if let tiff = image.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
        return true
    }

    /// Write the sticker to a temporary PNG for drag-and-drop.
    static func writeTemporaryPNG(_ cg: CGImage, baseName: String) -> URL? {
        guard let png = pngData(cg) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Photo2Mac-Stickers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(baseName)-sticker.png")
        do {
            try png.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
