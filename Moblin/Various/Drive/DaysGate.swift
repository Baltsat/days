import Foundation

/// user-req: one keep/empty rule for every Days device (phone, Mac, later glasses). No camera or UI code here, so the replay tool
/// (Tools/days-gate-replay.swift) runs the shipped logic over old takes.
/// A stretch is empty only when nothing moved or sounded for `quiet` seconds and every look for `empty` seconds found nobody.
/// A failed look counts as nothing; one look with a person starts the count again.
/// science-ref: replay on 56 h of KB's phone takes at a 10 s look: 60 s leaves 0.16 h of empty with a person clearly in frame (30 s: 0.39 h).
struct DaysGate {
    var quiet = 20.0
    var empty = 60.0
    var looks = 4
    var fresh = 45.0
    var deep = 180.0
    /// science-ref: replay on 56 h: 120 s leaves 2.9% of time not uploaded with 0 words, 0 editor picks and 0 s of a person inside;
    /// 90 s loses 1 word and 10 s of a person.
    var drop = 120.0
    var alive = 3.0
    private(set) var lastActive = 0.0
    private(set) var lastTick = 0.0
    private(set) var emptySince = 0.0
    private(set) var emptyAt = 0.0
    private(set) var emptyLooks = 0
    private(set) var lastDeaf = 0.0

    mutating func deaf(_ now: Double) {
        lastDeaf = now
    }

    func canDrop(_ now: Double) -> Bool {
        isEmpty(now) && now - lastActive > drop && now - lastDeaf > drop
    }

    mutating func reset(_ now: Double) {
        lastActive = now
        lastDeaf = now
        lastTick = 0
        emptySince = 0
        emptyAt = 0
        emptyLooks = 0
    }

    mutating func tick(_ now: Double) {
        lastTick = now
    }

    mutating func active(_ now: Double) {
        lastActive = max(lastActive, now)
    }

    mutating func look(_ now: Double, person: Bool?) {
        guard let person else {
            return
        }
        if person {
            emptySince = 0
            emptyLooks = 0
            active(now)
        } else {
            emptyAt = now
            emptySince = emptySince > 0 ? emptySince : now
            emptyLooks += 1
        }
    }

    func wantsLook(_ now: Double, last: Double) -> Bool {
        now - lastActive > 8 && now - last >= 10
    }

    func listening(_ now: Double) -> Bool {
        now - lastActive > quiet
    }

    func isEmpty(_ now: Double) -> Bool {
        lastActive > 0 && now - lastTick < alive && now - lastActive > quiet
            && emptySince > 0 && now - emptySince >= empty && emptyLooks >= looks && now - emptyAt < fresh
    }

    func isDeep(_ now: Double) -> Bool {
        isEmpty(now) && now - lastActive > deep
    }
}
