// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML

/// Tiled 2× neural super-resolution powered by CoreML (SPAN 2xNomosUni_span_multijpg_ldl).
/// Preserves natural skin/facial details and Depth-of-Field without GAN hallucinations.
enum SpanUpscaler {
    private static let tileSize = 256
    private static let pad = 16
    private static let stride = tileSize - 2 * pad // 224

    private static let model: MLModel? = {
        let bundles = [Bundle.main] + Bundle.allBundles
        for b in bundles {
            if let url = b.url(forResource: "SPAN2x", withExtension: "mlmodelc") {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = .all
                if let m = try? MLModel(contentsOf: url, configuration: cfg) {
                    return m
                }
            }
        }
        return nil
    }()

    static var isAvailable: Bool { model != nil }

    /// Upscales `image` by exactly 2× using overlapping 256×256 tiles while
    /// preserving the original alpha channel. Returns nil if the model is
    /// unavailable or image dimensions exceed safe bounds.
    static func upscale2x(_ image: CIImage, context: CIContext) -> CIImage? {
        guard let model else { return nil }
        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        guard inW > 0, inH > 0, inW <= 4096, inH <= 4096 else { return nil }

        let normalized = (src.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))

        let cs = (normalized.colorSpace?.model == .rgb ? normalized.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!

        // Render unpremultiplied opaque RGB into RGBA8 buffer (top-down row order).
        let opaque = normalized
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: CGRect(x: 0, y: 0, width: inW, height: inH))
        guard let srcCG = context.createCGImage(
            opaque,
            from: CGRect(x: 0, y: 0, width: inW, height: inH),
            format: .RGBA8,
            colorSpace: cs
        ) else { return nil }

        let inBytesPerRow = inW * 4
        var inRGBA = [UInt8](repeating: 0, count: inH * inBytesPerRow)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let inCtx = CGContext(
            data: &inRGBA,
            width: inW,
            height: inH,
            bitsPerComponent: 8,
            bytesPerRow: inBytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        inCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: inW, height: inH))

        let outW = inW * 2
        let outH = inH * 2
        let outBytesPerRow = outW * 4
        var outRGBA = [UInt8](repeating: 255, count: outH * outBytesPerRow)

        guard let inputArray = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: tileSize), NSNumber(value: tileSize)],
            dataType: .float32
        ) else { return nil }

        let planeCount = tileSize * tileSize
        let inFloats = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let inv255: Float = 1.0 / 255.0

        var y0 = 0
        while y0 < inH {
            let validH = min(stride, inH - y0)
            var x0 = 0
            while x0 < inW {
                let validW = min(stride, inW - x0)

                // Fill 3x256x256 CHW planar Float32 patch with edge-clamped padding.
                for ty in 0..<tileSize {
                    let sy = max(0, min(inH - 1, y0 - pad + ty))
                    let rowBase = sy * inBytesPerRow
                    let dstRow = ty * tileSize
                    for tx in 0..<tileSize {
                        let sx = max(0, min(inW - 1, x0 - pad + tx))
                        let px = rowBase + sx * 4
                        let d = dstRow + tx
                        inFloats[d]                  = Float(inRGBA[px])     * inv255
                        inFloats[planeCount + d]     = Float(inRGBA[px + 1]) * inv255
                        inFloats[2 * planeCount + d] = Float(inRGBA[px + 2]) * inv255
                    }
                }

                guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": inputArray]),
                      let result = try? model.prediction(from: provider),
                      let outArray = result.featureValue(for: "output")?.multiArrayValue else {
                    return nil
                }

                let outTileSize = tileSize * 2 // 512
                let outPlane = outTileSize * outTileSize
                let outPad = pad * 2           // 32
                let copyW = validW * 2
                let copyH = validH * 2
                let dstOriginX = x0 * 2
                let dstOriginY = y0 * 2

                if outArray.dataType == .float16 {
                    #if arch(arm64)
                    let outPtr = outArray.dataPointer.assumingMemoryBound(to: Float16.self)
                    for ty in 0..<copyH {
                        let sy = outPad + ty
                        let srcRow = sy * outTileSize + outPad
                        let dstRow = (dstOriginY + ty) * outBytesPerRow + dstOriginX * 4
                        for tx in 0..<copyW {
                            let s = srcRow + tx
                            let d = dstRow + tx * 4
                            outRGBA[d]     = clampByte(Float(outPtr[s]))
                            outRGBA[d + 1] = clampByte(Float(outPtr[outPlane + s]))
                            outRGBA[d + 2] = clampByte(Float(outPtr[2 * outPlane + s]))
                            outRGBA[d + 3] = 255
                        }
                    }
                    #else
                    return nil
                    #endif
                } else {
                    let outPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                    for ty in 0..<copyH {
                        let sy = outPad + ty
                        let srcRow = sy * outTileSize + outPad
                        let dstRow = (dstOriginY + ty) * outBytesPerRow + dstOriginX * 4
                        for tx in 0..<copyW {
                            let s = srcRow + tx
                            let d = dstRow + tx * 4
                            outRGBA[d]     = clampByte(outPtr[s])
                            outRGBA[d + 1] = clampByte(outPtr[outPlane + s])
                            outRGBA[d + 2] = clampByte(outPtr[2 * outPlane + s])
                            outRGBA[d + 3] = 255
                        }
                    }
                }

                x0 += stride
            }
            y0 += stride
        }

        guard let outProvider = CGDataProvider(data: Data(outRGBA) as CFData),
              let outCG = CGImage(
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: outBytesPerRow,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: outProvider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else { return nil }

        let rgb2x = CIImage(cgImage: outCG, options: [.colorSpace: cs])
        // Re-apply Lanczos-upscaled alpha mask from original image.
        let scaleFilter = CIFilter.lanczosScaleTransform()
        scaleFilter.inputImage = normalized.clampedToExtent()
        scaleFilter.scale = 2.0
        scaleFilter.aspectRatio = 1.0
        if let scaledMask = scaleFilter.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH)) {
            let blend = CIFilter.blendWithAlphaMask()
            blend.inputImage = rgb2x
            blend.backgroundImage = CIImage(color: .clear)
                .cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
            blend.maskImage = scaledMask
            if let composed = blend.outputImage {
                return composed.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
            }
        }
        return rgb2x.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
    }

    @inline(__always)
    private static func clampByte(_ v: Float) -> UInt8 {
        if v <= 0 { return 0 }
        if v >= 1 { return 255 }
        return UInt8((v * 255.0).rounded())
    }
}
