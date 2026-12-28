// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
#if canImport(MetalFX)
import MetalFX
#endif

/// Pure renderer: original NSImage + EditStack -> displayable NSImage.
/// No state besides a shared CIContext. Safe to call on background threads.
public enum ImageRenderer {

    private static let sharedDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private static let sharedCommandQueue: MTLCommandQueue? = sharedDevice?.makeCommandQueue()
    private static let casPipeline: MTLComputePipelineState? = {
        guard let dev = sharedDevice else { return nil }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void casSharpen(texture2d<half, access::sample> inTex [[texture(0)]],
                               texture2d<half, access::write> outTex [[texture(1)]],
                               constant float &sharpness [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
            constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
            float2 p = float2(gid) + 0.5;
            half4 c = inTex.sample(s, p);
            half3 n  = inTex.sample(s, p + float2(0, -1)).rgb;
            half3 s0 = inTex.sample(s, p + float2(0,  1)).rgb;
            half3 w  = inTex.sample(s, p + float2(-1, 0)).rgb;
            half3 e  = inTex.sample(s, p + float2( 1, 0)).rgb;
            half3 minRGB = min(c.rgb, min(min(n, s0), min(w, e)));
            half3 maxRGB = max(c.rgb, max(max(n, s0), max(w, e)));
            half3 invMax = 1.0h / max(maxRGB, half3(1e-5h));
            half3 amp = sqrt(clamp(min(minRGB, 1.0h - maxRGB) * invMax, half3(0.0h), half3(1.0h)));
            half peak = -1.0h / mix(8.0h, 5.0h, half(clamp(sharpness, 0.0, 1.0)));
            half3 weight = amp * peak;
            half3 outRGB = clamp((c.rgb + (n + s0 + w + e) * weight) / (1.0h + 4.0h * weight), half3(0.0h), half3(1.0h));
            outTex.write(half4(outRGB, c.a), gid);
        }
        """
        guard let lib = try? dev.makeLibrary(source: source, options: nil),
              let fn = lib.makeFunction(name: "casSharpen") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    public static let sharedContext: CIContext = {
        // GPU-backed when available.
        if let dev = sharedDevice {
            return CIContext(mtlDevice: dev)
        }
        return CIContext(options: nil)
    }()

    /// Render the original image through the stack and return a new NSImage.
    /// `sourceCI` lets callers avoid re-converting NSImage->CIImage on every render
    /// (slider live preview hammers this path).
    ///
    /// The result is always sized in pixels (1 point = 1 pixel), like the
    /// originals `OpenImage` holds, so the canvas does not jump in size between
    /// a neutral stack and the first edit of a 300 dpi file.
    public static func render(original: NSImage,
                              sourceCI: CIImage? = nil,
                              stack: EditStack) -> NSImage {
        guard !stack.isNeutral else { return original }
        guard let ciIn = sourceCI ?? makeCIImage(from: original) else { return original }
        let ci = pipeline(ciIn, stack: stack)
        guard let cg = makeCGImage(ci, sourceSpace: ciIn.colorSpace) else { return original }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// The whole stack as a Core Image graph, without rendering it.
    /// Order: flip -> rotate -> crop -> adjustments -> subject cutout -> blur
    /// regions -> resize (geometry first so adjustments operate on the
    /// actually-displayed pixels, resize last so it resamples the final result
    /// once). The cutout mask is found on the geometry stage, before
    /// adjustments, so moving a Tune slider never re-runs subject detection.
    public static func pipeline(_ ciIn: CIImage, stack: EditStack) -> CIImage {
        let geo = geometryStage(ciIn, stack: stack)
        var ci = geo

        let adj = stack.adjustments
        if !adj.isNeutral {
            ci = applyAdjustments(adj, to: ci)
        }

        if let cutout = stack.subjectCutout {
            ci = applySubjectCutout(cutout, to: ci, geometry: geo, source: ciIn, stack: stack)
        }

        if !stack.blurRegions.isEmpty {
            ci = applyBlurRegions(stack.blurRegions, to: ci)
        }

        if let spec = stack.resize {
            ci = resize(ci, to: EditGeometry.resizedSize(spec, from: ci.extent.size))
        }
        return ci
    }

    /// Cache key for subject detection: the source image plus everything in
    /// the stack that moves pixels before the cutout step.
    static func subjectKey(source ciIn: CIImage, stack: EditStack) -> (key: String, source: AnyObject) {
        let src: AnyObject = ciIn.cgImage ?? ciIn
        var key = "\(ObjectIdentifier(src).hashValue)|\(Int(ciIn.extent.width))x\(Int(ciIn.extent.height))"
        key += "|\(stack.flipHorizontal ? 1 : 0)\(stack.flipVertical ? 1 : 0)|\(String(format: "%.3f", stack.rotateDegrees))"
        if let c = EditGeometry.effectiveCrop(for: stack, sourceSize: ciIn.extent.size) {
            key += String(format: "|%.5f,%.5f,%.5f,%.5f", c.x, c.y, c.width, c.height)
        }
        return (key, src)
    }

    /// Subject analysis for the geometry stage of `stack` over `ciIn`.
    static func subjectAnalysis(source ciIn: CIImage, stack: EditStack) -> SubjectAnalysis? {
        let k = subjectKey(source: ciIn, stack: stack)
        if let hit = SubjectSegmenter.cachedAnalysis(key: k.key) { return hit }
        return SubjectSegmenter.analysis(for: geometryStage(ciIn, stack: stack), key: k.key, source: k.source)
    }

    private static func applySubjectCutout(_ cutout: SubjectCutout, to image: CIImage,
                                           geometry geo: CIImage, source ciIn: CIImage,
                                           stack: EditStack) -> CIImage {
        let k = subjectKey(source: ciIn, stack: stack)
        guard let analysis = SubjectSegmenter.cachedAnalysis(key: k.key)
                ?? SubjectSegmenter.analysis(for: geo, key: k.key, source: k.source),
              let mask = CutoutCompositor.workMask(analysis: analysis, cutout: cutout) else {
            return image
        }
        return CutoutCompositor.composite(image, mask: mask, cutout: cutout)
    }

    /// Flip -> rotate -> crop, with the result's origin at (0, 0).
    public static func geometryStage(_ ciIn: CIImage, stack: EditStack) -> CIImage {
        var ci = ciIn
        let sourceSize = ciIn.extent.size

        if stack.flipHorizontal {
            ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                   .transformed(by: CGAffineTransform(translationX: ci.extent.width, y: 0))
        }
        if stack.flipVertical {
            ci = ci.transformed(by: CGAffineTransform(scaleX: 1, y: -1))
                   .transformed(by: CGAffineTransform(translationX: 0, y: ci.extent.height))
        }
        if abs(stack.rotateDegrees) > 0.0001 {
            let rad = -CGFloat(stack.rotateDegrees) * .pi / 180.0  // CG is CCW, UI is CW
            let rotated = ci.transformed(by: CGAffineTransform(rotationAngle: rad))
            // Translate back to origin (0,0) for clean extent.
            let dx = -rotated.extent.origin.x
            let dy = -rotated.extent.origin.y
            ci = rotated.transformed(by: CGAffineTransform(translationX: dx, y: dy))
        }
        if let c = EditGeometry.effectiveCrop(for: stack, sourceSize: sourceSize),
           c.width > 0, c.height > 0 {
            // CropRect.y is measured from the TOP of the image: it is produced
            // by CropEditState against the canvas NSView, which is flipped
            // (ImageCanvasView: isFlipped = true). A CIImage built from a
            // CGImage has its origin at the BOTTOM, so y must be flipped here
            // or every off-centre crop keeps the mirrored band.
            //
            // Snap crop bounds to integer pixel coordinates within ci.extent so
            // createCGImage (which expands fractional extents via .integral)
            // never leaves partial-alpha / white fringe pixels along top & right.
            let ext = ci.extent
            let limitW = max(1.0, floor(ext.width + 1e-6))
            let limitH = max(1.0, floor(ext.height + 1e-6))
            let targetW = max(1.0, min(limitW, (c.width * ext.width).rounded()))
            let targetH = max(1.0, min(limitH, (c.height * ext.height).rounded()))
            let dx = max(0.0, min(limitW - targetW, (c.x * ext.width).rounded()))
            let dy = max(0.0, min(limitH - targetH, ((1.0 - c.y - c.height) * ext.height).rounded()))
            let r = CGRect(x: ext.minX + dx, y: ext.minY + dy, width: targetW, height: targetH)
            ci = ci.cropped(to: r)
                   .transformed(by: CGAffineTransform(translationX: -r.origin.x, y: -r.origin.y))
        }
        return ci
    }

    /// Composite Gaussian-blurred regions onto `image` using normalized
    /// top-left coordinates (`BlurRegion`). Clamps before blurring to avoid
    /// darkened edge fringes.
    private static func applyBlurRegions(_ regions: [BlurRegion], to image: CIImage) -> CIImage {
        let ext = image.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 0, h > 0 else { return image }

        let gray = CGColorSpaceCreateDeviceGray()
        var current = image
        for region in regions {
            guard region.width > 0.001, region.height > 0.001 else { continue }
            guard let ctx = CGContext(data: nil,
                                      width: w,
                                      height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: w,
                                      space: gray,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                continue
            }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            // CGContext origin is bottom-left; flip normalized top-left y.
            let rx = CGFloat(region.x) * CGFloat(w)
            let rw = CGFloat(region.width) * CGFloat(w)
            let rh = CGFloat(region.height) * CGFloat(h)
            let ry = (1.0 - CGFloat(region.y) - CGFloat(region.height)) * CGFloat(h)
            let rect = CGRect(x: rx, y: ry, width: rw, height: rh)

            ctx.setFillColor(gray: 1, alpha: 1)
            switch region.shape {
            case .rect:
                let corner = min(rw, rh) * 0.06
                let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            case .ellipse:
                ctx.fillEllipse(in: rect)
            }

            guard let maskCG = ctx.makeImage() else { continue }
            let maskCI = CIImage(cgImage: maskCG)
                .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))

            let blur = CIFilter.gaussianBlur()
            blur.inputImage = current.clampedToExtent()
            blur.radius = Float(max(1.0, region.radius))
            guard let blurred = blur.outputImage?.cropped(to: ext) else { continue }

            let blend = CIFilter.blendWithMask()
            blend.inputImage = blurred
            blend.backgroundImage = current
            blend.maskImage = maskCI
            if let composed = blend.outputImage?.cropped(to: ext) {
                current = composed
            }
        }
        return current
    }

    /// Resample to `target` pixels. When upscaling, uses MetalFX + CAS as the
    /// baseline and optionally blends in RealPLKSR 4× neural detail (`usePhotoDetailAI`)
    /// using `aiUpscaleBlend`.
    static func resize(_ image: CIImage, to target: CGSize) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0,
              abs(src.width - target.width) > 0.5 || abs(src.height - target.height) > 0.5
        else { return image }

        let isUpscale = target.width > src.width + 0.5 || target.height > src.height + 0.5
        if isUpscale {
            let baseline: CIImage
            if let fx = upscaleWithMetalFX(image, to: target) {
                baseline = fx
            } else {
                let lanczos = lanczosResize(image, to: target)
                let sharpen = CIFilter.sharpenLuminance()
                sharpen.inputImage = lanczos
                sharpen.sharpness = 0.35
                baseline = sharpen.outputImage?.cropped(to: CGRect(origin: .zero, size: target)) ?? lanczos
            }

            let useAI = UserDefaults.standard.bool(forKey: "usePhotoDetailAI")
            let engineRaw = UserDefaults.standard.string(forKey: "aiUpscaleEngine") ?? AIUpscaleEngine.localRealPLKSR.rawValue
            let engine = AIUpscaleEngine(rawValue: engineRaw) ?? .localRealPLKSR
            let ai4x: CIImage? = {
                guard useAI else { return nil }
                switch engine {
                case .localRealPLKSR:
                    return RealPLKSRUpscaler.upscale4x(image, context: sharedContext)
                case .colabRealESRGAN:
                    return ColabRealESRGANUpscaler.cached4x(for: image, context: sharedContext)
                }
            }()
            if let ai4x {
                let aiTarget = resampleUpscaled(ai4x, to: target)
                let blend: Float
                switch engine {
                case .localRealPLKSR:
                    let storedBlend = UserDefaults.standard.object(forKey: "aiUpscaleBlend") as? Double ?? 0.75
                    blend = Float(min(max(storedBlend, 0.0), 1.0))
                case .colabRealESRGAN:
                    blend = 0.50
                }
                if blend <= 0.001 {
                    return baseline
                }
                if blend >= 0.999 {
                    return aiTarget
                }
                let dissolve = CIFilter.dissolveTransition()
                dissolve.inputImage = baseline
                dissolve.targetImage = aiTarget
                dissolve.time = blend
                if let blended = dissolve.outputImage?.cropped(to: CGRect(origin: .zero, size: target)) {
                    return blended
                }
                return aiTarget
            }
            return baseline
        }

        return lanczosResize(image, to: target)
    }

    private static func resampleUpscaled(_ image: CIImage, to target: CGSize) -> CIImage {
        let sz = image.extent.size
        if abs(sz.width - target.width) <= 0.5 && abs(sz.height - target.height) <= 0.5 {
            return image
        }
        if target.width > sz.width + 0.5 || target.height > sz.height + 0.5,
           let fx = upscaleWithMetalFX(image, to: target) {
            return fx
        }
        return lanczosResize(image, to: target)
    }

    private static func lanczosResize(_ image: CIImage, to target: CGSize) -> CIImage {
        let src = image.extent
        let sy = target.height / src.height
        let sx = target.width / src.width
        let f = CIFilter.lanczosScaleTransform()
        // Clamp first: without it the kernel samples transparent pixels past
        // the edge and every border comes out darker than the image.
        f.inputImage = image.clampedToExtent()
        f.scale = Float(sy)
        f.aspectRatio = Float(sx / sy)
        guard let out = f.outputImage else { return image }
        return out.cropped(to: CGRect(origin: .zero, size: target))
    }

    private static func upscaleWithMetalFX(_ image: CIImage, to target: CGSize) -> CIImage? {
        #if canImport(MetalFX)
        guard let dev = sharedDevice,
              let queue = sharedCommandQueue,
              MTLFXSpatialScalerDescriptor.supportsDevice(dev) else {
            return nil
        }

        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        let outW = Int(target.width.rounded())
        let outH = Int(target.height.rounded())
        guard inW > 0, inH > 0,
              outW >= inW, outH >= inH,
              outW > inW || outH > inH,
              outW <= 16384, outH <= 16384 else {
            return nil
        }

        let normalized = (src.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))

        let inDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: inW, height: inH, mipmapped: false)
        inDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        inDesc.storageMode = .private

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: outW, height: outH, mipmapped: false)
        outDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        outDesc.storageMode = .private

        guard let inTex = dev.makeTexture(descriptor: inDesc),
              let outTex = dev.makeTexture(descriptor: outDesc),
              let cmd = queue.makeCommandBuffer() else {
            return nil
        }

        let scalerDesc = MTLFXSpatialScalerDescriptor()
        scalerDesc.inputWidth = inW
        scalerDesc.inputHeight = inH
        scalerDesc.outputWidth = outW
        scalerDesc.outputHeight = outH
        scalerDesc.colorTextureFormat = .rgba8Unorm
        scalerDesc.outputTextureFormat = .rgba8Unorm
        scalerDesc.colorProcessingMode = .perceptual
        guard let scaler = scalerDesc.makeSpatialScaler(device: dev) else {
            return nil
        }

        let cs = (normalized.colorSpace?.model == .rgb ? normalized.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let opaqueForFX = normalized
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: CGRect(x: 0, y: 0, width: inW, height: inH))
        sharedContext.render(opaqueForFX, to: inTex, commandBuffer: cmd,
                             bounds: CGRect(x: 0, y: 0, width: inW, height: inH),
                             colorSpace: cs)
        scaler.colorTexture = inTex
        scaler.outputTexture = outTex
        scaler.inputContentWidth = inW
        scaler.inputContentHeight = inH
        scaler.encode(commandBuffer: cmd)

        var finalTex = outTex
        if let casPipe = casPipeline,
           let sharpTex = dev.makeTexture(descriptor: outDesc),
           let enc = cmd.makeComputeCommandEncoder() {
            var sharpness: Float = 0.65
            enc.setComputePipelineState(casPipe)
            enc.setTexture(outTex, index: 0)
            enc.setTexture(sharpTex, index: 1)
            enc.setBytes(&sharpness, length: MemoryLayout<Float>.size, index: 0)
            let tgW = max(1, min(16, casPipe.threadExecutionWidth))
            let tgH = max(1, min(16, casPipe.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
            let grid = MTLSize(width: outW, height: outH, depth: 1)
            enc.dispatchThreads(grid, threadsPerThreadgroup: threadsPerGroup)
            enc.endEncoding()
            finalTex = sharpTex
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }

        guard let rgbUpscaled = CIImage(mtlTexture: finalTex, options: [.colorSpace: cs]) else {
            return nil
        }
        // Preserve original alpha via Lanczos mask because MetalFX writes opaque alpha (1.0).
        let scaledMask = lanczosResize(normalized, to: CGSize(width: outW, height: outH))
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = rgbUpscaled
        blend.backgroundImage = CIImage(color: .clear)
            .cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
        blend.maskImage = scaledMask
        if let composed = blend.outputImage {
            return composed.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
        }
        return rgbUpscaled.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
        #else
        return nil
        #endif
    }

    /// Render `ci` into a CGImage in the source's colour space when that is an
    /// RGB space, else in sRGB.
    ///
    /// Rendering into the SOURCE's space matters: without it createCGImage
    /// falls back to DeviceRGB and a Display P3 or Adobe RGB photo loses its
    /// gamut on the first edit — measured: P3 [254,0,0] came out [233,51,35].
    /// But a grayscale (or CMYK) space cannot back an RGBA8 bitmap: Core Image
    /// returns nil, and the old fallback then handed back the untouched
    /// original, so every edit of a grayscale photo was silently ignored.
    static func makeCGImage(_ ci: CIImage, sourceSpace: CGColorSpace?) -> CGImage? {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let space = (sourceSpace?.model == .rgb) ? sourceSpace! : srgb
        if let cg = sharedContext.createCGImage(ci, from: ci.extent,
                                                format: .RGBA8, colorSpace: space) {
            return cg
        }
        guard space !== srgb else { return nil }
        return sharedContext.createCGImage(ci, from: ci.extent,
                                           format: .RGBA8, colorSpace: srgb)
    }

    /// The image as pixels: an NSImage whose size in points equals its size in
    /// pixels, with EXIF orientation already applied (NSImage does that).
    ///
    /// NSImage sizes a 300 dpi photo in points — 4000 px wide becomes 960 pt —
    /// while everything Photo2Mac renders is sized in pixels. Mixing the two
    /// made the canvas jump on the first edit and the info panel report the
    /// wrong dimensions.
    public static func pixelSized(_ image: NSImage) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return image
        }
        let px = NSSize(width: cg.width, height: cg.height)
        if image.size == px { return image }
        return NSImage(cgImage: cg, size: px)
    }

    /// Apply adjustments to CIImage and return new CIImage.
    /// Exposed for unit tests so they can exercise the pipeline cheaply.
    public static func applyAdjustments(_ a: Adjustments, to image: CIImage) -> CIImage {
        var out = image

        // CIColorControls: brightness [-1,1] additive, contrast [0,inf] mult, saturation [0,2]
        // Map UI's -1...1 to subtle ranges.
        let needsColorControls = a.brightness != 0 || a.contrast != 0 || a.saturation != 0
        if needsColorControls {
            let f = CIFilter.colorControls()
            f.inputImage = out
            f.brightness = Float(a.brightness * 0.5)        // -0.5 ... 0.5
            f.contrast = Float(1.0 + a.contrast * 0.5)      // 0.5 ... 1.5
            f.saturation = Float(1.0 + a.saturation)        // 0 ... 2
            if let o = f.outputImage { out = o }
        }

        if a.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = out
            f.ev = Float(a.exposure)
            if let o = f.outputImage { out = o }
        }

        return out
    }

    /// Convert NSImage to CIImage going through the best CGImage we can produce.
    public static func makeCIImage(from image: NSImage) -> CIImage? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CIImage(cgImage: cg)
        }
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let cg = rep.cgImage {
            return CIImage(cgImage: cg)
        }
        return nil
    }
}
