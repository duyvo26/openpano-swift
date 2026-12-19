//
//  RigTestView.swift
//  openpano
//
//  Manual test page for ESP32 panorama rig.
//

import SwiftUI

struct RigTestView: View {
    @State private var rig = ESP32RigController()
    @State private var log: [String] = []
    @State private var targetB: Double = 0
    @State private var targetT: Double = 90

    var body: some View {
        Form {
            Section("Kết nối") {
                HStack {
                    Text(rig.isConnected ? "Đã kết nối" : "Chưa kết nối")
                        .foregroundColor(rig.isConnected ? .green : .red)
                    Spacer()
                    Button(rig.isConnected ? "Ngắt" : "Kết nối") {
                        Task {
                            if rig.isConnected { rig.disconnect() }
                            else { await rig.connect() }
                            append("state: \(rig.isConnected)")
                        }
                    }
                }
            }

            Section("Lệnh nhanh") {
                HStack {
                    Button("HOME") { send("HOME") }
                    Button("STOP") { send("STOP") }
                    Button("STATUS") { Task { if let s = await rig.getStatus() { append("STATUS \(s.0) \(s.1)") } else { append("no status") } } }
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
                .frame(height: 160)
                Button("Xóa log") { log.removeAll() }
            }
        }
        .navigationTitle("Test Rig")
    }

    private func send(_ cmd: String) {
        Task {
            let resp = await rig.sendAndWait(match: { _ in true }, command: cmd, timeout: 10)
            append("\(cmd) -> \(resp ?? "nil")")
        }
    }

    private func append(_ s: String) {
        log.append(s)
        if log.count > 50 { log.removeFirst() }
    }
}