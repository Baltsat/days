import CoreBluetooth
import CryptoKit
import Foundation

/// user-req: the watch works with either iPhone and switches between two (KB, 2026-12-29). watchOS talks to one paired iPhone only, so
/// any other iPhone with Days answers over Bluetooth. Every message is sealed with a key that both phones keep in KB's private Drive and
/// the watch gets from the paired one: a stranger nearby can neither see the picture nor press Record.
enum DaysLink {
    static var service: CBUUID { CBUUID(string: "D3A5B0E1-6C1F-4F55-9C39-0D5A7E5C4640") }
    static var up: CBUUID { CBUUID(string: "D3A5B0E1-6C1F-4F55-9C39-0D5A7E5C4641") }
    static var down: CBUUID { CBUUID(string: "D3A5B0E1-6C1F-4F55-9C39-0D5A7E5C4642") }

    enum Side: String {
        case watch
        case phone
    }

    static var key: Data? {
        get { UserDefaults.standard.data(forKey: "daysLinkKey") }
        set { UserDefaults.standard.set(newValue, forKey: "daysLinkKey") }
    }

    static func frame(_ message: [String: Any], from side: Side, key: Data, now: Double = Date().timeIntervalSince1970) -> Data? {
        let packet: [String: Any] = ["from": side.rawValue, "at": now, "message": message]
        guard let plain = try? PropertyListSerialization.data(fromPropertyList: packet, format: .binary, options: 0),
              let sealed = try? ChaChaPoly.seal(plain, using: SymmetricKey(data: key)).combined
        else {
            return nil
        }
        let size = UInt32(sealed.count)
        return Data([UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]) + sealed
    }
}

/// Puts the Bluetooth pieces back together. A message that is old, repeated, sent by the wrong side or sealed with another key is dropped.
struct DaysLinkReader {
    let from: DaysLink.Side
    private var buffer = Data()
    private var latest = 0.0

    init(from: DaysLink.Side) {
        self.from = from
    }

    mutating func reset() {
        buffer.removeAll()
    }

    mutating func read(_ piece: Data, key: Data, now: Double = Date().timeIntervalSince1970) -> [[String: Any]] {
        buffer.append(piece)
        var messages: [[String: Any]] = []
        while buffer.count >= 4 {
            let size = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard size <= 200_000 else {
                reset()
                break
            }
            guard buffer.count >= 4 + size else {
                break
            }
            let sealed = Data(buffer.dropFirst(4).prefix(size))
            buffer = Data(buffer.dropFirst(4 + size))
            guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
                  let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key)),
                  let packet = try? PropertyListSerialization.propertyList(from: plain, format: nil) as? [String: Any],
                  packet["from"] as? String == from.rawValue,
                  let at = packet["at"] as? Double, at > latest, abs(now - at) < 120,
                  let message = packet["message"] as? [String: Any]
            else {
                continue
            }
            latest = at
            messages.append(message)
        }
        return messages
    }
}
