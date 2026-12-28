import Foundation

final class DaysPace: @unchecked Sendable {
    static let shared = DaysPace()
    static var chunkBytes: Int {
        DaysGovernor.charging ? 32 << 20 : 1 << 20
    }

    private let lock = NSLock()
    private var streaming = false
    private var recording = false
    private var cameraOffAt: TimeInterval?
    private var cameraFrameAt: TimeInterval = 0

    static var live: Bool {
        shared.lock.withLock { shared.streaming || shared.recording }
    }

    static var isCameraOff: Bool {
        shared.lock.withLock { shared.cameraOffAt != nil }
    }

    static func setCameraOff(_ value: Bool) {
        shared.lock.withLock { shared.cameraOffAt = value ? shared.cameraOffAt ?? ProcessInfo.processInfo.systemUptime : nil }
    }

    /// On 2026-12-28 two takes kept one frame in 2 s while the camera filmed: an interruption had begun and iOS never said that it
    /// ended. A frame from the camera is the proof that it films. True when this frame ends a camera-off state older than 1 s.
    static func cameraFrame(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        shared.lock.withLock {
            shared.cameraFrameAt = now
            guard let at = shared.cameraOffAt, now - at > 1 else {
                return false
            }
            shared.cameraOffAt = nil
            return true
        }
    }

    static func cameraSilent(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        shared.lock.withLock { now - shared.cameraFrameAt > 1 }
    }

    static var isRecording: Bool {
        shared.lock.withLock { shared.recording }
    }

    static var lanes: Int {
        DaysGovernor.lanes
    }

    static func setStreaming(_ value: Bool) {
        update { shared.streaming = value }
    }

    static func setRecording(_ value: Bool) {
        update { shared.recording = value }
    }

    private static func update(_ change: () -> Void) {
        let (before, after) = shared.lock.withLock {
            let before = shared.streaming || shared.recording
            change()
            return (before, shared.streaming || shared.recording)
        }
        if after, !before {
            DaysGovernor.start()
        } else if before, !after {
            DaysGovernor.stop()
        }
    }

    static func sleep(seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while live, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    static func space(bytes: Int, since start: Date) async {
        DaysGovernor.noteSent(bytes)
        await sleep(seconds: Double(bytes) / max(DaysGovernor.bytesPerSecond, DaysGovernor.minRate) - Date().timeIntervalSince(start))
    }

    static func pauseWhileLive() async {
        while live, DaysGovernor.bytesPerSecond == 0 || DaysNet.shared.current != .wifi, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
