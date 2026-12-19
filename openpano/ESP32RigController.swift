//
//  ESP32RigController.swift
//  openpano
//

import Foundation
import Network

@Observable
final class ESP32RigController {
    enum State { case disconnected, connecting, connected, error(String) }
    private(set) var state: State = .disconnected

    /// Single shared connection — ESP32 server handles only one client at a time.
    static let shared = ESP32RigController()

    private var connection: NWConnection?
    static let hostKey = "pano.rigHost"
    private var host: String {
        let v = UserDefaults.standard.string(forKey: Self.hostKey)
        return (v?.isEmpty == false) ? v! : "192.168.4.1"
    }
    private let port: UInt16 = 80

    private var receiveBuffer = ""
    private var lineQueue: [String] = []
    private var waiter: ((String) -> Bool, CheckedContinuation<String?, Never>)?

    /// Debug hooks (used by RigTestView).
    var onReceive: ((String) -> Void)?
    var onSendError: ((String) -> Void)?

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    func connect() async {
        connection?.cancel()
        connection = nil
        lineQueue.removeAll()
        state = .connecting
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                DispatchQueue.main.async { self.state = .connected }
                self.startReceiving(conn)
            case .failed(let err):
                DispatchQueue.main.async { self.state = .error(err.localizedDescription) }
            case .cancelled:
                DispatchQueue.main.async { self.state = .disconnected }
            default: break
            }
        }
        conn.start(queue: .global())

        for _ in 0..<50 {
            if case .connected = state { return }
            if case .error = state { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if isConnected {
            _ = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "SET_B_SPEED|5000", timeout: 3)
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        state = .disconnected
        lineQueue.removeAll()
        if let w = waiter {
            waiter = nil
            w.1.resume(returning: nil)
        }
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
            guard !line.isEmpty else { continue }
            onReceive?(line)
            lineQueue.append(line)
            trySatisfyWaiter()
        }
    }

    private func trySatisfyWaiter() {
        guard let (pred, cont) = waiter else { return }
        if let idx = lineQueue.firstIndex(where: pred) {
            let line = lineQueue.remove(at: idx)
            waiter = nil
            cont.resume(returning: line)
        }
    }

    func sendAndWait(match: @escaping (String) -> Bool, command: String, timeout: TimeInterval = 30) async -> String? {
        guard let conn = connection, isConnected else { return nil }
        let data = (command + "\n").data(using: .utf8)!
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                DispatchQueue.main.async { self?.onSendError?("\(error)") }
            }
        })

        return await withCheckedContinuation { cont in
            self.waiter = (match, cont)
            // check already queued
            self.trySatisfyWaiter()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if self.waiter != nil {
                    self.waiter = nil
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - High-level

    func home() async -> Bool {
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "HOME")
        return resp == "MOVEDONE"
    }

    func stop() async { _ = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "STOP", timeout: 5) }

    func moveT(degrees: Int) async -> Bool {
        let clamped = max(0, min(180, degrees))
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "MOVE_T|\(clamped)")
        return resp == "MOVEDONE"
    }

    func moveB(degrees: Int) async -> Bool {
        let clamped = max(0, min(360, degrees))
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "MOVE_B|\(clamped)")
        return resp == "MOVEDONE"
    }

    func getStatus() async -> (Int, Int)? {
        guard let resp = await sendAndWait(match: { $0.hasPrefix("STATUS|") }, command: "GET_STATUS", timeout: 5) else { return nil }
        let parts = resp.split(separator: "|")
        guard parts.count == 3, parts[0] == "STATUS",
              let b = Int(parts[1]), let t = Int(parts[2]) else { return nil }
        return (b, t)
    }
}