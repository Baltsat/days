import Foundation

/// user-req: an empty stretch is not uploaded and nothing wanted is lost. The recorder never stops. While a stretch is empty
/// (DaysGate canDrop: nobody for 60 s and nothing moved or sounded for 120 s) the take is closed. On wake a new take starts with the
/// last 20 s before the wake, its times moved to start at zero.
/// user-req: a stretch stays only until it has been judged (KB, 2026-12-30): what leaves the last 20 s is gone. From the wake until the new
/// take is open everything also goes to a side file, which is deleted when the take has it.
/// science-ref: a take with a hole in its timeline is cut short at the hole by AVFoundation (1015 s read as 302 s) and ffmpeg
/// shifts the audio after it, so the stretch is cut out as a take boundary, never as a hole inside one file.
final class DaysSieve {
    enum State {
        case open
        /// He may have left. The segments wait here and in the side file: when he is back they all go on and the copy is deleted, and when he is gone the take ends where he left.
        case doubt
        case paused
        case waking
    }

    enum Verdict {
        case pass(Data)
        case pause
        case hold
        case wake
    }

    /// See DaysGate.margin.
    private var preroll = 16.0
    static let settle = 10.0
    static let rest = 20.0
    static let room = 200 << 20

    var sideDir: URL?
    var name = ""
    private(set) var state = State.open
    private(set) var skippedSeconds = 0.0
    private(set) var skippedBytes = 0
    /// How long ago the take really ended when it is closed: the time that waited in doubt.
    private(set) var cutSeconds = 0.0
    private let lock = NSLock()
    private var deepSince: Double?
    private var deepSeen = 0.0
    private var doubtSince: Double?
    private var full = false
    private var ring: [(data: Data, start: Double, end: Double)] = []
    private var initSegment = Data()
    private var scales: [UInt32: UInt32] = [:]
    private var audioTrack: UInt32?
    private var shift: [UInt32: UInt64] = [:]
    private var side: FileHandle?
    private var sideFile: URL?
    private var sideShift: [UInt32: UInt64] = [:]
    private var storedAt: Swift.Set<Int> = []
    private var resumedAt = -1000.0
    /// Files of builds up to 468 end in ".empty.mp4": judged junk of the last week, never uploaded.
    private static let keptSuffix = ".kept.mp4"
    private static let writing = NSLock()
    private static var writingName: String?

    /// The side file this process is still writing. A kill clears it; what is left on disk is then uploaded.
    static var writingSide: String? {
        writing.withLock { writingName }
    }

    static func setWritingSide(_ name: String?) {
        writing.withLock { writingName = name }
    }

    static func keptFiles(in dir: URL) -> [URL] {
        let writing = writingSide
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(keptSuffix) && $0 != writing }.sorted().map { dir.appending(component: $0) }
    }

    static var enabled: Bool {
        !UserDefaults.standard.bool(forKey: "daysKeepEmpty") && !DaysShoot.deliberate
    }

    func mark(_ pts: Double, deep: Bool, doubt: Bool = false, margin: Double = 16) {
        lock.withLock {
            preroll = margin
            doubtSince = doubt ? doubtSince ?? pts : nil
            if deep {
                deepSince = deepSince ?? pts
                deepSeen = pts
            } else {
                deepSince = nil
            }
        }
    }

    private func droppable(_ start: Double, _ end: Double) -> Bool {
        lock.withLock {
            guard let deepSince else {
                return false
            }
            return start >= deepSince + Self.settle && end <= deepSeen + 2 && start >= resumedAt + Self.rest
        }
    }

    private func isDeep(_ end: Double) -> Bool {
        lock.withLock { deepSince != nil && end <= deepSeen + 2 }
    }

    private func isDoubtful(_ start: Double) -> Bool {
        lock.withLock { doubtSince.map { start >= $0 } ?? false }
    }

    func begin(initSegment: Data) {
        end()
        self.initSegment = initSegment
        (scales, audioTrack) = Self.tracks(initSegment)
        prune()
    }

    func end() {
        state = .open
        ring = []
        shift = [:]
        sideShift = [:]
        storedAt = []
        resumedAt = -1000
        skippedSeconds = 0
        skippedBytes = 0
        try? side?.close()
        side = nil
        sideFile = nil
        Self.setWritingSide(nil)
        full = false
        lock.withLock {
            deepSince = nil
            doubtSince = nil
        }
    }

    /// Where the oldest waiting segment begins, in the clock of the recorder.
    var heldStart: Double? {
        ring.first?.start
    }

    var heldSeconds: Double {
        guard let first = ring.first, let last = ring.last else {
            return 0
        }
        return last.end - first.start
    }

    func offer(_ data: Data, start: Double, end: Double) -> Verdict {
        switch state {
        case .open:
            guard Self.enabled, !initSegment.isEmpty else {
                return .pass(rebased(data))
            }
            let doubtful = isDoubtful(start)
            full = full && doubtful
            if doubtful, !full {
                state = .doubt
                ring = [(data, start, end)]
                store(data, start)
                return .hold
            }
            guard droppable(start, end) else {
                return .pass(rebased(data))
            }
            state = .paused
            cutSeconds = end - start
            skippedSeconds = 0
            skippedBytes = 0
            prune()
            hold(data, start, end, trim: true)
            return .pause
        case .doubt:
            ring.append((data, start, end))
            store(data, start)
            if isDeep(end) {
                state = .paused
                dropSide()
                cutSeconds = heldSeconds
                skippedSeconds = 0
                skippedBytes = 0
                prune()
                trim(end)
                return .pause
            }
            full = ring.reduce(0) { $0 + $1.data.count } > Self.room
            guard full || !isDoubtful(start) else {
                return .hold
            }
            return .pass(release())
        case .paused:
            if isDeep(end) {
                hold(data, start, end, trim: true)
                return .hold
            }
            state = .waking
            ring.forEach { store($0.data, $0.start) }
            hold(data, start, end, trim: false)
            return .wake
        case .waking:
            hold(data, start, end, trim: false)
            return .hold
        }
    }

    /// `last`: the recording has stopped and this is its end. He may have walked in with it, before the next look.
    func tail(_ data: Data, last: Bool) -> Data? {
        guard state != .open else {
            return rebased(data)
        }
        if state == .doubt {
            return release() + rebased(data)
        }
        if state == .waking || last, let end = ring.last?.end {
            hold(data, end, end, trim: false)
            if last {
                writeRingToSide()
            }
        }
        return nil
    }

    /// What waited in doubt, in order; the take goes on with it.
    func release() -> Data {
        guard state == .doubt else {
            return Data()
        }
        state = .open
        let out = ring.reduce(into: Data()) { $0.append(rebased($1.data)) }
        ring = []
        dropSide()
        return out
    }

    /// `opened`: the new take has a file. Without one the side file stays, for a week.
    func resume(opened: Bool) -> [Data] {
        guard state == .paused || state == .waking else {
            return []
        }
        state = .open
        shift = [:]
        resumedAt = ring.last?.end ?? resumedAt
        if let first = ring.first, let audioTrack, let scale = scales[audioTrack],
           let base = Self.decodeTimes(first.data)[audioTrack]
        {
            let seconds = Double(base) / Double(scale)
            for (track, scale) in scales {
                shift[track] = UInt64((seconds * Double(scale)).rounded())
            }
        }
        let out = ring.map { rebased($0.data) }
        ring = []
        if opened {
            dropSide()
        } else {
            try? side?.close()
            side = nil
            sideFile = nil
            sideShift = [:]
            storedAt = []
            Self.setWritingSide(nil)
        }
        return out
    }

    private func hold(_ data: Data, _ start: Double, _ end: Double, trim: Bool) {
        ring.append((data, start, end))
        guard trim else {
            store(data, start)
            while ring.count > 1, ring.reduce(0, { $0 + $1.data.count }) > 64 << 20 {
                ring.removeFirst()
            }
            return
        }
        self.trim(end)
    }

    private func trim(_ end: Double) {
        let preroll = lock.withLock { self.preroll }
        while let first = ring.first, end - first.end > preroll {
            skippedSeconds += first.end - first.start
            skippedBytes += first.data.count
            ring.removeFirst()
        }
    }

    private func store(_ data: Data, _ start: Double) {
        let key = Int((start * 1000).rounded())
        guard storedAt.insert(key).inserted else {
            return
        }
        if side == nil, let sideDir, !name.isEmpty {
            let url = sideDir.appendingPathComponent(name + Self.keptSuffix)
            sideFile = url
            if !FileManager.default.fileExists(atPath: url.path) {
                try? initSegment.write(to: url)
            }
            side = try? FileHandle(forWritingTo: url)
            _ = try? side?.seekToEnd()
            Self.setWritingSide(url.lastPathComponent)
        }
        if sideShift.isEmpty {
            sideShift = Self.shift(of: data, scales: scales, audio: audioTrack)
        }
        try? side?.write(contentsOf: rebased(data, by: sideShift))
        try? side?.synchronize()
    }

    /// One file, starting at zero, of exactly what the ring holds. Replaces whatever was written for the absence.
    private func writeRingToSide() {
        guard let sideDir, !name.isEmpty, let first = ring.first else {
            return
        }
        let url = sideDir.appendingPathComponent(name + Self.keptSuffix)
        let tmp = sideDir.appendingPathComponent(name + ".kept.writing")
        let shift = Self.shift(of: first.data, scales: scales, audio: audioTrack)
        var body = initSegment
        for item in ring {
            body.append(rebased(item.data, by: shift))
        }
        do {
            try body.write(to: tmp, options: .atomic)
            try? side?.close()
            side = nil
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
            sideFile = url
            sideShift = shift
            storedAt = Swift.Set(ring.map { Int(($0.start * 1000).rounded()) })
            side = try? FileHandle(forWritingTo: url)
            _ = try? side?.seekToEnd()
            Self.setWritingSide(url.lastPathComponent)
            let span = (ring.last?.end ?? first.start) - first.start
            try? FileManager.default.setAttributes(
                [.creationDate: Date().addingTimeInterval(-span)],
                ofItemAtPath: url.path
            )
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private func dropSide() {
        try? side?.close()
        side = nil
        if let sideFile {
            try? FileManager.default.removeItem(at: sideFile)
        }
        sideFile = nil
        sideShift = [:]
        storedAt = []
        Self.setWritingSide(nil)
    }

    private func prune() {
        guard let sideDir, let files = try? FileManager.default.contentsOfDirectory(
            at: sideDir, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        var kept: [(URL, Date, Int)] = []
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let date = values?.contentModificationDate ?? Date()
            if Date().timeIntervalSince(date) > 7 * 86400 {
                try? FileManager.default.removeItem(at: file)
            } else {
                kept.append((file, date, values?.fileSize ?? 0))
            }
        }
        kept.sort { $0.1 < $1.1 }
        var total = kept.reduce(0) { $0 + $1.2 }
        while total > 4 << 30, kept.count > 1 {
            total -= kept[0].2
            try? FileManager.default.removeItem(at: kept.removeFirst().0)
        }
    }

    private func rebased(_ data: Data) -> Data {
        rebased(data, by: shift)
    }

    private func rebased(_ data: Data, by shift: [UInt32: UInt64]) -> Data {
        guard !shift.isEmpty else {
            return data
        }
        var bytes = [UInt8](data)
        for (track, offset, wide) in Self.decodeTimeFields(bytes) {
            guard let sub = shift[track] else {
                continue
            }
            let value = Self.read(bytes, offset, wide ? 8 : 4)
            Self.write(&bytes, offset, wide ? 8 : 4, value > sub ? value - sub : 0)
        }
        return Data(bytes)
    }

    private static func shift(of data: Data, scales: [UInt32: UInt32], audio: UInt32?) -> [UInt32: UInt64] {
        guard let audio, let scale = scales[audio], scale > 0, let base = decodeTimes(data)[audio] else {
            return [:]
        }
        let seconds = Double(base) / Double(scale)
        var out: [UInt32: UInt64] = [:]
        for (track, scale) in scales {
            out[track] = UInt64((seconds * Double(scale)).rounded())
        }
        return out
    }

    private static func read(_ b: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0 ..< count {
            v = v << 8 | UInt64(b[at + i])
        }
        return v
    }

    private static func write(_ b: inout [UInt8], _ at: Int, _ count: Int, _ value: UInt64) {
        for i in 0 ..< count {
            b[at + i] = UInt8(truncatingIfNeeded: value >> UInt64(8 * (count - 1 - i)))
        }
    }

    private static func boxes(_ b: [UInt8], _ from: Int, _ to: Int) -> [(type: String, body: Int, end: Int)] {
        var out: [(String, Int, Int)] = []
        var at = from
        while at + 8 <= to {
            var size = Int(read(b, at, 4))
            var header = 8
            if size == 1, at + 16 <= to {
                size = Int(truncatingIfNeeded: read(b, at + 8, 8))
                header = 16
            } else if size == 0 {
                size = to - at
            }
            guard size >= header, at + size <= to else {
                break
            }
            out.append((String(decoding: b[at + 4 ..< at + 8], as: UTF8.self), at + header, at + size))
            at += size
        }
        return out
    }

    private static func decodeTimeFields(_ b: [UInt8]) -> [(track: UInt32, offset: Int, wide: Bool)] {
        var out: [(UInt32, Int, Bool)] = []
        for moof in boxes(b, 0, b.count) where moof.type == "moof" {
            for traf in boxes(b, moof.body, moof.end) where traf.type == "traf" {
                var track: UInt32?
                var field: (Int, Bool)?
                for box in boxes(b, traf.body, traf.end) {
                    if box.type == "tfhd", box.body + 8 <= box.end {
                        track = UInt32(read(b, box.body + 4, 4))
                    } else if box.type == "tfdt", box.body + 8 <= box.end {
                        let wide = b[box.body] == 1
                        if !wide || box.body + 12 <= box.end {
                            field = (box.body + 4, wide)
                        }
                    }
                }
                if let track, let field {
                    out.append((track, field.0, field.1))
                }
            }
        }
        return out
    }

    static func decodeTimes(_ data: Data) -> [UInt32: UInt64] {
        let b = [UInt8](data)
        var out: [UInt32: UInt64] = [:]
        for (track, offset, wide) in decodeTimeFields(b) where out[track] == nil {
            out[track] = read(b, offset, wide ? 8 : 4)
        }
        return out
    }

    static func tracks(_ data: Data) -> ([UInt32: UInt32], UInt32?) {
        let b = [UInt8](data)
        var scales: [UInt32: UInt32] = [:]
        var audio: UInt32?
        for moov in boxes(b, 0, b.count) where moov.type == "moov" {
            for trak in boxes(b, moov.body, moov.end) where trak.type == "trak" {
                var track: UInt32?
                var scale: UInt32?
                var sound = false
                for box in boxes(b, trak.body, trak.end) {
                    if box.type == "tkhd", box.body + 24 <= box.end {
                        track = UInt32(read(b, box.body + (b[box.body] == 1 ? 20 : 12), 4))
                    } else if box.type == "mdia" {
                        for inner in boxes(b, box.body, box.end) {
                            if inner.type == "mdhd", inner.body + 24 <= inner.end {
                                scale = UInt32(read(b, inner.body + (b[inner.body] == 1 ? 20 : 12), 4))
                            } else if inner.type == "hdlr", inner.body + 12 <= inner.end {
                                sound = String(decoding: b[inner.body + 8 ..< inner.body + 12], as: UTF8.self) == "soun"
                            }
                        }
                    }
                }
                if let track, let scale, scale > 0 {
                    scales[track] = scale
                    if sound {
                        audio = track
                    }
                }
            }
        }
        return (scales, audio)
    }
}
