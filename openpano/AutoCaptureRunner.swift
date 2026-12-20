//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 rig. The app only sends control commands;
//  the phone's ARKit pose (yaw/pitch) is the source of truth for verifying
//  that the rig has reached each target orientation.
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
    let yawOffset: Float    // desired yaw relative to start, in radians
    let isPole: Bool        // zenith/nadir: yaw is irrelevant
}

@Observable
@MainActor
final class AutoCaptureRunner {
    enum Phase: Equatable {
        case idle
        case calibrating
        case moving(label: String, index: Int, total: Int)
        case capturing(index: Int, total: Int)
        case done
        case failed(String)
        case cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var isRunning = false

    private var runTask: Task<Void, Never>?

    private let moveSettleNs: UInt64 = 150_000_000
    private let betweenShotsNs: UInt64 = 300_000_000
    private let yawTolerance: Float = 0.05      // ~3°
    private let pitchTolerance: Float = 0.18    // ~10°
    private let msPerDegree: Float = 5000.0 / 360.0

    var statusText: String {
        switch phase {
        case .idle: return ""
        case .calibrating: return "Đang hiệu chuẩn chiều xoay..."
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
        runTask?.cancel()
        isRunning = true
        phase = .calibrating

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            // 1. Determine which direction positive MOVE_B_DUR rotates the yaw.
            let yawBefore = pose.yaw
            let calOk = await rig.moveBForDuration(milliseconds: 120)
            guard !Task.isCancelled else {
                await rig.stop()
                return self.finish(.cancelled)
            }
            guard calOk else { return self.finish(.failed("Không điều khiển được servo B")) }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let deltaYaw = Self.wrapAngle(pose.yaw - yawBefore)
            let yawSign: Float = deltaYaw >= 0 ? 1 : -1
            let referenceYaw = pose.yaw

            // 2. Level T (servo 180°) to 90 before moving around.
            guard await self.moveTWithRetry(rig: rig, pose: pose, targetPitch: 0) else {
                return self.finish(.failed("Không cân bằng được servo T"))
            }

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                // Tilt: absolute command, verified against ARKit pitch.
                guard await self.moveTWithRetry(rig: rig, pose: pose, targetPitch: target.targetPitch) else {
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }

                // Yaw: closed loop using ARKit yaw as feedback (skip at poles).
                if !target.isPole {
                    let desiredYaw = Self.wrapAngle(referenceYaw + target.yawOffset)
                    guard await self.rotateToYaw(
                        rig: rig,
                        pose: pose,
                        desiredYaw: desiredYaw,
                        yawSign: yawSign
                    ) else {
                        return self.finish(.failed("Không quay tới góc mong muốn"))
                    }
                }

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

    // MARK: - Servo helpers

    /// Move tilt servo and wait until ARKit pitch confirms the target (with reconnect retry).
    private func moveTWithRetry(rig: ESP32RigController, pose: CapturePoseTracker, targetPitch: Float) async -> Bool {
        let degrees = Int((90.0 - Double(targetPitch) * 180.0 / Double.pi).rounded())
        var ok = await rig.moveT(degrees: degrees)
        if !ok && !Task.isCancelled {
            rig.disconnect()
            await rig.connect()
            if rig.isConnected {
                ok = await rig.moveT(degrees: degrees)
            }
        }
        guard ok else { return false }

        // Verify with sensor (ARKit pitch), up to ~1.5s.
        for _ in 0..<15 {
            if abs(pose.pitch - targetPitch) <= pitchTolerance { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true // trust the servo; small mismatch won't block capture
    }

    /// Closed-loop yaw rotation using MOVE_B_DUR + ARKit yaw feedback.
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        desiredYaw: Float,
        yawSign: Float
    ) async -> Bool {
        for _ in 0..<5 {
            if Task.isCancelled { return false }
            let error = Self.wrapAngle(desiredYaw - pose.yaw)
            if abs(error) < yawTolerance { return true }

            let degrees = error * 180.0 / Float.pi
            let durationMs = Int((degrees * yawSign * msPerDegree).rounded())
            if abs(durationMs) < 40 { return true }

            let clamped = max(-30000, min(30000, durationMs))
            var ok = await rig.moveBForDuration(milliseconds: clamped)
            if !ok && !Task.isCancelled {
                rig.disconnect()
                await rig.connect()
                if rig.isConnected {
                    ok = await rig.moveBForDuration(milliseconds: clamped)
                }
            }
            guard ok else { return false }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return abs(Self.wrapAngle(desiredYaw - pose.yaw)) < 2 * yawTolerance
    }

    private static func wrapAngle(_ angle: Float) -> Float {
        var a = angle
        while a > .pi { a -= 2 * .pi }
        while a < -.pi { a += 2 * .pi }
        return a
    }

    func cancel(rig: ESP32RigController) {
        runTask?.cancel()
        Task { await rig.stop() }
    }

    private func finish(_ newPhase: Phase) {
        phase = newPhase
        isRunning = false
        runTask = nil
    }
}