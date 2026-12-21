//
//  ESP32RigController.swift
//  openpano
//
//  BLE GATT client for the ESP32 OpenPano Rig v2.
//  Protocol: #<seq> <CMD> [args]  <->  #<seq> OK [data] / #<seq> ERR <reason>
//

import Foundation
import CoreBluetooth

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
final class ESP32RigController: NSObject {
    enum State: Equatable { case disconnected, connecting, connected, error(String) }
    private(set) var state: State = .disconnected

    static let shared = ESP32RigController()
    static let deviceName = "ESP32_PANO"
    static let serviceUUID = CBUUID(string: "2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f01")
    static let charUUID = CBUUID(string: "2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f02")

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var controlChar: CBCharacteristic?
    private var scanning = false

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

    override init() {
        super.init()
    }

    // MARK: - Connect / disconnect

    func connect() async {
        RigLog.write("BLE connect start")
        eventQueue.removeAll()
        failPendingWaiter()
        state = .connecting

        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: nil)
        } else if central?.state == .poweredOn {
            if let p = peripheral {
                // Fast path: reconnect to the known peripheral without rescanning.
                RigLog.write("BLE direct reconnect to \(p.name ?? "device")")
                p.delegate = self
                central?.connect(p, options: nil)
            } else {
                startScan()
            }
        }

        for _ in 0..<100 {
            if case .connected = state { return }
            if case .error = state { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        central?.stopScan()
        scanning = false
        if !isConnected {
            RigLog.write("BLE connect timeout")
            state = .error("Không tìm thấy \(Self.deviceName)")
        }
    }

    func disconnect() {
        RigLog.write("BLE disconnect")
        central?.stopScan()
        scanning = false
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        peripheral = nil
        controlChar = nil
        eventQueue.removeAll()
        failPendingWaiter()
        state = .disconnected
    }

    private func startScan() {
        guard let c = central, !scanning, !isConnected else { return }
        scanning = true
        RigLog.write("BLE scan")
        c.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
    }

    private func handleCentralState(_ newState: CBManagerState) {
        switch newState {
        case .poweredOn:
            if case .connecting = state { startScan() }
        case .poweredOff:
            state = .error("Bluetooth đang tắt")
        case .unauthorized:
            state = .error("Chưa cấp quyền Bluetooth")
        case .unsupported:
            state = .error("Không hỗ trợ Bluetooth")
        default:
            break
        }
    }

    private func handleDiscover(_ p: CBPeripheral) {
        guard !isConnected else { return }
        central?.stopScan()
        scanning = false
        peripheral = p
        p.delegate = self
        RigLog.write("BLE connecting to \(p.name ?? "device")")
        central?.connect(p, options: nil)
    }

    private func handleIncoming(_ line: String) {
        guard !line.isEmpty else { return }
        RigLog.write("RX \(line)")
        onReceive?(line)
        eventQueue.append(line)
        trySatisfyWaiter()
    }

    // MARK: - Request / response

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

    func request(_ command: String, timeout: TimeInterval = 5) async -> String? {
        guard isConnected, let p = peripheral, let ch = controlChar else { return nil }

        failPendingWaiter()
        eventQueue.removeAll()

        seqCounter += 1
        let seq = String(seqCounter)
        let prefix = "#\(seq) "
        let frame = "#\(seq) \(command)"
        RigLog.write("TX \(frame)")
        onSend?(frame)
        guard let data = frame.data(using: .utf8) else { return nil }
        p.writeValue(data, for: ch, type: .withResponse)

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

    /// Rotate B for an exact signed duration (ms), replies OK when automatically stopped.
    func bPulse(milliseconds: Int, magnitude: Int = 8) async -> Bool {
        let ms = max(-3000, min(3000, milliseconds))
        let mag = max(3, min(20, magnitude))
        return await request("B_PULSE \(ms) \(mag)", timeout: 6) != nil
    }

    func beep() async -> Bool {
        await request("BEEP", timeout: 3) != nil
    }
}

// MARK: - CoreBluetooth delegates

extension ESP32RigController: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let newState = central.state
        Task { @MainActor in self.handleCentralState(newState) }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        Task { @MainActor in self.handleDiscover(peripheral) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.peripheral = peripheral
            peripheral.delegate = self
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "connect failed"
        Task { @MainActor in
            RigLog.write("BLE connect failed: \(msg)")
            self.peripheral = nil
            if case .connecting = self.state {
                // Keep waiting for the timeout: fall back to scanning.
                self.startScan()
            } else {
                self.state = .error(msg)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            RigLog.write("BLE disconnected")
            // Keep `peripheral` so the next connect() can reconnect directly.
            self.controlChar = nil
            self.failPendingWaiter()
            self.state = .disconnected
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                self.state = .error(error.localizedDescription)
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
                self.state = .error("Không tìm thấy service")
                return
            }
            peripheral.discoverCharacteristics([Self.charUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            if let error {
                self.state = .error(error.localizedDescription)
                return
            }
            guard let ch = service.characteristics?.first(where: { $0.uuid == Self.charUUID }) else {
                self.state = .error("Không tìm thấy characteristic")
                return
            }
            self.controlChar = ch
            peripheral.setNotifyValue(true, for: ch)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let error {
                self.state = .error(error.localizedDescription)
                return
            }
            if characteristic.isNotifying {
                RigLog.write("BLE ready")
                self.state = .connected
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let data = characteristic.value
        Task { @MainActor in
            if let error {
                RigLog.write("BLE recv error: \(error.localizedDescription)")
                return
            }
            guard let data, let text = String(data: data, encoding: .utf8) else { return }
            self.handleIncoming(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            let msg = error.localizedDescription
            Task { @MainActor in self.onSendError?(msg) }
        }
    }
}