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
            URL(string: "https://youtu.be/\(id)?t=\(angle.youtubeOffset + Int(seconds ?? 0))")
        }
        if let youtube {
            UIApplication.shared.open(youtube)
            return
        }
        /// user-req: a tap opens YouTube; when the take is not on YouTube yet the app says so, and playing the copy from the phone
        /// or from Drive is a choice, not a silent switch (KB, 2026-12-09).
        guard asked else {
            guard angle.driveId != nil || (angle.angle == "phone" && DaysIndex.shared.localURL(startMs: startMs) != nil) else {
                let alert = UIAlertController(title: "Not uploaded yet",
                                              message: "This take is still on the device that recorded it. It opens here when its upload ends.",
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .cancel))
                topController()?.present(alert, animated: true)
                return
            }
            let alert = UIAlertController(title: "Not on YouTube yet",
                                          message: "This take is still on its way to YouTube. You can play the original now.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Play the original", style: .default) { _ in
                play(angle: angle, startMs: startMs, at: seconds, asked: true)
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            topController()?.present(alert, animated: true)
            return
        }
        if angle.angle == "phone", let local = DaysIndex.shared.localURL(startMs: startMs) {
            play(url: local, at: seconds, fallback: youtube)
            return
        }
        guard let id = angle.driveId, let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media") else {
            if let youtube {
                UIApplication.shared.open(youtube)
            }
            return
        }
        guard !busy else {
            return
        }
        busy = true
        Task { @MainActor in
            guard let token = try? await driveAuth.accessToken() else {
                busy = false
                if let youtube {
                    await UIApplication.shared.open(youtube)
                }
                return
            }
            play(url: url, at: seconds, headers: ["Authorization": "Bearer \(token)"], fallback: youtube)
        }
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

    func watch(_ item: AVPlayerItem, fallback: URL?) {
        observation = item.observe(\.status) { [weak self] item, _ in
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
