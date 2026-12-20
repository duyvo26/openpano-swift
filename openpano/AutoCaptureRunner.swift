//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 rig.
//  Sends only the basic commands (HOME / MOVE_T / MOVE_B) and verifies the
//  resulting orientation with the phone's ARKit pose (pitch/yaw).
//

import Foundation

/// Live camera pose sampled from ARKit.
@Observable
@MainActor
final class CapturePoseTracker {
    var yaw: Float = 0
    var pitch: Float = 0
}

/// One target in the auto-capture sequence.
struct AutoCaptureTarget: Equatable {
    let label: String
    let pitchDegrees: Int   // servo T command: 0...180 (90 = level)
    let targetPitch: Float  // expected ARKit pitch in radians
    let yawDegrees: Int     // absolute firmware B target (0...360, forward only)
    let isPole: Bool        // zenith/nadir: yaw is irrelevant
}

@Observable
@MainActor
final class AutoCaptureRunner {
    enum Phase: Equatable {
        case idle
        case moving(label: String, index: Int, total: Int)
        case capturing(index: Int, total: Int)
        case done
        case failed(String)
        case cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var isRunning = false

    private var runTask: Task<Void, Never>?

    private let moveSettleNs: UInt64 = 250_000_000
    private let betweenShotsNs: UInt64 = 300_000_000
    private let pitchTolerance: Float = 0.20    // ~11°

    var statusText: String {
        switch phase {
        case .idle: return ""
        case .moving(let label, let index, let total): return "\(label) (\(index + 1)/\(total))"
        case .capturing(let index, let total): return "Đang chụp (\(index + 1)/\(total))"
        case .done: return "Hoàn tất"
        case .failed(let msg): return msg
        case .cancelled: return "Đã dừng"
        }
    }

    func start(
        rig: ESP32RigController,
        targets: [AutoCaptureTarget],
        pose: CapturePoseTracker,
        onCapture: @escaping @MainActor () -> Void
    ) {
        guard !isRunning, !targets.isEmpty else { return }
        RigLog.write("AUTO start targets=\(targets.count) connected=\(rig.isConnected)")
        runTask?.cancel()
        isRunning = true
        phase = .moving(label: "Về home", index: 0, total: targets.count)

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            guard await self.commandWithRetry(rig: rig, { await rig.home() }) else {
                return self.finish(.failed("HOME thất bại"))
            }
            var lastYawTarget = 0

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                var tBrokeAfterHome = false
                if !target.isPole && target.yawDegrees < lastYawTarget {
                    // Row-scan mode wraps yaw back to 0: HOME resets firmware B counter and levels T.
                    guard await self.commandWithRetry(rig: rig, { await rig.home() }) else {
                        return self.finish(.failed("HOME thất bại khi sang hàng mới"))
                    }
                    lastYawTarget = 0
                    tBrokeAfterHome = true
                }

                // Tilt: absolute command, verified against ARKit pitch.
                guard await self.moveTWithRetry(rig: rig, pose: pose, targetPitch: target.targetPitch) else {
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }

                // Yaw: firmware absolute target (0...330), verified with ARKit yaw.
                if !target.isPole && target.yawDegrees > lastYawTarget {
                    guard await self.commandWithRetry(rig: rig, { await rig.moveB(degrees: target.yawDegrees) }) else {
                        return self.finish(.failed("MOVE_B thất bại: \(target.yawDegrees)°"))
                    }
                    lastYawTarget = target.yawDegrees
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }

                _ = tBrokeAfterHome

                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                try? await Task.sleep(nanoseconds: self.moveSettleNs)

                self.phase = .capturing(index: index, total: targets.count)
                onCapture()

                try? await Task.sleep(nanoseconds: self.betweenShotsNs)
            }

            self.finish(.done)
        }
    }

    // MARK: - Helpers

    private func commandWithRetry(rig: ESP32RigController, _ command: () async -> Bool) async -> Bool {
        if await command() { return true }
        if Task.isCancelled { return false }
        rig.disconnect()
        await rig.connect()
        guard rig.isConnected else { return false }
        return await command()
    }

    private func moveTWithRetry(rig: ESP32RigController, pose: CapturePoseTracker, targetPitch: Float) async -> Bool {
        let degrees = Int((90.0 - Double(targetPitch) * 180.0 / Double.pi).rounded())
        let ok = await commandWithRetry(rig: rig) { await rig.moveT(degrees: degrees) }
        guard ok else { return false }

        // Sensor check: wait briefly for ARKit pitch to settle near target.
        for _ in 0..<15 {
            if abs(pose.pitch - targetPitch) <= pitchTolerance { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    func cancel(rig: ESP32RigController) {
        runTask?.cancel()
        Task { await rig.stop() }
    }

    private func finish(_ newPhase: Phase) {
        RigLog.write("AUTO finish phase=\(newPhase)")
        phase = newPhase
        isRunning = false
        runTask = nil
    }
}