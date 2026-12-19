//
//  ESP32RigController.swift
//  openpano
//
//  Controls an ESP32-based panorama rig over Wi-Fi (TCP, port 80).
//  The rig exposes an AP "ESP32_PANO" and accepts text commands.
//

import Foundation
import Network

@Observable
final class ESP32RigController {
    enum State { case disconnected, connecting, connected, error(String) }
    private(set) var state: State = .disconnected

    private var connection: NWConnection?
    private let host = "192.168.4.1"
    private let port: UInt16 = 80
    private var receiveBuffer = ""
    private var pendingContinuation: CheckedContinuation<String?, Never>?

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    func connect() async {
        state = .connecting
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.state = .connected
                self.startReceiving(conn)
            case .failed(let err):
                self.state = .error(err.localizedDescription)
            case .cancelled:
                self.state = .disconnected
            default:
                break
            }
        }
        conn.start(queue: .global())

        // wait up to 5s for ready
        for _ in 0..<50 {
            if case .connected = state { return }
            if case .error = state { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        state = .disconnected
    }

    private func startReceiving(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, let text = String(data: data, encoding: .utf8) {
                self.receiveBuffer += text
                self.flushLines()
            }
            if isComplete || error != nil {
                self.state = .disconnected
                return
            }
            self.startReceiving(conn)
        }
    }

    private func flushLines() {
        while let nl = receiveBuffer.firstIndex(of: "\n") {
            let line = String(receiveBuffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            receiveBuffer = String(receiveBuffer[receiveBuffer.index(after: nl)...])
            if !line.isEmpty {
                if let cont = pendingContinuation {
                    pendingContinuation = nil
                    cont.resume(returning: line)
                }
            }
        }
    }

    /// Send a command and wait for a single response line (timeout seconds).
    func sendAndWait(_ command: String, timeout: TimeInterval = 30) async -> String? {
        guard let conn = connection, isConnected else { return nil }
        let data = (command + "\n").data(using: .utf8)!
        conn.send(content: data, completion: .contentProcessed { _ in })

        return await withCheckedContinuation { cont in
            self.pendingContinuation = cont
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if self.pendingContinuation != nil {
                    self.pendingContinuation = nil
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - High-level helpers

    func home() async { _ = await sendAndWait("HOME") }
    func stop() async { _ = await sendAndWait("STOP") }

    func moveT(degrees: Int) async -> Bool {
        let clamped = max(0, min(180, degrees))
        let resp = await sendAndWait("MOVE_T|\(clamped)")
        return resp == "MOVEDONE"
    }

    func moveB(degrees: Int) async -> Bool {
        let clamped = max(0, min(360, degrees))
        let resp = await sendAndWait("MOVE_B|\(clamped)")
        return resp == "MOVEDONE"
    }

    func getStatus() async -> (Int, Int)? {
        guard let resp = await sendAndWait("GET_STATUS") else { return nil }
        let parts = resp.split(separator: "|")
        guard parts.count == 3, parts[0] == "STATUS",
              let b = Int(parts[1]), let t = Int(parts[2]) else { return nil }
        return (b, t)
    }
}