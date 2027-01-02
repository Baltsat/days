import AVKit
import UIKit

/// user-req: a take that is on YouTube opens on YouTube at its place in the day's video (KB, 2026-12-02); a take that is not
/// there yet plays from the phone or from Drive in the native player.
@MainActor
enum DaysPlayer {
    private static var restore: UIInterfaceOrientationMask?
    private static var busy = false

    static func play(url: URL, at seconds: Double? = nil, headers: [String: String]? = nil, fallback: URL? = nil) {
        guard !busy || headers != nil else {
            return
        }
        busy = true
        let options: [String: Any]? = headers.map { ["AVURLAssetHTTPHeaderFieldsKey": $0] }
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
        let player = AVPlayer(playerItem: item)
        let controller = DaysPlayerController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        controller.modalPresentationStyle = .fullScreen
        controller.onClose = {
            busy = false
            player.pause()
            if let restore {
                AppDelegate.orientationLock = restore
                self.restore = nil
            }
        }
        controller.watch(item, fallback: fallback)
        guard let top = topController() else {
            busy = false
            return
        }
        if restore == nil {
            restore = AppDelegate.orientationLock
        }
        AppDelegate.orientationLock = .allButUpsideDown
        top.present(controller, animated: true) {
            if let seconds, seconds > 0 {
                player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
            }
            player.play()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak controller] in
            guard controller?.viewIfLoaded?.window == nil else {
                return
            }
            controller?.onClose?()
            controller?.onClose = nil
        }
    }

    static func play(angle: DaysAngle, startMs: Int64, at seconds: Double? = nil, asked: Bool = false) {
        let youtube = angle.youtube.flatMap { id in
            let at = Int(seconds ?? 0)
            let out = angle.youtubeCuts.reduce(0) { $0 + max(0, min(at, $1[1]) - $1[0]) }
            return URL(string: "https://youtu.be/\(id)?t=\(angle.youtubeOffset + at - out)")
        }
        if let youtube {
            UIApplication.shared.open(youtube)
            return
        }
        /// user-req: a tap opens YouTube; when the take is not on YouTube yet the app says so, and playing the copy from the phone
        /// or from Drive is a choice, not a silent switch (KB, 2026-12-09).
        let local = angle.angle == "phone" ? DaysIndex.shared.localURL(startMs: startMs) : nil
        guard local != nil || angle.driveId != nil || (angle.bytes > 0 && angle.uploaded >= angle.bytes) else {
            tell("Not uploaded yet", "This take is still on the device that recorded it. It opens here when its upload ends.")
            return
        }
        guard asked else {
            tell("Not on YouTube yet", "This take is still on its way to YouTube. You can play the original now.", "Play the original") {
                play(angle: angle, startMs: startMs, at: seconds, asked: true)
            }
            return
        }
        if let local {
            play(url: local, at: seconds)
        } else {
            original(angle, at: seconds)
        }
    }

    /// user-req: every original opens, also after its copy has left Drive for the GitHub archive (KB, 2026-12-26).
    private static func original(_ angle: DaysAngle, at seconds: Double?) {
        guard !busy, let top = topController() else {
            return
        }
        busy = true
        let player = AVPlayer()
        let controller = DaysPlayerController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        controller.modalPresentationStyle = .fullScreen
        controller.note(angle.angle == "phone" ? "Opening the original, up to 30 seconds…" : "Opening the original…")
        if restore == nil {
            restore = AppDelegate.orientationLock
        }
        AppDelegate.orientationLock = .allButUpsideDown
        let job = Task { @MainActor in
            do {
                let url = try await ArchiveServer.shared.url(parts(angle), at: seconds ?? 0)
                try Task.checkCancellation()
                let item = AVPlayerItem(url: url)
                controller.watch(item, fallback: nil) {
                    if let seconds, abs(player.currentTime().seconds - seconds) > 2 {
                        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
                    }
                    player.play()
                }
                player.replaceCurrentItem(with: item)
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                daysLog("original \(angle.tag) \(error)")
                controller.dismiss(animated: true) {
                    if githubAuth.token == nil || isRefused(error) {
                        connect { original(angle, at: seconds) }
                    } else {
                        tell("Could not open the original", "The archive did not answer. Check the internet and try again.")
                    }
                }
            }
        }
        controller.onClose = {
            busy = false
            job.cancel()
            player.pause()
            if let restore {
                AppDelegate.orientationLock = restore
                self.restore = nil
            }
        }
        top.present(controller, animated: true)
    }

    private static func isRefused(_ error: Error) -> Bool {
        if case ArchiveError.http(401) = error {
            return true
        }
        return false
    }

    private static func parts(_ angle: DaysAngle) async throws -> [ArchivePart] {
        var failure: Error = ArchiveError.missing
        if let token = githubAuth.token {
            do {
                return try await archiveGitHub(tag: angle.tag, token: token)
            } catch {
                failure = error
            }
        }
        if let id = angle.driveId, let token = try? await driveAuth.accessToken(),
           let parts = try? await archiveDrive(id: id, token: token)
        {
            return parts
        }
        throw failure
    }

    /// The archive is private, so a phone signs in to it one time.
    private static func connect(then: @escaping () -> Void) {
        tell("Sign in to GitHub once", "This original is in the private archive on GitHub. Sign in as balkonsta one time and every original opens on this phone.", "Sign in") {
            githubConnect()
            Task { @MainActor in
                while githubStatus.connecting, githubStatus.userCode == nil {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard let code = githubStatus.userCode, let url = URL(string: githubStatus.verificationUri) else {
                    tell("Could not reach GitHub", "Check the internet and try again.")
                    return
                }
                tell("Code \(code)", "The code is copied. Paste it on the page that opens, then come back here.", "Open GitHub") {
                    UIPasteboard.general.string = code
                    UIApplication.shared.open(url)
                }
                while githubStatus.connecting {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                if githubAuth.token != nil {
                    then()
                } else {
                    tell("Not signed in", githubStatus.text)
                }
            }
        }
    }

    private static func tell(_ title: String, _ text: String, _ action: String? = nil, _ run: (() -> Void)? = nil) {
        let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
        if let action {
            alert.addAction(UIAlertAction(title: action, style: .default) { _ in run?() })
        }
        alert.addAction(UIAlertAction(title: action == nil ? "OK" : "Cancel", style: .cancel))
        topController()?.present(alert, animated: true)
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let next = top?.presentedViewController {
            top = next
        }
        return top
    }
}

final class DaysPlayerController: AVPlayerViewController {
    var onClose: (() -> Void)?
    private var observation: NSKeyValueObservation?

    private let label = UILabel()

    func note(_ text: String) {
        label.text = text
        label.textColor = .white
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        guard label.superview == nil, let overlay = contentOverlayView else {
            return
        }
        overlay.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
        ])
    }

    func watch(_ item: AVPlayerItem, fallback: URL?, ready: (@MainActor @Sendable () -> Void)? = nil) {
        observation = item.observe(\.status) { [weak self] item, _ in
            if item.status == .readyToPlay {
                DispatchQueue.main.async {
                    self?.label.isHidden = true
                    ready?()
                }
            }
            guard item.status == .failed else {
                return
            }
            DispatchQueue.main.async {
                daysLog("player failed \(item.error?.localizedDescription ?? "")")
                self?.dismiss(animated: true) {
                    if let fallback {
                        UIApplication.shared.open(fallback)
                    }
                }
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil {
            observation = nil
            onClose?()
            onClose = nil
        }
    }
}
