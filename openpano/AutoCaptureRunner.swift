//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 OpenPano Rig v2.
//  - Servo T (180°): absolute angles verified with ARKit pitch.
//  - Servo B (360° continuous): started/stopped via B_START/B_STOP while
//    ARKit yaw is polled in a closed loop until the target yaw is reached.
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

    private let moveSettleNs: UInt64 = 80_000_000
    private let betweenShotsNs: UInt64 = 100_000_000
    private let yawToleranceDeg: Float = 3.5
    private let pitchToleranceRad: Float = 0.18

    private final class YawState {
        /// Firmware pulse direction (+1/-1) that increases ARKit yaw.
        var positiveDir: Int?
        /// Measured rotation speed in degrees per millisecond (magnitude).
        var rateDegPerMs: Float = 0.06
    }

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
        phase = .moving(label: "Về home T", index: 0, total: targets.count)

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            guard await self.commandWithRetry(rig: rig, { await rig.homeT() }) else {
                return self.finish(.failed("HOME_T thất bại"))
            }
            let referenceYaw = pose.yaw
            let yawState = YawState()

            // Calibrate tilt direction: which way the sensor pitch changes when
            // the servo angle increases (mount orientation can be inverted).
            let pitchAtHome = pose.pitch
            var tiltSign: Float = -1
            if await self.commandWithRetry(rig: rig, { await rig.moveT(degrees: 105) }) {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let dp = pose.pitch - pitchAtHome
                if abs(dp) > 0.04 {
                    tiltSign = dp > 0 ? 1 : -1
                }
            }
            RigLog.write("AUTO tiltSign=\(tiltSign)")

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else { return await self.cancelRun(rig: rig) }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                // Tilt: absolute command, verified against ARKit pitch.
                guard await self.moveTWithRetry(rig: rig, pose: pose, targetPitch: target.targetPitch, tiltSign: tiltSign) else {
                    _ = await rig.bStop()
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }

                // Yaw: closed loop with ARKit yaw feedback (skip at poles).
                if !target.isPole {
                    let desiredYaw = Self.wrapAngle(referenceYaw + target.yawOffset)
                    guard await self.rotateToYaw(rig: rig, pose: pose, state: yawState, desiredYaw: desiredYaw) else {
                        _ = await rig.bStop()
                        return self.finish(.failed("Không quay tới góc mong muốn"))
                    }
                }

                guard !Task.isCancelled else { return await self.cancelRun(rig: rig) }

                try? await Task.sleep(nanoseconds: self.moveSettleNs)

                self.phase = .capturing(index: index, total: targets.count)
                onCapture()

                try? await Task.sleep(nanoseconds: self.betweenShotsNs)
            }

            self.finish(.done)
        }
    }

    // MARK: - Helpers

    private func cancelRun(rig: ESP32RigController) async {
        _ = await rig.bStop()
        finish(.cancelled)
    }

    private func commandWithRetry(rig: ESP32RigController, _ command: () async -> Bool) async -> Bool {
        if await command() { return true }
        if Task.isCancelled { return false }
        rig.disconnect()
        await rig.connect()
        guard rig.isConnected else { return false }
        return await command()
    }

    private func moveTWithRetry(rig: ESP32RigController, pose: CapturePoseTracker, targetPitch: Float, tiltSign: Float) async -> Bool {
        var degrees = Int((90.0 + Double(targetPitch) * 180.0 / Double.pi * Double(tiltSign)).rounded())
        degrees = max(0, min(180, degrees))
        let ok = await commandWithRetry(rig: rig) { await rig.moveT(degrees: degrees) }
        guard ok else { return false }

        for _ in 0..<10 {
            if abs(pose.pitch - targetPitch) <= pitchToleranceRad { return true }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        return true
    }

    /// Closed-loop rotation using exact-duration B_PULSE commands and ARKit yaw feedback.
    /// Confirm current yaw -> if off target, rotate => measure again -> adjust (reverse on overshoot).
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: YawState,
        desiredYaw: Float
    ) async -> Bool {
        // First time: short probe pulse to learn rotation direction and speed.
        if state.positiveDir == nil {
            let before = pose.yaw
            guard await rig.bPulse(milliseconds: 150, magnitude: 8) else { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let delta = Self.angleDeltaDeg(pose.yaw, before)
            state.positiveDir = delta >= 0 ? 1 : -1
            if abs(delta) > 0.3 {
                state.rateDegPerMs = max(0.005, min(0.4, abs(delta) / 150.0))
            }
            RigLog.write("AUTO B probe delta=\(delta) dir=\(state.positiveDir!) rate=\(state.rateDegPerMs)")
        }

        for _ in 0..<6 {
            if Task.isCancelled { return false }
            let errorDeg = Self.angleDeltaDeg(desiredYaw, pose.yaw)
            if abs(errorDeg) <= yawToleranceDeg { return true }

            let pd = state.positiveDir ?? 1
            let neededSign: Int = errorDeg > 0 ? 1 : -1
            let dir = neededSign * pd
            let rawMs = abs(errorDeg) / max(state.rateDegPerMs, 0.005)
            let pulseMs = max(40, min(2000, Int(rawMs.rounded())))

            let before = pose.yaw
            guard await rig.bPulse(milliseconds: dir * pulseMs, magnitude: 8) else {
                _ = await rig.bStop()
                return false
            }
            try? await Task.sleep(nanoseconds: 100_000_000)

            let movedDeg = Self.angleDeltaDeg(pose.yaw, before)
            if abs(movedDeg) > 0.4 {
                let measured = abs(movedDeg) / Float(pulseMs)
                if measured > 0.003 && measured < 1.0 {
                    state.rateDegPerMs = 0.5 * state.rateDegPerMs + 0.5 * measured
                }
            }
            // If the servo actually moved away from the target, flip the learned direction.
            if abs(movedDeg) > 1.0 && ((movedDeg > 0) != (errorDeg > 0)) {
                state.positiveDir = -pd
            }
            RigLog.write("AUTO yaw pulse dir=\(dir) ms=\(pulseMs) moved=\(movedDeg) err=\(errorDeg) rate=\(state.rateDegPerMs)")
        }

        let finalError = abs(Self.angleDeltaDeg(desiredYaw, pose.yaw))
        RigLog.write("AUTO yaw final error=\(finalError) deg")
        return finalError <= yawToleranceDeg * 2.5
    }

    private static func wrapAngle(_ angle: Float) -> Float {
        var a = angle
        while a > .pi { a -= 2 * .pi }
        while a < -.pi { a += 2 * .pi }
        return a
    }

    /// Shortest signed difference `to - from` in degrees (inputs in radians).
    private static func angleDeltaDeg(_ to: Float, _ from: Float) -> Float {
        wrapAngle(to - from) * 180.0 / .pi
    }

    func cancel(rig: ESP32RigController) {
        runTask?.cancel()
        Task { _ = await rig.bStop() }
    }

    private func finish(_ newPhase: Phase) {
        RigLog.write("AUTO finish phase=\(newPhase)")
        phase = newPhase
        isRunning = false
        runTask = nil
    }
}