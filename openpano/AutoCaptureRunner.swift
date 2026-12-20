//
//  AutoCaptureRunner.swift
//  openpano
//
//  Automated capture on the ESP32 rig. The app sends only basic control
//  commands known to work (HOME / MOVE_T / MOVE_B) and uses the phone's
//  ARKit pose (yaw/pitch) as feedback to verify position and rotation.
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
    private let yawToleranceDeg: Float = 6.0
    private let pitchTolerance: Float = 0.18    // ~10°

    /// Tracks firmware's internal angleB (starts at 0 after HOME, moves forward only).
    private final class YawState {
        var fwAngle: Float = 0
        var yawDirection: Float?
        var degPerFwDeg: Float = 1   // magnitude: sensor degrees per firmware degree
        var needsTReset = false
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
        runTask?.cancel()
        isRunning = true
        phase = .moving(label: "Chuẩn bị", index: 0, total: targets.count)

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            // HOME levels T (90°) and resets firmware's tracked B angle to 0.
            guard await self.commandWithRetry(rig: rig, { await rig.home() }) else {
                return self.finish(.failed("HOME thất bại"))
            }
            let referenceYaw = pose.yaw
            let state = YawState()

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
                    if state.yawDirection == nil {
                        // First rotation: rotate forward by this target's offset and learn direction.
                        let baseDeg = target.yawOffset * 180.0 / Float.pi
                        let before = pose.yaw
                        guard await self.forwardMove(rig: rig, state: state, degrees: baseDeg) else {
                            return self.finish(.failed("Không quay được servo B"))
                        }
                        try? await Task.sleep(nanoseconds: self.moveSettleNs)
                        let measured = Self.wrapAngle(pose.yaw - before) * 180.0 / Float.pi
                        state.yawDirection = measured >= 0 ? 1 : -1
                        if abs(measured) > 1 {
                            state.degPerFwDeg = max(0.3, min(3.0, abs(measured) / baseDeg))
                        }
                    }

                    guard let dir = state.yawDirection else { continue }
                    let desiredYaw = Self.wrapAngle(referenceYaw + target.yawOffset * dir)
                    guard await self.rotateToYaw(rig: rig, pose: pose, state: state, desiredYaw: desiredYaw) else {
                        return self.finish(.failed("Không quay tới góc mong muốn"))
                    }

                    if state.needsTReset {
                        guard await self.moveTWithRetry(rig: rig, pose: pose, targetPitch: target.targetPitch) else {
                            return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                        }
                        state.needsTReset = false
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

    private func commandWithRetry(rig: ESP32RigController, _ command: () async -> Bool) async -> Bool {
        if await command() { return true }
        if Task.isCancelled { return false }
        rig.disconnect()
        await rig.connect()
        guard rig.isConnected else { return false }
        return await command()
    }

    /// Rotate tilt servo (absolute) and verify ARKit pitch.
    private func moveTWithRetry(rig: ESP32RigController, pose: CapturePoseTracker, targetPitch: Float) async -> Bool {
        let degrees = Int((90.0 - Double(targetPitch) * 180.0 / Double.pi).rounded())
        let ok = await commandWithRetry(rig: rig) { await rig.moveT(degrees: degrees) }
        guard ok else { return false }

        for _ in 0..<15 {
            if abs(pose.pitch - targetPitch) <= pitchTolerance { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    /// Forward-only rotation using firmware MOVE_B|target while tracking its internal angle.
    /// Wraps past 360° by calling HOME (resets firmware counter; T must be restored afterwards).
    private func forwardMove(rig: ESP32RigController, state: YawState, degrees: Float) async -> Bool {
        var deg = Int(degrees.rounded())
        if deg <= 0 { deg += 360 }
        deg = max(1, min(360, deg))

        var target = state.fwAngle + Float(deg)
        if target > 360.0 {
            // Wrap firmware counter. HOME also levels T; caller restores T afterwards.
            let okHome = await commandWithRetry(rig: rig, { await rig.home() })
            guard okHome else { return false }
            state.fwAngle = 0
            state.needsTReset = true
            target = Float(deg)
            if target > 360.0 { target = 360.0 }
        }

        let targetInt = max(1, min(360, Int(target.rounded())))
        // Ensure target is strictly greater than firmware's angle for forward motion.
        if Float(targetInt) <= state.fwAngle && state.fwAngle < 360 {
            // Already at/past target; nothing to do.
            return true
        }
        let ok = await commandWithRetry(rig: rig) { await rig.moveB(degrees: targetInt) }
        if ok { state.fwAngle = Float(targetInt) }
        return ok
    }

    /// Closed-loop yaw correction using ARKit yaw feedback + forward-only rotation.
    private func rotateToYaw(
        rig: ESP32RigController,
        pose: CapturePoseTracker,
        state: YawState,
        desiredYaw: Float
    ) async -> Bool {
        guard let dir = state.yawDirection else { return false }
        for _ in 0..<3 {
            if Task.isCancelled { return false }
            let errorDeg = Self.wrapAngle(desiredYaw - pose.yaw) * 180.0 / Float.pi
            if abs(errorDeg) <= yawToleranceDeg { return true }

            // Forward firmware degrees needed: sensor change = dir * degPerFwDeg * cmd
            var cmd = errorDeg * dir / state.degPerFwDeg
            if cmd < 0 {
                if abs(errorDeg) <= yawToleranceDeg * 1.6 { return true }
                cmd += 360
            }
            guard await forwardMove(rig: rig, state: state, degrees: cmd) else { return false }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        let finalErr = abs(Self.wrapAngle(desiredYaw - pose.yaw) * 180.0 / Float.pi)
        return finalErr <= yawToleranceDeg * 2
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