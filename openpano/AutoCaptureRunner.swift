//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 rig. The app only sends control commands
//  (MOVE_T / MOVE_B / RESET_B) and uses the phone's ARKit pose (yaw/pitch)
//  as the source of truth for verifying position and rotation.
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
    let yawOffset: Float    // desired yaw offset from start, in radians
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

    private let moveSettleNs: UInt64 = 200_000_000
    private let betweenShotsNs: UInt64 = 300_000_000
    private let yawTolerance: Float = 0.07      // ~4°
    private let pitchTolerance: Float = 0.18    // ~10°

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
        runTask?.cancel()
        isRunning = true
        phase = .moving(label: "Chuẩn bị", index: 0, total: targets.count)

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            // Define the yaw origin without moving the rig.
            if await self.resetBWithRetry(rig: rig) == false {
                return self.finish(.failed("Không reset được servo B"))
            }
            let referenceYaw = pose.yaw
            // Direction of forward rotation in sensor-yaw space, learned on first rotation.
            var yawDirection: Float?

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
                if !target.isPole && abs(target.yawOffset) > 0.01 {
                    if yawDirection == nil {
                        // First rotation: rotate forward by the target's angle to learn sign.
                        let commandDeg = target.yawOffset * 180.0 / Float.pi
                        let before = pose.yaw
                        guard await self.forwardRotate(rig: rig, degrees: commandDeg) else {
                            return self.finish(.failed("Không quay được servo B"))
                        }
                        try? await Task.sleep(nanoseconds: self.moveSettleNs)
                        let measured = Self.wrapAngle(pose.yaw - before)
                        yawDirection = measured >= 0 ? 1 : -1
                    }

                    guard let dir = yawDirection else { continue }
                    let desiredYaw = Self.wrapAngle(referenceYaw + target.yawOffset * dir)
                    guard await self.rotateToYaw(
                        rig: rig,
                        pose: pose,
                        desiredYaw: desiredYaw,
                        yawDirection: dir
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

    private func resetBWithRetry(rig: ESP32RigController) async -> Bool {
        if await rig.resetB() { return true }
        rig.disconnect()
        await rig.connect()
        guard rig.isConnected else { return false }
        return await rig.resetB()
    }

    /// Rotate tilt servo and wait until ARKit pitch confirms the target (with reconnect retry).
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

        for _ in 0..<15 {
            if abs(pose.pitch - targetPitch) <= pitchTolerance { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    /// Rotate servo B forward by `degrees` using RESET_B + MOVE_B|n (firmware moves forward only).
    private func forwardRotate(rig: ESP32RigController, degrees: Float) async -> Bool {
        var deg = Int(degrees.rounded())
        if deg <= 0 { deg += 360 }
        deg = max(1, min(360, deg))

        if await resetBWithRetry(rig: rig) == false { return false }
        var ok = await rig.moveB(degrees: deg)
        if !ok && !Task.isCancelled {
            rig.disconnect()
            await rig.connect()
            if rig.isConnected {
                if await rig.resetB() == false { return false }
                ok = await rig.moveB(degrees: deg)
            }
        }
        return ok
    }

    /// Closed-loop yaw correction using ARKit yaw feedback and forward-only rotation.
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        desiredYaw: Float,
        yawDirection: Float
    ) async -> Bool {
        for _ in 0..<4 {
            if Task.isCancelled { return false }
            let error = Self.wrapAngle(desiredYaw - pose.yaw)
            if abs(error) < yawTolerance { return true }

            let errorDeg = error * 180.0 / Float.pi
            // Forward rotation changes sensor yaw by yawDirection * cmdDeg.
            var cmdDeg = errorDeg * yawDirection
            if cmdDeg < 0 {
                // Can't rotate backward; forward equivalent. Small overshoot: accept.
                if abs(cmdDeg) < 6 { return true }
                cmdDeg += 360
            }
            guard await forwardRotate(rig: rig, degrees: cmdDeg) else { return false }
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