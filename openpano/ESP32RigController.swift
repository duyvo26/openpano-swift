//
//  ESP32RigController.swift
//  openpano
//
//  TCP client for the ESP32 OpenPano Rig v2 (WiFi AP, port 80).
//  Protocol: #<seq> <CMD> [args]  <->  #<seq> OK [data] / #<seq> ERR <reason>
//

import Foundation
import Network

/// File logger for debugging rig communication (Documents/rig_log.txt).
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

    static let shared = ESP32RigController()
    static let hostKey = "pano.rigHost"

    private var host: String {
        let v = UserDefaults.standard.string(forKey: Self.hostKey)
        return (v?.isEmpty == false) ? v! : "192.168.4.1"
    }
    private let port: UInt16 = 80

    private var connection: NWConnection?
    private var receiveBuffer = ""
    private var eventQueue: [String] = []
    private struct Waiter {
        let id: UInt64
        let match: (String) -> Bool
        let cont: CheckedContinuation<String?, Never>
    }
    private var waiter: Waiter?
    private var waiterId: UInt64 = 0
    private var seqCounter: Int = 0

    /// Debug hooks (used by UI test pages).
    var onSend: ((String) -> Void)?
    var onReceive: ((String) -> Void)?
    var onSendError: ((String) -> Void)?

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    // MARK: - Connection

    func connect() async {
        RigLog.write("CONNECT start host=\(host)")
        connection?.cancel()
        connection = nil
        receiveBuffer = ""
        eventQueue.removeAll()
        failPendingWaiter()
        state = .connecting

        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in self?.handleState(newState, conn: conn) }
        }
        conn.start(queue: .global())

        for _ in 0..<50 {
            if case .connected = state { return }
            if case .error = state { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    func disconnect() {
        RigLog.write("DISCONNECT")
        connection?.cancel()
        connection = nil
        eventQueue.removeAll()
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
            RigLog.write("CONN failed: \(err.localizedDescription)")
            state = .error(err.localizedDescription)
            failPendingWaiter()
        case .cancelled:
            RigLog.write("CONN cancelled")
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
                    RigLog.write("RECV closed")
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
            eventQueue.append(line)
            trySatisfyWaiter()
        }
    }

    private func trySatisfyWaiter() {
        guard let current = waiter else { return }
        if let idx = eventQueue.firstIndex(where: current.match) {
            let line = eventQueue.remove(at: idx)
            waiter = nil
            current.cont.resume(returning: line)
        }
    }

    private func failPendingWaiter() {
        guard let current = waiter else { return }
        waiter = nil
        current.cont.resume(returning: nil)
    }

    private func sendRaw(_ line: String) {
        guard let conn = connection else { return }
        RigLog.write("TX \(line)")
        onSend?(line)
        let data = (line + "\n").data(using: .utf8)!
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.onSendError?("\(error)") }
        })
    }

    // MARK: - Request/response

    /// Sends `#<seq> <command>` and waits for the matching `#<seq> OK ...`.
    /// Returns the OK payload (possibly empty), or nil on timeout/ERR/disconnected.
    func request(_ command: String, timeout: TimeInterval = 5) async -> String? {
        guard connection != nil, isConnected else { return nil }

        failPendingWaiter()
        eventQueue.removeAll()

        seqCounter += 1
        let seq = String(seqCounter)
        let prefix = "#\(seq) "

        sendRaw("#\(seq) \(command)")

        waiterId &+= 1
        let id = waiterId
        let line = await withCheckedContinuation { cont in
            waiter = Waiter(id: id, match: { $0.hasPrefix(prefix) }, cont: cont)
            trySatisfyWaiter()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, self.waiter?.id == id else { return }
                let current = self.waiter!
                self.waiter = nil
                self.eventQueue.removeAll()
                RigLog.write("TIMEOUT waiting for #\(seq) \(command)")
                current.cont.resume(returning: nil)
            }
        }

        guard let line else { return nil }
        let rest = String(line.dropFirst(prefix.count))
        if rest == "OK" { return "" }
        if rest.hasPrefix("OK ") { return String(rest.dropFirst(3)) }
        RigLog.write("ERROR response: \(line)")
        return nil
    }

    // MARK: - High-level API

    func ping() async -> Bool {
        await request("PING", timeout: 3) != nil
    }

    func status() async -> (t: Int, b: Bool)? {
        guard let payload = await request("STATUS", timeout: 3) else { return nil }
        // Expected: "T=90 B=0"
        guard let tRange = payload.range(of: "T="), let bRange = payload.range(of: "B=") else { return nil }
        let tStr = payload[tRange.upperBound...].prefix { $0 != " " }
        let bStr = payload[bRange.upperBound...].prefix { $0 != " " }
        guard let t = Int(tStr), let b = Int(bStr) else { return nil }
        return (t, b != 0)
    }

    func homeT() async -> Bool {
        await request("HOME_T", timeout: 6) != nil
    }

    func moveT(degrees: Int) async -> Bool {
        let clamped = max(0, min(180, degrees))
        return await request("MOVE_T \(clamped)", timeout: 6) != nil
    }

    func bStart(direction: Int, magnitude: Int? = nil) async -> Bool {
        let dir = direction >= 0 ? 1 : -1
        let cmd = magnitude.map { "B_START \(dir) \(max(3, min(20, $0)))" } ?? "B_START \(dir)"
        return await request(cmd, timeout: 3) != nil
    }

    func bStop() async -> Bool {
        await request("B_STOP", timeout: 3) != nil
    }

    func beep() async -> Bool {
        await request("BEEP", timeout: 3) != nil
    }
}