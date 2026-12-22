// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML

/// Tiled 4× neural super-resolution powered by CoreML (4xNomosWebPhoto_RealPLKSR).
/// Used as an opt-in "AI Photo Detail" pass and blended with the MetalFX + CAS baseline.
enum RealPLKSRUpscaler {
    static let scaleFactor = 4
    private static let tileSize = 256
    private static let pad = 16
    private static let stride = tileSize - 2 * pad // 224

    private static let rgbCache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 4
        return c
    }()

    private static let model: MLModel? = {
        let bundles = [Bundle.main] + Bundle.allBundles
        for b in bundles {
            if let url = b.url(forResource: "RealPLKSR4x", withExtension: "mlmodelc") {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = .cpuAndGPU
                if let m = try? MLModel(contentsOf: url, configuration: cfg) {
                    return m
                }
            }
        }
        return nil
    }()

    static var isAvailable: Bool { model != nil }

    static func cacheKey(for image: CIImage, context: CIContext) -> NSString? {
        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        guard inW > 0, inH > 0, inW <= 3072, inH <= 3072 else { return nil }
        let normalized = (src.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))
        let cs = (normalized.colorSpace?.model == .rgb ? normalized.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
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
            data: &inRGBA, width: inW, height: inH,
            bitsPerComponent: 8, bytesPerRow: inBytesPerRow,
            space: cs, bitmapInfo: bitmapInfo
        ) else { return nil }
        inCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: inW, height: inH))
        return "\(inW)x\(inH)-\(sampledHash(inRGBA))" as NSString
    }

    static func hasCached4x(for image: CIImage, context: CIContext) -> Bool {
        guard let key = cacheKey(for: image, context: context) else { return false }
        return rgbCache.object(forKey: key) != nil
    }

    /// Upscales `image` by 4× using overlapping 256×256 -> 1024×1024 tiles while
    /// preserving the original alpha channel. Caches the opaque 4× RGB result so
    /// adjusting the Natural Mix blend slider re-composites without re-running CoreML.
    static func upscale4x(_ image: CIImage, context: CIContext) -> CIImage? {
        guard let model else { return nil }
        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        guard inW > 0, inH > 0, inW <= 3072, inH <= 3072 else { return nil }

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

        let outW = inW * scaleFactor
        let outH = inH * scaleFactor
        let cacheKey = "\(inW)x\(inH)-\(sampledHash(inRGBA))" as NSString
        let rgb4x: CIImage
        if let cached = rgbCache.object(forKey: cacheKey) {
            rgb4x = cached
        } else {
            guard let computed = runTiledModel(
                model: model,
                inRGBA: inRGBA,
                inW: inW,
                inH: inH,
                inBytesPerRow: inBytesPerRow,
                outW: outW,
                outH: outH,
                colorSpace: cs,
                bitmapInfo: bitmapInfo
            ) else { return nil }
            rgbCache.setObject(computed, forKey: cacheKey)
            rgb4x = computed
        }

        // Re-apply Lanczos-upscaled alpha mask from original image.
        let scaleFilter = CIFilter.lanczosScaleTransform()
        scaleFilter.inputImage = normalized.clampedToExtent()
        scaleFilter.scale = Float(scaleFactor)
        scaleFilter.aspectRatio = 1.0
        if let scaledMask = scaleFilter.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH)) {
            let blend = CIFilter.blendWithAlphaMask()
            blend.inputImage = rgb4x
            blend.backgroundImage = CIImage(color: .clear)
                .cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
            blend.maskImage = scaledMask
            if let composed = blend.outputImage {
                return composed.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
            }
        }
        return rgb4x.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
    }

    private static func runTiledModel(
        model: MLModel,
        inRGBA: [UInt8],
        inW: Int,
        inH: Int,
        inBytesPerRow: Int,
        outW: Int,
        outH: Int,
        colorSpace cs: CGColorSpace,
        bitmapInfo: UInt32
    ) -> CIImage? {
        let outBytesPerRow = outW * 4
        var outRGBA = [UInt8](repeating: 255, count: outH * outBytesPerRow)

        guard let inputArray = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: tileSize), NSNumber(value: tileSize)],
            dataType: .float32
        ) else { return nil }

        let planeCount = tileSize * tileSize
        let inFloats = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let u8ToFloatLUT: [Float] = (0..<256).map { Float($0) * (1.0 / 255.0) }

        let outTileSize = tileSize * scaleFactor // 1024
        let outPlane = outTileSize * outTileSize
        let outPad = pad * scaleFactor           // 64

        let success: Bool = inRGBA.withUnsafeBufferPointer { inBuf in
            guard let inBase = inBuf.baseAddress else { return false }
            return u8ToFloatLUT.withUnsafeBufferPointer { lutBuf in
                guard let lut = lutBuf.baseAddress else { return false }
                var y0 = 0
                while y0 < inH {
                    let validH = min(stride, inH - y0)
                    var x0 = 0
                    while x0 < inW {
                        let validW = min(stride, inW - x0)

                        // Fill 3x256x256 CHW planar Float32 patch via LUT + raw pointers.
                        for ty in 0..<tileSize {
                            let sy = max(0, min(inH - 1, y0 - pad + ty))
                            let rowBase = sy * inBytesPerRow
                            let dstRow = ty * tileSize
                            for tx in 0..<tileSize {
                                let sx = max(0, min(inW - 1, x0 - pad + tx))
                                let px = rowBase + sx * 4
                                let d = dstRow + tx
                                inFloats[d]                  = lut[Int(inBase[px])]
                                inFloats[planeCount + d]     = lut[Int(inBase[px + 1])]
                                inFloats[2 * planeCount + d] = lut[Int(inBase[px + 2])]
                            }
                        }

                        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": inputArray]),
                              let result = try? model.prediction(from: provider),
                              let outArray = result.featureValue(for: "output")?.multiArrayValue else {
                            return false
                        }

                        let copyW = validW * scaleFactor
                        let copyH = validH * scaleFactor
                        let dstOriginX = x0 * scaleFactor
                        let dstOriginY = y0 * scaleFactor

                        if outArray.dataType == .float16 {
                            #if arch(arm64)
                            let outPtr = outArray.dataPointer.assumingMemoryBound(to: Float16.self)
                            copyTile(
                                outPtr,
                                to: &outRGBA,
                                outTileSize: outTileSize,
                                outPlane: outPlane,
                                outPad: outPad,
                                copyW: copyW,
                                copyH: copyH,
                                dstOriginX: dstOriginX,
                                dstOriginY: dstOriginY,
                                outBytesPerRow: outBytesPerRow
                            ) { Float($0) }
                            #else
                            let outPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                            copyTile(
                                outPtr,
                                to: &outRGBA,
                                outTileSize: outTileSize,
                                outPlane: outPlane,
                                outPad: outPad,
                                copyW: copyW,
                                copyH: copyH,
                                dstOriginX: dstOriginX,
                                dstOriginY: dstOriginY,
                                outBytesPerRow: outBytesPerRow
                            ) { float16BitsToFloat($0) }
                            #endif
                        } else {
                            let outPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                            copyTile(
                                outPtr,
                                to: &outRGBA,
                                outTileSize: outTileSize,
                                outPlane: outPlane,
                                outPad: outPad,
                                copyW: copyW,
                                copyH: copyH,
                                dstOriginX: dstOriginX,
                                dstOriginY: dstOriginY,
                                outBytesPerRow: outBytesPerRow
                            ) { $0 }
                        }

                        x0 += stride
                    }
                    y0 += stride
                }
                return true
            }
        }
        guard success else { return nil }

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

        return CIImage(cgImage: outCG, options: [.colorSpace: cs])
    }

    private static func copyTile<T>(
        _ outPtr: UnsafePointer<T>,
        to outRGBA: inout [UInt8],
        outTileSize: Int,
        outPlane: Int,
        outPad: Int,
        copyW: Int,
        copyH: Int,
        dstOriginX: Int,
        dstOriginY: Int,
        outBytesPerRow: Int,
        toFloat: (T) -> Float
    ) {
        outRGBA.withUnsafeMutableBufferPointer { outBuf in
            guard let outBase = outBuf.baseAddress else { return }
            for ty in 0..<copyH {
                let sy = outPad + ty
                let srcRow = sy * outTileSize + outPad
                let dstRow = (dstOriginY + ty) * outBytesPerRow + dstOriginX * 4
                for tx in 0..<copyW {
                    let s = srcRow + tx
                    let d = dstRow + tx * 4
                    outBase[d]     = clampByte(toFloat(outPtr[s]))
                    outBase[d + 1] = clampByte(toFloat(outPtr[outPlane + s]))
                    outBase[d + 2] = clampByte(toFloat(outPtr[2 * outPlane + s]))
                    outBase[d + 3] = 255
                }
            }
        }
    }

    private static func sampledHash(_ bytes: [UInt8]) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        let n = bytes.count
        let step = Swift.max(1, n / 4096)
        var i = 0
        while i < n {
            h ^= UInt64(bytes[i])
            h &*= 1099511628211
            i += step
        }
        return h ^ UInt64(n)
    }

    @inline(__always)
    private static func clampByte(_ v: Float) -> UInt8 {
        if v <= 0 { return 0 }
        if v >= 1 { return 255 }
        return UInt8((v * 255.0).rounded())
    }

    #if !arch(arm64)
    /// Decodes an IEEE 754 binary16 bit pattern to Float on architectures without Swift Float16.
    @inline(__always)
    private static func float16BitsToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = UInt32(h & 0x7C00) >> 10
        let frac = UInt32(h & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e: UInt32 = 113
            while (f & 0x0400) == 0 {
                f <<= 1
                e -= 1
            }
            return Float(bitPattern: sign | (e << 23) | ((f & 0x03FF) << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (frac << 13))
        }
        return Float(bitPattern: sign | ((exp + 112) << 23) | (frac << 13))
    }
    #endif
}
