//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 OpenPano Rig v2.
//  - Servo T (180°): closed-loop tilt control driven by ARKit pitch feedback.
//  - Servo B (360° continuous): started/stopped via B_START/B_STOP while
//    ARKit yaw is polled in a closed loop until the target yaw is reached.
//

import Foundation
import simd

/// Live camera pose sampled from ARKit, with a short rolling history used to
/// decide when the camera is mechanically stable and AF/AE have settled.
@Observable
@MainActor
final class CapturePoseTracker {
    private struct Sample {
        let time: TimeInterval
        let yaw: Float
        let pitch: Float
        let position: simd_float3
        let exposure: Double
        let sharpness: Float
    }

    var yaw: Float = 0
    var pitch: Float = 0
    private(set) var exposure: Double = 0
    private(set) var sharpness: Float = 0
    private var samples: [Sample] = []

    /// Called from the ARSession delegate on every frame.
    func update(yaw: Float, pitch: Float, position: simd_float3, exposure: Double, sharpness: Float) {
        self.yaw = yaw
        self.pitch = pitch
        self.exposure = exposure
        self.sharpness = sharpness
        let now = Date().timeIntervalSinceReferenceDate
        samples.append(Sample(time: now, yaw: yaw, pitch: pitch, position: position, exposure: exposure, sharpness: sharpness))
        // Keep ~2 seconds of history.
        let cutoff = now - 2.0
        if let first = samples.firstIndex(where: { $0.time >= cutoff }), first > 0 {
            samples.removeFirst(first)
        }
    }

    private func samplesInWindow(_ window: TimeInterval) -> ArraySlice<Sample> {
        guard let last = samples.last else { return [] }
        let cutoff = last.time - window
        var idx = samples.count - 1
        while idx > 0 && samples[idx - 1].time >= cutoff { idx -= 1 }
        return samples[idx...]
    }

    private static func angleDelta(_ a: Float, _ b: Float) -> Float {
        var d = a - b
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return abs(d)
    }

    /// Camera pose is nearly constant over the window (no servo motion / vibration).
    func isMotionStable(window: TimeInterval = 0.35) -> Bool {
        guard let last = samples.last else { return false }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - last.time < 0.4 else { return false }   // frames must be fresh
        let ws = samplesInWindow(window)
        guard let first = ws.first, last.time - first.time >= window * 0.9, ws.count >= 6 else { return false }
        for s in ws {
            if Self.angleDelta(s.yaw, last.yaw) > 0.0035 { return false }   // ~0.2°
            if abs(s.pitch - last.pitch) > 0.0035 { return false }
            if simd_distance(s.position, last.position) > 0.002 { return false } // 2 mm
        }
        return true
    }

    /// Pose + exposure + focus (sharpness proxy) are all nearly constant.
    /// Waits until autofocus and auto-exposure have stopped adjusting.
    func isCaptureStable(window: TimeInterval = 0.55) -> Bool {
        guard let last = samples.last else { return false }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - last.time < 0.4 else { return false }
        let ws = samplesInWindow(window)
        guard let first = ws.first, last.time - first.time >= window * 0.9, ws.count >= 8 else { return false }
        let lastExp = max(last.exposure, 1e-4)
        let lastSharp = max(last.sharpness, 1e-3)
        for s in ws {
            if Self.angleDelta(s.yaw, last.yaw) > 0.0035 { return false }
            if abs(s.pitch - last.pitch) > 0.0035 { return false }
            if simd_distance(s.position, last.position) > 0.002 { return false }
            if abs(s.exposure - last.exposure) / lastExp > 0.03 { return false }
            if last.sharpness > 0.5,
               abs(s.sharpness - last.sharpness) / lastSharp > 0.08 { return false }
        }
        return true
    }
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

    /// Minimum imaging settle after motion stops (lets AF/AE react), before
    /// checking for a stable pose + exposure + sharpness window.
    private let imagingSettleMinNs: UInt64 = 450_000_000
    private let motionStableTimeoutNs: UInt64 = 4_000_000_000
    private let imagingStableTimeoutNs: UInt64 = 4_000_000_000
    private let betweenShotsNs: UInt64 = 100_000_000
    private let yawToleranceDeg: Float = 3.5
    private let tiltToleranceRad: Float = 0.06
    private let tiltPoleToleranceRad: Float = 0.22
    private let tiltMaxErrorRad: Float = 0.18

    private final class YawState {
        /// Firmware pulse direction (+1/-1) that increases ARKit yaw.
        var positiveDir: Int?
        /// Measured rotation speed in degrees per millisecond (magnitude).
        var rateDegPerMs: Float = 0.06
    }

    private final class TiltState {
        /// ARKit pitch (radians) measured while servo T is at 90° (home).
        var pitchAtHome: Float = 0
        /// Signed Δpitch (radians) per +1° of servo T angle.
        var slopeRadPerDeg: Float = -.pi / 180
        /// Last commanded servo T angle in degrees.
        var lastAngleDeg: Int = 105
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
        onCapture: @escaping @MainActor () -> Bool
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
            let tiltState = TiltState()

            // Calibrate the servo T <-> ARKit pitch relationship (home pitch,
            // direction and slope) with a 90° -> 105° probe.
            guard await self.calibrateTilt(rig: rig, pose: pose, state: tiltState) else {
                _ = await rig.bStop()
                return self.finish(.failed("Hiệu chuẩn T thất bại"))
            }

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else { return await self.cancelRun(rig: rig) }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                // Tilt: closed-loop control driven by the ARKit pitch sensor.
                let tiltTolerance = target.isPole ? self.tiltPoleToleranceRad : self.tiltToleranceRad
                guard await self.rotateToPitch(
                    rig: rig,
                    pose: pose,
                    state: tiltState,
                    targetPitch: target.targetPitch,
                    tolerance: tiltTolerance
                ) else {
                    _ = await rig.bStop()
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }

                // Yaw: closed loop with ARKit yaw feedback (skip at poles).
                if !target.isPole {
                    let desiredYaw = Self.wrapAngle(referenceYaw + target.yawOffset)
                    guard await self.rotateToYaw(
                        rig: rig,
                        pose: pose,
                        state: yawState,
                        tiltState: tiltState,
                        desiredYaw: desiredYaw
                    ) else {
                        _ = await rig.bStop()
                        return self.finish(.failed("Không quay tới góc mong muốn"))
                    }
                }

                // Re-verify tilt before capturing (pitch can drift during yaw, or
                // a BLE reconnect may have homed the tilt servo).
                guard await self.rotateToPitch(
                    rig: rig,
                    pose: pose,
                    state: tiltState,
                    targetPitch: target.targetPitch,
                    tolerance: tiltTolerance
                ) else {
                    _ = await rig.bStop()
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }

                guard !Task.isCancelled else { return await self.cancelRun(rig: rig) }

                // Stability gate: wait for the servos to settle AND for
                // autofocus / auto-exposure to converge before the shot.
                await self.waitForStableCapture(pose: pose)

                self.phase = .capturing(index: index, total: targets.count)
                var captured = false
                for attempt in 0..<3 {
                    if onCapture() {
                        captured = true
                        break
                    }
                    RigLog.write("AUTO capture failed attempt=\(attempt + 1) target=\(target.label)")
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    await self.waitForStableCapture(pose: pose)
                }
                if !captured {
                    RigLog.write("AUTO capture missing target=\(target.label) pitch=\(target.pitchDegrees)")
                    _ = await rig.bStop()
                    return self.finish(.failed("Không chụp được ảnh: \(target.label)"))
                }
                RigLog.write("AUTO captured target=\(target.label) yawDeg=\(pose.yaw * 180 / .pi) pitchDeg=\(pose.pitch * 180 / .pi) exposure=\(pose.exposure) sharpness=\(pose.sharpness)")

                try? await Task.sleep(nanoseconds: self.betweenShotsNs)
            }

            self.finish(.done)
        }
    }

    // MARK: - Helpers

    /// Two-phase capture gate:
    /// 1. Wait until ARKit pose (yaw/pitch/translation) stops changing.
    /// 2. Wait until exposure and focus sharpness stop changing too, so the
    ///    autofocus / auto-exposure transition is finished before the frame is taken.
    private func waitForStableCapture(pose: CapturePoseTracker) async {
        let motionDeadline = Date().addingTimeInterval(Double(motionStableTimeoutNs) / 1_000_000_000)
        while Date() < motionDeadline {
            if Task.isCancelled { return }
            if pose.isMotionStable(window: 0.35) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let motionStable = pose.isMotionStable(window: 0.35)
        RigLog.write("AUTO motion stable=\(motionStable) yawDeg=\(pose.yaw * 180 / .pi) pitchDeg=\(pose.pitch * 180 / .pi)")

        let startImaging = Date()
        let imagingDeadline = Date().addingTimeInterval(Double(imagingStableTimeoutNs) / 1_000_000_000)
        while Date() < imagingDeadline {
            if Task.isCancelled { return }
            let elapsed = Date().timeIntervalSince(startImaging)
            if elapsed >= Double(imagingSettleMinNs) / 1_000_000_000, pose.isCaptureStable(window: 0.55) {
                RigLog.write("AUTO capture stable wait=\(String(format: "%.2f", elapsed))s exposure=\(pose.exposure) sharpness=\(pose.sharpness)")
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        RigLog.write("AUTO capture stability timeout; capturing anyway yawDeg=\(pose.yaw * 180 / .pi) pitchDeg=\(pose.pitch * 180 / .pi)")
    }

    private func cancelRun(rig: ESP32RigController) async {
        _ = await rig.bStop()
        finish(.cancelled)
    }

    private func commandWithRetry(rig: ESP32RigController, _ command: () async -> Bool) async -> Bool {
        if await command() { return true }
        if Task.isCancelled { return false }
        if !rig.isConnected {
            // Unexpected BLE drop: reconnect directly to the known peripheral.
            await rig.connect()
        } else {
            rig.disconnect()
            await rig.connect()
        }
        guard rig.isConnected else { return false }
        return await command()
    }

    /// Reconnect after an unexpected BLE drop. If the ESP32 rebooted, its tilt
    /// servo is back at home, so re-home and reset the tilt baseline.
    private func reconnectAfterDrop(rig: ESP32RigController, tiltState: TiltState) async -> Bool {
        RigLog.write("AUTO BLE reconnect start")
        if rig.isConnected { rig.disconnect() }
        await rig.connect()
        guard rig.isConnected else {
            RigLog.write("AUTO BLE reconnect failed")
            return false
        }
        _ = await rig.bStop()
        if await rig.homeT() {
            tiltState.lastAngleDeg = 90
        }
        RigLog.write("AUTO BLE reconnect ok")
        return true
    }

    /// Probe the servo T <-> ARKit pitch mapping: measure pitch at home (90°),
    /// move to 105° and derive the signed Δpitch per servo degree.
    private func calibrateTilt(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: TiltState
    ) async -> Bool {
        try? await Task.sleep(nanoseconds: 150_000_000)
        let homePitch = pose.pitch
        state.pitchAtHome = homePitch

        guard await commandWithRetry(rig: rig, { await rig.moveT(degrees: 105) }) else { return false }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let dp = pose.pitch - homePitch

        var slope = -Float.pi / 180.0
        if abs(dp) >= 0.03 {
            let measured = dp / 15.0
            let magnitude = max(0.005, min(0.035, abs(measured)))
            slope = measured >= 0 ? magnitude : -magnitude
        }
        state.slopeRadPerDeg = slope
        state.lastAngleDeg = 105
        RigLog.write("AUTO T calibrate homePitchDeg=\(homePitch * 180 / .pi) slopeDegPerDeg=\(slope * 180 / .pi)")
        return true
    }

    /// Closed-loop tilt: command T -> measure ARKit pitch -> correct until the
    /// target pitch is reached (or the servo range saturates).
    private func rotateToPitch(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: TiltState,
        targetPitch: Float,
        tolerance: Float
    ) async -> Bool {
        for _ in 0..<6 {
            if Task.isCancelled { return false }

            let error = targetPitch - pose.pitch
            if abs(error) <= tolerance {
                RigLog.write("AUTO T reached target=\(targetPitch * 180 / .pi) pitch=\(pose.pitch * 180 / .pi) errDeg=\(error * 180 / .pi)")
                return true
            }

            // Absolute model (independent of the previous angle, so it stays
            // correct even after a BLE reconnect homed the servo).
            let rawAngle = 90.0 + (targetPitch - state.pitchAtHome) / state.slopeRadPerDeg
            let desired = max(0, min(180, Int(rawAngle.rounded())))
            if desired == state.lastAngleDeg {
                RigLog.write("AUTO T saturated angle=\(desired) errDeg=\(error * 180 / .pi)")
                break
            }

            let previousAngle = state.lastAngleDeg
            let beforePitch = pose.pitch
            guard await commandWithRetry(rig: rig, { await rig.moveT(degrees: desired) }) else { return false }
            try? await Task.sleep(nanoseconds: 120_000_000)

            let newPitch = pose.pitch
            let dA = Float(desired - previousAngle)
            let dP = newPitch - beforePitch
            if abs(dA) >= 2, abs(dP) >= 0.008 {
                let measured = dP / dA
                if abs(measured) >= 0.005, abs(measured) <= 0.035 {
                    state.slopeRadPerDeg = 0.5 * state.slopeRadPerDeg + 0.5 * measured
                }
            }
            state.lastAngleDeg = desired
            RigLog.write("AUTO T target=\(targetPitch * 180 / .pi) angle=\(desired) pitch=\(newPitch * 180 / .pi) errDeg=\((targetPitch - newPitch) * 180 / .pi) slopeDegPerDeg=\(state.slopeRadPerDeg * 180 / .pi)")
        }

        let finalError = abs(targetPitch - pose.pitch)
        RigLog.write("AUTO T final errorDeg=\(finalError * 180 / .pi)")
        return finalError <= tiltMaxErrorRad
    }

    /// Closed-loop rotation using exact-duration B_PULSE commands and ARKit yaw feedback.
    /// Confirm current yaw -> if off target, rotate => measure again -> adjust (reverse on overshoot).
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: YawState,
        tiltState: TiltState,
        desiredYaw: Float
    ) async -> Bool {
        // First time: short probe pulse to learn rotation direction and speed.
        if state.positiveDir == nil {
            let before = pose.yaw
            if !(await rig.bPulse(milliseconds: 150, magnitude: 8)) {
                guard await reconnectAfterDrop(rig: rig, tiltState: tiltState) else { return false }
                guard await rig.bPulse(milliseconds: 150, magnitude: 8) else { return false }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let delta = Self.angleDeltaDeg(pose.yaw, before)
            state.positiveDir = delta >= 0 ? 1 : -1
            if abs(delta) > 0.3 {
                state.rateDegPerMs = max(0.005, min(0.4, abs(delta) / 150.0))
            }
            RigLog.write("AUTO B probe delta=\(delta) dir=\(state.positiveDir!) rate=\(state.rateDegPerMs)")
        }

        for _ in 0..<8 {
            if Task.isCancelled { return false }
            let errorDeg = Self.angleDeltaDeg(desiredYaw, pose.yaw)
            if abs(errorDeg) <= yawToleranceDeg { return true }

            let pd = state.positiveDir ?? 1
            let neededSign: Int = errorDeg > 0 ? 1 : -1
            let dir = neededSign * pd
            let rawMs = abs(errorDeg) / max(state.rateDegPerMs, 0.005)
            let pulseMs = max(40, min(2000, Int(rawMs.rounded())))

            let before = pose.yaw
            if !(await rig.bPulse(milliseconds: dir * pulseMs, magnitude: 8)) {
                RigLog.write("AUTO BLE lost during pulse; reconnecting")
                guard await reconnectAfterDrop(rig: rig, tiltState: tiltState) else {
                    _ = await rig.bStop()
                    return false
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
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