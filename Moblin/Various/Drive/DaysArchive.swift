import CoreMedia
import Foundation
import Network

/// Plays an original from where it lies (this device, GitHub archive, Drive) at any second, without downloading it. AVPlayer reads
/// neither HEVC in MPEG-TS nor a file cut into 2 GB parts, so a server on 127.0.0.1 gives it the same pictures and sound, not
/// re-encoded, as HLS in short MP4 pieces. The same file is in days-mac/app and in the iPhone app.

struct ArchivePart: Sendable {
    var url: URL
    var size: Int64
    var headers: [String: String] = [:]
}

enum ArchiveError: Error { case http(Int), missing, format(String) }

private final class ArchiveNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// The parts of one take read as one file.
actor ArchiveFile {
    let parts: [ArchivePart]
    nonisolated let size: Int64
    private var direct: [Int: (URL, Date)] = [:]
    // ranges asked in one session share one HTTP/2 connection and its speed, so every range has a session of its own
    private static let nets: [URLSession] = (0 ..< 24).map { _ in
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.urlCache = nil
        return URLSession(configuration: c)
    }
    private var turn = 0

    init(_ parts: [ArchivePart]) {
        self.parts = parts
        size = parts.reduce(0) { $0 + $1.size }
    }

    func read(_ from: Int64, _ count: Int64) async throws -> Data {
        var out = Data(), base: Int64 = 0
        let end = min(size, from + count)
        for (i, p) in parts.enumerated() {
            let a = max(from, base), b = min(end, base + p.size)
            if a < b { out.append(try await wide(i, a - base, b - base)) }
            base += p.size
        }
        return out
    }

    /// one connection gives a tenth of the line, so a big range comes over many
    private func wide(_ i: Int, _ a: Int64, _ b: Int64) async throws -> Data {
        let n = min(24, (b - a) >> 20)
        guard n > 1, !parts[i].url.isFileURL else { return try await piece(i, a, b) }
        _ = try? await place(i)
        return try await withThrowingTaskGroup(of: (Int64, Data).self) { g in
            for k in 0 ..< n { g.addTask { (k, try await self.piece(i, a + (b - a) * k / n, a + (b - a) * (k + 1) / n)) } }
            var got: [Int64: Data] = [:]
            for try await (k, d) in g { got[k] = d }
            return (0 ..< n).reduce(into: Data()) { $0.append(got[$1]!) }
        }
    }

    private func net() -> URLSession {
        turn += 1
        return Self.nets[turn % Self.nets.count]
    }

    private func piece(_ i: Int, _ a: Int64, _ b: Int64) async throws -> Data {
        let p = parts[i]
        if p.url.isFileURL {
            let h = try FileHandle(forReadingFrom: p.url)
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(a))
            return try h.read(upToCount: Int(b - a)) ?? Data()
        }
        var last: Error = ArchiveError.missing
        for t in 0 ..< 4 {
            try Task.checkCancellation()
            do {
                var r = URLRequest(url: try await place(i))
                if direct[i] == nil { p.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) } }
                r.setValue("bytes=\(a)-\(b - 1)", forHTTPHeaderField: "Range")
                let (d, resp) = try await net().data(for: r)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 206 || (code == 200 && a == 0 && Int64(d.count) == p.size) else { throw ArchiveError.http(code) }
                guard Int64(d.count) == b - a else { throw ArchiveError.format("short read") }
                return d
            } catch {
                last = error
                direct[i] = nil
                try await Task.sleep(nanoseconds: UInt64(300_000_000 << t))
            }
        }
        throw last
    }

    /// GitHub answers with a signed address that must be asked without the token and lives a few minutes.
    private func place(_ i: Int) async throws -> URL {
        if let (u, t) = direct[i], Date().timeIntervalSince(t) < 240 { return u }
        direct[i] = nil
        let p = parts[i]
        guard p.url.host == "api.github.com" else { return p.url }
        var r = URLRequest(url: p.url)
        p.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
        let (_, resp) = try await net().data(for: r, delegate: ArchiveNoRedirect())
        guard let h = resp as? HTTPURLResponse else { throw ArchiveError.missing }
        guard let s = h.value(forHTTPHeaderField: "Location"), let u = URL(string: s) else { throw ArchiveError.http(h.statusCode) }
        direct[i] = (u, Date())
        return u
    }
}

/// The release of a take: `<session>_screen`, `<session>_webcam`, `<start>_phone`, and `<start>_webcam` for the front camera of a phone.
func archiveTag(_ session: String, _ angle: String) -> String {
    let base = session.hasSuffix("_phone") ? String(session.dropLast(6)) : session
    return "\(base)_\(angle == "face" ? "webcam" : angle)"
}

func archiveGitHub(tag: String, token: String, repo: String = "balkonsta/days-archive") async throws -> [ArchivePart] {
    var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/tags/\(tag)")!)
    r.timeoutInterval = 20
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (d, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw ArchiveError.http(code) }
    let all = ((try JSONSerialization.jsonObject(with: d) as? [String: Any])?["assets"] as? [[String: Any]]) ?? []
    guard all.contains(where: { $0["name"] as? String == "done.txt" }) else { throw ArchiveError.missing }
    let media = all.filter { a in
        let n = a["name"] as? String ?? ""
        return a["state"] as? String == "uploaded" && (n.hasSuffix(".ts") || n.hasSuffix(".mp4") || n.contains(".part"))
    }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    let parts = media.compactMap { a -> ArchivePart? in
        guard let u = (a["url"] as? String).flatMap(URL.init), let n = (a["size"] as? NSNumber)?.int64Value else { return nil }
        return ArchivePart(url: u, size: n, headers: ["Authorization": "Bearer \(token)", "Accept": "application/octet-stream"])
    }
    guard !parts.isEmpty else { throw ArchiveError.missing }
    return parts
}

func archiveDrive(id: String, token: String) async throws -> [ArchivePart] {
    var r = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?fields=size,trashed")!)
    r.timeoutInterval = 20
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (d, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw ArchiveError.http(code) }
    let o = try JSONSerialization.jsonObject(with: d) as? [String: Any]
    guard o?["trashed"] as? Bool != true, let n = Int64(o?["size"] as? String ?? ""), n > 0 else { throw ArchiveError.missing }
    return [ArchivePart(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!, size: n,
                        headers: ["Authorization": "Bearer \(token)"])]
}

private struct Sample { var pts: Int64; var dts: Int64; var key: Bool; var data: Data; var at: Int64 }

private extension Data {
    mutating func be32(_ v: Int) { append(contentsOf: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    mutating func be64(_ v: Int64) { be32(Int(v >> 32)); be32(Int(v & 0xFFFF_FFFF)) }
    mutating func be16(_ v: Int) { append(contentsOf: [UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    func u32(_ o: Int) -> Int { (0 ..< 4).reduce(0) { $0 << 8 | Int(self[startIndex + o + $1]) } }
    func u64(_ o: Int) -> Int64 { Int64(u32(o)) << 32 | Int64(u32(o + 4)) }
}

private func box(_ t: String, _ body: [Data]) -> Data {
    var d = Data()
    d.be32(8 + body.reduce(0) { $0 + $1.count })
    d.append(contentsOf: t.utf8)
    body.forEach { d.append($0) }
    return d
}

private func bytes(_ f: (inout Data) -> Void) -> Data { var d = Data(); f(&d); return d }

/// Reads MPEG-TS from any packet on: whole pictures and sound frames with their times.
private struct TSParser {
    var video = -1, audio = -1, hevc = true, pmt = -1
    var rate = 48000, channels = 2, asc = Data()
    var v: [Sample] = [], a: [Sample] = []
    var params: [Int: Data] = [:]
    private var open: [Int: (Data, Int64)] = [:]
    private static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    mutating func feed(_ d: Data, at base: Int64) {
        let b = [UInt8](d)
        var o = 0
        while o + 188 <= b.count {
            guard b[o] == 0x47 else { o += 1; continue }
            packet(b, o, base + Int64(o))
            o += 188
        }
    }

    mutating func finish() { for p in Array(open.keys) { close(p) } }

    private mutating func packet(_ b: [UInt8], _ o: Int, _ at: Int64) {
        let pid = Int(b[o + 1] & 0x1F) << 8 | Int(b[o + 2]), start = b[o + 1] & 0x40 != 0, ctl = b[o + 3] >> 4 & 3
        guard ctl & 1 == 1 else { return }
        var p = o + 4
        if ctl & 2 == 2 { p += 1 + Int(b[p]) }
        let end = o + 188
        guard p < end else { return }
        if pid == 0 || pid == pmt {
            guard start else { return }
            p += 1 + Int(b[p])
            guard p + 12 < end else { return }
            let stop = min(end, p + 3 + (Int(b[p + 1] & 0x0F) << 8 | Int(b[p + 2])) - 4)
            if pid == 0 {
                pmt = Int(b[p + 10] & 0x1F) << 8 | Int(b[p + 11])
            } else {
                var q = p + 12 + (Int(b[p + 10] & 0x0F) << 8 | Int(b[p + 11]))
                while q + 5 <= stop {
                    let kind = b[q], id = Int(b[q + 1] & 0x1F) << 8 | Int(b[q + 2])
                    if kind == 0x24 || kind == 0x1B, video < 0 { video = id; hevc = kind == 0x24 }
                    if kind == 0x0F, audio < 0 { audio = id }
                    q += 5 + (Int(b[q + 3] & 0x0F) << 8 | Int(b[q + 4]))
                }
            }
            return
        }
        guard pid == video || pid == audio else { return }
        if start {
            close(pid)
            open[pid] = (Data(b[p ..< end]), at)
        } else {
            open[pid]?.0.append(contentsOf: b[p ..< end])
        }
    }

    private func stamp(_ b: [UInt8], _ o: Int) -> Int64 {
        Int64(b[o] >> 1 & 7) << 30 | Int64(b[o + 1]) << 22 | Int64(b[o + 2] >> 1) << 15 | Int64(b[o + 3]) << 7 | Int64(b[o + 4] >> 1)
    }

    private mutating func close(_ pid: Int) {
        guard let (d, at) = open.removeValue(forKey: pid), d.count > 14, d[0] == 0, d[1] == 0, d[2] == 1, d[7] & 0x80 != 0 else { return }
        let b = [UInt8](d), body = 9 + Int(b[8])
        guard body < b.count, b.count >= 19 || b[7] & 0x40 == 0 else { return }
        let pts = stamp(b, 9), dts = b[7] & 0x40 != 0 ? stamp(b, 14) : pts
        pid == video ? picture(b, body, pts, dts, at) : sound(b, body, pts, at)
    }

    private mutating func picture(_ b: [UInt8], _ from: Int, _ pts: Int64, _ dts: Int64, _ at: Int64) {
        var cuts: [(Int, Int)] = [], i = from, begin = -1
        while i + 3 <= b.count {
            if b[i + 2] > 1 { i += 3; continue }
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if begin >= 0 { cuts.append((begin, i)) }
                begin = i + 3
                i += 3
            } else { i += 1 }
        }
        if begin >= 0 { cuts.append((begin, b.count)) }
        var out = Data(capacity: b.count), key = false
        for (s, e0) in cuts {
            var e = e0
            while e > s, b[e - 1] == 0 { e -= 1 }
            guard e > s else { continue }
            let t = hevc ? Int(b[s] >> 1 & 0x3F) : Int(b[s] & 0x1F)
            if hevc ? (32 ... 34).contains(t) : (t == 7 || t == 8) { params[t] = Data(b[s ..< e]); continue }
            if hevc ? t == 35 : t == 9 { continue }
            if hevc ? (16 ... 21).contains(t) : t == 5 { key = true }
            out.be32(e - s)
            out.append(contentsOf: b[s ..< e])
        }
        if !out.isEmpty { v.append(Sample(pts: pts, dts: dts, key: key, data: out, at: at)) }
    }

    private mutating func sound(_ b: [UInt8], _ from: Int, _ pts: Int64, _ at: Int64) {
        var o = from, n: Int64 = 0
        while o + 7 <= b.count, b[o] == 0xFF, b[o + 1] & 0xF0 == 0xF0 {
            let len = Int(b[o + 3] & 3) << 11 | Int(b[o + 4]) << 3 | Int(b[o + 5] >> 5), head = b[o + 1] & 1 == 1 ? 7 : 9
            guard len > head, o + len <= b.count else { return }
            let kind = Int(b[o + 2] >> 6) + 1, sr = Int(b[o + 2] >> 2 & 15), ch = Int(b[o + 2] & 1) << 2 | Int(b[o + 3] >> 6)
            guard sr < Self.rates.count else { return }
            rate = Self.rates[sr]; channels = ch
            asc = Data([UInt8(kind << 3 | sr >> 1), UInt8((sr & 1) << 7 | ch << 3)])
            let t = pts + n * 1024 * 90000 / Int64(rate)
            a.append(Sample(pts: t, dts: t, key: true, data: Data(b[o + head ..< o + len]), at: at))
            o += len; n += 1
        }
    }
}

/// One take as HLS: pieces are found by time when the player asks for them.
actor ArchiveTake {
    /// seconds in a piece; a phone take is heavy, so its pieces are shorter and the first one comes sooner
    private var step = 6.0
    nonisolated let file: ArchiveFile
    private var ts = false
    private(set) var seconds = 0.0
    private(set) var header = Data()
    private var base: Int64 = 0
    private var shape = TSParser()
    private var scale: [Int: Int64] = [:]
    private var videoTrack = 1
    /// time in seconds -> byte offset of a place already seen
    private var marks: [(Double, Int64)] = []
    private var starts: [Int: Int64] = [:]
    private var work: [Int: Task<Data, Error>] = [:]

    init(_ f: ArchiveFile) { file = f }

    /// false: a plain MP4 that AVPlayer reads by itself.
    func open() async throws -> Bool {
        let head = try await file.read(0, min(file.size, 4 << 20))
        guard head.count > 16 else { throw ArchiveError.format("empty") }
        ts = head[0] == 0x47 && head.count > 188 && head[188] == 0x47
        if ts { try await openTS(head) } else if try await !openMP4(head) { return false }
        return true
    }

    func playlist(from start: Double) -> String {
        let n = max(1, Int((seconds / step).rounded(.up)))
        var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(Int(step) + 3)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        if start > 0 { s += String(format: "#EXT-X-START:TIME-OFFSET=%.3f,PRECISE=YES\n", start) }
        for i in 0 ..< n { s += String(format: "#EXTINF:%.3f,\n%d.m4s\n", min(step, max(0.1, seconds - Double(i) * step)), i) }
        return s + "#EXT-X-ENDLIST\n"
    }

    func piece(_ k: Int) async throws -> Data {
        if let t = work[k] { return try await t.value }
        let t = Task { ts ? try await pieceTS(k) : try await pieceMP4(k) }
        work[k] = t
        defer { if work.count > 6 { for i in work.keys where abs(i - k) > 2 { work[i] = nil } } }
        do { return try await t.value } catch { work[k] = nil; throw error }
    }

    /// The offset of a place not later than `t` and at most `slack` seconds before it.
    private func find(_ t: Double, slack: Double, _ time: (Int64) async throws -> (Double, Int64)?) async throws -> Int64 {
        var lo = marks.last { $0.0 <= t } ?? (0, 0), hi = marks.first { $0.0 > t } ?? (max(seconds, t + 0.1), file.size)
        for _ in 0 ..< 12 {
            if t - lo.0 < slack || hi.1 - lo.1 < 2 << 20 { break }
            let share = (t - slack / 2 - lo.0) / max(0.1, hi.0 - lo.0)
            let guess = lo.1 + Int64(Double(hi.1 - lo.1) * min(0.98, max(0.02, share)))
            guard let (s, at) = try await time(guess), at < hi.1, at > lo.1 else { hi.1 = guess; continue }
            marks.append((s, at))
            if s <= t { lo = (s, at) } else { hi = (s, at) }
        }
        marks.sort { $0.0 < $1.0 }
        return lo.1
    }

    // MARK: MPEG-TS

    private func openTS(_ head: Data) async throws {
        var p = TSParser()
        p.feed(head, at: 0); p.finish()
        guard let first = p.v.first(where: \.key) else { throw ArchiveError.format("no picture") }
        base = first.pts
        let tail = max(0, (file.size - (4 << 20)) / 188 * 188)
        var q = p; q.v = []; q.a = []
        q.feed(try await file.read(tail, file.size - tail), at: tail); q.finish()
        seconds = Double((q.v.last?.pts ?? base) - base) / 90000 + 1 / 30
        shape = p; shape.v = []; shape.a = []
        header = try head4(p)
    }

    private func pieceTS(_ k: Int) async throws -> Data {
        let t0 = Double(k) * step, t1 = t0 + step
        let last = t1 >= seconds
        func sec(_ s: Int64) -> Double { Double(s - base) / 90000 }
        var at: Int64
        if k == 0 { at = 0 } else if let s = starts[k] { at = s } else {
            at = try await find(t0, slack: 3) { [self] o in
                let o = o / 188 * 188
                var p = shape
                p.feed(try await file.read(o, 768 << 10), at: o); p.finish()
                guard let v = p.v.first else { return nil }
                return (Double(v.pts - base) / 90000, v.at)
            }
        }
        var p = shape
        var chunk = max(Int64(1 << 20), Int64(Double(file.size) / max(1, seconds) * step * 1.1))
        var begin: Int?, stop: Int?
        while at < file.size {
            let n = min(chunk / 188 * 188, file.size - at)
            p.feed(try await file.read(at, n), at: at)
            at += n
            chunk = max(1 << 20, chunk / 4)
            begin = p.v.firstIndex { $0.key && sec($0.pts) >= t0 - 0.02 }
            if !last, let b = begin { stop = p.v.indices.first { $0 > b && p.v[$0].key && sec(p.v[$0].pts) >= t1 - 0.02 } }
            // the sound of the last pictures comes a little later in the file
            if let e = stop, let s = p.a.last, s.pts >= p.v[e].pts { break }
        }
        if at >= file.size { p.finish() }
        guard let b = begin else { return Data() }
        let e = stop ?? p.v.count
        let from = p.v[b].pts, to = stop.map { p.v[$0].pts } ?? Int64.max
        if let s = stop { starts[k + 1] = p.v[s].at }
        let sound = p.a.filter { $0.pts >= from && $0.pts < to }
        return fragment(k, Array(p.v[b ..< e]), stop.map { p.v[$0].dts }, sound)
    }

    private func head4(_ p: TSParser) throws -> Data {
        let order = p.hevc ? [32, 33, 34] : [7, 8]
        let sets = order.compactMap { p.params[$0].map { [UInt8]($0) } }
        guard sets.count == order.count else { throw ArchiveError.format("no parameter sets") }
        var desc: CMFormatDescription?
        let bufs = sets.map { s -> UnsafeMutablePointer<UInt8> in
            let u = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count); u.initialize(from: s, count: s.count); return u
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }, sizes = sets.map(\.count)
        _ = p.hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                  nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                  nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
        guard let f = desc, let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let conf = atoms[p.hevc ? "hvcC" : "avcC"] as? Data else { throw ArchiveError.format("no codec description") }
        let dim = CMVideoFormatDescriptionGetDimensions(f), w = Int(dim.width), h = Int(dim.height)
        let unity = bytes { d in for v in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { d.be32(v) } }
        func trak(_ id: Int, _ time: Int, _ kind: String, _ entry: Data) -> Data {
            let pic = kind == "vide"
            let tkhd = box("tkhd", [bytes { d in
                d.be32(3); d.be32(0); d.be32(0); d.be32(id); d.be32(0); d.be32(0); d.be64(0); d.be16(0); d.be16(0); d.be16(pic ? 0 : 0x100); d.be16(0)
                d.append(unity); d.be32(pic ? w << 16 : 0); d.be32(pic ? h << 16 : 0)
            }])
            let mdhd = box("mdhd", [bytes { d in d.be32(0); d.be32(0); d.be32(0); d.be32(time); d.be32(0); d.be16(0x55C4); d.be16(0) }])
            let hdlr = box("hdlr", [bytes { d in d.be32(0); d.be32(0); d.append(contentsOf: kind.utf8); d.be64(0); d.be32(0); d.append(0) }])
            let mhd = pic ? box("vmhd", [bytes { d in d.be32(1); d.be64(0) }]) : box("smhd", [bytes { d in d.be64(0) }])
            let dinf = box("dinf", [box("dref", [bytes { d in d.be32(0); d.be32(1) }, box("url ", [bytes { $0.be32(1) }])])])
            let stbl = box("stbl", [box("stsd", [bytes { d in d.be32(0); d.be32(1) }, entry]), box("stts", [bytes { $0.be64(0) }]),
                                    box("stsc", [bytes { $0.be64(0) }]), box("stsz", [bytes { d in d.be64(0); d.be32(0) }]), box("stco", [bytes { $0.be64(0) }])])
            return box("trak", [tkhd, box("mdia", [mdhd, hdlr, box("minf", [mhd, dinf, stbl])])])
        }
        let ventry = box(p.hevc ? "hvc1" : "avc1", [bytes { d in
            d.be32(0); d.be16(0); d.be16(1); d.append(Data(count: 16)); d.be16(w); d.be16(h); d.be32(0x480000); d.be32(0x480000); d.be32(0); d.be16(1)
            d.append(Data(count: 32)); d.be16(24); d.be16(0xFFFF)
        }, box(p.hevc ? "hvcC" : "avcC", [conf])])
        var traks = [trak(1, 90000, "vide", ventry)], trex = [1]
        if !p.asc.isEmpty {
            let esds = bytes { d in
                d.be32(0); d.append(contentsOf: [3, 23 + UInt8(p.asc.count), 0, 2, 0, 4, 15 + UInt8(p.asc.count), 0x40, 0x15, 0, 0, 0]); d.be32(0); d.be32(256_000)
                d.append(contentsOf: [5, UInt8(p.asc.count)]); d.append(p.asc); d.append(contentsOf: [6, 1, 2])
            }
            traks.append(trak(2, p.rate, "soun", box("mp4a", [bytes { d in
                d.be32(0); d.be16(0); d.be16(1); d.be64(0); d.be16(p.channels); d.be16(16); d.be32(0); d.be32(p.rate << 16)
            }, box("esds", [esds])])))
            trex.append(2)
        }
        let mvhd = box("mvhd", [bytes { d in
            d.be32(0); d.be32(0); d.be32(0); d.be32(90000); d.be32(0); d.be32(0x10000); d.be16(0x100); d.be16(0); d.be64(0); d.append(unity)
            d.append(Data(count: 24)); d.be32(3)
        }])
        let mvex = box("mvex", trex.map { id in box("trex", [bytes { d in d.be32(0); d.be32(id); d.be32(1); d.be32(0); d.be32(0); d.be32(0) }]) })
        return box("ftyp", [Data("iso6".utf8), bytes { $0.be32(1) }, Data("iso6mp41".utf8)]) + box("moov", [mvhd] + traks + [mvex])
    }

    private func fragment(_ k: Int, _ v: [Sample], _ next: Int64?, _ a: [Sample]) -> Data {
        func traf(_ id: Int, _ time: Int64, _ list: [(Int, Int, Int, Int)], _ at: Int) -> Data {
            box("traf", [box("tfhd", [bytes { d in d.be32(0x20000); d.be32(id) }]), box("tfdt", [bytes { d in d.be32(0x1000000); d.be64(time) }]),
                         box("trun", [bytes { d in
                             d.be32(0x1000F01); d.be32(list.count); d.be32(at)
                             for s in list { d.be32(s.0); d.be32(s.1); d.be32(s.2); d.be32(s.3 & 0xFFFF_FFFF) }
                         }])])
        }
        var vl: [(Int, Int, Int, Int)] = []
        for i in v.indices {
            let after = i + 1 < v.count ? v[i + 1].dts : next ?? (v[i].dts + 3000)
            vl.append((Int(max(1, after - v[i].dts)), v[i].data.count, v[i].key ? 0x2000000 : 0x1010000, Int(v[i].pts - v[i].dts)))
        }
        let rate = Int64(shape.rate)
        let al = a.map { (1024, $0.data.count, 0x2000000, 0) }
        let vsize = v.reduce(0) { $0 + $1.data.count }
        func moof(_ n: Int) -> Data {
            var t = [traf(1, max(0, (v.first?.dts ?? base) - base), vl, n + 8)]
            if let f = a.first { t.append(traf(2, max(0, (f.pts - base) * rate / 90000), al, n + 8 + vsize)) }
            return box("moof", [box("mfhd", [bytes { d in d.be32(0); d.be32(k + 1) }])] + t)
        }
        let m = moof(moof(0).count)
        var out = m
        out.reserveCapacity(m.count + 8 + vsize + a.reduce(0) { $0 + $1.data.count })
        out.be32(8 + vsize + a.reduce(0) { $0 + $1.data.count })
        out.append(contentsOf: "mdat".utf8)
        v.forEach { out.append($0.data) }
        a.forEach { out.append($0.data) }
        return out
    }

    // MARK: fragmented MP4 of the iPhone

    private func each(_ d: Data, _ from: Int, _ to: Int, _ f: (String, Int, Int) -> Void) {
        var o = from
        while o + 8 <= to {
            let n = d.u32(o)
            guard n >= 8, o + n <= to else { return }
            f(String(decoding: d[d.startIndex + o + 4 ..< d.startIndex + o + 8], as: UTF8.self), o + 8, o + n)
            o += n
        }
    }

    private func openMP4(_ head: Data) async throws -> Bool {
        var o = 0, end = 0
        while o + 8 <= head.count {
            let n = head.u32(o), t = String(decoding: head[o + 4 ..< o + 8], as: UTF8.self)
            if t == "moof" { end = o; break }
            guard n >= 8, t != "mdat" else { return false }
            o += n
        }
        guard end > 0 else { return false }
        header = Data(head[0 ..< end])
        let d = header
        var ids: [Int] = []
        each(d, 0, end) { t, a, b in
            guard t == "moov" else { return }
            each(d, a, b) { t, a, b in
                guard t == "trak" else { return }
                var id = 0, time: Int64 = 0, pic = false
                each(d, a, b) { t, a, b in
                    if t == "tkhd" { id = d.u32(a + (d[a] == 1 ? 20 : 12)) }
                    if t == "mdia" {
                        each(d, a, b) { t, a, _ in
                            if t == "mdhd" { time = Int64(d.u32(a + (d[a] == 1 ? 20 : 12))) }
                            if t == "hdlr" { pic = d[a + 8 ..< a + 12] == Data("vide".utf8) }
                        }
                    }
                }
                ids.append(id); scale[id] = max(1, time)
                if pic { videoTrack = id }
            }
        }
        guard !ids.isEmpty else { return false }
        step = 4
        let first = moofs(head, 0).first
        base = 0
        let zero = first?.0 ?? 0
        marks = [(zero, Int64(end))]
        var tail: Int64 = 8 << 20
        while true {
            let from = max(Int64(end), file.size - tail)
            if let m = moofs(try await file.read(from, file.size - from), from).last { seconds = m.0 + m.2; break }
            guard from > Int64(end), tail < 128 << 20 else { throw ArchiveError.format("no end") }
            tail *= 2
        }
        return true
    }

    /// (start of the pictures in seconds, offset, length in seconds) of every moof that begins inside `d`
    private func moofs(_ d: Data, _ at: Int64) -> [(Double, Int64, Double)] {
        var out: [(Double, Int64, Double)] = [], from = d.startIndex
        let sign = Data("moof".utf8)
        while let r = d.range(of: sign, in: from ..< d.endIndex) {
            from = r.upperBound
            let o = r.lowerBound - d.startIndex - 4
            guard o >= 0, o + 24 < d.count else { continue }
            let n = d.u32(o)
            guard n > 24, n < 1 << 20, o + n <= d.count, d.u32(o + 8) == 16, d[d.startIndex + o + 12] == 0x6D else { continue }
            var start: Double?, len = 0.0
            each(d, o + 8, o + n) { t, a, b in
                guard t == "traf" else { return }
                var id = 0, time: Int64 = 0, def = 0, total = 0
                each(d, a, b) { t, a, b in
                    let s = d.startIndex
                    if t == "tfhd" {
                        let f = d.u32(a); id = d.u32(a + 4)
                        var q = a + 8
                        if f & 1 != 0 { q += 8 }
                        if f & 2 != 0 { q += 4 }
                        if f & 8 != 0 { def = d.u32(q) }
                    }
                    if t == "tfdt" { time = d[s + a] == 1 ? d.u64(a + 4) : Int64(d.u32(a + 4)) }
                    if t == "trun" {
                        let f = d.u32(a), c = d.u32(a + 4)
                        var q = a + 8 + (f & 1 != 0 ? 4 : 0) + (f & 4 != 0 ? 4 : 0)
                        let w = [0x100, 0x200, 0x400, 0x800].filter { f & $0 != 0 }.count * 4
                        if f & 0x100 == 0 { total += c * def } else { for _ in 0 ..< c where q + 4 <= b { total += d.u32(q); q += w } }
                    }
                }
                let sc = Double(scale[id] ?? 1)
                if id == videoTrack || start == nil { start = Double(time) / sc; len = max(len, Double(total) / sc) }
            }
            guard let s = start else { continue }
            out.append((s, at + Int64(o), len))
            // the sound and pictures follow: jump over them to the next box
            if o + n + 8 <= d.count, d.u32(o + n) > 8 { from = min(d.endIndex, d.startIndex + o + n + d.u32(o + n)) }
        }
        return out
    }

    private func pieceMP4(_ k: Int) async throws -> Data {
        let t0 = Double(k) * step, t1 = t0 + step
        var at: Int64
        if let s = starts[k] { at = s } else {
            at = try await find(t0, slack: 50) { [self] o in
                // a phone writes a moof every 2 seconds, so one read of a little more holds one
                var n = max(Int64(1 << 20), Int64(Double(file.size) / max(1, seconds) * 2.3))
                while n <= 64 << 20 {
                    let d = try await file.read(o, n)
                    if let m = moofs(d, o).first { return (m.0, m.1) }
                    if o + n >= file.size { return nil }
                    n *= 2
                }
                return nil
            }
            // from there box by box: a moof and its mdat give the place of the next moof
            var d = try await file.read(at, 64 << 10)
            while d.count > 16, d.u32(0) + 8 <= d.count {
                let next = at + Int64(d.u32(0)) + Int64(d.u32(d.u32(0)))
                guard next > at + 16, next < file.size else { break }
                d = try await file.read(next, 64 << 10)
                guard let m = moofs(d, next).first, m.1 == next, m.0 <= t0 else { break }
                marks.append((m.0, next)); at = next
            }
            marks.sort { $0.0 < $1.0 }
        }
        var d = Data()
        let origin = at
        var chunk = max(Int64(1 << 20), Int64(Double(file.size) / max(1, seconds) * step * 1.1))
        while true {
            let n = min(chunk, file.size - at)
            d.append(try await file.read(at, n))
            at += n
            let all = moofs(d, origin), end = at >= file.size
            let b = all.first { $0.0 >= t0 - 0.02 }, e = b.flatMap { b in all.first { $0.0 >= t1 - 0.02 && $0.1 > b.1 } }
            if let b, let e { starts[k + 1] = e.1; return Data(d[Int(b.1 - origin) ..< Int(e.1 - origin)]) }
            if end { return b.map { Data(d[Int($0.1 - origin)...]) } ?? Data() }
            chunk = max(1 << 20, chunk / 4)
        }
    }
}

/// The local HTTP server. The path starts with a random key, so another program on the device cannot read the takes.
final class ArchiveServer: @unchecked Sendable {
    static let shared = ArchiveServer()
    private let queue = DispatchQueue(label: "archive.http", attributes: .concurrent)
    private let lock = NSLock()
    private let key = UUID().uuidString
    private var listener: NWListener?
    private var takes: [String: (ArchiveTake, Double)] = [:]

    /// `at`: the second where the player starts; it then does not load the beginning first.
    func url(_ parts: [ArchivePart], at: Double = 0) async throws -> URL {
        let port = try await start()
        let t = ArchiveTake(ArchiveFile(parts))
        let hls = try await t.open()
        let id = UUID().uuidString
        lock.withLock { takes = [id: (t, at)] }
        return URL(string: "http://127.0.0.1:\(port)/\(key)/\(id)/" + (hls ? "take.m3u8" : "take.mp4"))!
    }

    private func start() async throws -> UInt16 {
        // iOS takes the socket away from an app that sleeps and the listener does not say so, so each take gets a new one
        lock.withLock { listener?.cancel(); listener = nil }
        let par = NWParameters.tcp
        par.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: par)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.serve(c, Data())
        }
        l.start(queue: queue)
        for _ in 0 ..< 100 {
            if case .ready = l.state, let p = l.port { lock.withLock { listener = l }; return p.rawValue }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        l.cancel()
        throw ArchiveError.missing
    }

    private func serve(_ c: NWConnection, _ had: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] d, _, done, err in
            guard let self, err == nil, let d, had.count < 65536 else { c.cancel(); return }
            let all = had + d
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { done ? c.cancel() : self.serve(c, all); return }
            let text = String(decoding: all[..<end.lowerBound], as: UTF8.self), rest = Data(all[end.upperBound...])
            Task {
                await self.answer(c, text)
                self.serve(c, rest)
            }
        }
    }

    private func answer(_ c: NWConnection, _ text: String) async {
        let lines = text.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        let path = first.count > 1 ? first[1].split(separator: "/").map(String.init) : []
        guard path.count == 3, path[0] == key, let (t, start) = lock.withLock({ takes[path[1]] }) else { return await send(c, 404, "text/plain", Data()) }
        do {
            switch path[2] {
            case "take.m3u8": await send(c, 200, "application/vnd.apple.mpegurl", Data(await t.playlist(from: start).utf8))
            case "init.mp4": await send(c, 200, "video/mp4", await t.header)
            case "take.mp4":
                let size = t.file.size
                let range = lines.first { $0.lowercased().hasPrefix("range:") }?.split(separator: "=").last?.split(separator: "-", omittingEmptySubsequences: false)
                let a = range.flatMap { Int64($0[0]) } ?? 0
                let b = min(size - 1, range.flatMap { $0.count > 1 ? Int64($0[1]) : nil } ?? size - 1)
                guard a < size else { return await send(c, 416, "video/mp4", Data()) }
                guard await write(c, "HTTP/1.1 \(range == nil ? "200 OK" : "206 Partial Content")\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n"
                    + "Content-Range: bytes \(a)-\(b)/\(size)\r\nContent-Length: \(b - a + 1)\r\n\r\n") else { return }
                var o = a
                while o <= b {
                    let d = try await t.file.read(o, min(2 << 20, b - o + 1))
                    guard await write(c, d) else { return }
                    o += Int64(d.count)
                }
            default:
                guard let k = Int(path[2].replacingOccurrences(of: ".m4s", with: "")) else { return await send(c, 404, "text/plain", Data()) }
                await send(c, 200, "video/mp4", try await t.piece(k))
            }
        } catch {
            await send(c, 503, "text/plain", Data())
        }
    }

    private func send(_ c: NWConnection, _ code: Int, _ type: String, _ d: Data) async {
        _ = await write(c, Data("HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(d.count)\r\n\r\n".utf8) + d)
    }

    private func write(_ c: NWConnection, _ s: String) async -> Bool { await write(c, Data(s.utf8)) }
    private func write(_ c: NWConnection, _ d: Data) async -> Bool {
        await withCheckedContinuation { w in c.send(content: d, completion: .contentProcessed { w.resume(returning: $0 == nil) }) }
    }
}
