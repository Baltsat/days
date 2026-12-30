@testable import Moblin
import Testing

struct DaysLightSuite {
    private func run(_ light: inout DaysLight, from: Double = 0, seconds: Double, burnt: Double, near: Double) {
        for i in 0 ..< Int(seconds * 2) {
            _ = light.step(burnt: burnt, near: near, now: from + Double(i) / 2)
        }
    }

    @Test
    func aBurntWindowPullsTheExposureDownToTheFloorAtMost() {
        var light = DaysLight()
        run(&light, seconds: 60, burnt: 0.2, near: 0.3)
        #expect(light.bias == DaysLight.floor)
    }

    @Test
    func aLampAloneChangesNothing() {
        var light = DaysLight()
        run(&light, seconds: 60, burnt: 0.005, near: 0.008)
        #expect(light.bias == 0)
    }

    @Test
    func itComesBackOnlyWhenNothingWouldBurn() {
        var light = DaysLight()
        run(&light, seconds: 5, burnt: 0.05, near: 0.1)
        let low = light.bias
        run(&light, from: 5, seconds: 30, burnt: 0, near: 0.02)
        #expect(light.bias == low)
        run(&light, from: 35, seconds: 60, burnt: 0, near: 0)
        #expect(light.bias == 0)
    }
}
