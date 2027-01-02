import Foundation
@testable import Moblin
import Testing

@Suite(.serialized)
struct DaysSieveSuite {
    private func sieve() throws -> (DaysSieve, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sieve = DaysSieve()
        sieve.sideDir = dir
        sieve.name = "a.mp4"
        sieve.begin(initSegment: Data([1]))
        return (sieve, dir)
    }

    private func files(_ dir: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    /// Junk from second 0 to 100 in pieces of 2 s, then his return. Returns the seconds the next take begins with.
    private func play(_ sieve: DaysSieve) -> Double {
        for s in stride(from: 0.0, to: 100, by: 2) {
            sieve.mark(s, deep: true)
            sieve.mark(s + 2, deep: true)
            _ = sieve.offer(Data([UInt8(s)]), start: s, end: s + 2)
        }
        return sieve.heldSeconds
    }

    @Test
    func junkIsNotStoredAndTheReturnIsWhole() throws {
        let (sieve, dir) = try sieve()
        #expect(play(sieve) >= 12)
        #expect(files(dir).isEmpty)
        sieve.mark(100, deep: false)
        guard case .wake = sieve.offer(Data([100]), start: 100, end: 102) else {
            Issue.record("no wake")
            return
        }
        _ = sieve.offer(Data([102]), start: 102, end: 104)
        #expect(files(dir).count == 1)
        sieve.name = "b.mp4"
        let next = sieve.resume(opened: true).map { $0[0] }
        #expect(next.first.map { $0 <= 88 } == true)
        #expect(next.suffix(2) == [100, 102])
        #expect(files(dir).isEmpty)
    }

    @Test
    func aShortAbsenceStaysWhole() throws {
        let (sieve, dir) = try sieve()
        var out: [UInt8] = []
        for s in stride(from: 0.0, to: 60, by: 2) {
            let away = s >= 20 && s < 40
            sieve.mark(s, deep: false, doubt: away)
            sieve.mark(s + 1.9, deep: false, doubt: away)
            if case let .pass(data) = sieve.offer(Data([UInt8(s)]), start: s, end: s + 2) {
                out += data
            }
        }
        #expect(out == stride(from: 0, to: 60, by: 2).map { UInt8($0) })
        #expect(files(dir).isEmpty)
    }

    @Test
    func theTakeEndsWhereHeLeft() throws {
        let (sieve, dir) = try sieve()
        var out: [UInt8] = [], paused = false
        for s in stride(from: 0.0, to: 60, by: 2) {
            sieve.mark(s, deep: s >= 50, doubt: s >= 20)
            sieve.mark(s + 1.9, deep: s >= 50, doubt: s >= 20)
            switch sieve.offer(Data([UInt8(s)]), start: s, end: s + 2) {
            case let .pass(data): out += data
            case .pause: paused = true
            default: break
            }
        }
        #expect(paused)
        #expect(out.last == 18)
        #expect(files(dir).isEmpty)
    }

    @Test
    func stopInDoubtLosesNothing() throws {
        let (sieve, _) = try sieve()
        for s in stride(from: 0.0, to: 10, by: 2) {
            sieve.mark(s, deep: false, doubt: true)
            _ = sieve.offer(Data([UInt8(s)]), start: s, end: s + 2)
        }
        #expect(sieve.tail(Data([10]), last: true).map { [UInt8]($0) } == [0, 2, 4, 6, 8, 10])
    }

    @Test
    func anOddSegmentInAnEmptyRoomWakesNobody() throws {
        let (sieve, dir) = try sieve()
        _ = play(sieve)
        #expect(sieve.tail(Data([100]), last: false) == nil)
        #expect(sieve.state == .paused)
        #expect(files(dir).isEmpty)
    }

    @Test
    func theJunkOfOldBuildsIsNotUploaded() throws {
        let (_, dir) = try sieve()
        try Data([1]).write(to: dir.appendingPathComponent("old.mp4.empty.mp4"))
        #expect(DaysSieve.keptFiles(in: dir).isEmpty)
    }

    @Test
    func aKillWhileTheStretchIsUnjudgedLeavesItOnDisk() throws {
        let (sieve, dir) = try sieve()
        for s in stride(from: 0.0, to: 10, by: 2) {
            sieve.mark(s, deep: false, doubt: true)
            _ = sieve.offer(Data([UInt8(s)]), start: s, end: s + 2)
        }
        let names = files(dir)
        #expect(names.count == 1)
        let data = try Data(contentsOf: dir.appendingPathComponent(names[0]))
        #expect(data.contains(0) && data.contains(8))
        #expect(DaysSieve.keptFiles(in: dir).isEmpty)
        DaysSieve.setWritingSide(nil)
        #expect(DaysSieve.keptFiles(in: dir).count == 1)
    }

    /// He walks in during the same second the recording is stopped. The look has not run; the take is already closed.
    @Test
    func aStopInTheSecondHeReturnsKeepsThatSecond() throws {
        let (sieve, dir) = try sieve()
        _ = play(sieve)
        #expect(files(dir).isEmpty)
        _ = sieve.tail(Data([100]), last: true)
        sieve.end()
        let names = files(dir)
        #expect(names.count == 1)
        let bytes = [UInt8](try Data(contentsOf: dir.appendingPathComponent(names[0])))
        #expect(bytes.contains(100))
        #expect(bytes.contains { $0 >= 80 && $0 < 100 && $0 % 2 == 0 })
        let created = try dir.appendingPathComponent(names[0]).resourceValues(forKeys: [.creationDateKey]).creationDate
        #expect((created?.timeIntervalSinceNow ?? 0) < -10)
        #expect(DaysSieve.keptFiles(in: dir).count == 1)
    }

    @Test
    func aReturnWithoutANewTakeStaysOnThePhone() throws {
        let (sieve, dir) = try sieve()
        _ = play(sieve)
        sieve.mark(100, deep: false)
        _ = sieve.offer(Data([100]), start: 100, end: 102)
        sieve.end()
        #expect(files(dir).count == 1)
    }
}
