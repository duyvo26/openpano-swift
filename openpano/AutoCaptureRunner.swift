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
        /// Firmware B_START direction that increases ARKit yaw (+1 or -1).
        var positiveDir: Int?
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

    /// Closed-loop rotation using B_START / B_STOP and ARKit yaw feedback.
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: YawState,
        desiredYaw: Float
    ) async -> Bool {
        for _ in 0..<6 {
            if Task.isCancelled { return false }
            let errorDeg = Self.angleDeltaDeg(desiredYaw, pose.yaw)
            if abs(errorDeg) <= yawToleranceDeg { _ = await rig.bStop(); return true }

            let neededSign: Int = errorDeg > 0 ? 1 : -1
            // Pick a firmware direction according to learned positiveDir (default guess: +1 increases yaw).
            let dir = neededSign * (state.positiveDir ?? 1)
            // Slower pulses make fine positioning predictable; overshoot is corrected in reverse.
            let mag = abs(errorDeg) > 25 ? 8 : (abs(errorDeg) > 8 ? 5 : 4)

            guard await rig.bStart(direction: dir, magnitude: mag) else { return false }

            let startYaw = pose.yaw
            var lastYaw = startYaw
            var lastTime = Date()
            let deadline = Date().addingTimeInterval(4.0)

            while Date() < deadline && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 40_000_000)
                let now = Date()
                let curYaw = pose.yaw
                let dt = max(now.timeIntervalSince(lastTime), 0.001)
                let dyaw = Self.angleDeltaDeg(curYaw, lastYaw)
                let speed = dyaw / Float(dt) // deg/s
                lastYaw = curYaw
                lastTime = now

                let movedSinceStart = Self.angleDeltaDeg(curYaw, startYaw)

                // Learn which firmware direction increases yaw on the first movement.
                if state.positiveDir == nil && abs(movedSinceStart) > 1.5 {
                    let movedPositive = movedSinceStart > 0
                    state.positiveDir = movedPositive ? dir : -dir
                }

                let remaining = Self.angleDeltaDeg(desiredYaw, curYaw)
                if abs(remaining) <= yawToleranceDeg { break }

                // If we started moving the wrong way, stop and let the next iteration flip direction.
                if let pd = state.positiveDir, dir != neededSign * pd, abs(movedSinceStart) > 1.5 {
                    break
                }

                // Predictive stop: leave enough angle for ~200ms braking latency.
                let movingTowardTarget = (speed * remaining) > 0
                if movingTowardTarget && abs(speed) > 2 {
                    let predicted = abs(speed) * 0.20
                    if abs(remaining) <= predicted + yawToleranceDeg * 0.5 { break }
                }
            }

            _ = await rig.bStop()
            try? await Task.sleep(nanoseconds: 120_000_000)

            let residual = Self.angleDeltaDeg(desiredYaw, pose.yaw)
            if abs(residual) <= yawToleranceDeg { return true }
            // Overshoot or undershoot: next iteration starts the servo in the needed direction (reverse if overshot).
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