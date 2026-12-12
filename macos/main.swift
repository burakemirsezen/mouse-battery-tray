import Cocoa
import Foundation
import CoreBluetooth

func request(_ socket: URLSessionWebSocketTask, _ path: String) async throws -> [String: Any] {
    let body: [String: String] = ["path": path, "verb": "GET", "msgId": UUID().uuidString]
    try await socket.send(.data(JSONSerialization.data(withJSONObject: body)))
    while true {
        let message = try await socket.receive()
        let data: Data
        switch message { case .data(let d): data = d; case .string(let s): data = Data(s.utf8); @unknown default: continue }
        guard data.count <= 2097152 else { throw NSError(domain: "G HUB", code: 1) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["path"] as? String == path, root["verb"] as? String == "GET" else { continue }
        if let result = root["result"] as? [String: Any], result["code"] as? String != "SUCCESS" { throw NSError(domain: "G HUB", code: 2) }
        guard let payload = root["payload"] as? [String: Any] else { throw NSError(domain: "G HUB", code: 3) }
        return payload
    }
}
final class BluetoothBattery: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var central: CBCentralManager!
    var devices: [UUID: CBPeripheral] = [:]
    var reading: ((String, Int) -> Void)?
    override init() { super.init(); central = CBCentralManager(delegate: self, queue: .main) }
    func centralManagerDidUpdateState(_ central: CBCentralManager) { refresh() }
    func refresh() {
        guard central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "180F"), CBUUID(string: "1812")])
        for device in connected where device.name?.localizedCaseInsensitiveContains("M650") == true {
            devices[device.identifier] = device
            device.delegate = self
            if device.state == .connected {
                if let services = device.services, !services.isEmpty {
                    for service in services where service.uuid == CBUUID(string: "180F") {
                        for characteristic in service.characteristics ?? [] where characteristic.uuid == CBUUID(string: "2A19") { device.readValue(for: characteristic) }
                    }
                } else { device.discoverServices([CBUUID(string: "180F")]) }
            } else { central.connect(device) }
        }
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([CBUUID(string: "180F")])
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] { peripheral.discoverCharacteristics([CBUUID(string: "2A19")], for: service) }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            peripheral.readValue(for: characteristic)
            if characteristic.properties.contains(.notify) { peripheral.setNotifyValue(true, for: characteristic) }
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: "2A19"), error == nil, let value = characteristic.value?.first, value <= 100 else { return }
        reading?(peripheral.name ?? "Bluetooth fare", Int(value))
    }
}
@MainActor final class App: NSObject, NSApplicationDelegate {
    var bluetooth: BluetoothBattery!
    var bluetoothDate: Date?
    var item: NSStatusItem!
    var timer: Timer?
    var busy = false
    var last: Int?
    var status: NSMenuItem!
    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "?%"
        let menu = NSMenu()
        status = menu.addItem(withTitle: "G HUB kontrol ediliyor…", action: nil, keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        let refresh = menu.addItem(withTitle: "Şimdi yenile", action: #selector(update), keyEquivalent: "r"); refresh.target = self
        let quit = menu.addItem(withTitle: "Çıkış", action: #selector(quitApp), keyEquivalent: "q"); quit.target = self
        item.menu = menu
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.update() } }
        bluetooth = BluetoothBattery()
        bluetooth.reading = { [weak self] name, value in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.last = value
                self.bluetoothDate = Date()
                self.item.button?.title = "\(value)%"
                self.item.button?.appearsDisabled = false
                self.status.title = "\(name) · Bluetooth · %\(value)"
                self.item.button?.toolTip = self.status.title
            }
        }
        update()
    }
    @objc func quitApp() { NSApp.terminate(nil) }
    @objc func update() {
        bluetooth?.refresh()
        if let date = bluetoothDate, Date().timeIntervalSince(date) < 120 { return }
        guard !busy else { return }; busy = true
        Task {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 5
            let session = URLSession(configuration: config)
            let socket = session.webSocketTask(with: URL(string: "ws://127.0.0.1:9010")!, protocols: ["json"])
            socket.maximumMessageSize = 2097152
            socket.resume()
            let timeout = Task { try? await Task.sleep(nanoseconds: 5_000_000_000); if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) } }
            defer { timeout.cancel(); socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel(); busy = false }
            do {
                let devices = try await request(socket, "/devices/list")
                let mice = (devices["deviceInfos"] as? [[String: Any]] ?? []).filter { $0["deviceType"] as? String == "MOUSE" && ($0["capabilities"] as? [String: Any])?["hasBatteryStatus"] as? Bool == true }
                guard let mouse = mice.first(where: { $0["state"] as? String == "ACTIVE" }) ?? mice.first, let id = mouse["id"] as? String, mouse["state"] as? String != "NOT_CONNECTED" else { throw NSError(domain: "Fare bulunamadı", code: 0) }
                let battery = try await request(socket, "/battery/\(id)/state")
                guard let value = battery["percentage"] as? Double, value.isFinite, (0...100).contains(value), battery["isBatteryRemoved"] as? Bool != true, battery["batteryStateOfChargeSupport"] as? String != "STATE_OF_CHARGE_NOT_SUPPORTED" else { throw NSError(domain: "Pil bilgisi yok", code: 0) }
                last = Int(value.rounded())
                let charging = battery["charging"] as? Bool == true
                item.button?.title = "\(charging ? "ϟ" : "")\(last!)%"
                item.button?.appearsDisabled = false
                status.title = "\(mouse["displayName"] as? String ?? "Logitech mouse") · \(mouse["state"] as? String ?? "")"
                item.button?.toolTip = status.title
            } catch {
                item.button?.title = last.map { "\($0)%" } ?? "?%"
                item.button?.appearsDisabled = true
                status.title = "G HUB / fare bağlantısı yok" + (last == nil ? "" : " · Son bilinen değer")
                item.button?.toolTip = status.title
            }
        }
    }
}
MainActor.assumeIsolated {
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

}
