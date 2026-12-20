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
            // Only level the 180° tilt servo (T=90). Do NOT call firmware HOME,
            // which resets servo B's tracked angle to 0 without physically moving it.
            let ok = await rig.moveT(degrees: 90)
            guard !Task.isCancelled else { return self.finish(.cancelled) }
            guard ok else { return self.finish(.failed("Cân bằng servo T thất bại/timeout")) }

            try? await Task.sleep(nanoseconds: self.homingSettleNs)

            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                self.phase = .moving(label: target.label, index: index, total: targets.count)

                let tOk = await rig.moveT(degrees: target.pitchDegrees)
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                let bOk = await rig.moveB(degrees: target.yawDegrees)
                guard !Task.isCancelled else {
                    await rig.stop()
                    return self.finish(.cancelled)
                }

                guard tOk, bOk else {
                    return self.finish(.failed("Di chuyển thất bại/timeout"))
                }

                try? await Task.sleep(nanoseconds: self.moveSettleNs)

                self.phase = .capturing(index: index, total: targets.count)
                onCapture()

                try? await Task.sleep(nanoseconds: self.betweenShotsNs)
            }

            self.finish(.done)
        }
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