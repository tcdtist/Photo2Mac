// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum CutoutBrushMode: String, CaseIterable, Identifiable {
    case pick, add, erase
    var id: String { rawValue }
}

enum SubjectStatus: Equatable {
    case idle
    case analyzing
    case ready(count: Int)
    case unavailable
}

/// What the canvas needs to highlight subjects under the pointer.
final class SubjectOverlay {
    let documentID: UUID
    let key: String
    let analysis: SubjectAnalysis
    /// Per subject label: highlight shown for "click to add" / "click to remove".
    let addTints: [Int: NSImage]
    let removeTints: [Int: NSImage]
    let createdAt = Date()

    init(documentID: UUID, key: String, analysis: SubjectAnalysis) {
        self.documentID = documentID
        self.key = key
        self.analysis = analysis
        let size = NSSize(width: analysis.labelWidth, height: analysis.labelHeight)
        addTints = analysis.tintImages(color: .controlAccentColor).mapValues { NSImage(cgImage: $0, size: size) }
        removeTints = analysis.tintImages(color: .systemRed).mapValues { NSImage(cgImage: $0, size: size) }
    }
}

// MARK: - Workspace actions

extension Workspace {

    /// Entering the tool detects subjects for preview without mutating the
    /// edit stack. The cutout only activates when the user explicitly clicks
    /// Remove Background or selects/paints a subject.
    func enterSubjectTool() {
        cutoutMode = .pick
        refreshSubjectAnalysis()
    }

    /// Run (or reuse) subject detection for the selected document so the
    /// canvas can highlight subjects. Cheap when the geometry is unchanged.
    func refreshSubjectAnalysis() {
        guard tool == .subject, let doc = selected, let ci = doc.sourceCIImage else { return }
        let stack = doc.stack
        let key = ImageRenderer.subjectKey(source: ci, stack: stack).key
        if let o = subjectOverlay, o.documentID == doc.id, o.key == key {
            refreshStickerPreview()
            return
        }
        subjectToken &+= 1
        let token = subjectToken
        subjectStatus = .analyzing
        let docID = doc.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let analysis = ImageRenderer.subjectAnalysis(source: ci, stack: stack)
            let overlay = analysis.map { SubjectOverlay(documentID: docID, key: key, analysis: $0) }
            DispatchQueue.main.async {
                guard let self, self.subjectToken == token else { return }
                self.subjectOverlay = overlay
                if let a = analysis {
                    self.subjectStatus = .ready(count: a.instanceCount)
                } else {
                    self.subjectStatus = .unavailable
                }
                self.refreshStickerPreview()
            }
        }
    }

    /// The overlay, only when it matches the selected image as it is now.
    var currentSubjectOverlay: SubjectOverlay? {
        guard let doc = selected, let o = subjectOverlay, o.documentID == doc.id,
              let ci = doc.sourceCIImage,
              o.key == ImageRenderer.subjectKey(source: ci, stack: doc.stack).key else { return nil }
        return o
    }

    /// Subjects currently kept, as Vision labels.
    func selectedSubjectLabels(for doc: OpenImage) -> IndexSet {
        guard let c = doc.stack.subjectCutout, let o = currentSubjectOverlay else { return IndexSet() }
        return o.analysis.instances(for: c)
    }

    func enableCutout() {
        guard let doc = selected else { return }
        if doc.stack.subjectCutout == nil {
            doc.commitChange { doc.stack.subjectCutout = SubjectCutout() }
        }
    }

    func removeCutout() {
        guard let doc = selected, doc.stack.subjectCutout != nil else { return }
        doc.commitChange { doc.stack.subjectCutout = nil }
    }

    /// Click on the canvas: toggle the subject under the pointer. With
    /// `only`, keep just that subject.
    func clickSubject(at p: NormPoint, only: Bool) {
        guard let doc = selected, let o = currentSubjectOverlay else {
            NSSound.beep()
            return
        }
        let a = o.analysis
        let label = a.label(at: p)
        guard label != 0 else {
            NSSound.beep()
            return
        }
        var c = doc.stack.subjectCutout ?? SubjectCutout()
        let current: IndexSet = doc.stack.subjectCutout == nil ? IndexSet() : a.instances(for: c)
        var next: IndexSet
        if only {
            next = IndexSet(integer: label)
        } else if current.contains(label) {
            next = current.subtracting(IndexSet(integer: label))
        } else {
            next = current.union(IndexSet(integer: label))
        }
        if next == a.allInstances {
            c.allSubjects = true
            c.picks = []
        } else {
            let existing = c.allSubjects ? [] : c.picks
            c.allSubjects = false
            c.picks = next.compactMap { l in
                if let keep = existing.first(where: { a.label(at: $0) == l }) { return keep }
                return l == label ? p : a.anchor(for: l)
            }
        }
        doc.commitChange { doc.stack.subjectCutout = c }
    }

    func selectAllSubjects() {
        updateCutout { $0.allSubjects = true; $0.picks = [] }
    }

    func addCutoutStroke(points: [NormPoint], radius: Double, erase: Bool) {
        guard !points.isEmpty else { return }
        updateCutout { $0.strokes.append(CutoutStroke(erase: erase, radius: radius, points: points)) }
    }

    func undoLastCutoutStroke() {
        guard selected?.stack.subjectCutout?.strokes.isEmpty == false else { return }
        updateCutout { $0.strokes.removeLast() }
    }

    func clearCutoutStrokes() {
        guard selected?.stack.subjectCutout?.strokes.isEmpty == false else { return }
        updateCutout { $0.strokes.removeAll() }
    }

    /// One undoable change to the cutout (creating it when needed).
    func updateCutout(_ change: (inout SubjectCutout) -> Void) {
        guard let doc = selected else { return }
        var c = doc.stack.subjectCutout ?? SubjectCutout()
        change(&c)
        doc.commitChange { doc.stack.subjectCutout = c }
    }

    // MARK: Sticker

    /// Re-render the sticker thumbnail (and its drag file) in the background.
    func refreshStickerPreview() {
        guard tool == .subject, let doc = selected, let cutout = doc.stack.subjectCutout else {
            stickerPreview = nil
            stickerFileURL = nil
            lastStickerKey = nil
            return
        }
        let stickerStack = StickerMaker.stickerStack(from: doc.stack)
        let geoKey = doc.sourceCIImage.map { ImageRenderer.subjectKey(source: $0, stack: stickerStack).key } ?? ""
        let key = "\(doc.id.uuidString)|\(geoKey)|\(cutout.stickerSignature)|\(stickerStack.adjustments)|\(stickerStack.resize.map { "\($0.width)x\($0.height)\($0.keepsAspect)" } ?? "")"
        if key == lastStickerKey, stickerPreview != nil { return }
        lastStickerKey = key

        stickerToken &+= 1
        let token = stickerToken
        let base = doc.url.deletingPathExtension().lastPathComponent
        let original = doc.originalImage
        let sourceCI = doc.sourceCIImage
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.stickerToken == token else { return }
            let cg = StickerMaker.render(original: original, sourceCI: sourceCI, stack: stickerStack)
            let url = cg.flatMap { StickerMaker.writeTemporaryPNG($0, baseName: base) }
            DispatchQueue.main.async {
                guard self.stickerToken == token else { return }
                self.stickerPreview = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                self.stickerFileURL = url
            }
        }
    }

    /// Copy the cut-out subject to the clipboard as a transparent PNG sticker.
    func copySticker() {
        guard let doc = selected else { return }
        let original = doc.originalImage
        let sourceCI = doc.sourceCIImage
        let stack = doc.stack
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let cg = StickerMaker.render(original: original, sourceCI: sourceCI, stack: stack)
            DispatchQueue.main.async {
                guard let cg, StickerMaker.copyToPasteboard(cg) else {
                    NSSound.beep()
                    return
                }
                self?.showToast(icon: "checkmark.circle.fill", message: t("Sticker copied — paste it anywhere"))
            }
        }
    }

    /// Save the cutout (with the chosen background) as PNG / WebP / HEIC.
    func saveCutoutAs() {
        guard let doc = selected else { return }
        var stack = doc.stack
        if stack.subjectCutout == nil { stack.subjectCutout = SubjectCutout() }
        let panel = NSSavePanel()
        panel.title = t("Save Cutout")
        panel.nameFieldStringValue = SaveService.suggestedExportURL(
            for: doc.url, stack: stack, extension: "png"
        ).lastPathComponent
        panel.allowedContentTypes = [.png, .webP, .heic]
        panel.directoryURL = doc.url.deletingLastPathComponent()
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.standardizedFileURL == doc.url.standardizedFileURL {
            NSAlert.fail(t("Exportul nu poate inlocui fisierul deschis. Foloseste Salveaza (Cmd+S).")).runModal()
            return
        }
        if let written = SaveService.write(doc: doc, to: url, mode: .flattened, stack: stack,
                                           quality: 1.0, isExport: true) {
            didExportFile(at: written.url)
        }
    }
}

// MARK: - Inspector

struct SubjectInspector: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var doc: OpenImage
    @State private var dragSnapshot: EditStack?

    private static let swatches: [CutoutColor] = [
        .white,
        CutoutColor(r: 0, g: 0, b: 0),
        CutoutColor(r: 0.93, g: 0.93, b: 0.94),
        CutoutColor(r: 0.10, g: 0.45, b: 0.95),
        CutoutColor(r: 0.98, g: 0.82, b: 0.25),
        CutoutColor(r: 0.95, g: 0.45, b: 0.55),
        CutoutColor(r: 0.35, g: 0.78, b: 0.55),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    statusRow
                    if let cutout = doc.stack.subjectCutout {
                        modeSection
                        Divider()
                        backgroundSection(cutout)
                        Divider()
                        edgeSection(cutout)
                        Divider()
                        stickerSection
                    } else {
                        Text(t("Lift the subject from the background, like a sticker. Runs on-device."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            workspace.enableCutout()
                        } label: {
                            Label(t("Remove Background"), systemImage: "person.crop.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                .padding(.trailing, 4)
                .padding(.bottom, 8)
            }
            if doc.stack.subjectCutout != nil {
                Divider()
                footer
            }
        }
        .onAppear { workspace.refreshSubjectAnalysis() }
        .onChange(of: doc.id) { workspace.refreshSubjectAnalysis() }
        .onChange(of: doc.stack) { workspace.refreshSubjectAnalysis() }
    }

    // MARK: Sections

    @ViewBuilder private var statusRow: some View {
        HStack(spacing: 8) {
            switch workspace.subjectStatus {
            case .analyzing, .idle:
                ProgressView().controlSize(.small)
                Text(t("Finding subjects…"))
            case .ready(let count) where count == 0:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(t("No subject found — paint it in with Add"))
            case .ready(let count):
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                Text(t("%d of %d subjects kept", workspace.selectedSubjectLabels(for: doc).count, count))
                    .monospacedDigit()
            case .unavailable:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(t("Subject detection is not available on this Mac"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $workspace.cutoutMode) {
                Label(t("Select"), systemImage: "cursorarrow.rays").tag(CutoutBrushMode.pick)
                Label(t("Add"), systemImage: "paintbrush.pointed").tag(CutoutBrushMode.add)
                Label(t("Erase"), systemImage: "eraser").tag(CutoutBrushMode.erase)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(modeHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if workspace.cutoutMode != .pick {
                sliderRow(t("Brush Size"), value: $workspace.cutoutBrushSize, range: 6...160,
                          display: "\(Int(workspace.cutoutBrushSize.rounded())) pt")
            }

            HStack(spacing: 8) {
                Button(t("All Subjects")) { workspace.selectAllSubjects() }
                    .disabled(doc.stack.subjectCutout?.allSubjects == true)
                Button(t("Undo Stroke")) { workspace.undoLastCutoutStroke() }
                    .disabled(doc.stack.subjectCutout?.strokes.isEmpty != false)
                Button(t("Clear Strokes")) { workspace.clearCutoutStrokes() }
                    .disabled(doc.stack.subjectCutout?.strokes.isEmpty != false)
            }
            .controlSize(.small)
        }
    }

    private var modeHint: String {
        switch workspace.cutoutMode {
        case .pick: return t("Click a subject to keep or drop it. Option-click keeps only that one. Drag a kept subject out as a sticker.")
        case .add: return t("Paint over parts the detection missed.")
        case .erase: return t("Paint over parts that should go.")
        }
    }

    private func backgroundSection(_ cutout: SubjectCutout) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("Background")).font(.caption).foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { cutout.background },
                set: { v in workspace.updateCutout { $0.background = v } })) {
                Text(t("Transparent")).tag(CutoutBackground.transparent)
                Text(t("Color")).tag(CutoutBackground.color)
                Text(t("Blur")).tag(CutoutBackground.blur)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch cutout.background {
            case .transparent:
                if !formatKeepsTransparency {
                    Label(t("%@ has no transparency: Save fills it with white. Use Save Cutout for PNG.",
                            doc.url.pathExtension.uppercased()),
                          systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .color:
                HStack(spacing: 6) {
                    ForEach(Array(Self.swatches.enumerated()), id: \.offset) { _, sw in
                        Button {
                            workspace.updateCutout { $0.color = sw }
                        } label: {
                            Circle()
                                .fill(Color(red: sw.r, green: sw.g, blue: sw.b))
                                .frame(width: 20, height: 20)
                                .overlay(Circle().stroke(cutout.color == sw ? Color.accentColor : Color.primary.opacity(0.25),
                                                         lineWidth: cutout.color == sw ? 2.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                    ColorPicker("", selection: Binding(
                        get: { Color(red: cutout.color.r, green: cutout.color.g, blue: cutout.color.b) },
                        set: { newColor in
                            let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? .white
                            workspace.updateCutout {
                                $0.color = CutoutColor(r: Double(ns.redComponent), g: Double(ns.greenComponent),
                                                       b: Double(ns.blueComponent))
                            }
                        }), supportsOpacity: false)
                    .labelsHidden()
                }
            case .blur:
                sliderRow(t("Blur Strength"), value: liveBinding(\.backgroundBlur, scale: 1000),
                          range: 2...50, display: "\(Int((cutout.backgroundBlur * 1000).rounded()))",
                          tracking: true)
            }
        }
    }

    private func edgeSection(_ cutout: SubjectCutout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sliderRow(t("Soften Edge"), value: liveBinding(\.feather, scale: 1000),
                      range: 0...8, display: "\(Int((cutout.feather * 1000).rounded()))", tracking: true)
            sliderRow(t("Sticker Outline"), value: liveBinding(\.outline, scale: 1000),
                      range: 0...30, display: "\(Int((cutout.outline * 1000).rounded()))", tracking: true)
            Toggle(isOn: Binding(get: { cutout.shadow },
                                 set: { v in workspace.updateCutout { $0.shadow = v } })) {
                Text(t("Drop Shadow")).font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var stickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("Sticker")).font(.caption).foregroundStyle(.secondary)
            ZStack {
                CheckerboardView()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if let img = workspace.stickerPreview {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(8)
                        .onDrag {
                            if let url = workspace.stickerFileURL,
                               let provider = NSItemProvider(contentsOf: url) {
                                return provider
                            }
                            return NSItemProvider()
                        }
                        .help(t("Drag the sticker into Finder, Messages, Figma…"))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 112)
            .frame(maxWidth: .infinity)

            Text(t("Drag the sticker out, or copy it."))
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    workspace.copySticker()
                } label: {
                    Label(t("Copy Sticker"), systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .help(t("Copy Sticker") + " (⇧⌘C)")
                Button {
                    workspace.saveCutoutAs()
                } label: {
                    Label(t("Save Cutout…"), systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(role: .destructive) {
                workspace.removeCutout()
            } label: {
                Text(t("Turn Off")).frame(maxWidth: .infinity)
            }
            Button {
                workspace.applyTool()
            } label: {
                Text(t("Done")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: Helpers

    private var formatKeepsTransparency: Bool {
        !["jpg", "jpeg", "jpe", "bmp"].contains(doc.url.pathExtension.lowercased())
    }

    /// Slider binding that edits the stack live (no history) and records one
    /// undo step when the drag ends (see `tracking`).
    private func liveBinding(_ path: WritableKeyPath<SubjectCutout, Double>, scale: Double) -> Binding<Double> {
        Binding(
            get: { (doc.stack.subjectCutout?[keyPath: path] ?? 0) * scale },
            set: { v in
                guard var c = doc.stack.subjectCutout else { return }
                c[keyPath: path] = v / scale
                doc.stack.subjectCutout = c
            })
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           display: String, tracking: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: display).font(.caption).monospacedDigit()
            }
            Slider(value: value, in: range) { editing in
                guard tracking else { return }
                if editing {
                    dragSnapshot = doc.stack
                } else if let snap = dragSnapshot {
                    dragSnapshot = nil
                    doc.commitSnapshot(snap)
                }
            }
        }
    }
}

/// Light checkerboard that reads as "transparent".
struct CheckerboardView: View {
    var cell: CGFloat = 8
    var body: some View {
        Canvas { ctx, size in
            let cols = Int(ceil(size.width / cell)), rows = Int(ceil(size.height / cell))
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.92)))
            for r in 0..<rows {
                for c in 0..<cols where (r + c) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell)),
                             with: .color(Color(white: 0.80)))
                }
            }
        }
    }
}
