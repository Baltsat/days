import AVFoundation
import Foundation

/// science-ref: device log 2026-11-01 — a backgrounded app was suspended 14 min, then its detached tasks sent ~20 MB per 30 min; foreground chunks sent ~12 MB/s.
/// user-req: on a charger with a backlog, keep uploading at full speed with the app in the background.
final class DaysAwake: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var on = false
    @MainActor private static var player: AVAudioPlayer?

    static var active: Bool {
        lock.withLock { on }
    }

    static func set(_ value: Bool) {
        let changed = lock.withLock {
            let changed = on != value
            on = value
            return changed
        }
        if changed {
            daysLog("awake \(value)")
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                value ? play() : stop()
            }
        }
    }

    @MainActor private static func play() {
        guard player?.isPlaying != true,
              let url = Bundle.main.url(forResource: "Alerts.bundle/Silence", withExtension: "mp3")
        else {
            return
        }
        processorControlQueue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, options: [.mixWithOthers])
            try? session.setActive(true)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard active, player?.isPlaying != true, let next = try? AVAudioPlayer(contentsOf: url) else {
                        return
                    }
                    next.numberOfLoops = -1
                    next.volume = 0
                    next.play()
                    player = next
                }
            }
        }
    }

    @MainActor private static func stop() {
        player?.stop()
        player = nil
    }
}
