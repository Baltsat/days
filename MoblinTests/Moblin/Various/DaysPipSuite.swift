import Foundation
@testable import Moblin
import Testing

@Suite(.serialized)
@MainActor
struct DaysPipSuite {
    private let pip = DaysPip.shared

    private func reset() {
        pip.screenShareStopped()
        pip.face(attached: false)
        pip.swapped = false
        daysFaceAttached = nil
    }

    @Test
    func aSharedScreenWithOneCameraShowsNoBubble() {
        reset()
        pip.screenShareStarted()
        #expect(pip.screenSharing)
        #expect(!pip.shown)
        pip.face(attached: true)
        #expect(pip.shown)
        pip.face(attached: false)
        #expect(pip.screenSharing)
        #expect(!pip.shown)
        reset()
    }

    @Test
    func aRefusedCameraIsTriedAgain() async throws {
        reset()
        daysFaceAttached = UUID()
        pip.face(attached: true)
        pip.swapped = true
        DaysPip.refuse()
        try await Task.sleep(for: .milliseconds(100))
        #expect(pip.refused)
        #expect(!pip.both)
        #expect(!pip.live)
        #expect(!pip.swapped)
        #expect(daysFaceAttached == nil)
        pip.face(attached: true)
        #expect(pip.both)
        reset()
    }

    @Test
    func sharingTheScreenKeepsTheFaceInTheBubble() {
        reset()
        pip.face(attached: true)
        pip.faceDelivered()
        pip.screenShareStarted()
        #expect(pip.live)
        pip.screenShareStopped()
        #expect(pip.live)
        pip.face(attached: false)
        pip.face(attached: true)
        #expect(!pip.live)
        pip.faceDelivered()
        #expect(pip.live)
        reset()
    }
}
