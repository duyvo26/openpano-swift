//
//  AutoCaptureRunner.swift
//  openpano
//
//  Runs the automated capture sequence on the ESP32 panorama rig:
//  home -> for each target: move T, move B, settle, capture.
//

import Foundation

/// One servo target in the auto-capture sequence.
struct AutoCaptureTarget: Equatable {
    let label: String
    let pitchDegrees: Int // servo T: 0...180 (90 = level)
    let yawDegrees: Int   // servo B: 0...360
}

@Observable
@MainActor
final class AutoCaptureRunner {
    enum Phase: Equatable {
        case idle
        case homing
        case moving(label: String, index: Int, total: Int)
        case capturing(index: Int, total: Int)
        case done
        case failed(String)
        case cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var isRunning = false

    private var runTask: Task<Void, Never>?

    // Timing configuration
    private let homingSettleNs: UInt64 = 200_000_000
    private let moveSettleNs: UInt64 = 150_000_000
    private let betweenShotsNs: UInt64 = 300_000_000

    var statusText: String {
        switch phase {
        case .idle: return ""
        case .homing: return "Đang cân bằng servo T..."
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
        onCapture: @escaping @MainActor () -> Void
    ) {
        guard !isRunning, !targets.isEmpty else { return }
        runTask?.cancel()
        isRunning = true
        phase = .homing

        runTask = Task { [weak self] in
            guard let self else { return }
            guard rig.isConnected else { return self.finish(.failed("Chưa kết nối rig")) }

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                guard await self.moveWithRetry(rig: rig, isTilt: true, degrees: target.pitchDegrees) else {
                    return self.finish(.failed("MOVE_T thất bại: \(target.pitchDegrees)°"))
                }
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                guard await self.moveWithRetry(rig: rig, isTilt: false, degrees: target.yawDegrees) else {
                    return self.finish(.failed("MOVE_B thất bại: \(target.yawDegrees)°"))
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

    /// Move a servo, retrying once after a reconnect if the command times out.
    private func moveWithRetry(rig: ESP32RigController, isTilt: Bool, degrees: Int) async -> Bool {
        let ok = isTilt
            ? await rig.moveT(degrees: degrees)
            : await rig.moveB(degrees: degrees)
        if ok { return true }
        if Task.isCancelled { return false }

        rig.disconnect()
        await rig.connect()
        if !rig.isConnected { return false }

        return isTilt
            ? await rig.moveT(degrees: degrees)
            : await rig.moveB(degrees: degrees)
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