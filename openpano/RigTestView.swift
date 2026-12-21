//
//  RigTestView.swift
//  openpano
//
//  Manual test page for the ESP32 OpenPano Rig v2.
//

import SwiftUI

struct RigTestView: View {
    @State private var rig = ESP32RigController.shared
    @State private var log: [String] = []
    @State private var targetT: Double = 90
    @State private var bMag: Double = 10
    @State private var rawCommand: String = "STATUS"

    var body: some View {
        Form {
            Section("Kết nối") {
                HStack {
                    Text(stateText)
                        .foregroundColor(rig.isConnected ? .green : (rig.state == .connecting ? .orange : .red))
                    Spacer()
                    if rig.state == .connecting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button(rig.isConnected ? "Ngắt" : "Kết nối") {
                            Task {
                                if rig.isConnected { rig.disconnect() }
                                else { await rig.connect() }
                                append("state: \(rig.state)")
                            }
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: rig.state)
                Text("Kết nối BLE tới thiết bị \(ESP32RigController.deviceName)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Lệnh nhanh") {
                HStack {
                    Button("PING") { send("PING") }
                        .buttonStyle(.borderless)
                    Button("STATUS") { send("STATUS") }
                        .buttonStyle(.borderless)
                    Button("HOME_T") { send("HOME_T", timeout: 6) }
                        .buttonStyle(.borderless)
                }
            }

            Section("Lệnh thô (tự thêm #seq)") {
                HStack {
                    TextField("Command", text: $rawCommand)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Gửi") { send(rawCommand) }
                }
            }

            Section("Servo T (0-180)") {
                Slider(value: $targetT, in: 0...180, step: 1)
                Text("\(Int(targetT))°")
                Button("MOVE_T") {
                    Task {
                        let ok = await rig.moveT(degrees: Int(targetT))
                        append("MOVE_T \(Int(targetT)) -> \(ok)")
                    }
                }
            }

            Section("Servo B (360 continuous)") {
                Slider(value: $bMag, in: 3...20, step: 1)
                Text("Magnitude: \(Int(bMag))")
                HStack {
                    Button("B_START +1") {
                        Task {
                            let ok = await rig.bStart(direction: 1, magnitude: Int(bMag))
                            append("B_START +1 \(Int(bMag)) -> \(ok)")
                        }
                    }
                    .buttonStyle(.borderless)
                    Button("B_START -1") {
                        Task {
                            let ok = await rig.bStart(direction: -1, magnitude: Int(bMag))
                            append("B_START -1 \(Int(bMag)) -> \(ok)")
                        }
                    }
                    .buttonStyle(.borderless)
                    Button("B_STOP") {
                        Task {
                            let ok = await rig.bStop()
                            append("B_STOP -> \(ok)")
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }

            Section("Log") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(log.indices, id: \.self) { i in
                            Text(log[i]).font(.system(size: 12, design: .monospaced))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 180)
                Button("Xóa log") { log.removeAll() }
            }
        }
        .navigationTitle("Test Rig")
        .onAppear {
            rig.onSend = { cmd in
                DispatchQueue.main.async { append(">>> \(cmd)") }
            }
            rig.onReceive = { line in
                DispatchQueue.main.async { append("<<< \(line)") }
            }
            rig.onSendError = { err in
                DispatchQueue.main.async { append("ERR: \(err)") }
            }
            if !rig.isConnected {
                Task {
                    append("scanning for \(ESP32RigController.deviceName)...")
                    await rig.connect()
                    append("state: \(rig.state), connected=\(rig.isConnected)")
                }
            }
        }
    }

    private var stateText: String {
        switch rig.state {
        case .connected: return "Đã kết nối"
        case .connecting: return "Đang kết nối..."
        case .disconnected: return "Chưa kết nối"
        case .error(let msg): return "Lỗi: \(msg)"
        }
    }

    private func send(_ cmd: String, timeout: TimeInterval = 5) {
        guard !cmd.isEmpty else { return }
        Task {
            let payload = await rig.request(cmd, timeout: timeout)
            append("\(cmd) -> \(payload ?? "nil")")
        }
    }

    private func append(_ s: String) {
        log.append(s)
        if log.count > 80 { log.removeFirst() }
    }
}