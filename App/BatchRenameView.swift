// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct BatchRenameView: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    @State private var items: [BatchRenameItem] = []
    @State private var rule = BatchRenameRule()
    @State private var lastBatchPairs: [BatchRenameResult.Pair] = []
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isDropTargeted = false

    private static let displayDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private var previewRows: [BatchRenamePreviewRow] {
        BatchRenameService.buildPreview(items: items, rule: rule)
    }

    private var pendingCount: Int {
        previewRows.filter { $0.item.isIncluded && $0.hasChange }.count
    }

    private var allIncluded: Bool {
        !items.isEmpty && items.allSatisfy(\.isIncluded)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            sourceBar
            Divider()

            HSplitView {
                controlsColumn
                    .frame(minWidth: 300, idealWidth: 330, maxWidth: 380)

                previewColumn
                    .frame(minWidth: 420)
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 820, minHeight: 580)
        .onAppear {
            if items.isEmpty {
                preloadInitialItems()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async {
                        appendURLs([url])
                    }
                }
            }
            return true
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.and.list.clipboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(t("Batch Rename"))
                    .font(.headline)
                Text(t("Build your filename pattern by picking presets or clicking blocks to add, reorder, and customize."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var sourceBar: some View {
        HStack(spacing: 8) {
            Button {
                chooseFilesFromFinder()
            } label: {
                Label(t("Choose Files / Folder…"), systemImage: "folder.badge.plus")
            }

            if let doc = workspace.selected {
                Button {
                    let folder = doc.url.deletingLastPathComponent()
                    let siblingURLs = Workspace.images(in: folder)
                    items = BatchRenameService.loadItems(from: siblingURLs)
                    statusMessage = nil
                    errorMessage = nil
                } label: {
                    Label(t("Current Folder"), systemImage: "folder")
                }
                .help(doc.url.deletingLastPathComponent().path)
            }

            if !workspace.documents.isEmpty {
                Button {
                    items = BatchRenameService.loadItems(from: workspace.documents.map(\.url))
                    statusMessage = nil
                    errorMessage = nil
                } label: {
                    Label(t("Open Tabs (%d)", workspace.documents.count), systemImage: "macwindow")
                }
            }

            Spacer()

            if !items.isEmpty {
                Button(t("Clear")) {
                    items.removeAll()
                    statusMessage = nil
                    errorMessage = nil
                }
                .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
    }

    private var controlsColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                presetsSection
                Divider()
                patternBuilderSection
                Divider()
                separatorPicker
                if rule.usesDate {
                    dateControls
                }
                if rule.usesCounter {
                    sequenceOptions
                }
                if rule.usesOriginalName {
                    findReplaceSection
                }
                Divider()
                caseAndSortSection

                if let firstChanged = previewRows.first(where: { $0.item.isIncluded }) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(t("Example"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(firstChanged.proposedName)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.accentColor.opacity(0.10))
                            )
                    }
                }
            }
            .padding(14)
        }
    }

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Popular Presets"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(BatchRenamePreset.allCases) { preset in
                    Button {
                        preset.apply(to: &rule)
                    } label: {
                        Text(preset.label)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var patternBuilderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("Filename Pattern"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !rule.tokens.isEmpty {
                    Button(t("Reset")) {
                        rule.tokens = [
                            BatchRenameToken(kind: .text("")),
                            BatchRenameToken(kind: .date),
                            BatchRenameToken(kind: .counter),
                        ]
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            if rule.tokens.isEmpty {
                Text(t("Click a block below to start building the filename."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(rule.tokens.enumerated()), id: \.element.id) { index, token in
                        tokenRow(index: index, token: token)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(t("Add Block"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 5)], alignment: .leading, spacing: 5) {
                    addTokenButton(title: t("+ Text"), systemImage: "textformat") {
                        rule.tokens.append(BatchRenameToken(kind: .text("")))
                    }
                    addTokenButton(title: t("+ Date"), systemImage: "calendar") {
                        rule.tokens.append(BatchRenameToken(kind: .date))
                    }
                    addTokenButton(title: t("+ Counter"), systemImage: "number") {
                        rule.tokens.append(BatchRenameToken(kind: .counter))
                    }
                    addTokenButton(title: t("+ Original"), systemImage: "doc.text") {
                        rule.tokens.append(BatchRenameToken(kind: .originalName))
                    }
                    addTokenButton(title: t("+ Size"), systemImage: "aspectratio") {
                        rule.tokens.append(BatchRenameToken(kind: .dimensions))
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func addTokenButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func tokenRow(index: Int, token: BatchRenameToken) -> some View {
        HStack(spacing: 6) {
            Image(systemName: token.systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 16)

            switch token.kind {
            case .text(let value):
                TextField(t("e.g. Mai"), text: Binding(
                    get: { value },
                    set: { newValue in
                        if index < rule.tokens.count {
                            rule.tokens[index].kind = .text(newValue)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            case .date:
                Text(token.title)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Text(rule.dateFormat.formatPreview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            case .counter:
                Text(token.title)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Text(String(format: "%0\(max(1, min(6, rule.zeroPadDigits)))d", max(0, rule.startNumber)))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            case .originalName:
                Text(token.title)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Text("photo")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            case .dimensions:
                Text(token.title)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Text("1920x1080")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 2) {
                Button {
                    guard index > 0 else { return }
                    rule.tokens.swapAt(index, index - 1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .disabled(index == 0)

                Button {
                    guard index + 1 < rule.tokens.count else { return }
                    rule.tokens.swapAt(index, index + 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= rule.tokens.count)

                Button {
                    rule.tokens.remove(at: index)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
    }

    private var separatorPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t("Separator"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: $rule.separator) {
                Text("_").tag("_")
                Text("-").tag("-")
                Text(t("Space")).tag(" ")
                Text(t("None")).tag("")
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }
    }

    private var dateControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("Date Source"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $rule.dateSource) {
                    ForEach(BatchDateSource.allCases) { src in
                        Text(src.label).tag(src)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(t("Date Format"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $rule.dateFormat) {
                    ForEach(BatchDateFormat.allCases) { fmt in
                        Text(fmt.label).tag(fmt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
    }

    private var sequenceOptions: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("Start at"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("1", value: $rule.startNumber, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    .monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(t("Digits"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $rule.zeroPadDigits) {
                    Text("1").tag(1)
                    Text("01").tag(2)
                    Text("001").tag(3)
                    Text("0001").tag(4)
                }
                .labelsHidden()
                .frame(width: 78)
            }
        }
    }

    private var findReplaceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Find & Replace (in Original Name)"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(t("Find"), text: $rule.findText)
                    .textFieldStyle(.roundedBorder)
                TextField(t("Replace with"), text: $rule.replaceText)
                    .textFieldStyle(.roundedBorder)
            }
            Toggle(t("Case sensitive"), isOn: $rule.caseSensitive)
                .toggleStyle(.checkbox)
                .font(.caption)
        }
    }

    private var caseAndSortSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("Letter Case"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $rule.filenameCase) {
                        ForEach(BatchFilenameCase.allCases) { c in
                            Text(c.label).tag(c)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(t("Sort Order"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $rule.sortOrder) {
                        ForEach(BatchSortOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }
        }
    }

    private var previewColumn: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle(isOn: Binding(
                    get: { allIncluded },
                    set: { checked in
                        for idx in items.indices {
                            items[idx].isIncluded = checked
                        }
                    }
                )) {
                    Text(t("Files (%d)", items.count))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .disabled(items.isEmpty)

                Spacer()

                Text(t("%d will be renamed", pendingCount))
                    .font(.caption)
                    .foregroundStyle(pendingCount > 0 ? Color.accentColor : Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.4))

            Divider()

            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary)
                    Text(t("Drop images or folders here, or click Choose Files / Folder…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .background(isDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
            } else {
                List {
                    ForEach(previewRows) { row in
                        previewRowView(row)
                    }
                }
                .listStyle(.inset)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
                )
            }
        }
    }

    private func previewRowView(_ row: BatchRenamePreviewRow) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { row.item.isIncluded },
                set: { val in
                    if let idx = items.firstIndex(where: { $0.id == row.item.id }) {
                        items[idx].isIncluded = val
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.item.url.lastPathComponent)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(row.item.isIncluded ? .primary : .secondary)

                if let meta = rowSubtitle(for: row.item) {
                    Text(meta)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.proposedName)
                    .font(.callout.weight(row.hasChange ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(
                        !row.item.isIncluded ? Color.secondary
                        : (row.hasChange ? Color.green : Color.secondary)
                    )

                if let note = row.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private func rowSubtitle(for item: BatchRenameItem) -> String? {
        if let exif = item.exifDate {
            return t("EXIF: %@", Self.displayDateFormatter.string(from: exif))
        }
        if let created = item.createdDate {
            return t("Created: %@", Self.displayDateFormatter.string(from: created))
        }
        if let mod = item.modifiedDate {
            return t("Modified: %@", Self.displayDateFormatter.string(from: mod))
        }
        return nil
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            } else if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            if !lastBatchPairs.isEmpty {
                Button(t("Undo Batch Rename")) {
                    undoLastRename()
                }
                .controlSize(.small)
            }

            Spacer()

            Button(t("Close")) {
                dismiss()
            }

            Button(t("Rename %d File(s)", pendingCount)) {
                runRename()
            }
            .buttonStyle(.borderedProminent)
            .disabled(pendingCount == 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func preloadInitialItems() {
        if let doc = workspace.selected {
            let folder = doc.url.deletingLastPathComponent()
            items = BatchRenameService.loadItems(from: Workspace.images(in: folder))
        } else if !workspace.documents.isEmpty {
            items = BatchRenameService.loadItems(from: workspace.documents.map(\.url))
        }
    }

    private func chooseFilesFromFinder() {
        let panel = NSOpenPanel()
        panel.title = t("Select images or folders to rename")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .tiff, .webP, ImageFormat.avif.utType, .gif, .bmp]
        if let dir = workspace.selected?.url.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        appendURLs(panel.urls)
    }

    private func appendURLs(_ urls: [URL]) {
        items = BatchRenameService.loadItems(from: urls, existing: items)
        statusMessage = nil
        errorMessage = nil
    }

    private func runRename() {
        let rows = previewRows
        let result = BatchRenameService.execute(rows: rows, workspace: workspace)
        lastBatchPairs = result.renamedPairs

        let replacedMap = Dictionary(uniqueKeysWithValues: result.renamedPairs.map {
            ($0.oldURL.standardizedFileURL, $0.newURL.standardizedFileURL)
        })
        items = items.map { item in
            if let newURL = replacedMap[item.url.standardizedFileURL] {
                var updated = BatchRenameService.makeItem(for: newURL)
                updated.isIncluded = item.isIncluded
                return updated
            }
            return item
        }

        if result.failed.isEmpty {
            let msg = t("Renamed %d file(s)", result.renamedPairs.count)
            statusMessage = msg
            errorMessage = nil
            workspace.showToast(icon: "checkmark.circle.fill", message: msg)
        } else {
            statusMessage = nil
            errorMessage = t("Renamed %d, %d failed.", result.renamedPairs.count, result.failed.count)
        }
    }

    private func undoLastRename() {
        let result = BatchRenameService.undo(pairs: lastBatchPairs, workspace: workspace)
        let restoredMap = Dictionary(uniqueKeysWithValues: result.renamedPairs.map {
            ($0.oldURL.standardizedFileURL, $0.newURL.standardizedFileURL)
        })
        items = items.map { item in
            if let restoredURL = restoredMap[item.url.standardizedFileURL] {
                var updated = BatchRenameService.makeItem(for: restoredURL)
                updated.isIncluded = item.isIncluded
                return updated
            }
            return item
        }
        lastBatchPairs = []
        if result.failed.isEmpty {
            let msg = t("Restored %d filename(s)", result.renamedPairs.count)
            statusMessage = msg
            errorMessage = nil
            workspace.showToast(icon: "arrow.uturn.backward.circle.fill", message: msg)
        } else {
            statusMessage = nil
            errorMessage = t("Restored %d, %d failed.", result.renamedPairs.count, result.failed.count)
        }
    }
}

private extension BatchDateFormat {
    var formatPreview: String {
        switch self {
        case .compactDate:          return "20261217"
        case .compactDateTime:      return "20261217_214405"
        case .compactDateTimeShort: return "20261217_2144"
        case .solidDateTime:        return "20261217214405"
        case .dayMonthYear:         return "17122026"
        case .yearMonth:            return "202612"
        case .isoDate:              return "2026-12-17"
        }
    }
}
