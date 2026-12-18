// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import SwiftUI
import UniformTypeIdentifiers

enum ImageFormat: String, CaseIterable, Identifiable {
    case jpeg, png, heic, tiff, avif, webp

    var id: String { rawValue }

    var label: String {
        switch self {
        case .jpeg: return "JPEG (.jpg)"
        case .png:  return "PNG (.png)"
        case .heic: return "HEIC (.heic)"
        case .tiff: return "TIFF (.tiff)"
        case .avif: return "AVIF (.avif)"
        case .webp: return "WebP (.webp)"
        }
    }

    var shortLabel: String {
        switch self {
        case .webp: return "WebP"
        default:    return rawValue.uppercased()
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png:  return "png"
        case .heic: return "heic"
        case .tiff: return "tiff"
        case .avif: return "avif"
        case .webp: return "webp"
        }
    }

    var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png:  return .png
        case .heic: return .heic
        case .tiff: return .tiff
        case .avif: return UTType("public.avif") ?? .jpeg
        case .webp: return .webP
        }
    }

    var isLossy: Bool {
        self != .png && self != .tiff
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("initialZoomMode") var initialZoomModeRaw: String = InitialZoom.fit.rawValue
    @AppStorage("maxRecentItems") var maxRecentItems: Int = 10
    @AppStorage("alwaysRefitOnResize") var alwaysRefitOnResize: Bool = false
    @AppStorage("maxUndoLevels") var maxUndoLevels: Int = 50
    @AppStorage("saveMode") var saveModeRaw: String = SaveMode.flattened.rawValue
    @AppStorage("convertTargetFormat") var convertFormatRaw: String = ImageFormat.jpeg.rawValue
    @AppStorage("autoConvertOnSave") var autoConvertOnSave: Bool = false
    @AppStorage("convertQuality") var convertQuality: Double = 0.92
    @AppStorage("autoSaveAfterCrop") var autoSaveAfterCrop: Bool = true
    @AppStorage("usePhotoDetailAI") var usePhotoDetailAI: Bool = false
    @AppStorage("aiUpscaleBlend") var aiUpscaleBlend: Double = 0.75
    @AppStorage("customCropAspects") var customCropAspectsJSON: String = "[]"
    @AppStorage("defaultCropAspect") var defaultCropAspectKey: String = CropAspect.nineNineteen.storageKey
    @AppStorage("rememberLastCropAspect") var rememberLastCropAspect: Bool = true
    @AppStorage("lastMoveFolderPath") var lastMoveFolderPath: String = ""
    @AppStorage("recentMoveFolderPaths") var recentMoveFolderPathsJSON: String = "[]"

    var initialZoomMode: InitialZoom {
        get { InitialZoom(rawValue: initialZoomModeRaw) ?? .fit }
        set { initialZoomModeRaw = newValue.rawValue }
    }

    /// What Cmd+S does to the file. Defaults to `.flattened`: it is what every
    /// other lightweight editor does, and it is the only mode whose result is
    /// visible to the rest of the system without an extra export step.
    var saveMode: SaveMode {
        get { SaveMode(rawValue: saveModeRaw) ?? .flattened }
        set { saveModeRaw = newValue.rawValue }
    }

    var convertFormat: ImageFormat {
        get { ImageFormat(rawValue: convertFormatRaw) ?? .jpeg }
        set { convertFormatRaw = newValue.rawValue }
    }

    var customCropAspects: [CustomAspectPreset] {
        guard let data = customCropAspectsJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([CustomAspectPreset].self, from: data) else {
            return []
        }
        return decoded
    }

    var defaultCropAspect: CropAspect {
        CropAspect(storageKey: defaultCropAspectKey) ?? .original
    }

    func setDefaultCropAspect(_ aspect: CropAspect) {
        defaultCropAspectKey = aspect.storageKey
    }

    @discardableResult
    func saveCustomCropAspect(width: Double, height: Double) -> CropAspect? {
        guard let resolved = CropAspect.fromDimensions(width: width, height: height) else { return nil }
        if case .custom(let w, let h) = resolved {
            let preset = CustomAspectPreset(width: w, height: h)
            var list = customCropAspects
            if !list.contains(where: { $0.storageKey == preset.storageKey }) {
                list.append(preset)
                writeCustomCropAspects(list)
            }
        }
        defaultCropAspectKey = resolved.storageKey
        return resolved
    }

    func removeCustomCropAspect(_ preset: CustomAspectPreset) {
        let filtered = customCropAspects.filter { $0.storageKey != preset.storageKey }
        writeCustomCropAspects(filtered)
        if defaultCropAspectKey == preset.storageKey {
            defaultCropAspectKey = CropAspect.original.storageKey
        }
    }

    private func writeCustomCropAspects(_ list: [CustomAspectPreset]) {
        guard let data = try? JSONEncoder().encode(list),
              let json = String(data: data, encoding: .utf8) else { return }
        customCropAspectsJSON = json
    }

    // MARK: - Move destination memory

    var lastMoveFolderURL: URL? {
        guard !lastMoveFolderPath.isEmpty else { return nil }
        return URL(fileURLWithPath: lastMoveFolderPath, isDirectory: true).standardizedFileURL
    }

    var recentMoveFolderURLs: [URL] {
        guard let data = recentMoveFolderPathsJSON.data(using: .utf8),
              let paths = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    }

    func recordMoveDestination(_ folderURL: URL) {
        let normalized = folderURL.standardizedFileURL.path
        lastMoveFolderPath = normalized
        var paths = recentMoveFolderURLs.map(\.path).filter { $0 != normalized }
        paths.insert(normalized, at: 0)
        if paths.count > 5 {
            paths = Array(paths.prefix(5))
        }
        if let data = try? JSONEncoder().encode(paths),
           let json = String(data: data, encoding: .utf8) {
            recentMoveFolderPathsJSON = json
        }
    }

    func clearMoveHistory() {
        lastMoveFolderPath = ""
        recentMoveFolderPathsJSON = "[]"
    }
}
