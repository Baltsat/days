import Foundation
@testable import Moblin
import Testing

/// A minute-by-minute life of a take, one tick a second. A dropped stretch is not kept, so every way to lose KB is here.
struct DaysGateSuite {
    private func run(_ seconds: Int, person: Bool, voice: Int? = nil, noise: Bool = true, blind: Bool = false, dark: Bool = false, hears: Bool = true,
                     from: DaysGate? = nil) -> DaysGate
    {
        var gate = from ?? DaysGate()
        let start = from?.lastTick ?? 1000
        if from == nil {
            gate.reset(start)
        }
        for s in 1 ... seconds {
            let now = start + Double(s)
            gate.tick(now)
            gate.sight(now, blind: blind, dark: dark)
            if noise {
                gate.active(now)
            }
            if hears {
                gate.heard(now)
            }
            if let voice, s % voice == 0 {
                gate.voice(now)
            }
            if s % 10 == 0 {
                gate.look(now, person: person)
            }
        }
        return gate
    }

    private func junk(_ gate: DaysGate) -> Bool {
        gate.canLeave(gate.lastTick) || gate.canSkip(gate.lastTick) || gate.canDrop(gate.lastTick)
    }

    @Test
    func nobodyAndOnlyTheStreet() {
        #expect(!junk(run(40, person: false)))
        #expect(junk(run(60, person: false)))
    }

    @Test
    func aVoiceKeepsAnEmptyPicture() {
        #expect(!junk(run(1200, person: false, voice: 40)))
        #expect(!junk(run(1200, person: false, voice: 100, blind: true)))
    }

    @Test
    func noPictureAndNoVoice() {
        #expect(!junk(run(115, person: false, blind: true)))
        #expect(junk(run(130, person: false, blind: true)))
    }

    @Test
    func kbInThePictureStays() {
        #expect(!junk(run(1200, person: true)))
        #expect(!junk(run(1200, person: true, noise: false)))
    }

    @Test
    func theDarkIsGivenMoreTime() {
        #expect(!junk(run(290, person: false, dark: true)))
        #expect(junk(run(320, person: false, dark: true)))
    }

    @Test
    func aRestedPhoneDoesNotHurryInTheMiddleOfAnAbsence() {
        var gate = DaysGate()
        gate.pace(15)
        var away = run(60, person: false, from: started(gate))
        let margin = away.margin
        away.pace(4)
        #expect(away.margin == margin)
        #expect(!junk(away))
        var back = run(10, person: true, from: away)
        back.pace(4)
        #expect(back.margin < margin)
    }

    @Test
    func aLightThatFlickersDoesNotEndTheDarkWait() {
        var gate = run(100, person: false, dark: true)
        gate.sight(gate.lastTick, blind: false, dark: false)
        #expect(!junk(gate))
    }

    @Test
    func aGapWithoutLooksIsNotAnAbsence() {
        var gate = run(20, person: false)
        let now = gate.lastTick + 300
        gate.tick(now)
        gate.heard(now)
        gate.look(now, person: false)
        #expect(!junk(gate))
    }

    @Test
    func aSlowPhoneWaitsLonger() {
        var gate = DaysGate()
        gate.pace(15)
        #expect(!junk(run(110, person: false, from: started(gate))))
        #expect(junk(run(140, person: false, from: started(gate))))
        gate.pace(5)
        #expect(junk(run(60, person: false, from: started(gate))))
    }

    private func started(_ gate: DaysGate) -> DaysGate {
        var gate = gate
        gate.reset(1000)
        gate.tick(1000)
        return gate
    }

    @Test
    func aCarriedCameraIsNotAnEmptyRoom() {
        var gate = DaysGate()
        gate.reset(1000)
        for s in 1 ... 600 {
            let now = 1000 + Double(s)
            gate.tick(now)
            gate.heard(now)
            gate.active(now)
            if s % 20 == 0 {
                gate.moved(now)
            }
            if s % 10 == 0 {
                gate.look(now, person: false)
            }
        }
        #expect(!junk(gate))
    }

    @Test
    func deafDropsNothing() {
        #expect(!junk(run(1200, person: false, hears: false)))
        #expect(!junk(run(1200, person: false, noise: false, hears: false)))
        #expect(!junk(run(1200, person: false, blind: true, hears: false)))
    }

    @Test
    func hisReturnEndsIt() {
        let away = run(600, person: false)
        #expect(junk(away))
        #expect(!junk(run(10, person: true, from: away)))
        #expect(!junk(run(2, person: false, voice: 1, from: away)))
    }
}
