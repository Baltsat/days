import Foundation
@testable import Moblin
import Testing

@Suite
struct DaysLinkSuite {
    private let key = Data((0 ..< 32).map { UInt8($0) })

    private func pieces(_ data: Data, _ size: Int) -> [Data] {
        stride(from: 0, to: data.count, by: size).map { Data(data.dropFirst($0).prefix(size)) }
    }

    @Test
    func aPictureAndACommandCrossInSmallPieces() throws {
        let picture = Data((0 ..< 30000).map { UInt8($0 % 251) })
        let first = try #require(DaysLink.frame(WatchMessageToWatch.pack(type: .preview, data: picture), from: .phone, key: key, now: 100))
        let second = try #require(DaysLink.frame(WatchMessageToWatch.pack(type: .zoom, data: Float(1.3)), from: .phone, key: key, now: 101))
        var reader = DaysLinkReader(from: .phone)
        let messages = pieces(first + second, 182).flatMap { reader.read($0, key: key, now: 101) }
        try #require(messages.count == 2)
        #expect(messages[0]["data"] as? Data == picture)
        #expect(messages[1]["data"] as? Float == 1.3)
    }

    @Test
    func strangersAndRepeatsAreDropped() throws {
        let record = WatchMessageFromWatch.pack(type: .setIsRecording, data: true)
        let good = try #require(DaysLink.frame(record, from: .watch, key: key, now: 100))
        let foreign = try #require(DaysLink.frame(record, from: .watch, key: Data(repeating: 7, count: 32), now: 101))
        let wrongSide = try #require(DaysLink.frame(record, from: .phone, key: key, now: 102))
        let old = try #require(DaysLink.frame(record, from: .watch, key: key, now: 103))
        var reader = DaysLinkReader(from: .watch)
        #expect(reader.read(foreign, key: key, now: 101).isEmpty)
        #expect(reader.read(wrongSide, key: key, now: 102).isEmpty)
        #expect(reader.read(good, key: key, now: 102).first?["data"] as? Bool == true)
        #expect(reader.read(good, key: key, now: 103).isEmpty)
        #expect(reader.read(old, key: key, now: 400).isEmpty)
        #expect(reader.read(Data([255, 255, 255, 255, 1, 2]), key: key, now: 103).isEmpty)
        let next = try #require(DaysLink.frame(record, from: .watch, key: key, now: 104))
        #expect(reader.read(next, key: key, now: 104).count == 1)
    }
}
