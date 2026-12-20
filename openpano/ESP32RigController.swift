//
//  ESP32RigController.swift
//  openpano
//

import Foundation
import Network

/// File logger for debugging the rig communication (Documents/rig_log.txt).
enum RigLog {
    static let url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("rig_log.txt")

    static func write(_ message: String) {
        let line = "\(Date().timeIntervalSince1970): \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url)
        }
    }
}

@Observable
@MainActor
final class ESP32RigController {
    enum State: Equatable { case disconnected, connecting, connected, error(String) }
    private(set) var state: State = .disconnected

    /// Single shared connection — ESP32 server handles only one client at a time.
    static let shared = ESP32RigController()

    static let hostKey = "pano.rigHost"
    private var host: String {
        let v = UserDefaults.standard.string(forKey: Self.hostKey)
        return (v?.isEmpty == false) ? v! : "192.168.4.1"
    }
    private let port: UInt16 = 80

    private var connection: NWConnection?
    private var receiveBuffer = ""
    private var lineQueue: [String] = []

    private struct Waiter {
        let id: UInt64
        let match: (String) -> Bool
        let cont: CheckedContinuation<String?, Never>
    }
    private var waiter: Waiter?
    private var waiterCounter: UInt64 = 0

    /// Debug hooks (used by UI test pages).
    var onReceive: ((String) -> Void)?
    var onSend: ((String) -> Void)?
    var onSendError: ((String) -> Void)?

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    func connect() async {
        RigLog.write("CONNECT start host=\(host)")
        connection?.cancel()
        connection = nil
        lineQueue.removeAll()
        receiveBuffer = ""
        failPendingWaiter()
        state = .connecting

        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in self?.handleState(newState, conn: conn) }
        }
        conn.start(queue: .global())

        for _ in 0..<50 {
            if case .connected = state { break }
            if case .error = state { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        if isConnected {
            // Fire-and-forget: don't wait for its MOVEDONE (it would linger in the queue).
            sendRaw("SET_B_SPEED|5000")
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        lineQueue.removeAll()
        receiveBuffer = ""
        failPendingWaiter()
        state = .disconnected
    }

    private func handleState(_ newState: NWConnection.State, conn: NWConnection) {
        switch newState {
        case .ready:
            RigLog.write("CONN ready")
            state = .connected
            startReceiving(conn)
        case .failed(let err):
            state = .error(err.localizedDescription)
            failPendingWaiter()
        case .cancelled:
            state = .disconnected
            failPendingWaiter()
        default:
            break
        }
    }

    private func startReceiving(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, let text = String(data: data, encoding: .utf8) {
                    self.receiveBuffer += text
                    self.flushLines()
                }
                if isComplete || error != nil {
                    self.state = .disconnected
                    self.failPendingWaiter()
                    return
                }
                self.startReceiving(conn)
            }
        }
    }

    private func flushLines() {
        while let nl = receiveBuffer.firstIndex(of: "\n") {
            let line = String(receiveBuffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            receiveBuffer = String(receiveBuffer[receiveBuffer.index(after: nl)...])
            guard !line.isEmpty else { continue }
            RigLog.write("RX \(line)")
            onReceive?(line)
            lineQueue.append(line)
            trySatisfyWaiter()
        }
    }

    private func trySatisfyWaiter() {
        guard let current = waiter else { return }
        if let idx = lineQueue.firstIndex(where: current.match) {
            let line = lineQueue.remove(at: idx)
            waiter = nil
            current.cont.resume(returning: line)
        }
    }

    private func failPendingWaiter() {
        guard let current = waiter else { return }
        waiter = nil
        current.cont.resume(returning: nil)
    }

    private func sendRaw(_ command: String) {
        guard let conn = connection else { return }
        RigLog.write("TX \(command)")
        onSend?(command)
        let data = (command + "\n").data(using: .utf8)!
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.onSendError?("\(error)") }
        })
    }

    /// Send a command and wait for a response line matching `match`.
    /// Only one command may be in flight; any previous waiter is resolved with nil.
    func sendAndWait(match: @escaping (String) -> Bool, command: String, timeout: TimeInterval = 15) async -> String? {
        guard connection != nil, isConnected else { return nil }

        failPendingWaiter()
        lineQueue.removeAll() // drop stale/unsolicited lines before sending
        sendRaw(command)

        waiterCounter &+= 1
        let id = waiterCounter
        return await withCheckedContinuation { cont in
            waiter = Waiter(id: id, match: match, cont: cont)
            trySatisfyWaiter()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, self.waiter?.id == id else { return }
                let current = self.waiter!
                self.waiter = nil
                self.lineQueue.removeAll()
                RigLog.write("TIMEOUT waiting response")
                current.cont.resume(returning: nil)
            }
        }
    }

    // MARK: - High-level

    func home() async -> Bool {
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "HOME", timeout: 10)
        return resp == "MOVEDONE"
    }

    func stop() async {
        _ = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "STOP", timeout: 5)
    }

    func moveT(degrees: Int) async -> Bool {
        let clamped = max(0, min(180, degrees))
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "MOVE_T|\(clamped)", timeout: 8)
        return resp == "MOVEDONE"
    }

    func moveB(degrees: Int) async -> Bool {
        let clamped = max(0, min(360, degrees))
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "MOVE_B|\(clamped)", timeout: 15)
        return resp == "MOVEDONE"
    }

    /// Rotate servo B for a signed duration (ms): positive = CW, negative = CCW.
    func moveBForDuration(milliseconds: Int) async -> Bool {
        let clamped = max(-30000, min(30000, milliseconds))
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "MOVE_B_DUR|\(clamped)", timeout: 15)
        return resp == "MOVEDONE"
    }

    /// Reset firmware's tracked B angle to 0 without physically rotating.
    func resetB() async -> Bool {
        let resp = await sendAndWait(match: { $0 == "MOVEDONE" }, command: "RESET_B", timeout: 5)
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