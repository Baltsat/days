// Replays DaysGate over a dataset of old takes and prints what the shipped rule would have done.
// build: swiftc -O -o /tmp/days-gate-replay Moblin/Various/Drive/DaysGate.swift Tools/days-gate-replay.swift
// run:   /tmp/days-gate-replay windows.json [motion_threshold]
// windows.json: [{"stem": take, "i": index of a 10 s window, "vad": share of the window with voice, "diff": mean frame change,
//                 "face": share of frames with a face, "human": share with a body, "pbytes": video bytes, "pick": used by the editor}]
import Foundation

struct Window: Decodable {
    let stem: String
    let i: Int
    let vad: Double
    let diff: Double
    let face: Double
    let human: Double
    let pbytes: Double
    let pick: Bool?
}

@main
struct Replay {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: days-gate-replay windows.json [motion_threshold]")
            return
        }
        let windows = try JSONDecoder().decode([Window].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        let motion = args.count > 2 ? Double(args[2]) ?? 5 : 5
        var seed: UInt64 = 42
        func chance() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        var total = 0.0, bytes = 0.0, empty = 0.0, emptyBytes = 0.0, deep = 0.0, person = 0.0
        var picks = 0, picksInEmpty = 0, wake = [Double]()
        for (_, take) in Dictionary(grouping: windows, by: \.stem).sorted(by: { $0.key < $1.key }) {
            var gate = DaysGate()
            gate.reset(0)
            var wasEmpty = false
            for w in take.sorted(by: { $0.i < $1.i }) {
                let seen = max(w.face, w.human)
                var emptySeconds = 0.0, deepSeconds = 0.0
                for s in 0 ..< 10 {
                    let now = Double(w.i * 10 + s) + 1
                    gate.tick(now)
                    if w.vad > 0.05 || w.diff > motion {
                        gate.active(now)
                    }
                    if s == 5 {
                        gate.look(now, person: chance() < seen)
                    }
                    let isEmpty = gate.isEmpty(now)
                    if wasEmpty, !isEmpty {
                        wake.append(Double(s))
                    }
                    wasEmpty = isEmpty
                    emptySeconds += isEmpty ? 1 : 0
                    deepSeconds += gate.isDeep(now) ? 1 : 0
                }
                total += 10
                bytes += w.pbytes
                empty += emptySeconds
                deep += deepSeconds
                emptyBytes += w.pbytes * emptySeconds / 10
                if emptySeconds >= 5, seen >= 0.5 {
                    person += emptySeconds
                }
                if w.pick == true {
                    picks += 1
                    picksInEmpty += emptySeconds >= 5 ? 1 : 0
                }
            }
        }
        print(String(format: "hours %.1f  video %.0f GB", total / 3600, bytes / 1e9))
        print(String(format: "empty %.1f%% of time (deep %.1f%%), %.1f%% of video bytes (%.1f GB)",
                     empty / total * 100, deep / total * 100, emptyBytes / bytes * 100, emptyBytes / 1e9))
        print(String(format: "person clearly in frame while empty: %.2f h", person / 3600))
        print("editor picks inside empty: \(picksInEmpty) of \(picks)")
    }
}
