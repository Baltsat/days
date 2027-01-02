import Foundation

/// Says within seconds that the recorder stopped taking frames. No camera or UI code here, so it runs over old takes too.
/// science-ref: iPhone 13, 2027-01-02 21:24: a hot phone, Days in the background, 4K. The writer took 1 frame of 20 for 40 s with breaks of
/// 9 s, and the file opened after it had every frame from the start.
struct DaysStall {
    private var since = 0.0
    private var written = 0
    private var lost = 0
    private var bad = 0
    private var strainedAt = -1000.0

    enum Verdict {
        case fine
        case strained
        case stalled
    }

    mutating func frame(_ now: Double, written took: Bool) -> Verdict {
        if since == 0 {
            since = now
        }
        written += took ? 1 : 0
        lost += took ? 0 : 1
        guard now - since >= 3 else {
            return .fine
        }
        bad = lost >= 30 && Double(lost) > 1.5 * Double(written) ? bad + 1 : 0
        since = now
        written = 0
        lost = 0
        guard bad > 0 else {
            return .fine
        }
        strainedAt = now
        guard bad > 1 else {
            return .strained
        }
        bad = 0
        return .stalled
    }

    func isStrained(_ now: Double) -> Bool {
        now - strainedAt < 60
    }
}
