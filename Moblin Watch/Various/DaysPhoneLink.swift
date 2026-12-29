import CoreBluetooth
import Foundation

/// The watch end of the Bluetooth line to an iPhone that is not paired with this watch.
@MainActor
final class DaysPhoneLink: NSObject {
    var onMessage: (([String: Any]) -> Void)?
    private var manager: CBCentralManager?
    private var phone: CBPeripheral?
    private var up: CBCharacteristic?
    private var ready = false
    private var writing = false
    private var reader = DaysLinkReader(from: .phone)
    private var out = Data()
    private var aliveAt = Date.now

    /// Called every second. A line that says nothing for 15 s is dropped and searched for again.
    func tick() {
        guard DaysLink.key != nil else {
            return
        }
        guard let manager else {
            manager = CBCentralManager(delegate: self, queue: .main)
            return
        }
        guard manager.state == .poweredOn else {
            return
        }
        if let phone {
            if Date.now.timeIntervalSince(aliveAt) > 15 {
                manager.cancelPeripheralConnection(phone)
                drop()
            }
        } else if !manager.isScanning {
            manager.scanForPeripherals(withServices: [DaysLink.service])
        }
    }

    func send(_ message: [String: Any]) {
        guard ready, out.count < 4000, let key = DaysLink.key,
              let frame = DaysLink.frame(message, from: .watch, key: key)
        else {
            return
        }
        out.append(frame)
        pump()
    }

    private func pump() {
        guard ready, !writing, !out.isEmpty, let phone, let up else {
            return
        }
        let piece = Data(out.prefix(phone.maximumWriteValueLength(for: .withoutResponse)))
        out = Data(out.dropFirst(piece.count))
        writing = true
        phone.writeValue(piece, for: up, type: .withResponse)
    }

    private func drop() {
        phone = nil
        up = nil
        ready = false
        writing = false
        out.removeAll()
        reader.reset()
    }
}

extension DaysPhoneLink: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            drop()
        }
        tick()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData _: [String: Any],
                        rssi _: NSNumber)
    {
        guard phone == nil else {
            return
        }
        central.stopScan()
        phone = peripheral
        aliveAt = .now
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([DaysLink.service])
    }

    func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error _: (any Error)?) {
        if peripheral == phone {
            drop()
        }
    }

    func centralManager(_: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error _: (any Error)?) {
        if peripheral == phone {
            drop()
        }
    }
}

extension DaysPhoneLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices _: (any Error)?) {
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics([DaysLink.up, DaysLink.down], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error _: (any Error)?) {
        up = service.characteristics?.first { $0.uuid == DaysLink.up }
        if let down = service.characteristics?.first(where: { $0.uuid == DaysLink.down }) {
            peripheral.setNotifyValue(true, for: down)
        }
    }

    func peripheral(_: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        ready = error == nil && characteristic.isNotifying && up != nil
    }

    func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error _: (any Error)?) {
        guard let key = DaysLink.key, let value = characteristic.value else {
            return
        }
        for message in reader.read(value, key: key) {
            aliveAt = .now
            onMessage?(message)
        }
    }

    func peripheral(_: CBPeripheral, didWriteValueFor _: CBCharacteristic, error _: (any Error)?) {
        writing = false
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices _: [CBService]) {
        up = nil
        ready = false
        peripheral.discoverServices([DaysLink.service])
    }
}
