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
    /// user-req: only the parts with KB in the picture are kept; while he is behind the camera nothing is (KB, 2027-01-02).
    /// science-ref: his take of 2027-01-02 09:00: 4 absences of 62-108 s in 10 minutes, and 5 minutes of patience kept them all. At 30 s the
    /// archive (185 takes, 69 h) gives up 7.7% of the time; 30 of those pieces checked by eye.
    var left = 30.0
    /// user-req: the worst mistake is a return that is not saved; some empty seconds more are fine (KB, 2027-01-02).
    /// science-ref: replay of 41 takes with a fixed camera, he is marked every 2 s, 1619 returns. What saves a return is the part kept before
    /// it: with twice the time between looks plus 14 s none is late at a steady pace from 4 to 10 s, and one by 2 s in 8 replays with a changing pace. A rarer look only misses
    /// him when he crosses the picture in 2-6 s. Beyond 10 s the patience has to grow to 2 minutes.
    private(set) var look = 4.0
    private(set) var margin = 22.0
    static let rarest = 20.0

    /// user-req: the filter tires under load and recovers, like a living thing (KB, 2027-01-02). It looks less often and keeps more.
    /// While he is away it can only become more patient: what the last rare looks may have missed is still inside the longer margin.
    mutating func pace(_ seconds: Double) {
        look = min(max(seconds, 4), Self.rarest)
        let tired = look > 10, away = emptySince > 0
        margin = max(tired ? 50 : 2 * look + 14, away ? margin : 0)
        left = max(tired ? 120 : 30, away ? left : 0)
        mute = max(tired ? 90 : 45, away ? mute : 0)
    }

    /// He may speak from behind the camera with pauses.
    var mute = 45.0
    /// In the dark the eye misses him, so there it waits.
    var leftDark = 300.0
    private(set) var dark = false
    private(set) var movedAt = 0.0
    private(set) var stillSince = 0.0
    private(set) var posedAt = 0.0
    private(set) var voicedAt = 0.0
    private(set) var lastActive = 0.0
    private(set) var lastTick = 0.0
    private(set) var emptySince = 0.0
    private(set) var emptyAt = 0.0
    private(set) var emptyLooks = 0
    private(set) var lastDeaf = 0.0
    private(set) var blindSince = 0.0
    private(set) var heardAt = 0.0

    mutating func deaf(_ now: Double) {
        lastDeaf = now
    }

    func canDrop(_ now: Double) -> Bool {
        isEmpty(now) && now - lastActive > drop && hears(now)
    }

    /// The sound classifier works and has missed nothing. A dropped stretch is not kept anywhere, so without it nothing is dropped.
    private func hears(_ now: Double) -> Bool {
        now - lastDeaf > drop && now - heardAt < fresh
    }

    mutating func heard(_ now: Double) {
        heardAt = now
    }

    /// user-req: a stretch can be junk with KB in it too (KB, 2026-12-30). There is no picture: the lens is covered, it is dark, or iOS took
    /// the camera away and the last frame stands blurred. Only the voice can be worth keeping then, so noise does not count.
    mutating func sight(_ now: Double, blind: Bool, dark: Bool = false) {
        /// A light that flickers on does not end the longer wait of a dark room.
        self.dark = dark || self.dark && emptySince > 0 && now - emptySince < leftDark
        blindSince = blind ? (blindSince > 0 ? blindSince : now) : 0
    }

    /// The last look found nobody, whatever moves or sounds in the picture.
    func isLeft(_ now: Double) -> Bool {
        emptySince > 0 && now - emptyAt < fresh && now - lastTick < alive
    }

    /// How far apart the frames may lie. Nothing but darkness, or nobody for 5 minutes, needs no full rate, and the phone rests. His return
    /// gets the full rate with the first look that finds him.
    func thin(_ now: Double) -> Double {
        if isBlind(now), now - blindSince > empty {
            return 0.5
        }
        return isLeft(now) && now - emptySince > 300 ? 1.0 / 15 : 0
    }

    /// He may have left: what is filmed from here waits until that is clear.
    func inDoubt(_ now: Double) -> Bool {
        isLeft(now) && blindSince == 0 && !dark && now - voicedAt > 5
    }

    /// The whole picture moved: the camera is carried or somebody passed close by.
    mutating func moved(_ now: Double) {
        movedAt = now
        stillSince = stillSince > 0 ? now : 0
    }

    /// user-req: KB is gone and only the street, a fan or leaves go on (KB, 2026-12-30). Noise and movement in the background kept such
    /// stretches whole. A camera that is carried moves the whole picture, so his walks are not touched. Without a picture canSkip decides.
    func canLeave(_ now: Double) -> Bool {
        let patience = dark ? leftDark : left
        return isLeft(now) && blindSince == 0 && now - emptySince > patience && now - movedAt > patience
            && now - voicedAt > max(patience, mute) && now - lastDeaf > mute && now - heardAt < fresh
    }

    func isBlind(_ now: Double) -> Bool {
        blindSince > 0 && now - lastTick < alive
    }

    func canSkip(_ now: Double) -> Bool {
        isBlind(now) && now - blindSince > drop && now - voicedAt > drop && hears(now)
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
        isStill(now) && now - stillSince > still && hears(now)
    }

    mutating func reset(_ now: Double) {
        stillSince = 0
        posedAt = 0
        voicedAt = now
        movedAt = now
        lastActive = now
        lastDeaf = now
        lastTick = 0
        emptySince = 0
        emptyAt = 0
        emptyLooks = 0
        blindSince = 0
        heardAt = now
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
            /// Nobody looked for a while (the phone was too hot or too busy): what happened in between is not known.
            if now - emptyAt > 3 * look + 5 {
                emptySince = 0
            }
            emptyAt = now
            emptySince = emptySince > 0 ? emptySince : now
            emptyLooks += 1
        }
    }

    func wantsLook(_ now: Double, last: Double) -> Bool {
        (now - lastActive > 8 || isStill(now) || isLeft(now)) && now - last >= look
    }

    func listening(_ now: Double) -> Bool {
        now - lastActive > quiet || isStill(now) || isBlind(now) || isLeft(now)
    }

    func isEmpty(_ now: Double) -> Bool {
        lastActive > 0 && now - lastTick < alive && now - lastActive > quiet
            && emptySince > 0 && now - emptySince >= empty && emptyLooks >= looks && now - emptyAt < fresh
    }

    func isDeep(_ now: Double) -> Bool {
        isEmpty(now) && now - lastActive > deep
    }
}
