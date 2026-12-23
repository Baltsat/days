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
    /// user-req: KB lying on a sofa for an hour is not content; a short piece of it is, as an insert (KB, 2026-12-24). A person who keeps
    /// one pose with nobody talking, singing, playing or typing is kept for 5 minutes; the rest goes to the side file like an empty
    /// stretch. KB marked quiet still stretches of 140-300 s as "keep", so shorter ones are never touched.
    var still = 300.0
    private(set) var stillSince = 0.0
    private(set) var posedAt = 0.0
    private(set) var voicedAt = 0.0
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

    mutating func voice(_ now: Double) {
        voicedAt = now
        stillSince = stillSince > 0 ? now : 0
    }

    mutating func pose(_ now: Double, same: Bool) {
        if !same || stillSince == 0 || now - posedAt > fresh {
            stillSince = now
        }
        posedAt = now
    }

    func wantsPose(_ now: Double) -> Bool {
        now - voicedAt > empty
    }

    func isStill(_ now: Double) -> Bool {
        stillSince > 0 && now - stillSince > empty && now - posedAt < fresh && now - lastTick < alive
    }

    func canTrim(_ now: Double) -> Bool {
        isStill(now) && now - stillSince > still && now - lastDeaf > drop
    }

    mutating func reset(_ now: Double) {
        stillSince = 0
        posedAt = 0
        voicedAt = now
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
        (now - lastActive > 8 || isStill(now)) && now - last >= 10
    }

    func listening(_ now: Double) -> Bool {
        now - lastActive > quiet || isStill(now)
    }

    func isEmpty(_ now: Double) -> Bool {
        lastActive > 0 && now - lastTick < alive && now - lastActive > quiet
            && emptySince > 0 && now - emptySince >= empty && emptyLooks >= looks && now - emptyAt < fresh
    }

    func isDeep(_ now: Double) -> Bool {
        isEmpty(now) && now - lastActive > deep
    }
}
