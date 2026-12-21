//
//  AutoRigView.swift
//  openpano
//
//  Auto-move capture UI driven by the ESP32 panorama rig.
//

import SwiftUI

struct AutoRigOverlay: View {
    let targets: [AutoCaptureTarget]
    let pose: CapturePoseTracker
    let onCapture: @MainActor () -> Void

    @State private var rig = ESP32RigController.shared
    @State private var runner = AutoCaptureRunner()
    @State private var debugLog: [String] = []

    var body: some View {
        GeometryReader { geo in
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()

            VStack(spacing: 16) {
                Text(rig.isConnected ? "Rig đã kết nối" : (runner.isRunning ? "Đang kết nối lại rig..." : "Chưa kết nối rig"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.white)

                if rig.isConnected || runner.isRunning {
                    if runner.isRunning {
                        Text(runner.statusText)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.yellow)
                            .multilineTextAlignment(.center)
                        Button(action: { runner.cancel(rig: rig) }) {
                            Text("Dừng")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 26)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Color.red.opacity(0.85)))
                        }
                    } else {
                        Text("\(targets.count) ảnh sẽ chụp")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.8))
                        Button(action: startAutoCapture) {
                            Text("Bắt đầu auto capture")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 32)
                                .padding(.vertical, 16)
                                .background(Capsule().fill(Color.white))
                        }
                        if !runner.statusText.isEmpty {
                            Text(runner.statusText)
                                .font(.system(size: 13))
                                .foregroundColor(.yellow)
                        }
                    }
                } else if rig.state == .connecting {
                    HStack(spacing: 10) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                        Text("Đang kết nối \(ESP32RigController.deviceName)...")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .transition(.opacity)
                } else {
                    Button(action: { Task { await rig.connect() } }) {
                        Text("Kết nối rig")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 32)
                            .padding(.vertical, 16)
                            .background(Capsule().fill(Color.white))
                    }
                    if case .error(let msg) = rig.state {
                        Text(msg)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                    }
                }

                if !debugLog.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(debugLog.indices, id: \.self) { i in
                            Text(debugLog[i])
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white)
                        }
                    }
                    .padding(8)
                    .background(Color.black.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(10)
            .animation(.easeInOut(duration: 0.2), value: rig.state)
            .rotationEffect(.degrees(-90))
            .position(x: geo.size.width / 2, y: geo.size.height - 230)
        }
        }
        .onAppear {
            rig.onSend = { cmd in
                DispatchQueue.main.async {
                    debugLog.append(">>> \(cmd)")
                    if debugLog.count > 4 { debugLog.removeFirst() }
                }
            }
            rig.onReceive = { line in
                DispatchQueue.main.async {
                    debugLog.append("<<< \(line)")
                    if debugLog.count > 4 { debugLog.removeFirst() }
                }
            }
            rig.onSendError = { err in
                DispatchQueue.main.async {
                    debugLog.append("ERR: \(err)")
                    if debugLog.count > 10 { debugLog.removeFirst() }
                }
            }
        }
        .onDisappear {
            if runner.isRunning { runner.cancel(rig: rig) }
        }
    }

    private func startAutoCapture() {
        guard rig.isConnected, !runner.isRunning else { return }
        runner.start(rig: rig, targets: targets, pose: pose, onCapture: onCapture)
    }
}