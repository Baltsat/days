import CoreBluetooth
import Foundation
import WatchConnectivity

/// The iPhone that is not paired with the watch offers the same picture, state and buttons over Bluetooth.
@MainActor
final class DaysWatchLink: NSObject {
    static let shared = DaysWatchLink()
    private nonisolated(unsafe) static var heardAt = Date.distantPast

    nonisolated static var connected: Bool {
        Date().timeIntervalSince(heardAt) < 10
    }

    private var manager: CBPeripheralManager?
    private var down: CBMutableCharacteristic?
    private var watch: CBCentral?
    private var readers: [UUID: DaysLinkReader] = [:]
    private var out = Data()

    func start() {
        guard manager == nil, DaysLink.key != nil, WCSession.isSupported(),
              WCSession.default.activationState == .activated, !WCSession.default.isPaired
        else {
            return
        }
        daysLog("watch link: on, no watch is paired with this iPhone")
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    /// The key is a file next to the index on Drive. The oldest file wins, so two phones that make one at the same time still agree.
    static func fetchKey(_ api: DriveApi, folder: String) async throws {
        let name = "watch-link.key"
        var id = try await api.findFile(name: name, folderId: folder)
        if id == nil {
            let fresh = Data((0 ..< 32).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedData()
            let made = try await api.createFile(name: name, folderId: folder, content: fresh, mimeType: "text/plain")
            id = try await api.findFile(name: name, folderId: folder) ?? made
        }
        guard let id, let key = try await Data(base64Encoded: api.downloadMedia(fileId: id)), key.count == 32 else {
            return
        }
        if key != DaysLink.key {
            DaysLink.key = key
            daysLog("watch link: key ready")
        }
        shared.start()
    }

    func send(_ message: [String: Any], picture: Bool = false) {
        guard let key = DaysLink.key, out.count < (picture ? 1 : 60000),
              let frame = DaysLink.frame(message, from: .phone, key: key)
        else {
            return
        }
        out.append(frame)
        pump()
    }

    private func pump() {
        guard let manager, let down, let watch else {
            out.removeAll()
            return
        }
        while !out.isEmpty {
            let piece = Data(out.prefix(watch.maximumUpdateValueLength))
            guard manager.updateValue(piece, for: down, onSubscribedCentrals: [watch]) else {
                return
            }
            out = Data(out.dropFirst(piece.count))
        }
    }

    private func handle(_ message: [String: Any], from central: CBCentral) {
        let known = Self.connected && watch?.identifier == central.identifier
        Self.heardAt = Date()
        guard let model = MoblinApp.globalModel else {
            return
        }
        if !known {
            daysLog("watch link: watch connected")
            watch = central
            out.removeAll()
            model.sendInitToWatch()
        }
        if message["type"] as? String == WatchMessageFromWatch.daysState.rawValue {
            guard let state = try? JSONEncoder().encode(model.daysWatchState()) else {
                return
            }
            send(["type": WatchMessageFromWatch.daysState.rawValue, "data": state])
        } else {
            model.session(WCSession.default, didReceiveMessage: message)
        }
    }

    private func gone(_ central: CBCentral) {
        readers[central.identifier]?.reset()
        guard watch?.identifier == central.identifier else {
            return
        }
        daysLog("watch link: watch gone")
        watch = nil
        out.removeAll()
        Self.heardAt = .distantPast
        MoblinApp.globalModel?.setLowFpsImage()
    }
}

extension DaysWatchLink: @preconcurrency CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        daysLog("watch link: bluetooth state=\(peripheral.state.rawValue) allowed=\(CBManager.authorization == .allowedAlways)")
        guard peripheral.state == .poweredOn else {
            return
        }
        let up = CBMutableCharacteristic(type: DaysLink.up, properties: .write, value: nil, permissions: .writeable)
        let down = CBMutableCharacteristic(type: DaysLink.down, properties: .notify, value: nil, permissions: .readable)
        let service = CBMutableService(type: DaysLink.service, primary: true)
        service.characteristics = [up, down]
        self.down = down
        peripheral.removeAllServices()
        peripheral.add(service)
        if !peripheral.isAdvertising {
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [DaysLink.service]])
        }
    }

    func peripheralManagerDidStartAdvertising(_: CBPeripheralManager, error: (any Error)?) {
        daysLog("watch link: visible to the watch, error=\(error.map { "\($0)" } ?? "-")")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else {
            return
        }
        peripheral.respond(to: first, withResult: .success)
        guard let key = DaysLink.key else {
            return
        }
        for request in requests {
            let id = request.central.identifier
            if readers[id] == nil, readers.count >= 8 {
                readers.removeAll()
            }
            for message in readers[id, default: DaysLinkReader(from: .watch)].read(request.value ?? Data(), key: key) {
                handle(message, from: request.central)
            }
        }
    }

    func peripheralManager(_: CBPeripheralManager, central: CBCentral, didSubscribeTo _: CBCharacteristic) {
        readers[central.identifier]?.reset()
    }

    func peripheralManager(_: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom _: CBCharacteristic) {
        gone(central)
    }

    func peripheralManagerIsReady(toUpdateSubscribers _: CBPeripheralManager) {
        pump()
    }
}
