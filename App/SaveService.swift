// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import AppKit
import UniformTypeIdentifiers

enum SaveService {

    /// Ceiling on the original we are willing to embed in mode C. Above roughly
    /// 64 MB of payload ImageIO writes a file it cannot read back while
    /// reporting success; this stays well clear of that cliff.
    static let maxEmbeddedOriginalBytes = 48 * 1_000_000

    /// Save back to the file the document was opened from (overwrite).
    /// macOS automatically captures a filesystem version via NSFileVersion
    /// so the user can recover the previous content from Finder if needed.
    /// When `autoConvertOnSave` is enabled in the Convert tool, converts and
    /// replaces the original file with `convertFormat`.
    @discardableResult
    static func saveInPlace(doc: OpenImage) -> URL? {
        let settings = AppSettings.shared
        if settings.autoConvertOnSave {
            return convertAndReplace(
                doc: doc,
                to: settings.convertFormat,
                quality: CGFloat(settings.convertQuality))
        }
        if settings.autoConvertLargeLossless,
           settings.saveMode != .sidecar,
           ["png", "tif", "tiff", "bmp"].contains(doc.url.pathExtension.lowercased()),
           !(doc.stack.subjectCutout?.needsAlpha == true && !settings.smartLossyFormat.supportsAlpha) {
            let outSize = EditGeometry.outputSize(for: doc.stack, sourceSize: doc.originalImage.size)
            if Int(outSize.width) * Int(outSize.height) >= 900_000 {
                return convertAndReplace(
                    doc: doc,
                    to: settings.smartLossyFormat,
                    quality: CGFloat(settings.saveQuality))
            }
        }
        // Best-effort version snapshot before overwrite.
        _ = try? NSFileVersion.addOfItem(at: doc.url, withContentsOf: doc.url)
        guard let written = write(doc: doc, to: doc.url, quality: CGFloat(settings.saveQuality)) else { return nil }
        doc.markSaved()
        return written.url
    }

    /// Convert `doc` to `format`, replacing the original file on disk (deletes
    /// the old file when the extension changes) and retargeting the open tab.
    @discardableResult
    static func convertAndReplace(doc: OpenImage,
                                  to format: ImageFormat,
                                  quality: CGFloat = CGFloat(AppSettings.shared.convertQuality)) -> URL? {
        let oldURL = doc.url.standardizedFileURL
        let targetURL = convertedTargetURL(for: oldURL, extension: format.fileExtension)
        if targetURL.standardizedFileURL == oldURL {
            // Avoid redundant lossy re-encoding when the file is already in
            // the target format and has no unsaved edits.
            if !doc.isDirty {
                return oldURL
            }
            _ = try? NSFileVersion.addOfItem(at: oldURL, withContentsOf: oldURL)
            guard let written = write(doc: doc, to: oldURL, quality: quality) else { return nil }
            doc.markSaved()
            return written.url
        }

        let originalCreated = XMPStack.creationDate(of: oldURL)
        let mode: SaveMode = AppSettings.shared.saveMode == .sidecar ? .flattened : AppSettings.shared.saveMode
        guard let written = write(doc: doc, to: targetURL, mode: mode, quality: quality) else { return nil }
        guard FileManager.default.fileExists(atPath: targetURL.path) else { return nil }
        XMPStack.applyCreationDate(originalCreated, to: targetURL)

        try? FileManager.default.removeItem(at: oldURL)
        SidecarStore.clear(for: oldURL)
        AutosaveStore.shared.clear(for: oldURL)
        RecentFiles.shared.remove(oldURL)
        RecentFiles.shared.add(targetURL)
        doc.retarget(to: targetURL, writtenAs: written.mode)
        doc.markSaved()
        return written.url
    }

    /// Convert multiple image files on disk to `format`, replacing each
    /// original file once the new file is written.
    @discardableResult
    static func batchConvert(urls: [URL],
                             to format: ImageFormat,
                             quality: CGFloat = CGFloat(AppSettings.shared.convertQuality),
                             workspace: Workspace? = nil) -> (converted: Int, failed: Int) {
        var converted = 0
        var failed = 0
        for rawURL in urls {
            let oldURL = rawURL.standardizedFileURL
            if let openDoc = workspace?.documents.first(where: { $0.url.standardizedFileURL == oldURL }) {
                if convertAndReplace(doc: openDoc, to: format, quality: quality) != nil {
                    converted += 1
                } else {
                    failed += 1
                }
                continue
            }

            let saved = SavedState.resolve(for: oldURL)
            var stack = EditStack()
            var embeddedOriginal: Data?
            if case .editable(let s, let embedded) = saved {
                stack = s
                embeddedOriginal = embedded
            }
            let targetURL = convertedTargetURL(for: oldURL, extension: format.fileExtension)
            // Skip redundant re-encoding when the file already matches the
            // target format and has no pending non-destructive edits.
            if targetURL.standardizedFileURL == oldURL && stack == EditStack() {
                continue
            }

            guard let img = NSImage(contentsOf: oldURL), img.isValid else {
                failed += 1
                continue
            }
            var sourceImg = img
            var originalData: Data?
            if let embedded = embeddedOriginal, let orig = NSImage(data: embedded) {
                sourceImg = orig
                originalData = embedded
            }

            let originalCreated = XMPStack.creationDate(of: oldURL)
            let tempDoc = OpenImage(url: oldURL, image: sourceImg, originalFileData: originalData)
            tempDoc.applyRestoredStack(stack, asSaved: true)
            let mode: SaveMode = AppSettings.shared.saveMode == .sidecar ? .flattened : AppSettings.shared.saveMode
            guard write(doc: tempDoc, to: targetURL, mode: mode, quality: quality) != nil,
                  FileManager.default.fileExists(atPath: targetURL.path) else {
                failed += 1
                continue
            }
            XMPStack.applyCreationDate(originalCreated, to: targetURL)
            if targetURL.standardizedFileURL != oldURL {
                try? FileManager.default.removeItem(at: oldURL)
                SidecarStore.clear(for: oldURL)
                AutosaveStore.shared.clear(for: oldURL)
                RecentFiles.shared.remove(oldURL)
                RecentFiles.shared.add(targetURL)
            }
            converted += 1
        }
        return (converted, failed)
    }

    static func convertedTargetURL(for sourceURL: URL, extension ext: String) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default

        let direct = dir.appendingPathComponent("\(stem).\(ext)")
        if direct.standardizedFileURL == sourceURL.standardizedFileURL {
            return sourceURL
        }
        if !fm.fileExists(atPath: direct.path) {
            return direct
        }
        let first = dir.appendingPathComponent("\(stem)-converted.\(ext)")
        if !fm.fileExists(atPath: first.path) {
            return first
        }
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(stem)-converted-\(n).\(ext)")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            n += 1
        }
    }

    /// Show NSSavePanel with sensible defaults, then render + write XMP. The
    /// document then belongs to the new file, like Save As anywhere else on
    /// the Mac; use Export for a copy that leaves the document where it is.
    /// Returns the URL that was written, or nil if user cancelled / write failed.
    @discardableResult
    static func saveAs(doc: OpenImage) -> URL? {
        let panel = NSSavePanel()
        panel.title = t("Salveaza imaginea")
        panel.nameFieldLabel = t("Nume fisier:")
        // Default name: <original>-edited.<ext>, JPEG by default.
        let baseName = doc.url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = baseName + "-edited.jpg"
        panel.allowedContentTypes = [.jpeg, .png, .heic, .tiff, ImageFormat.avif.utType, .webP]
        panel.directoryURL = doc.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let outURL = panel.url else { return nil }
        return saveAs(doc: doc, to: outURL)
    }

    /// Save As without the panel (tests, and the panel path above).
    @discardableResult
    static func saveAs(doc: OpenImage, to outURL: URL,
                       mode: SaveMode = AppSettings.shared.saveMode) -> URL? {
        let sameFile = outURL.standardizedFileURL == doc.url.standardizedFileURL
        guard let written = write(doc: doc, to: outURL, mode: mode) else { return nil }
        if !sameFile {
            doc.retarget(to: outURL, writtenAs: written.mode)
            RecentFiles.shared.add(outURL)
        }
        doc.markSaved()
        return written.url
    }

    struct Written {
        let url: URL
        /// The mode the file was actually written in (Save As in sidecar mode
        /// writes a flattened file).
        let mode: SaveMode
    }

    /// Render through the stack and write to `url` with XMP-embedded stack.
    ///
    /// `stack` overrides the document's (Export adds its own scaling);
    /// `isExport` = a copy that leaves the document and its file untouched.
    static func write(doc: OpenImage, to url: URL,
                      mode: SaveMode = AppSettings.shared.saveMode,
                      stack: EditStack? = nil,
                      quality: CGFloat = CGFloat(AppSettings.shared.saveQuality),
                      isExport: Bool = false) -> Written? {
        let stack = stack ?? doc.stack
        let inPlace = url.standardizedFileURL == doc.url.standardizedFileURL

        // Capture the pristine bytes before anything can overwrite them. Doing
        // this lazily at embed time is too late: by then an earlier save may
        // already have replaced the file with the edited image.
        doc.pinOriginalDataIfPristine()

        // Mode B never rewrites the image: the edits go into a sidecar and the
        // original bytes stay exactly as they were.
        //
        // It is only meaningful while the file still IS the original. If an
        // earlier save baked pixels into it, a sidecar holding the full stack
        // would be applied on top of pixels that already contain it — the
        // double-application bug, re-entered through the back door of changing
        // the preference mid-session. In that case fall through and flatten:
        // the promise "never modify the original" is already void for this file.
        if mode == .sidecar, inPlace, !isExport, !doc.fileHasBakedEdits {
            guard SidecarStore.write(stack: stack, for: url) else {
                NSAlert.fail(t("Nu am putut scrie fisierul de editari alaturi de imagine."))
                    .runModal()
                return nil
            }
            return Written(url: url, mode: .sidecar)
        }

        guard let uti = XMPStack.utiType(for: url) else {
            NSAlert.fail(t("Photo2Mac nu poate scrie formatul %@. Foloseste Salveaza ca... si alege JPEG, PNG, HEIC sau TIFF.",
                            url.pathExtension.uppercased()))
                .runModal()
            return nil
        }
        let rendered = ImageRenderer.render(
            original: doc.originalImage,
            sourceCI: doc.sourceCIImage,
            stack: stack)
        guard var cg = rendered.cgImage(
            forProposedRect: nil, context: nil, hints: nil)
        else {
            NSAlert.fail(t("Nu am putut randa imaginea.")).runModal()
            return nil
        }
        // Formats without an alpha channel (JPEG/BMP) drop transparency to black
        // in ImageIO; composite transparent cutouts onto solid white instead.
        let ext = url.pathExtension.lowercased()
        if stack.subjectCutout?.needsAlpha == true,
           ["jpg", "jpeg", "jpe", "bmp"].contains(ext),
           let white = CutoutCompositor.flattenOverWhite(cg) {
            cg = white
        }

        // We are writing real pixels here. In sidecar mode that only happens via
        // Save As (a different URL), and the result is a flattened file — record
        // it as such, not as a sidecar file that has no sidecar. An export is
        // always a plain flattened copy.
        let effectiveMode: SaveMode = (mode == .sidecar || isExport) ? .flattened : mode

        // The file records which mode wrote it so reopening cannot misread it.
        var extraTags: [String: String] = [
            SavedState.modeProperty: effectiveMode.rawValue
        ]
        // The stack is written for provenance in every mode; only mode C marks
        // it as re-applicable, by shipping the original alongside it.
        if effectiveMode == .embeddedOriginal {
            // No pristine copy means we would be embedding the edited image and
            // calling it the original. Refuse rather than lie about it.
            guard let originalBytes = doc.pristineOriginalData() else {
                NSAlert.fail(t("Nu am putut citi imaginea originala pentru a o pastra in fisier."))
                    .runModal()
                return nil
            }
            // Above roughly 64 MB of payload ImageIO reports a successful write
            // and produces a file it cannot read back: every p2m tag returns
            // nil and even NSImage refuses it. Saving in place would replace the
            // user's photo with that. Measured cliff between 64 MB and 131 MB.
            guard originalBytes.count <= maxEmbeddedOriginalBytes else {
                NSAlert.fail(t("Imaginea originala e prea mare (%d MB) ca sa incapa in fisier. Alege alt mod de salvare in Preferinte.",
                                originalBytes.count / 1_000_000))
                    .runModal()
                return nil
            }
            extraTags[SavedState.originalProperty] =
                originalBytes.base64EncodedString()
            extraTags[SavedState.originalTypeProperty] =
                (XMPStack.utiType(for: doc.url) as String?)
                ?? UTType(filenameExtension: doc.url.pathExtension)?.identifier
                ?? ""
            extraTags[SavedState.originalHashProperty] =
                SavedState.sha256Hex(originalBytes)
        }

        let maxBytes = (effectiveMode == .embeddedOriginal || isExport)
            ? 0
            : max(0, AppSettings.shared.maxOutputFileSizeKB) * 1024
        let ok = XMPStack.write(
            stack: stack, image: cg, to: url, utiType: uti,
            sourceURL: doc.url, extraTags: extraTags,
            jpegQuality: quality, maxFileSizeBytes: maxBytes)
        if !ok {
            NSAlert.fail(t("Scrierea fisierului a esuat la %@.", url.lastPathComponent))
                .runModal()
            return nil
        }
        // Verify the write actually round-tripped before declaring success: a
        // file whose marker did not survive would be misread on reopen.
        if XMPStack.readP2MString(SavedState.modeProperty, from: url)
            != effectiveMode.rawValue {
            NSAlert.fail(t("Fisierul a fost scris, dar Photo2Mac nu poate reciti informatiile de editare din el."))
                .runModal()
        }
        if inPlace {
            doc.markFileFlattened()
            // See OpenImage.disableAutosave: a stack autosaved from here on
            // would be relative to an original this file no longer carries.
            if effectiveMode == .flattened { doc.disableAutosave() }
        }
        // A stale sidecar next to a now-flattened file would re-apply the edits.
        SidecarStore.clear(for: url)
        return Written(url: url, mode: effectiveMode)
    }

    // MARK: - Export

    /// Human-readable filename suffix chosen from the edit stack so exported
    /// copies sit cleanly beside the original without overwriting it.
    static func exportSuffix(for stack: EditStack) -> String {
        if stack.subjectCutout != nil { return "-nobg" }
        if !stack.isNeutral { return "-edited" }
        return "-copy"
    }

    /// Collision-free URL beside `sourceURL` using `exportSuffix(for: stack)`
    /// (`photo-nobg.png`, `photo-nobg-2.png`, ...). Never returns `sourceURL`.
    static func suggestedExportURL(for sourceURL: URL,
                                   stack: EditStack,
                                   extension ext: String) -> URL {
        let fm = FileManager.default
        let dir = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let suffix = exportSuffix(for: stack)
        let baseStem = stem.lowercased().hasSuffix(suffix.lowercased()) ? stem : "\(stem)\(suffix)"
        let cleanExt = ext.lowercased()
        let originalStd = sourceURL.standardizedFileURL

        let first = dir.appendingPathComponent("\(baseStem).\(cleanExt)")
        if first.standardizedFileURL != originalStd && !fm.fileExists(atPath: first.path) {
            return first
        }
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(baseStem)-\(n).\(cleanExt)")
            if candidate.standardizedFileURL != originalStd && !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            n += 1
        }
    }

    /// Default format extension for quick export: PNG whenever the cutout
    /// needs transparency, otherwise the user's last export format.
    static func defaultExportSpec(for doc: OpenImage) -> (ext: String, quality: CGFloat) {
        if doc.stack.subjectCutout?.needsAlpha == true {
            return ("png", 1.0)
        }
        let defaults = UserDefaults.standard
        let idx = defaults.object(forKey: ExportAccessory.lastFormatKey) as? Int ?? 0
        let fmt = ExportAccessory.Format(rawValue: idx) ?? .jpeg
        let q = fmt.isLossy
            ? CGFloat(defaults.object(forKey: ExportAccessory.lastQualityKey) as? Double ?? 0.9)
            : 1.0
        return (fmt.type.preferredFilenameExtension ?? "jpg", q)
    }

    /// Suggested filename (with extension) shown in the Export menu & panel.
    static func suggestedExportName(for doc: OpenImage) -> String {
        let spec = defaultExportSpec(for: doc)
        return suggestedExportURL(for: doc.url, stack: doc.stack, extension: spec.ext).lastPathComponent
    }

    /// One-click flattened export directly beside the original file using the
    /// smart suffix (`-nobg` / `-edited` / `-copy`). Keeps the original intact.
    @discardableResult
    static func quickExport(doc: OpenImage, workspace: Workspace? = nil) -> URL? {
        let spec = defaultExportSpec(for: doc)
        let outURL = suggestedExportURL(for: doc.url, stack: doc.stack, extension: spec.ext)
        guard let written = write(doc: doc, to: outURL, mode: .flattened,
                                  stack: doc.stack, quality: spec.quality,
                                  isExport: true) else {
            return nil
        }
        if let workspace {
            workspace.didExportFile(at: written.url)
        }
        return written.url
    }

    /// A flattened copy in the format, quality and size chosen in the panel.
    /// The document keeps its file, its edits and its unsaved state.
    @discardableResult
    static func export(doc: OpenImage, workspace: Workspace? = nil) -> URL? {
        let panel = NSSavePanel()
        panel.title = t("Exporta imaginea")
        panel.nameFieldLabel = t("Nume fisier:")
        panel.prompt = t("Exporta")
        let accessory = ExportAccessory(sourceURL: doc.url, stack: doc.stack, panel: panel)
        panel.accessoryView = accessory.accessoryView
        panel.isExtensionHidden = false
        panel.directoryURL = doc.url.deletingLastPathComponent()
        accessory.applyFormat()
        guard panel.runModal() == .OK, let outURL = panel.url else { return nil }
        if outURL.standardizedFileURL == doc.url.standardizedFileURL {
            NSAlert.fail(t("Exportul nu poate inlocui fisierul deschis. Foloseste Salveaza (Cmd+S)."))
                .runModal()
            return nil
        }
        let stack = exportStack(for: doc, longEdge: accessory.longEdge)
        guard let written = write(doc: doc, to: outURL, mode: .flattened, stack: stack,
                                  quality: accessory.quality, isExport: true) else {
            return nil
        }
        if let workspace {
            workspace.didExportFile(at: written.url)
        }
        return written.url
    }

    /// The document's stack, scaled down so the long side is at most
    /// `longEdge` pixels. Never scales up.
    static func exportStack(for doc: OpenImage, longEdge: Int?) -> EditStack {
        var stack = doc.stack
        guard let longEdge, longEdge > 0 else { return stack }
        let out = EditGeometry.outputSize(for: stack, sourceSize: doc.originalImage.size)
        let long = max(out.width, out.height)
        guard long > CGFloat(longEdge) else { return stack }
        let k = CGFloat(longEdge) / long
        stack.resize = ResizeSpec(width: max(1, Int((out.width * k).rounded())),
                                  height: max(1, Int((out.height * k).rounded())),
                                  keepsAspect: false)
        return stack
    }
}

/// Format, quality and size controls under the export panel.
private final class ExportAccessory: NSObject {
    enum Format: Int, CaseIterable {
        case jpeg, png, heic, tiff, avif, webp
        var type: UTType {
            switch self {
            case .jpeg: return .jpeg
            case .png:  return .png
            case .heic: return .heic
            case .tiff: return .tiff
            case .avif: return ImageFormat.avif.utType
            case .webp: return .webP
            }
        }
        var label: String {
            switch self {
            case .jpeg: return "JPEG"
            case .png:  return "PNG"
            case .heic: return "HEIC"
            case .tiff: return "TIFF"
            case .avif: return "AVIF"
            case .webp: return "WebP"
            }
        }
        var isLossy: Bool { self != .png && self != .tiff }
    }

    let view: NSView
    private weak var panel: NSSavePanel?
    private let sourceURL: URL
    private let stack: EditStack
    private let formatPopup = NSPopUpButton()
    private let qualitySlider = NSSlider(value: 0.9, minValue: 0.3, maxValue: 1.0,
                                         target: nil, action: nil)
    private let qualityLabel = NSTextField(labelWithString: "")
    private let sizeCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let sizeField = NSTextField(string: "2048")

    fileprivate static let lastFormatKey = "exportFormat"
    fileprivate static let lastQualityKey = "exportQuality"

    init(sourceURL: URL, stack: EditStack, panel: NSSavePanel) {
        self.sourceURL = sourceURL
        self.stack = stack
        self.panel = panel
        let defaults = UserDefaults.standard
        let grid = NSGridView(numberOfColumns: 3, rows: 0)
        view = grid
        super.init()

        for f in Format.allCases { formatPopup.addItem(withTitle: f.label) }
        // Preserve transparency automatically by defaulting to PNG for transparent cutouts
        // without overwriting the user's saved default format for regular photos.
        if stack.subjectCutout?.needsAlpha == true {
            formatPopup.selectItem(at: Format.png.rawValue)
        } else {
            formatPopup.selectItem(at: defaults.object(forKey: Self.lastFormatKey) as? Int ?? 0)
        }
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)

        qualitySlider.doubleValue = defaults.object(forKey: Self.lastQualityKey) as? Double ?? 0.9
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged)
        qualitySlider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        qualityLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)

        sizeCheck.title = t("Latura lunga maxima")
        sizeCheck.target = self
        sizeCheck.action = #selector(sizeToggled)
        let fmt = NumberFormatter()
        fmt.allowsFloats = false
        fmt.minimum = 16
        fmt.maximum = 100_000
        sizeField.formatter = fmt
        sizeField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        sizeField.isEnabled = false

        grid.addRow(with: [NSTextField(labelWithString: t("Format:")), formatPopup, NSGridCell.emptyContentView])
        grid.addRow(with: [NSTextField(labelWithString: t("Calitate:")), qualitySlider, qualityLabel])
        grid.addRow(with: [NSGridCell.emptyContentView, sizeCheck,
                           NSStackView(views: [sizeField, NSTextField(labelWithString: "px")])])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
        ])
        container.frame = NSRect(x: 0, y: 0, width: 420, height: 110)
        viewHolder = container
        qualityChanged()
    }

    /// NSGridView sized by Auto Layout inside a plain container, which is
    /// what the panel gets.
    private var viewHolder: NSView?
    var accessoryView: NSView { viewHolder ?? view }

    private var format: Format { Format(rawValue: formatPopup.indexOfSelectedItem) ?? .jpeg }

    var quality: CGFloat { format.isLossy ? CGFloat(qualitySlider.doubleValue) : 1.0 }

    var longEdge: Int? {
        guard sizeCheck.state == .on else { return nil }
        let v = sizeField.integerValue
        return v > 0 ? v : nil
    }

    func applyFormat() {
        let ext = format.type.preferredFilenameExtension ?? "jpg"
        panel?.allowedContentTypes = [format.type]
        panel?.nameFieldStringValue = SaveService.suggestedExportURL(
            for: sourceURL, stack: stack, extension: ext
        ).lastPathComponent
        qualitySlider.isEnabled = format.isLossy
        qualityLabel.textColor = format.isLossy ? .labelColor : .disabledControlTextColor
    }

    @objc private func formatChanged() {
        UserDefaults.standard.set(formatPopup.indexOfSelectedItem, forKey: Self.lastFormatKey)
        // Keep whatever name the user typed, change only the extension.
        if let current = panel?.nameFieldStringValue, !current.isEmpty {
            let stem = (current as NSString).deletingPathExtension
            panel?.allowedContentTypes = [format.type]
            panel?.nameFieldStringValue = stem + "." + (format.type.preferredFilenameExtension ?? "jpg")
            qualitySlider.isEnabled = format.isLossy
            qualityLabel.textColor = format.isLossy ? .labelColor : .disabledControlTextColor
        } else {
            applyFormat()
        }
    }

    @objc private func qualityChanged() {
        UserDefaults.standard.set(qualitySlider.doubleValue, forKey: Self.lastQualityKey)
        qualityLabel.stringValue = "\(Int((qualitySlider.doubleValue * 100).rounded()))%"
    }

    @objc private func sizeToggled() {
        sizeField.isEnabled = sizeCheck.state == .on
    }
}

extension NSAlert {
    static func fail(_ message: String) -> NSAlert {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Eroare la salvare"
        a.informativeText = message
        a.addButton(withTitle: "OK")
        return a
    }
}
