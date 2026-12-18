// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import Foundation
import ImageIO

enum BatchRenameTokenKind: Equatable, Hashable {
    case text(String)
    case date
    case originalName
    case counter
    case dimensions
}

struct BatchRenameToken: Identifiable, Equatable {
    let id: UUID
    var kind: BatchRenameTokenKind

    init(id: UUID = UUID(), kind: BatchRenameTokenKind) {
        self.id = id
        self.kind = kind
    }

    var title: String {
        switch kind {
        case .text:         return t("Text")
        case .date:         return t("Date")
        case .originalName: return t("Original Name")
        case .counter:      return t("Counter")
        case .dimensions:   return t("Dimensions")
        }
    }

    var systemImage: String {
        switch kind {
        case .text:         return "textformat"
        case .date:         return "calendar"
        case .originalName: return "doc.text"
        case .counter:      return "number"
        case .dimensions:   return "aspectratio"
        }
    }
}

enum BatchDateSource: String, CaseIterable, Identifiable {
    case autoExifOrCreated
    case exifOriginal
    case fileCreated
    case fileModified

    var id: String { rawValue }

    var label: String {
        switch self {
        case .autoExifOrCreated: return t("Auto (EXIF → File Created)")
        case .exifOriginal:      return t("EXIF Date Taken")
        case .fileCreated:       return t("File Creation Date")
        case .fileModified:      return t("File Modified Date")
        }
    }
}

enum BatchDateFormat: String, CaseIterable, Identifiable {
    case compactDate          // 20261217
    case compactDateTime      // 20261217_214405
    case compactDateTimeShort // 20261217_2144
    case solidDateTime        // 20261217214405
    case dayMonthYear         // 17122026
    case yearMonth            // 202612
    case isoDate              // 2026-12-17

    var id: String { rawValue }

    var formatString: String {
        switch self {
        case .compactDate:          return "yyyyMMdd"
        case .compactDateTime:      return "yyyyMMdd_HHmmss"
        case .compactDateTimeShort: return "yyyyMMdd_HHmm"
        case .solidDateTime:        return "yyyyMMddHHmmss"
        case .dayMonthYear:         return "ddMMyyyy"
        case .yearMonth:            return "yyyyMM"
        case .isoDate:              return "yyyy-MM-dd"
        }
    }

    var label: String {
        switch self {
        case .compactDate:          return "20261217 (YYYYMMDD)"
        case .compactDateTime:      return "20261217_214405"
        case .compactDateTimeShort: return "20261217_2144"
        case .solidDateTime:        return "20261217214405"
        case .dayMonthYear:         return "17122026 (DDMMYYYY)"
        case .yearMonth:            return "202612 (YYYYMM)"
        case .isoDate:              return "2026-12-17"
        }
    }
}

enum BatchFilenameCase: String, CaseIterable, Identifiable {
    case keep
    case lowercase
    case uppercase

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keep:      return t("Keep Case")
        case .lowercase: return t("lowercase")
        case .uppercase: return t("UPPERCASE")
        }
    }
}

enum BatchSortOrder: String, CaseIterable, Identifiable {
    case original
    case nameAscending
    case dateAscending
    case dateDescending

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original:       return t("As Added")
        case .nameAscending:  return t("Name (A–Z)")
        case .dateAscending:  return t("Date (Oldest First)")
        case .dateDescending: return t("Date (Newest First)")
        }
    }
}

enum BatchRenamePreset: String, CaseIterable, Identifiable {
    case nameDateSeq
    case dateNameSeq
    case dateSeq
    case imgDateTime
    case dateOriginal
    case nameSeq
    case findReplace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nameDateSeq:  return "Name_20261217_001"
        case .dateNameSeq:  return "20261217_Name_001"
        case .dateSeq:      return "20261217_001"
        case .imgDateTime:  return "IMG_20261217_214405"
        case .dateOriginal: return "20261217_Original"
        case .nameSeq:      return "Name_001"
        case .findReplace:  return t("Find & Replace")
        }
    }

    func apply(to rule: inout BatchRenameRule) {
        let existingText = rule.firstTextValue
        let customLabel = existingText.isEmpty ? "" : existingText

        switch self {
        case .nameDateSeq:
            rule.tokens = [
                BatchRenameToken(kind: .text(customLabel)),
                BatchRenameToken(kind: .date),
                BatchRenameToken(kind: .counter),
            ]
            rule.dateFormat = .compactDate
            rule.separator = "_"
        case .dateNameSeq:
            rule.tokens = [
                BatchRenameToken(kind: .date),
                BatchRenameToken(kind: .text(customLabel)),
                BatchRenameToken(kind: .counter),
            ]
            rule.dateFormat = .compactDate
            rule.separator = "_"
        case .dateSeq:
            rule.tokens = [
                BatchRenameToken(kind: .date),
                BatchRenameToken(kind: .counter),
            ]
            rule.dateFormat = .compactDate
            rule.separator = "_"
        case .imgDateTime:
            rule.tokens = [
                BatchRenameToken(kind: .text(customLabel.isEmpty ? "IMG" : customLabel)),
                BatchRenameToken(kind: .date),
            ]
            rule.dateFormat = .compactDateTime
            rule.separator = "_"
        case .dateOriginal:
            rule.tokens = [
                BatchRenameToken(kind: .date),
                BatchRenameToken(kind: .originalName),
            ]
            rule.dateFormat = .compactDate
            rule.separator = "_"
        case .nameSeq:
            rule.tokens = [
                BatchRenameToken(kind: .text(customLabel)),
                BatchRenameToken(kind: .counter),
            ]
            rule.separator = "_"
        case .findReplace:
            rule.tokens = [
                BatchRenameToken(kind: .originalName),
            ]
        }
    }
}

struct BatchRenameRule: Equatable {
    var tokens: [BatchRenameToken] = [
        BatchRenameToken(kind: .text("")),
        BatchRenameToken(kind: .date),
        BatchRenameToken(kind: .counter),
    ]
    var separator: String = "_"
    var dateSource: BatchDateSource = .autoExifOrCreated
    var dateFormat: BatchDateFormat = .compactDate
    var startNumber: Int = 1
    var zeroPadDigits: Int = 3
    var findText: String = ""
    var replaceText: String = ""
    var caseSensitive: Bool = false
    var filenameCase: BatchFilenameCase = .keep
    var sortOrder: BatchSortOrder = .dateAscending

    var firstTextValue: String {
        for token in tokens {
            if case .text(let value) = token.kind, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                return value
            }
        }
        return ""
    }

    var usesOriginalName: Bool {
        tokens.contains { $0.kind == .originalName }
    }

    var usesDate: Bool {
        tokens.contains { $0.kind == .date }
    }

    var usesCounter: Bool {
        tokens.contains { $0.kind == .counter }
    }
}

struct BatchRenameItem: Identifiable, Equatable {
    let id: UUID
    let url: URL
    var isIncluded: Bool
    let exifDate: Date?
    let createdDate: Date?
    let modifiedDate: Date?
    let pixelWidth: Int?
    let pixelHeight: Int?

    init(id: UUID = UUID(),
         url: URL,
         isIncluded: Bool = true,
         exifDate: Date? = nil,
         createdDate: Date? = nil,
         modifiedDate: Date? = nil,
         pixelWidth: Int? = nil,
         pixelHeight: Int? = nil) {
        self.id = id
        self.url = url.standardizedFileURL
        self.isIncluded = isIncluded
        self.exifDate = exifDate
        self.createdDate = createdDate
        self.modifiedDate = modifiedDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    func resolvedDate(for source: BatchDateSource) -> Date? {
        switch source {
        case .autoExifOrCreated:
            return exifDate ?? createdDate ?? modifiedDate
        case .exifOriginal:
            return exifDate
        case .fileCreated:
            return createdDate
        case .fileModified:
            return modifiedDate
        }
    }
}

struct BatchRenamePreviewRow: Identifiable {
    let item: BatchRenameItem
    let proposedName: String
    let destinationURL: URL
    let hasChange: Bool
    let note: String?

    var id: UUID { item.id }
}

struct BatchRenameResult {
    struct Pair: Equatable {
        let oldURL: URL
        let newURL: URL
    }

    let renamedPairs: [Pair]
    let failed: [(url: URL, error: String)]
}

enum BatchRenameService {

    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "avif", "gif", "bmp"
    ]

    /// Load image items from file and/or folder URLs (expanding directories
    /// non-recursively in Finder sort order), deduplicated by standardized path.
    static func loadItems(from urls: [URL], existing: [BatchRenameItem] = []) -> [BatchRenameItem] {
        var seen = Set(existing.map { $0.url.standardizedFileURL.path.lowercased() })
        var expanded: [URL] = []

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                expanded.append(contentsOf: Workspace.images(in: url))
            } else if supportedExtensions.contains(url.pathExtension.lowercased()),
                      FileManager.default.fileExists(atPath: url.path) {
                expanded.append(url)
            }
        }

        var result = existing
        for url in expanded {
            let key = url.standardizedFileURL.path.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(makeItem(for: url))
        }
        return result
    }

    static func makeItem(for url: URL) -> BatchRenameItem {
        let std = url.standardizedFileURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: std.path)
        let created = attrs?[.creationDate] as? Date
        let modified = attrs?[.modificationDate] as? Date
        let info = readImageMetadata(from: std)
        return BatchRenameItem(
            url: std,
            isIncluded: true,
            exifDate: info.exifDate,
            createdDate: created,
            modifiedDate: modified,
            pixelWidth: info.width,
            pixelHeight: info.height
        )
    }

    static func readEXIFDate(from url: URL) -> Date? {
        readImageMetadata(from: url).exifDate
    }

    private static func readImageMetadata(from url: URL) -> (exifDate: Date?, width: Int?, height: Int?) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let w = props[kCGImagePropertyPixelWidth as String] as? Int
        let h = props[kCGImagePropertyPixelHeight as String] as? Int

        var date: Date?
        if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if let s = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
                date = parseEXIFDate(s)
            }
            if date == nil, let s = exif[kCGImagePropertyExifDateTimeDigitized as String] as? String {
                date = parseEXIFDate(s)
            }
        }
        if date == nil,
           let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           let s = tiff[kCGImagePropertyTIFFDateTime as String] as? String {
            date = parseEXIFDate(s)
        }
        return (date, w, h)
    }

    private static let exifFormatters: [DateFormatter] = {
        let patterns = [
            "yyyy:MM:dd HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy:MM:dd HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss"
        ]
        return patterns.map { pattern in
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = pattern
            return df
        }
    }()

    static func parseEXIFDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for df in exifFormatters {
            if let d = df.date(from: trimmed) { return d }
        }
        let iso = ISO8601DateFormatter()
        return iso.date(from: trimmed)
    }

    static func sanitizeComponent(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .newlines)
        return trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }

    static func buildPreview(items: [BatchRenameItem], rule: BatchRenameRule) -> [BatchRenamePreviewRow] {
        let includedIndices = items.indices.filter { items[$0].isIncluded }
        let sortedIncludedIndices: [Int]
        switch rule.sortOrder {
        case .original:
            sortedIncludedIndices = includedIndices
        case .nameAscending:
            sortedIncludedIndices = includedIndices.sorted {
                items[$0].url.lastPathComponent.localizedStandardCompare(items[$1].url.lastPathComponent) == .orderedAscending
            }
        case .dateAscending:
            sortedIncludedIndices = includedIndices.sorted { lhs, rhs in
                let d0 = items[lhs].resolvedDate(for: rule.dateSource) ?? .distantFuture
                let d1 = items[rhs].resolvedDate(for: rule.dateSource) ?? .distantFuture
                if d0 != d1 { return d0 < d1 }
                return items[lhs].url.lastPathComponent.localizedStandardCompare(items[rhs].url.lastPathComponent) == .orderedAscending
            }
        case .dateDescending:
            sortedIncludedIndices = includedIndices.sorted { lhs, rhs in
                let d0 = items[lhs].resolvedDate(for: rule.dateSource) ?? .distantPast
                let d1 = items[rhs].resolvedDate(for: rule.dateSource) ?? .distantPast
                if d0 != d1 { return d0 > d1 }
                return items[lhs].url.lastPathComponent.localizedStandardCompare(items[rhs].url.lastPathComponent) == .orderedAscending
            }
        }

        // Gather existing files on disk per parent directory, excluding the
        // included files that are participating in this rename batch (so
        // cyclic or same-batch swaps like a->b, b->a remain valid).
        let includedSet = Set(includedIndices.map { items[$0].url.standardizedFileURL.path.lowercased() })
        var occupiedKeys = Set<String>()
        let parentDirs = Set(items.map { $0.url.deletingLastPathComponent().standardizedFileURL })
        for dir in parentDirs {
            let siblings = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
            for s in siblings {
                let key = s.standardizedFileURL.path.lowercased()
                if !includedSet.contains(key) {
                    occupiedKeys.insert(key)
                }
            }
        }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = rule.dateFormat.formatString

        let cleanFind = rule.findText
        let cleanReplace = sanitizeComponent(rule.replaceText)
        let sep = rule.separator
        let collisionSep = sep.isEmpty ? "_" : sep
        let padDigits = max(1, min(6, rule.zeroPadDigits))

        var assignedByIndex: [Int: BatchRenamePreviewRow] = [:]
        var seqCounter = max(0, rule.startNumber)

        for idx in sortedIncludedIndices {
            let item = items[idx]
            let dir = item.url.deletingLastPathComponent()
            let ext = item.url.pathExtension
            let origStem = item.url.deletingPathExtension().lastPathComponent
            var note: String? = nil

            let resolvedDate = item.resolvedDate(for: rule.dateSource)
            let dateStr = resolvedDate.map { df.string(from: $0) }
            let seqStr = String(format: "%0\(padDigits)d", seqCounter)

            var parts: [String] = []
            for token in rule.tokens {
                switch token.kind {
                case .text(let raw):
                    let cleaned = sanitizeComponent(raw).trimmingCharacters(in: .whitespaces)
                    if !cleaned.isEmpty { parts.append(cleaned) }

                case .date:
                    if let dateStr {
                        parts.append(dateStr)
                    } else {
                        note = t("No date found — skipped date")
                    }

                case .originalName:
                    var modifiedOrig = origStem
                    if !cleanFind.isEmpty {
                        let options: String.CompareOptions = rule.caseSensitive ? [] : [.caseInsensitive]
                        let replaced = origStem.replacingOccurrences(of: cleanFind, with: cleanReplace, options: options)
                        if !replaced.isEmpty {
                            modifiedOrig = replaced
                        }
                    }
                    parts.append(modifiedOrig)

                case .counter:
                    parts.append(seqStr)

                case .dimensions:
                    if let w = item.pixelWidth, let h = item.pixelHeight {
                        parts.append("\(w)x\(h)")
                    }
                }
            }

            seqCounter += 1

            var stem = parts.joined(separator: sep)
            if stem.isEmpty {
                stem = origStem
                if note == nil { note = t("Empty pattern — kept original name") }
            }

            switch rule.filenameCase {
            case .keep:      break
            case .lowercase: stem = stem.lowercased()
            case .uppercase: stem = stem.uppercased()
            }

            // Ensure target filename never collides with another file on disk
            // or another file already assigned in this batch.
            var finalStem = stem
            var candidateName = ext.isEmpty ? finalStem : "\(finalStem).\(ext)"
            var candidateURL = dir.appendingPathComponent(candidateName)
            var collisionIdx = 1
            while occupiedKeys.contains(candidateURL.standardizedFileURL.path.lowercased()) {
                let suffixNum = String(format: "%02d", collisionIdx)
                finalStem = "\(stem)\(collisionSep)\(suffixNum)"
                candidateName = ext.isEmpty ? finalStem : "\(finalStem).\(ext)"
                candidateURL = dir.appendingPathComponent(candidateName)
                collisionIdx += 1
            }
            occupiedKeys.insert(candidateURL.standardizedFileURL.path.lowercased())

            let hasChange = candidateURL.lastPathComponent != item.url.lastPathComponent
            assignedByIndex[idx] = BatchRenamePreviewRow(
                item: item,
                proposedName: candidateName,
                destinationURL: candidateURL,
                hasChange: hasChange,
                note: hasChange ? note : (note ?? t("Unchanged"))
            )
        }

        return items.indices.map { idx in
            if let row = assignedByIndex[idx] {
                return row
            }
            let item = items[idx]
            return BatchRenamePreviewRow(
                item: item,
                proposedName: item.url.lastPathComponent,
                destinationURL: item.url,
                hasChange: false,
                note: t("Excluded")
            )
        }
    }

    /// Execute renames safely using a two-phase temp move in each item's folder
    /// so swaps (e.g. A -> B and B -> A) and case-only renames never collide.
    static func execute(rows: [BatchRenamePreviewRow], workspace: Workspace? = nil) -> BatchRenameResult {
        let pending = rows.filter {
            $0.item.isIncluded && $0.destinationURL.lastPathComponent != $0.item.url.lastPathComponent
        }
        let pairs = pending.map {
            BatchRenameResult.Pair(oldURL: $0.item.url, newURL: $0.destinationURL)
        }
        return performPairs(pairs, workspace: workspace)
    }

    static func undo(pairs: [BatchRenameResult.Pair], workspace: Workspace? = nil) -> BatchRenameResult {
        let reversed = pairs.reversed().map {
            BatchRenameResult.Pair(oldURL: $0.newURL, newURL: $0.oldURL)
        }
        return performPairs(reversed, workspace: workspace)
    }

    private static func performPairs(_ pairs: [BatchRenameResult.Pair],
                                     workspace: Workspace?) -> BatchRenameResult {
        guard !pairs.isEmpty else { return BatchRenameResult(renamedPairs: [], failed: []) }

        let fm = FileManager.default
        struct Staged {
            let oldURL: URL
            let tempURL: URL
            let newURL: URL
            let hadSidecar: Bool
            let tempSidecarURL: URL
        }

        var staged: [Staged] = []
        var failed: [(url: URL, error: String)] = []

        // Phase 1: move sources -> unique temp names in the same folder.
        for pair in pairs {
            let dir = pair.oldURL.deletingLastPathComponent()
            let ext = pair.oldURL.pathExtension
            let token = UUID().uuidString
            let tempName = ext.isEmpty ? ".p2m-tmp-\(token)" : ".p2m-tmp-\(token).\(ext)"
            let tempURL = dir.appendingPathComponent(tempName)
            let oldSidecar = SidecarStore.url(for: pair.oldURL)
            let hadSidecar = fm.fileExists(atPath: oldSidecar.path)
            let tempSidecarURL = SidecarStore.url(for: tempURL)

            do {
                try fm.moveItem(at: pair.oldURL, to: tempURL)
                if hadSidecar {
                    try? fm.moveItem(at: oldSidecar, to: tempSidecarURL)
                }
                staged.append(Staged(
                    oldURL: pair.oldURL,
                    tempURL: tempURL,
                    newURL: pair.newURL,
                    hadSidecar: hadSidecar,
                    tempSidecarURL: tempSidecarURL
                ))
            } catch {
                failed.append((pair.oldURL, error.localizedDescription))
            }
        }

        // Phase 2: move temp names -> final destination names.
        var succeeded: [BatchRenameResult.Pair] = []
        for entry in staged {
            do {
                try fm.moveItem(at: entry.tempURL, to: entry.newURL)
                if entry.hadSidecar {
                    let newSidecar = SidecarStore.url(for: entry.newURL)
                    try? fm.moveItem(at: entry.tempSidecarURL, to: newSidecar)
                }
                updateReferences(oldURL: entry.oldURL, newURL: entry.newURL, workspace: workspace)
                succeeded.append(BatchRenameResult.Pair(oldURL: entry.oldURL, newURL: entry.newURL))
            } catch {
                // Rollback this item back to its original URL if phase 2 failed.
                try? fm.moveItem(at: entry.tempURL, to: entry.oldURL)
                if entry.hadSidecar {
                    try? fm.moveItem(at: entry.tempSidecarURL, to: SidecarStore.url(for: entry.oldURL))
                }
                failed.append((entry.oldURL, error.localizedDescription))
            }
        }

        return BatchRenameResult(renamedPairs: succeeded, failed: failed)
    }

    private static func updateReferences(oldURL: URL, newURL: URL, workspace: Workspace?) {
        let stdOld = oldURL.standardizedFileURL
        let stdNew = newURL.standardizedFileURL

        if let doc = workspace?.documents.first(where: { $0.url.standardizedFileURL == stdOld }) {
            doc.didMoveOnDisk(to: stdNew)
        } else {
            let oldAuto = AutosaveStore.shared.file(for: stdOld)
            let newAuto = AutosaveStore.shared.file(for: stdNew)
            if FileManager.default.fileExists(atPath: oldAuto.path) {
                try? FileManager.default.removeItem(at: newAuto)
                try? FileManager.default.moveItem(at: oldAuto, to: newAuto)
            }
        }

        if RecentFiles.shared.urls.contains(where: { $0.standardizedFileURL == stdOld }) {
            RecentFiles.shared.remove(stdOld)
            RecentFiles.shared.add(stdNew)
        }
    }
}
