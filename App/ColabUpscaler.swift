// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Photo2Mac contributors

import AppKit
import CoreImage
import Foundation

enum ColabUpscaleError: LocalizedError {
    case cliNotFound
    case imageEncodingFailed
    case commandFailed(String)
    case outputMissing

    var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return t("Colab CLI not found. Install it and sign in before running Colab T4.")
        case .imageEncodingFailed:
            return t("Could not encode the source image for upload.")
        case .commandFailed(let detail):
            return detail
        case .outputMissing:
            return t("Colab finished without returning an upscaled image.")
        }
    }
}

/// Opt-in remote 4× neural super-resolution via Google Colab T4 GPU (`RealESRGAN_x4plus`).
/// Caches opaque 4× RGB results so adjusting the Natural Mix slider stays instant without
/// making additional remote calls.
enum ColabRealESRGANUpscaler {
    static let sessionName = "photo2mac-upscale"

    private static let rgbCache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 8
        return c
    }()

    /// Resolves the `colab` CLI executable without hardcoding personal user paths.
    static func resolveCLI() -> URL? {
        let fm = FileManager.default
        let candidates = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/colab").path,
            "/opt/homebrew/bin/colab",
            "/usr/local/bin/colab",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/colab"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    static var isAvailable: Bool { resolveCLI() != nil }

    static func cacheKey(for image: CIImage, context: CIContext) -> NSString? {
        guard let sampled = sampledRGBA(image, context: context) else { return nil }
        return "\(sampled.width)x\(sampled.height)-\(sampled.hash)" as NSString
    }

    static func cached4x(for image: CIImage, context: CIContext) -> CIImage? {
        guard let key = cacheKey(for: image, context: context) else { return nil }
        return rgbCache.object(forKey: key)
    }

    static func hasCached4x(for image: CIImage, context: CIContext) -> Bool {
        cached4x(for: image, context: context) != nil
    }

    struct ActiveSession: Equatable {
        let name: String
        let endpoint: String
        let hardware: String
        let variant: String

        var isGPU: Bool {
            variant.uppercased() == "GPU"
        }

        var displayLabel: String {
            let label = (name.isEmpty || name == "?") ? endpoint : name
            return hardware.isEmpty ? label : "\(label) (\(hardware))"
        }
    }

    /// Parses `colab sessions` stdout lines of the form:
    /// `[name] endpoint | Hardware: X | Shape: Y | Variant: Z[ | Status: W]`.
    static func parseActiveSessions(from output: String) -> [ActiveSession] {
        output
            .split(whereSeparator: \.isNewline)
            .compactMap { rawLine -> ActiveSession? in
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("["),
                      !line.hasPrefix("[colab]"),
                      let closeBracket = line.firstIndex(of: "]") else {
                    return nil
                }
                let name = String(line[line.index(after: line.startIndex)..<closeBracket])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = line[line.index(after: closeBracket)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fields = rest.components(separatedBy: " | ")
                guard let endpoint = fields.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !endpoint.isEmpty else {
                    return nil
                }
                var hardware = ""
                var variant = ""
                for field in fields.dropFirst() {
                    let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("Hardware:") {
                        hardware = trimmed.dropFirst("Hardware:".count)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if trimmed.hasPrefix("Variant:") {
                        variant = trimmed.dropFirst("Variant:".count)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                return ActiveSession(name: name, endpoint: endpoint, hardware: hardware, variant: variant)
            }
    }

    /// Extracts an HTTP 5xx allocation code from `colab new` output, if present.
    static func allocationHTTPStatus(in output: String) -> Int? {
        for code in [503, 502, 504, 412] {
            if output.contains("HTTP \(code)") {
                return code
            }
        }
        return nil
    }

    /// Returns true when `colab new` failed due to backend capacity, transient 5xx,
    /// or concurrent-assignment limits.
    static func isAllocationCapacityError(_ output: String) -> Bool {
        if allocationHTTPStatus(in: output) != nil { return true }
        let lower = output.lowercased()
        return lower.contains("too many active sessions")
            || lower.contains("precondition failed")
            || lower.contains("capacity for this runtime")
    }

    /// Formats an actionable error message when allocating a Colab T4 runtime fails,
    /// distinguishing active session conflicts from transient capacity exhaustion.
    static func friendlyStartError(
        from rawOutput: String,
        activeSessions: [ActiveSession],
        defaultMessage: String
    ) -> String {
        let ownSessions = activeSessions.filter { $0.name == sessionName }
        let otherSessions = activeSessions.filter { $0.name != sessionName }
        let status = allocationHTTPStatus(in: rawOutput)

        if isAllocationCapacityError(rawOutput) {
            if !otherSessions.isEmpty {
                let prioritized = otherSessions.filter(\.isGPU)
                let shown = prioritized.isEmpty ? otherSessions : prioritized
                let labels = shown.map(\.displayLabel).joined(separator: ", ")
                let statusTag = status.map { "HTTP \($0)" } ?? t("allocation limit")
                if let firstNamed = shown.first(where: { !$0.name.isEmpty && $0.name != "?" }) {
                    return t(
                        "Colab T4 unavailable (%@): active session already running — %@. Wait for it to finish, run `colab stop -s %@`, or use Local AI.",
                        statusTag, labels, firstNamed.name
                    )
                }
                return t(
                    "Colab T4 unavailable (%@): active session already running — %@. Wait for it to finish, check `colab sessions`, or use Local AI.",
                    statusTag, labels
                )
            }
            if !ownSessions.isEmpty {
                return t(
                    "Colab T4 session '%@' is already running. Wait for it to finish or run `colab stop -s %@` before retrying.",
                    sessionName, sessionName
                )
            }
            if let code = status {
                return t(
                    "Colab T4 capacity is temporarily unavailable (HTTP %d). Wait a moment and retry, check `colab sessions`, or use Local AI.",
                    code
                )
            }
            return t(
                "Colab T4 allocation limit reached. Wait a moment and retry, check `colab sessions`, or use Local AI."
            )
        }

        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultMessage }
        return trimmed.split(separator: "\n").suffix(3).joined(separator: "\n")
    }

    /// Runs `RealESRGAN_x4plus` on a temporary Google Colab T4 session, caches the 4× result,
    /// and always stops the remote VM on exit.
    static func run4x(
        _ image: CIImage,
        context: CIContext,
        onStatus: @escaping @Sendable (String) -> Void
    ) async -> Result<CIImage, ColabUpscaleError> {
        guard let cliURL = resolveCLI() else {
            return .failure(.cliNotFound)
        }
        guard let key = cacheKey(for: image, context: context) else {
            return .failure(.imageEncodingFailed)
        }
        if let cached = rgbCache.object(forKey: key) {
            return .success(cached)
        }

        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        guard inW > 0, inH > 0 else { return .failure(.imageEncodingFailed) }

        let normalized = (src.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))
        let cs = (normalized.colorSpace?.model == .rgb ? normalized.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let srcCG = context.createCGImage(
            normalized,
            from: CGRect(x: 0, y: 0, width: inW, height: inH),
            format: .RGBA8,
            colorSpace: cs
        ) else {
            return .failure(.imageEncodingFailed)
        }

        let rep = NSBitmapImageRep(cgImage: srcCG)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return .failure(.imageEncodingFailed)
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("p2m-colab-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let localInput = tempDir.appendingPathComponent("p2m_in.png")
        let localScript = tempDir.appendingPathComponent("run_esrgan.py")
        let localOutput = tempDir.appendingPathComponent("p2m_out.jpg")
        do {
            try pngData.write(to: localInput, options: .atomic)
            try pythonScript().write(to: localScript, atomically: true, encoding: .utf8)
        } catch {
            return .failure(.commandFailed(error.localizedDescription))
        }

        return await Task.detached(priority: .userInitiated) {
            var sessionStarted = false
            defer {
                if sessionStarted {
                    onStatus(t("Stopping T4 session…"))
                    _ = runProcess(cliURL, args: ["stop", "-s", sessionName], timeoutSeconds: 45)
                }
            }

            onStatus(t("Checking Colab sessions…"))
            let precheck = runProcess(cliURL, args: ["sessions"], timeoutSeconds: 20)
            let precheckSessions = precheck.exitCode == 0
                ? parseActiveSessions(from: precheck.stdout + "\n" + precheck.stderr)
                : []
            if precheckSessions.contains(where: { $0.name == sessionName }) {
                return .failure(.commandFailed(t(
                    "Colab T4 session '%@' is already running. Wait for it to finish or run `colab stop -s %@` before retrying.",
                    sessionName, sessionName
                )))
            }

            // If another GPU session is already active, let Colab Pro try once while avoiding
            // a ~70s retry stall when free-tier concurrency limits return HTTP 503.
            let hasOtherGPU = precheckSessions.contains(where: { $0.isGPU && $0.name != sessionName })
            let startEnv = hasOtherGPU ? ["COLAB_CLI_ASSIGN_RETRIES": "0"] : nil

            onStatus(t("Starting Colab T4…"))
            let start = runProcess(
                cliURL,
                args: ["new", "-s", sessionName, "--gpu", "T4"],
                timeoutSeconds: 120,
                environment: startEnv
            )
            guard start.exitCode == 0 else {
                let raw = start.combinedOutput
                var sessions = precheckSessions
                if isAllocationCapacityError(raw), sessions.isEmpty {
                    let postcheck = runProcess(cliURL, args: ["sessions"], timeoutSeconds: 20)
                    if postcheck.exitCode == 0 {
                        sessions = parseActiveSessions(from: postcheck.stdout + "\n" + postcheck.stderr)
                    }
                }
                let message = friendlyStartError(
                    from: raw,
                    activeSessions: sessions,
                    defaultMessage: t("Failed to start Colab T4 session.")
                )
                return .failure(.commandFailed(message))
            }
            sessionStarted = true

            onStatus(t("Uploading image…"))
            let upload = runProcess(cliURL, args: ["upload", "-s", sessionName, localInput.path, "/content/p2m_in.png"], timeoutSeconds: 120)
            guard upload.exitCode == 0 else {
                return .failure(.commandFailed(upload.summary(defaultMessage: t("Upload to Colab failed."))))
            }

            onStatus(t("Running Real-ESRGAN 4×…"))
            let exec = runProcess(cliURL, args: ["exec", "-s", sessionName, "--file", localScript.path], timeoutSeconds: 300)
            guard exec.exitCode == 0 else {
                return .failure(.commandFailed(exec.summary(defaultMessage: t("Colab execution failed."))))
            }

            onStatus(t("Downloading result…"))
            let dl = runProcess(cliURL, args: ["download", "-s", sessionName, "/content/p2m_out.jpg", localOutput.path], timeoutSeconds: 120)
            guard dl.exitCode == 0, fm.fileExists(atPath: localOutput.path) else {
                return .failure(.outputMissing)
            }

            guard let outCI = CIImage(contentsOf: localOutput, options: [.applyOrientationProperty: false]) else {
                return .failure(.outputMissing)
            }
            // Materialize into an immutable CGImage so tempDir cleanup never invalidates the cache.
            let outExtent = outCI.extent
            guard let outCG = context.createCGImage(outCI, from: outExtent, format: .RGBA8, colorSpace: cs) else {
                return .failure(.outputMissing)
            }
            let cachedCI = CIImage(cgImage: outCG, options: [.colorSpace: cs])
            rgbCache.setObject(cachedCI, forKey: key)
            return .success(cachedCI)
        }.value
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var combinedOutput: String {
            let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !err.isEmpty && !out.isEmpty { return "\(err)\n\(out)" }
            return err.isEmpty ? out : err
        }

        func summary(defaultMessage: String) -> String {
            let trimmed = (stderr.isEmpty ? stdout : stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return defaultMessage }
            return trimmed.split(separator: "\n").suffix(3).joined(separator: "\n")
        }
    }

    private static func runProcess(
        _ executable: URL,
        args: [String],
        timeoutSeconds: TimeInterval,
        environment: [String: String]? = nil
    ) -> ProcessResult {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in environment {
                merged[k] = v
            }
            proc.environment = merged
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if proc.isRunning {
            proc.terminate()
            return ProcessResult(exitCode: -2, stdout: "", stderr: "Timed out after \(Int(timeoutSeconds))s.")
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    private static func sampledRGBA(_ image: CIImage, context: CIContext) -> (width: Int, height: Int, hash: UInt64)? {
        let src = image.extent
        let inW = Int(src.width.rounded())
        let inH = Int(src.height.rounded())
        guard inW > 0, inH > 0 else { return nil }
        let normalized = (src.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -src.origin.x, y: -src.origin.y))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = context.createCGImage(
            normalized,
            from: CGRect(x: 0, y: 0, width: inW, height: inH),
            format: .RGBA8,
            colorSpace: cs
        ) else { return nil }
        let bpr = inW * 4
        var buf = [UInt8](repeating: 0, count: inH * bpr)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: &buf, width: inW, height: inH, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info) else {
            return nil
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: inW, height: inH))
        var h: UInt64 = 14695981039346656037
        let n = buf.count
        let step = max(1, n / 4096)
        var i = 0
        while i < n {
            h ^= UInt64(buf[i])
            h &*= 1099511628211
            i += step
        }
        return (inW, inH, h ^ UInt64(n))
    }

    private static func pythonScript() -> String {
        """
        import os, subprocess, urllib.request
        import numpy as np
        from PIL import Image

        subprocess.run(["pip", "install", "-q", "spandrel"], check=True)
        import torch
        from spandrel import ModelLoader

        wpath = "/content/RealESRGAN_x4plus.pth"
        wurl = "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth"
        if not os.path.exists(wpath):
            urllib.request.urlretrieve(wurl, wpath)

        device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
        model = ModelLoader().load_from_file(wpath).to(device).eval()
        use_half = device.type == "cuda"
        if use_half:
            model = model.half()
        scale = model.scale

        im = Image.open("/content/p2m_in.png").convert("RGB")
        arr = np.asarray(im, dtype=np.float32) / 255.0
        h, w, _ = arr.shape
        tile, pad = 512, 32
        out = np.zeros((h * scale, w * scale, 3), dtype=np.float32)
        with torch.inference_mode():
            for y in range(0, h, tile):
                for x in range(0, w, tile):
                    y0, x0 = max(0, y - pad), max(0, x - pad)
                    y1, x1 = min(h, y + tile + pad), min(w, x + tile + pad)
                    ten = torch.from_numpy(arr[y0:y1, x0:x1]).permute(2, 0, 1).unsqueeze(0).to(device)
                    if use_half:
                        ten = ten.half()
                    pred = model(ten).clamp(0, 1).float().squeeze(0).permute(1, 2, 0).cpu().numpy()
                    oy0, ox0 = (y - y0) * scale, (x - x0) * scale
                    th, tw = (min(h, y + tile) - y) * scale, (min(w, x + tile) - x) * scale
                    out[y*scale:y*scale+th, x*scale:x*scale+tw] = pred[oy0:oy0+th, ox0:ox0+tw]

        Image.fromarray((out * 255.0 + 0.5).clip(0, 255).astype(np.uint8), mode="RGB").save(
            "/content/p2m_out.jpg", "JPEG", quality=92, subsampling=0, optimize=True
        )
        """
    }
}
