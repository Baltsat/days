import Foundation
@testable import Moblin
import Testing

@Suite(.serialized)
struct DaysPaceSuite {
    @Test
    func cameraFrameEndsAStuckCameraOff() {
        let now = ProcessInfo.processInfo.systemUptime
        DaysPace.setCameraOff(true)
        #expect(!DaysPace.cameraFrame(now: now + 0.5))
        #expect(DaysPace.isCameraOff)
        #expect(DaysPace.cameraFrame(now: now + 1.5))
        #expect(!DaysPace.isCameraOff)
        #expect(!DaysPace.cameraFrame(now: now + 1.6))
    }

    @Test
    func cameraOffStaysWithoutFrames() {
        let now = ProcessInfo.processInfo.systemUptime
        _ = DaysPace.cameraFrame(now: now)
        #expect(!DaysPace.cameraSilent(now: now + 0.5))
        #expect(DaysPace.cameraSilent(now: now + 1.5))
        DaysPace.setCameraOff(true)
        #expect(DaysPace.isCameraOff)
        DaysPace.setCameraOff(false)
        #expect(!DaysPace.isCameraOff)
    }
}
