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
        #expect(play(sieve) >= 20)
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
        #expect(next.first.map { $0 <= 80 } == true)
        #expect(next.suffix(2) == [100, 102])
        #expect(files(dir).isEmpty)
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
