// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Photo2Mac contributors

import XCTest
@testable import Photo2Mac

final class ColabUpscalerTests: XCTestCase {

    func testParseActiveSessionsParsesStandardOutput() {
        let sample = """
        [my-job] gpu-t4-s-abc123 | Hardware: T4 | Shape: Standard | Variant: GPU
        [?] cpu-s-xyz789 | Hardware: CPU | Shape: Standard | Variant: DEFAULT | Status: IDLE
        [colab] No active sessions found on server.
        """
        let sessions = ColabRealESRGANUpscaler.parseActiveSessions(from: sample)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].name, "my-job")
        XCTAssertEqual(sessions[0].hardware, "T4")
        XCTAssertEqual(sessions[0].variant, "GPU")
        XCTAssertTrue(sessions[0].isGPU)
        XCTAssertEqual(sessions[0].displayLabel, "my-job (T4)")

        XCTAssertEqual(sessions[1].name, "?")
        XCTAssertEqual(sessions[1].endpoint, "cpu-s-xyz789")
        XCTAssertFalse(sessions[1].isGPU)
        XCTAssertEqual(sessions[1].displayLabel, "cpu-s-xyz789 (CPU)")
    }

    func testFriendlyStartErrorExplainsActiveGPUConflictOn503() {
        let raw = "[colab] Backend returned HTTP 503 while allocating T4. Otherwise, capacity may be temporarily unavailable."
        let sessions = [
            ColabRealESRGANUpscaler.ActiveSession(
                name: "other-task",
                endpoint: "gpu-t4-s-abc123",
                hardware: "T4",
                variant: "GPU"
            )
        ]
        let msg = ColabRealESRGANUpscaler.friendlyStartError(
            from: raw,
            activeSessions: sessions,
            defaultMessage: "Failed"
        )
        XCTAssertTrue(msg.contains("HTTP 503"))
        XCTAssertTrue(msg.contains("other-task (T4)"))
        XCTAssertTrue(msg.contains("colab stop -s other-task"))
        XCTAssertFalse(msg.contains("Terms of Service"))
    }

    func testFriendlyStartErrorExplainsTemporaryCapacityWhenNoActiveSessions() {
        let raw = "[colab] Backend returned HTTP 503 while allocating T4. If this is a newly entitled account, accept Terms of Service."
        let msg = ColabRealESRGANUpscaler.friendlyStartError(
            from: raw,
            activeSessions: [],
            defaultMessage: "Failed"
        )
        XCTAssertTrue(msg.contains("HTTP 503"))
        XCTAssertTrue(msg.contains("temporarily unavailable"))
        XCTAssertFalse(msg.contains("Terms of Service"))
    }

    func testFriendlyStartErrorExplainsOrphanedActiveSessionWithoutStopFlag() {
        let raw = "[colab] Allocation refused (precondition failed). Too many active sessions."
        let sessions = [
            ColabRealESRGANUpscaler.ActiveSession(
                name: "?",
                endpoint: "gpu-t4-s-orphan",
                hardware: "T4",
                variant: "GPU"
            )
        ]
        let msg = ColabRealESRGANUpscaler.friendlyStartError(
            from: raw,
            activeSessions: sessions,
            defaultMessage: "Failed"
        )
        XCTAssertTrue(msg.contains("gpu-t4-s-orphan (T4)"))
        XCTAssertFalse(msg.contains("colab stop -s ?"))
        XCTAssertTrue(msg.contains("colab sessions"))
    }

    func testFriendlyStartErrorExplainsOwnExistingSession() {
        let raw = "[colab] Backend returned HTTP 503 while allocating T4."
        let sessions = [
            ColabRealESRGANUpscaler.ActiveSession(
                name: ColabRealESRGANUpscaler.sessionName,
                endpoint: "gpu-t4-s-self",
                hardware: "T4",
                variant: "GPU"
            )
        ]
        let msg = ColabRealESRGANUpscaler.friendlyStartError(
            from: raw,
            activeSessions: sessions,
            defaultMessage: "Failed"
        )
        XCTAssertTrue(msg.contains(ColabRealESRGANUpscaler.sessionName))
        XCTAssertTrue(msg.contains("colab stop -s \(ColabRealESRGANUpscaler.sessionName)"))
    }

    func testFriendlyStartErrorPreservesNonCapacityErrors() {
        let raw = "Error line 1\nOAuth token expired. Run colab auth."
        let msg = ColabRealESRGANUpscaler.friendlyStartError(
            from: raw,
            activeSessions: [],
            defaultMessage: "Failed"
        )
        XCTAssertTrue(msg.contains("OAuth token expired"))
    }
}
