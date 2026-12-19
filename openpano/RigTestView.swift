//
//  RigTestView.swift
//  openpano
//

import SwiftUI

struct RigTestView: View {
    @State private var rig = ESP32RigController.shared
    @State private var log: [String] = []
    @State private var targetB: Double = 0
    @State private var targetT: Double = 90
    @State private var rawCommand: String = "GET_STATUS"
    @AppStorage(ESP32RigController.hostKey) private var host: String = "192.168.4.1"

    var body: some View {
        Form {
            Section("Kết nối") {
                HStack {
                    Text(stateText)
                        .foregroundColor(rig.isConnected ? .green : .red)
                    Spacer()
                    Button(rig.isConnected ? "Ngắt" : "Kết nối") {
                        Task {
                            if rig.isConnected { rig.disconnect() }
                            else { await rig.connect() }
                            append("state: \(rig.state)")
                        }
                    }
                }
                TextField("IP ESP32", text: $host)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                Text("Wi-Fi phải là ESP32_PANO (mặc định 192.168.4.1:80)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Lệnh nhanh") {
                HStack {
                    Button("HOME") { send("HOME") }
                    Button("STOP") { send("STOP") }
                    Button("STATUS") {
                        Task {
                            if let s = await rig.getStatus() {
                                append("STATUS \(s.0) \(s.1)")
                            } else {
                                append("STATUS -> nil")
                            }
                        }
                    }
                }
            }

            Section("Lệnh thô") {
                HStack {
                    TextField("Command", text: $rawCommand)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Gửi") { send(rawCommand) }
                }
            }

            Section("Servo B (0-360)") {
                Slider(value: $targetB, in: 0...360, step: 1)
                Text("\(Int(targetB))°")
                Button("MOVE_B") {
                    Task {
                        let ok = await rig.moveB(degrees: Int(targetB))
                        append("MOVE_B \(Int(targetB)) -> \(ok)")
                    }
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
            rig.onReceive = { line in
                DispatchQueue.main.async { append("<<< \(line)") }
            }
            rig.onSendError = { err in
                DispatchQueue.main.async { append("SEND ERR: \(err)") }
            }
            if !rig.isConnected {
                Task {
                    append("connecting to \(host)...")
                    await rig.connect()
                    append("state: \(rig.state), connected=\(rig.isConnected)")
                    if rig.isConnected {
                        if let s = await rig.getStatus() {
                            append("GET_STATUS -> B=\(s.0) T=\(s.1)")
                        } else {
                            append("GET_STATUS -> nil (ESP32 không phản hồi)")
                        }
                    }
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

    private func send(_ cmd: String) {
        guard !cmd.isEmpty else { return }
        append("TX: \(cmd)")
        Task {
            let resp = await rig.sendAndWait(match: { _ in true }, command: cmd, timeout: 10)
            append("RX: \(resp ?? "nil")")
        }
    }

    private func append(_ s: String) {
        log.append(s)
        if log.count > 80 { log.removeFirst() }
    }
}