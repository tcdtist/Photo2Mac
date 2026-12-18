// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import libwebp

/// Serialize / deserialize the EditStack to an image file's XMP metadata.
/// Saved files thus carry the recipe; reopening them in Photo2Mac restores
/// the editable stack. Other apps still see the rendered pixels.
enum XMPStack {

    /// Our custom XMP namespace. Choose something that's unlikely to collide
    /// with established schemas like dc:, xmp:, crs: (Camera Raw), etc.
    static let namespace = "http://ns.photo2mac.cremenescu.ro/1.0/"
    static let prefix = "p2m"
    static let propertyName = "editStack"
    static var path: CFString { "\(prefix):\(propertyName)" as CFString }

    // Standard XMP namespaces used by all the well-known viewers — adding
    // these makes Photo2Mac's edits visible to Preview, Metapho, Bridge, etc.
    static let xmpNS = "http://ns.adobe.com/xap/1.0/"
    static let xmpPrefix = "xmp"
    static let tiffNS = "http://ns.adobe.com/tiff/1.0/"
    static let tiffPrefix = "tiff"
    static let dcNS = "http://purl.org/dc/elements/1.1/"
    static let dcPrefix = "dc"

    /// Read the EditStack from XMP if present, else nil.
    static func read(from url: URL) -> EditStack? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let tag = CGImageMetadataCopyTagWithPath(md, nil, path),
              let value = CGImageMetadataTagCopyValue(tag) else {
            return nil
        }
        // Value is typed as CFString -> NSString.
        let str: String?
        if let s = value as? String {
            str = s
        } else if let s = value as? NSString {
            str = s as String
        } else {
            str = nil
        }
        guard let json = str, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(EditStack.self, from: data)
    }

    /// Write `image` (rendered pixels) + EditStack JSON in XMP to `url`,
    /// using `utiType` as the destination format (JPEG/PNG/HEIC/TIFF).
    ///
    /// `sourceURL` is the file the pixels came from. Its EXIF / GPS / IPTC and
    /// any pre-existing XMP are carried across, because a photo editor that
    /// silently drops the camera, lens, capture date and GPS on every save is
    /// destroying data the user cannot get back.
    ///
    /// `extraTags` lets callers add p2m properties (save mode, embedded
    /// original) without this function knowing about them.
    ///
    /// Returns true on success.
    @discardableResult
    static func write(stack: EditStack,
                      image: CGImage,
                      to url: URL,
                      utiType: CFString,
                      sourceURL: URL? = nil,
                      extraTags: [String: String] = [:],
                      jpegQuality: CGFloat = 0.92,
                      maxFileSizeBytes: Int = 0) -> Bool {
        guard let data = try? JSONEncoder().encode(stack),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }

        // Read EVERYTHING from the source before opening the destination: when
        // saving in place the two are the same file, and reading it after
        // ImageIO has taken it for writing is asking for trouble.
        let inPlace = sourceURL.map { $0.standardizedFileURL == url.standardizedFileURL } ?? false
        let preservedCreationDate = inPlace ? sourceURL.flatMap { creationDate(of: $0) } : nil
        //
        // The metadata object is built FRESH and the source's foreign XMP is
        // copied onto it tag by tag. Handing ImageIO a
        // CGImageMetadataCreateMutableCopy of the source instead looks tidier
        // and works the first time, but on the SECOND write of the same file it
        // silently drops some of the custom properties while keeping others —
        // measured: p2m:saveMode and p2m:editStack vanished while
        // p2m:originalImage and p2m:originalType survived, even though all four
        // were present in the object handed to CGImageDestination. That is what
        // made a file lose its edit stack on the second Cmd+S.
        let md = CGImageMetadataCreateMutable()
        copyForeignXMP(from: sourceURL, into: md)
        var options = sourceProperties(sourceURL)
        options[kCGImageDestinationLossyCompressionQuality] = jpegQuality

        // p2m: our custom edit-stack JSON (for re-edit roundtrip).
        CGImageMetadataRegisterNamespaceForPrefix(
            md, namespace as CFString, prefix as CFString, nil)
        guard let stackTag = CGImageMetadataTagCreate(
            namespace as CFString,
            prefix as CFString,
            propertyName as CFString,
            .string,
            json as CFTypeRef
        ) else { return false }
        guard CGImageMetadataSetTagWithPath(md, nil, path, stackTag) else {
            return false
        }
        for (name, value) in extraTags {
            setP2MTag(md, name: name, value: value)
        }

        // Standard tags that make Photo2Mac edits visible to ordinary viewers.
        writeStandardDescription(md: md, stack: stack)

        if (utiType as String) == UTType.webP.identifier {
            let ok = writeWebP(image: image, metadata: md, to: url, quality: jpegQuality, maxFileSizeBytes: maxFileSizeBytes)
            if ok { applyCreationDate(preservedCreationDate, to: url) }
            return ok
        }

        if maxFileSizeBytes > 0 && isLossyUTI(utiType) {
            let ok = writeImageIOWithSizeCap(
                image: image,
                metadata: md,
                utiType: utiType,
                baseOptions: options,
                initialQuality: jpegQuality,
                maxFileSizeBytes: maxFileSizeBytes,
                to: url
            )
            if ok { applyCreationDate(preservedCreationDate, to: url) }
            return ok
        }

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, utiType, 1, nil
        ) else { return false }
        CGImageDestinationAddImageAndMetadata(dest, image, md, options as CFDictionary)
        let ok = CGImageDestinationFinalize(dest)
        if ok { applyCreationDate(preservedCreationDate, to: url) }
        return ok
    }

    private static func isLossyUTI(_ utiType: CFString) -> Bool {
        let s = utiType as String
        return s == UTType.jpeg.identifier
            || s == UTType.heic.identifier
            || s == UTType.heif.identifier
            || s == UTType.webP.identifier
            || s == "public.avif"
    }

    private static func encodeImageIOData(image: CGImage,
                                          metadata md: CGMutableImageMetadata,
                                          utiType: CFString,
                                          options: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, utiType, 1, nil) else { return nil }
        CGImageDestinationAddImageAndMetadata(dest, image, md, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func writeImageIOWithSizeCap(image: CGImage,
                                               metadata md: CGMutableImageMetadata,
                                               utiType: CFString,
                                               baseOptions: [CFString: Any],
                                               initialQuality: CGFloat,
                                               maxFileSizeBytes: Int,
                                               to url: URL) -> Bool {
        guard let data = encodeWithSizeCap(initialQuality: initialQuality, maxFileSizeBytes: maxFileSizeBytes, encode: { q in
            var opts = baseOptions
            opts[kCGImageDestinationLossyCompressionQuality] = q
            return encodeImageIOData(image: image, metadata: md, utiType: utiType, options: opts)
        }) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    private static func encodeWithSizeCap(initialQuality: CGFloat,
                                          maxFileSizeBytes: Int,
                                          encode: (CGFloat) -> Data?) -> Data? {
        let startQ = min(max(initialQuality, 0.3), 1.0)
        guard let initialData = encode(startQ) else { return nil }
        if maxFileSizeBytes <= 0 || initialData.count <= maxFileSizeBytes {
            return initialData
        }

        let minQ: CGFloat = 0.40
        guard startQ > minQ else { return initialData }
        guard let floorData = encode(minQ) else { return initialData }
        if floorData.count >= maxFileSizeBytes {
            return floorData
        }

        var low = minQ
        var high = startQ
        var bestUnderCap = floorData
        for _ in 0..<5 {
            let mid = (low + high) / 2.0
            guard let candidate = encode(mid) else { break }
            if candidate.count <= maxFileSizeBytes {
                bestUnderCap = candidate
                low = mid
            } else {
                high = mid
            }
        }
        return bestUnderCap
    }

    static func creationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
    }

    static func applyCreationDate(_ date: Date?, to url: URL) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: url.path)
    }

    private static func writeWebP(image: CGImage,
                                  metadata md: CGMutableImageMetadata,
                                  to url: URL,
                                  quality: CGFloat,
                                  maxFileSizeBytes: Int = 0) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return false }

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // CGContext draws premultiplied RGBA; WebPEncodeRGBA expects unpremultiplied RGBA.
        var idx = 0
        while idx < rgba.count {
            let a = Int(rgba[idx + 3])
            if a > 0 && a < 255 {
                rgba[idx]     = UInt8(min(255, Int(rgba[idx])     * 255 / a))
                rgba[idx + 1] = UInt8(min(255, Int(rgba[idx + 1]) * 255 / a))
                rgba[idx + 2] = UInt8(min(255, Int(rgba[idx + 2]) * 255 / a))
            }
            idx += 4
        }

        let xmpData = CGImageMetadataCreateXMPData(md, nil) as Data?
        guard let data = encodeWithSizeCap(initialQuality: quality, maxFileSizeBytes: maxFileSizeBytes, encode: { q in
            encodeWebPData(rgba: rgba, width: width, height: height, bytesPerRow: bytesPerRow, quality: q, xmpData: xmpData)
        }) else {
            return false
        }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    private static func encodeWebPData(rgba: [UInt8],
                                       width: Int,
                                       height: Int,
                                       bytesPerRow: Int,
                                       quality: CGFloat,
                                       xmpData: Data?) -> Data? {
        var encodedPtr: UnsafeMutablePointer<UInt8>?
        let encodedSize: Int = rgba.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            if quality >= 0.999 {
                return WebPEncodeLosslessRGBA(base, Int32(width), Int32(height), Int32(bytesPerRow), &encodedPtr)
            } else {
                let q = Float(max(10, min(100, quality * 100)))
                return WebPEncodeRGBA(base, Int32(width), Int32(height), Int32(bytesPerRow), q, &encodedPtr)
            }
        }
        guard encodedSize > 0, let encodedPtr else { return nil }
        defer { WebPFree(encodedPtr) }

        var rawWebP = WebPData(bytes: encodedPtr, size: encodedSize)
        if let xmpData,
           let mux = WebPMuxCreate(&rawWebP, 0) {
            defer { WebPMuxDelete(mux) }
            let setOK = xmpData.withUnsafeBytes { buf -> WebPMuxError in
                guard let base = buf.bindMemory(to: UInt8.self).baseAddress else {
                    return WEBP_MUX_INVALID_ARGUMENT
                }
                var chunk = WebPData(bytes: base, size: buf.count)
                let fourCC: [CChar] = [0x58, 0x4D, 0x50, 0x20, 0] // "XMP "
                return WebPMuxSetChunk(mux, fourCC, &chunk, 1)
            }
            if setOK == WEBP_MUX_OK {
                var assembled = WebPData()
                if WebPMuxAssemble(mux, &assembled) == WEBP_MUX_OK,
                   let bytes = assembled.bytes {
                    let finalData = Data(bytes: bytes, count: assembled.size)
                    WebPDataClear(&assembled)
                    return finalData
                }
            }
        }

        return Data(bytes: encodedPtr, count: encodedSize)
    }

    /// Namespaces we do NOT copy from the source:
    /// - `p2m` is ours and is rewritten from scratch on every save;
    /// - `exif` / `tiff` are re-derived by ImageIO from the destination
    ///   properties, which carry the real EXIF/TIFF segments;
    /// - `iio` is ImageIO's own bookkeeping.
    private static let nonPortablePrefixes: Set<String> = [prefix, "exif", "tiff", "iio"]

    /// Copy the source's third-party XMP (dc, xmpRights, photoshop, Lightroom,
    /// Capture One, ...) onto a fresh metadata object, so editing a photo in
    /// Photo2Mac does not throw away metadata another tool wrote.
    private static func copyForeignXMP(from sourceURL: URL?,
                                        into md: CGMutableImageMetadata) {
        guard let sourceURL,
              let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let existing = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let tags = CGImageMetadataCopyTags(existing) as? [CGImageMetadataTag]
        else { return }

        for tag in tags {
            guard let pfx = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String?,
                  let ns = CGImageMetadataTagCopyNamespace(tag) as String?,
                  !nonPortablePrefixes.contains(pfx)
            else { continue }
            CGImageMetadataRegisterNamespaceForPrefix(
                md, ns as CFString, pfx as CFString, nil)
            CGImageMetadataSetTagWithPath(
                md, nil, "\(pfx):\(name)" as CFString, tag)
        }
    }

    /// The source file's properties (EXIF / GPS / TIFF / IPTC), cleaned of the
    /// entries that describe the OLD pixels. Geometry is baked into the image
    /// we are about to write, so:
    /// - orientation is reset to 1 (the pixels are already upright), and
    /// - the stored pixel dimensions are dropped so ImageIO writes the real ones.
    private static func sourceProperties(_ sourceURL: URL?) -> [CFString: Any] {
        guard let sourceURL,
              let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              var props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil)
                as? [CFString: Any]
        else { return [:] }

        props.removeValue(forKey: kCGImagePropertyPixelWidth)
        props.removeValue(forKey: kCGImagePropertyPixelHeight)
        props[kCGImagePropertyOrientation] = 1

        // Do NOT forward IPTC. ImageIO keeps IPTC and XMP in sync, so handing it
        // an {IPTC} dictionary alongside a CGImageMetadata makes it REBUILD the
        // XMP packet from the properties — silently dropping every namespace it
        // does not know, p2m included. The symptom is brutal and easy to miss:
        // the FIRST save of a file is fine, and the second one loses the edit
        // stack and the save-mode marker, because the first save is what created
        // the IPTC block (from dc:description). The IPTC content we care about
        // is already in `md`, which is a copy of the source's own XMP.
        props.removeValue(forKey: kCGImagePropertyIPTCDictionary)
        props.removeValue(forKey: "{Photoshop}" as CFString)

        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension)
            props[kCGImagePropertyExifDictionary] = exif
        }
        return props
    }

    @discardableResult
    private static func setP2MTag(_ md: CGMutableImageMetadata,
                                    name: String, value: String) -> Bool {
        guard let tag = CGImageMetadataTagCreate(
            namespace as CFString, prefix as CFString, name as CFString,
            .string, value as CFTypeRef
        ) else { return false }
        return CGImageMetadataSetTagWithPath(
            md, nil, "\(prefix):\(name)" as CFString, tag)
    }

    /// Everything Photo2Mac stores in a file, from ONE metadata parse.
    /// Opening a mode-C file used to parse its XMP three times, and that XMP
    /// carries a whole second image.
    struct P2MRecord {
        var stack: EditStack?
        var strings: [String: String] = [:]
    }

    static func readRecord(from url: URL) -> P2MRecord {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let tags = CGImageMetadataCopyTags(md) as? [CGImageMetadataTag]
        else { return P2MRecord() }
        var record = P2MRecord()
        for tag in tags {
            guard (CGImageMetadataTagCopyNamespace(tag) as String?) == namespace,
                  let name = CGImageMetadataTagCopyName(tag) as String?,
                  let value = CGImageMetadataTagCopyValue(tag)
            else { continue }
            let str = (value as? String) ?? ((value as? NSString) as String?)
            guard let str else { continue }
            if name == propertyName {
                record.stack = str.data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode(EditStack.self, from: $0) }
            } else {
                record.strings[name] = str
            }
        }
        return record
    }

    /// Read a p2m string property, or nil.
    static func readP2MString(_ name: String, from url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let tag = CGImageMetadataCopyTagWithPath(
                md, nil, "\(prefix):\(name)" as CFString),
              let value = CGImageMetadataTagCopyValue(tag)
        else { return nil }
        if let s = value as? String { return s }
        if let s = value as? NSString { return s as String }
        return nil
    }

    /// Register xmp/tiff/dc tags so generic viewers (Preview, Metapho, Bridge)
    /// can see that the file was processed by Photo2Mac and which edits were
    /// applied, in plain text.
    private static func writeStandardDescription(md: CGMutableImageMetadata,
                                                  stack: EditStack) {
        CGImageMetadataRegisterNamespaceForPrefix(
            md, xmpNS as CFString, xmpPrefix as CFString, nil)
        CGImageMetadataRegisterNamespaceForPrefix(
            md, dcNS as CFString, dcPrefix as CFString, nil)

        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "?"
        let creatorTool = "Photo2Mac \(appVersion)"
        let description = humanDescription(of: stack, creator: creatorTool)

        // dc:description only. Writing tiff:ImageDescription as well looks
        // harmless, but in a PNG ImageIO merges the two into one text chunk and
        // in doing so drops some of our own properties — measured: with both
        // present and five p2m tags, p2m:originalSHA256 never reached the file.
        // Viewers read the description from dc:description anyway.
        setStringTag(md, ns: xmpNS, prefix: xmpPrefix,
                     name: "CreatorTool", value: creatorTool)
        setStringTag(md, ns: dcNS, prefix: dcPrefix,
                     name: "description", value: description)
    }

    @discardableResult
    private static func setStringTag(_ md: CGMutableImageMetadata,
                                       ns: String,
                                       prefix: String,
                                       name: String,
                                       value: String) -> Bool {
        guard let tag = CGImageMetadataTagCreate(
            ns as CFString,
            prefix as CFString,
            name as CFString,
            .string,
            value as CFTypeRef
        ) else { return false }
        let path = "\(prefix):\(name)" as CFString
        return CGImageMetadataSetTagWithPath(md, nil, path, tag)
    }

    /// One-line human-readable summary of the edits applied. Always English —
    /// this lives in the file metadata and is read by tools / people anywhere,
    /// so we keep it locale-independent regardless of the app's UI language.
    private static func humanDescription(of s: EditStack, creator: String) -> String {
        if s.isNeutral {
            return "\(creator) — no edits"
        }
        var parts: [String] = []
        if abs(s.rotateDegrees) > 0.0001 {
            parts.append(String(format: "rotate %.2f°", s.rotateDegrees))
        }
        if s.flipHorizontal { parts.append("flip horizontal") }
        if s.flipVertical { parts.append("flip vertical") }
        if let c = s.crop {
            parts.append(String(format: "crop %d%%×%d%% at (%d%%, %d%%)",
                                 Int(c.width * 100), Int(c.height * 100),
                                 Int(c.x * 100), Int(c.y * 100)))
        }
        let adj = s.adjustments
        if adj.brightness != 0 {
            parts.append(String(format: "brightness %+d", Int((adj.brightness * 100).rounded())))
        }
        if adj.contrast != 0 {
            parts.append(String(format: "contrast %+d", Int((adj.contrast * 100).rounded())))
        }
        if adj.saturation != 0 {
            parts.append(String(format: "saturation %+d", Int((adj.saturation * 100).rounded())))
        }
        if adj.exposure != 0 {
            parts.append(String(format: "exposure %+.2f EV", adj.exposure))
        }
        if let r = s.resize {
            parts.append(r.keepsAspect
                         ? "resize to fit \(r.width)×\(r.height) px"
                         : "resize to \(r.width)×\(r.height) px")
        }
        return "\(creator) — " + parts.joined(separator: ", ")
    }

    /// Destination UTI for a file URL, or nil when we cannot write that format.
    ///
    /// This used to fall through to JPEG for anything unrecognised, which meant
    /// saving in place over a `.webp` wrote JPEG bytes under the `.webp`
    /// extension — silently, because CGImageDestination happily accepts the
    /// mismatch. Returning nil lets callers refuse and offer Save As instead.
    static func utiType(for url: URL) -> CFString? {
        let ext = url.pathExtension.lowercased()
        let candidate: String?
        switch ext {
        case "jpg", "jpeg": candidate = UTType.jpeg.identifier
        case "png":         candidate = UTType.png.identifier
        case "heic":        candidate = UTType.heic.identifier
        case "heif":        candidate = UTType.heif.identifier
        case "tif", "tiff": candidate = UTType.tiff.identifier
        case "avif":        candidate = "public.avif"
        case "gif":         candidate = UTType.gif.identifier
        case "bmp":         candidate = UTType.bmp.identifier
        case "webp":        return UTType.webP.identifier as CFString
        default:            candidate = nil
        }
        guard let candidate else { return nil }
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return writable.contains(candidate) ? (candidate as CFString) : nil
    }
}
