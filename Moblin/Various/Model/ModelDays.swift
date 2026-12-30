import AVFoundation
import Foundation
import SwiftUI
import UserNotifications

private let daysQuickButtons: Set<SettingsQuickButtonType> = [
    .record, .mute, .torch, .blackScreen, .lockScreen, .live,
]

nonisolated(unsafe) private var daysTorchPaused = false
@MainActor private var daysCameraInterrupted = false

extension Model {
    func applyDaysDefaults() {
        database.portrait = false
        database.mirrorFrontCameraOnStream = false
        database.showAllSettings = false
        database.tapToFocus = true
        for button in database.quickButtons {
            button.enabled = daysQuickButtons.contains(button.type)
        }
        if database.streams.isEmpty {
            let stream = SettingsStream(name: "Main")
            stream.enabled = true
            database.streams.append(stream)
        }
        for stream in database.streams {
            stream.backgroundStreaming = true
            stream.recording.uploadToDrive = true
            stream.recording.autoStartRecording = false
            stream.recording.autoStopRecording = false
        }
        let lowLightKey = "daysLowLightBoost1"
        if !UserDefaults.standard.bool(forKey: lowLightKey) {
            for stream in database.streams {
                stream.lowLightBoost = true
            }
            UserDefaults.standard.set(true, forKey: lowLightKey)
        }
        DaysBackgroundUploader.shared.start()
        daysObserveScreen()
        if !UserDefaults.standard.bool(forKey: "daysAutoQuality1") {
            if DaysPreset.current == .allDay {
                DaysPreset.set(.auto)
            }
            UserDefaults.standard.set(true, forKey: "daysAutoQuality1")
        }
        if !UserDefaults.standard.bool(forKey: "daysWidestLens1"), !widestBackCameraId.isEmpty {
            for scene in database.scenes where scene.videoSource.cameraPosition == .back {
                scene.videoSource.backCameraId = widestBackCameraId
            }
            UserDefaults.standard.set(true, forKey: "daysWidestLens1")
        }
        applyDaysCaptureMigration()
        applyDaysBitrateMigration()
        applyDaysFocusMigration()
        daysObserveSubjectArea()
        daysObserveLifecycle()
        daysObserveCamera()
        daysObserveAudio()
        daysPickStereoMic()
        applyDaysPendingPreset()
        daysAutoPreset()
    }

    func applyDaysPendingPreset() {
        guard DaysPreset.pending else {
            return
        }
        DaysPreset.pending = false
        DaysQuality.shared.applied = nil
        daysAutoPreset()
    }

    func daysApplyPreset(_ preset: DaysPreset, reload: Bool = true) {
        let values = preset.values
        for stream in database.streams {
            stream.resolution = values.resolution
            stream.fps = values.fps
            stream.codec = .h264avc
            stream.bitrate = values.streamBitrate
            stream.rtmp.adaptiveBitrateEnabled = true
            stream.maxKeyFrameInterval = 2
            stream.audioCodec = .aac
            stream.audioBitrate = 192_000
            stream.recording.overrideStream = false
            stream.recording.videoCodec = values.recordingCodec
            stream.recording.videoBitrate = values.recordingBitrate
            stream.recording.maxKeyFrameInterval = 2
            stream.recording.audioBitrate = 256_000
        }
        database.videoStabilizationMode = .standard
        database.audio.preferStereoMic = true
        storeSettings()
        if reload, !isRecording, !isLive {
            reloadStreamIfEnabled(stream: stream)
            attachCamera()
        }
    }

    func daysPickStereoMic() {
        let want: SettingsMic = getSelectedScene()?.videoSource.cameraPosition == .front ? .front : .back
        guard let target = database.mics.mics.first(where: {
            $0.isAudioSession() && $0.builtInOrientation == want
        }) else {
            return
        }
        if database.mics.defaultMic != target.id {
            database.mics.defaultMic = target.id
        }
        if mic.current != noMic, mic.current != target, mic.current.builtInOrientation != nil {
            manualSelectMicById(id: target.id)
        }
    }

    func choosePreset(_ preset: DaysPreset) {
        DaysPreset.set(preset)
        if isRecording || isLive {
            DaysPreset.pending = true
        } else {
            DaysQuality.shared.applied = nil
            daysAutoPreset()
        }
    }

    func cycleQuality() {
        choosePreset(DaysPreset.current.next)
    }

    func daysFlipCamera() {
        if daysFaceOn, DaysPip.shared.both {
            DaysPip.shared.swapped.toggle()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        guard let scene = getSelectedScene() else {
            return
        }
        if scene.videoSource.cameraPosition == .front {
            scene.videoSource.cameraPosition = .back
        } else {
            scene.videoSource.cameraPosition = .front
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        daysCameraSideChanged()
    }

    /// user-req: Auto starts every take at 4K when cool and storage allows; heat steps it down mid-take
    /// (daysHeatDegradeStep) before frames drop or iOS kills us.
    func daysAutoPreset() {
        guard !isRecording else {
            return
        }
        let chosen = DaysPreset.current
        var target = chosen
        var reason: String?
        if statusOther.thermalState.rawValue <= ProcessInfo.ThermalState.fair.rawValue {
            daysFaceCooling = false
        }
        if chosen == .auto {
            let heat = statusOther.thermalState
            let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? Int64.max
            if heat == .critical || free < 20_000_000_000 {
                target = .allDay
                reason = heat == .critical ? "hot" : "low storage"
            } else if daysOldChip, heat == .serious || heat == .fair {
                target = .allDay
                reason = heat == .fair ? "warm" : "hot"
            } else if heat == .serious || free < 50_000_000_000 {
                target = .smooth
                reason = heat == .serious ? "hot" : free < 50_000_000_000 ? "low storage" : nil
            } else if daysFaceOn {
                target = .allDay
                reason = "face camera"
            } else if daysCameraHas4K() {
                target = .max
            } else {
                target = .smooth
            }
        }
        /// Two cameras at once run at 1080p30 at most: with Smooth (60 fps) or Max (4K) chosen, iOS refused the pair and only
        /// the main camera ran, without a word on the screen (iPhone 13, 2026-12-24).
        if daysFaceOn, target == .smooth || target == .max {
            target = .allDay
            reason = "face camera"
        }
        DaysQuality.shared.reason = reason
        guard DaysQuality.shared.applied != target else {
            return
        }
        DaysQuality.shared.applied = target
        daysLog("quality \(chosen.rawValue) -> \(target.short)")
        daysApplyPreset(target)
    }

    private func daysCameraHas4K() -> Bool {
        let position = getSelectedScene()?.videoSource.cameraPosition ?? .back
        guard let device = preferredCamera(position: position == .front ? .front : .back) else {
            return true
        }
        return device.formats.contains {
            $0.formatDescription.dimensions.width == 3840 && $0.formatDescription.dimensions.height == 2160
        }
    }

    /// user-req: the take never stops for heat, not even thermal critical. Only critical degrades, one
    /// rung at a time (fps, then resolution/bitrate, then the face camera), and a rung only recovers once
    /// the phone has stayed at fair or cooler for 3 min, so flapping near the threshold doesn't thrash it.
    func daysThermalChanged() {
        let state = statusOther.thermalState
        if daysDim.dimmed {
            disableScreenPreview()
        } else {
            maybeEnableScreenPreview()
        }
        youTubeThermalChanged(state)
        daysAutoPreset()
        daysHeatUpdate(state)
    }

    func daysHeatUpdate(_ state: ProcessInfo.ThermalState) {
        guard isRecording, !isLive else {
            return
        }
        guard state.rawValue > ProcessInfo.ThermalState.fair.rawValue else {
            if daysHeatCoolSince == nil {
                daysHeatCoolSince = Date()
            } else if Date().timeIntervalSince(daysHeatCoolSince!) > 180 {
                daysHeatRecoverStep()
                daysHeatCoolSince = Date()
            }
            return
        }
        daysHeatCoolSince = nil
        /// user-req: heat alone does not lower the recording; a hot phone keeps its full frame rate. Only a phone that stays at the
        /// top heat level gets a small step (60 -> 50 after 3 min, 50 -> 30 after 10 more), and resolution and bitrate are never
        /// lowered: better the app lags or dies than it records badly (KB, 2026-12-09).
        guard state == .critical else {
            daysHeatCriticalSince = nil
            return
        }
        let since = daysHeatCriticalSince ?? Date()
        daysHeatCriticalSince = since
        guard Date().timeIntervalSince(since) > 180, Date().timeIntervalSince(daysHeatStepAt) > 600 else {
            return
        }
        daysHeatDegradeStep(state)
    }

    private func daysHeatDegradeStep(_ state: ProcessInfo.ThermalState) {
        let lower = stream.fps > 50 ? 50 : 30
        if stream.fps > lower {
            daysHeatStepAt = Date()
            daysHeatFpsReduced = true
            daysHeatOriginalFps = daysHeatOriginalFps ?? stream.fps
            daysLog("heat: fps \(stream.fps) -> \(lower) thermal=\(state.rawValue)")
            setStreamFps(fps: lower)
        } else if !daysHeatFaceOff, daysFaceOn {
            daysHeatStepAt = Date()
            daysHeatFaceOff = true
            daysFaceCooling = true
            daysLog("heat: face camera off thermal=\(state.rawValue)")
            driveUploader.event(type: "face", detail: "{\"on\":false,\"thermal\":\(state.rawValue)}")
            daysFacePause()
        }
    }

    private func daysHeatRecoverStep() {
        if daysHeatFaceOff {
            daysHeatFaceOff = false
            daysFaceCooling = false
            daysLog("heat: recovered, face camera resuming")
            if DaysFace.wanted {
                daysSetFace(true)
            }
        } else if daysHeatFpsReduced {
            daysHeatFpsReduced = false
            if let original = daysHeatOriginalFps {
                daysLog("heat: recovered, fps restored to \(original)")
                setStreamFps(fps: original)
            }
            daysHeatOriginalFps = nil
        }
        // Resolution/bitrate step (daysHeatQualityReduced) stays down for the rest of the take, like any
        // other mid-take quality step: it only gets picked fresh by daysAutoPreset() on the next take.
    }

    /// user-req: no lost footage on a mid-take quality change; the camera keeps running at its format, only the
    /// canvas shrinks and the recorder switches files once the pipeline is on the new size (a few frames).
    /// The camera is re-attached at the new size after the take.
    func daysRollResolution(then: (@MainActor () -> Void)? = nil) {
        daysCameraStale = true
        stopRecorderIfNeeded(forceStop: true)
        setStreamResolution()
        setStreamFps()
        setStreamBitrate(stream: stream)
        processorControlQueue.async {
            processorPipelineQueue.async {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.isRecording else {
                            return
                        }
                        self.startDriveSessionIfNeeded()
                        self.daysRestartRecorder(attachCamera: false)
                        then?()
                    }
                }
            }
        }
    }

    func daysTakeEnded() {
        daysHeatStepAt = .distantPast
        daysHeatCriticalSince = nil
        daysHeatCoolSince = nil
        daysHeatFpsReduced = false
        daysHeatQualityReduced = false
        daysHeatFaceOff = false
        daysHeatOriginalFps = nil
        guard daysCameraStale else {
            return
        }
        daysCameraStale = false
        attachCamera()
    }
}

@MainActor private var daysCameraStale = false

@MainActor private var daysHeatStepAt = Date.distantPast
@MainActor private var daysHeatCriticalSince: Date?
@MainActor private var daysHeatCoolSince: Date?
@MainActor private var daysHeatFpsReduced = false
@MainActor private var daysHeatQualityReduced = false
@MainActor private var daysHeatFaceOff = false
@MainActor private var daysHeatOriginalFps: Int?

/// user-req: A12/A13 phones (XS, XR, 11) heat up fast at 4K; already hot at Cut, they start the next take at 1080p30.
private let daysOldChip: Bool = {
    var info = utsname()
    uname(&info)
    let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    guard model.hasPrefix("iPhone"), let major = Int(model.dropFirst(6).prefix { $0 != "," }) else {
        return false
    }
    return major <= 12
}()

@MainActor
final class DaysQuality: ObservableObject {
    static let shared = DaysQuality()
    @Published var chosen = DaysPreset.current
    @Published var applied: DaysPreset?
    @Published var reason: String?

    var label: String {
        guard let applied else {
            return chosen.short
        }
        guard chosen == .auto else {
            return applied.short
        }
        return "Auto · \(applied.short)\(reason.map { " (\($0))" } ?? "")"
    }
}

enum DaysPreset: String, CaseIterable {
    case auto, allDay, smooth, max

    struct Values {
        let resolution: SettingsStreamResolution
        let fps: Int
        let streamBitrate: UInt32
        let recordingCodec: SettingsStreamCodec
        let recordingBitrate: UInt32
    }

    var values: Values {
        switch self {
        case .auto, .allDay:
            Values(resolution: .r1920x1080, fps: 30, streamBitrate: 4_000_000,
                   recordingCodec: .h265hevc, recordingBitrate: 8_000_000)
        case .smooth:
            Values(resolution: .r1920x1080, fps: 60, streamBitrate: 12_000_000,
                   recordingCodec: .h265hevc, recordingBitrate: 14_000_000)
        case .max:
            Values(resolution: .r3840x2160, fps: 30, streamBitrate: 12_000_000,
                   recordingCodec: .h265hevc, recordingBitrate: 22_000_000)
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .auto: "Auto (best possible)"
        case .allDay: "All-day · 1080p30"
        case .smooth: "Smooth · 1080p60"
        case .max: "Max · 4K30"
        }
    }

    var short: String {
        switch self {
        case .auto: "Auto"
        case .allDay: "1080p30"
        case .smooth: "1080p60"
        case .max: "4K30"
        }
    }

    var next: DaysPreset {
        let all = DaysPreset.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    private static let key = "daysPreset"
    private static let pendingKey = "daysPresetPending"

    static var current: DaysPreset {
        DaysPreset(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }

    @MainActor
    static func set(_ preset: DaysPreset) {
        UserDefaults.standard.set(preset.rawValue, forKey: key)
        DaysQuality.shared.chosen = preset
    }

    static var pending: Bool {
        get { UserDefaults.standard.bool(forKey: pendingKey) }
        set { UserDefaults.standard.set(newValue, forKey: pendingKey) }
    }
}

final class DaysCaptureInfo: @unchecked Sendable {
    static let shared = DaysCaptureInfo()
    private let lock = NSLock()
    private var width = 0
    private var height = 0
    private var fps = 0
    private var fallback = false
    private weak var connection: AVCaptureConnection?

    func formatApplied(width: Int, height: Int, fps: Int) {
        lock.withLock {
            self.width = width
            self.height = height
            self.fps = fps
            fallback = false
        }
    }

    func formatMissing() {
        lock.withLock { fallback = true }
    }

    func attached(_ connection: AVCaptureConnection) {
        lock.withLock { self.connection = connection }
    }

    var summary: (format: String, stabilization: String, fellBack: Bool) {
        lock.withLock {
            let stab: String = switch connection?.activeVideoStabilizationMode {
            case .off: "Off"
            case .standard: "Standard"
            case .cinematic, .cinematicExtended, .cinematicExtendedEnhanced: "Cinematic"
            case .auto: "Auto"
            case .previewOptimized: "Preview"
            case nil: "–"
            @unknown default: "–"
            }
            let format = width == 0 ? "–" : "\(height)p\(fps)"
            return (format, stab, fallback)
        }
    }
}

extension Model {
    fileprivate func applyDaysCaptureMigration() {
        let key = "daysCaptureMigration4"
        guard !UserDefaults.standard.bool(forKey: key) else {
            return
        }
        let wide = widestBackCameraId.isEmpty ? nil : widestBackCameraId
        let backPositions: Set<SettingsSceneCameraPosition> = [
            .back, .backDualLowEnergy, .backTripleLowEnergy, .backWideDualLowEnergy,
        ]
        if let wide {
            for scene in database.scenes where backPositions.contains(scene.videoSource.cameraPosition) {
                scene.videoSource.cameraPosition = .back
                scene.videoSource.backCameraId = wide
            }
        }
        DaysPreset.set(.auto)
        UserDefaults.standard.set(true, forKey: key)
    }

    fileprivate func applyDaysFocusMigration() {
        let key = "daysFocusMigration1"
        guard !UserDefaults.standard.bool(forKey: key) else {
            return
        }
        database.tapToFocus = true
        camera.lockedFocuses.removeAll()
        camera.isFocusesLocked.removeAll()
        camera.isFocusLocked = false
        camera.aeAfLocked = false
        storeSettings()
        UserDefaults.standard.set(true, forKey: key)
    }

    fileprivate func applyDaysBitrateMigration() {
        if !UserDefaults.standard.bool(forKey: "daysGitHubOffMigration1") {
            UserDefaults.standard.set(false, forKey: DaysPrefs.githubArchive)
            UserDefaults.standard.set(true, forKey: "daysGitHubOffMigration1")
        }
        let key = "daysBitrateMigration14"
        guard !UserDefaults.standard.bool(forKey: key) else {
            return
        }
        DaysPreset.set(.auto)
        UserDefaults.standard.set(false, forKey: "daysYouTubeEnabled")
        storeSettings()
        UserDefaults.standard.set(true, forKey: key)
    }
}

extension Model {
    func daysCameraOff(_ off: Bool?) {
        guard let off else {
            return
        }
        let on = off && isRecording
        DaysPace.setCameraOff(on)
        /// user-req: the torch is lit only while the camera films: off with the camera, back on when the camera returns.
        if on, streamOverlay.isTorchOn {
            daysTorchPaused = true
            setTorch(on: false)
        } else if !on, daysTorchPaused {
            daysTorchPaused = false
            if isRecording {
                setTorch(on: true)
            }
        }
        sendDaysCameraOffToWatch(on)
        let center = UNUserNotificationCenter.current()
        let ids = ["days-camera-off", "days-camera-off-repeat"]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard on else {
            center.removeDeliveredNotifications(withIdentifiers: ids)
            return
        }
        daysLog("camera off while recording, alerting")
        let content = UNMutableNotificationContent()
        content.sound = .default
        /// iOS stops the camera when the small camera window is tucked behind the screen edge, and starts it again when the
        /// window is pulled out. A repeating banner would only spoil the screen recording.
        if DaysPip.shared.screenSharing {
            content.title = "Camera is off, screen and sound still record"
            content.body = "Pull the small camera window out from the screen edge, or open Days."
            center.add(UNNotificationRequest(identifier: ids[0], content: content, trigger: nil))
            return
        }
        content.title = "Camera is off, sound still records"
        content.body = "Unlock and open Days. Leave it on screen; it dims by itself. Never press the side button."
        center.add(UNNotificationRequest(identifier: ids[0], content: content, trigger: nil))
        center.add(UNNotificationRequest(identifier: ids[1], content: content,
                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: true)))
    }

    func daysObserveLifecycle() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if ProcessInfo.processInfo.arguments.contains("-daysTestRecord") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.startRecording()
            }
        }
        /// user-req: one action starts the take and locks the phone into it (KB, 2026-12-30). Only a supervised iPhone lets an app turn Guided
        /// Access on, so it goes the other way round: his triple click turns it on, and that starts the take. Its end stops nothing.
        NotificationCenter.default.addObserver(forName: UIAccessibility.guidedAccessStatusDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let on = UIAccessibility.isGuidedAccessEnabled
                daysLog("guided access \(on)")
                if on, let self, !self.isRecording {
                    self.startRecording()
                }
            }
        }
        let events: [(Notification.Name, String)] = [
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "unlocked"),
            (UIApplication.didEnterBackgroundNotification, "background"),
            (UIApplication.willResignActiveNotification, "covered"),
            (UIApplication.didBecomeActiveNotification, "active"),
        ]
        for (name, detail) in events {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                driveUploader.event(type: "app", detail: detail)
                MainActor.assumeIsolated {
                    daysLog("app \(detail), recording=\(self.isRecording), last touch: \(daysDim.lastTouchNote)")
                }
                MainActor.assumeIsolated {
                    if detail == "background" {
                        DaysPip.shared.window = self.streamPreviewView
                    } else if detail == "active" {
                        daysCameraInterrupted = false
                        self.daysCameraOff(false)
                        DaysPip.shared.window = nil
                        /// iOS leaves its small window on top when he comes back by the icon: two bubbles at once.
                        if self.pipController?.isPictureInPictureActive == true {
                            self.pipController?.stopPictureInPicture()
                        }
                    }
                    if detail == "active", self.isRecording, Date().timeIntervalSince(daysMicHeardAt) > 6 {
                        self.daysReviveMic()
                    }
                }
            }
        }
    }

    /// On 2026-12-26 the camera went on filming in the small window over other apps, but the take kept one frame in 2 s from the
    /// moment Days left the screen. The camera is off only when iOS says so.
    private func daysObserveCamera() {
        let center = NotificationCenter.default
        for (name, off) in [
            (Notification.Name.AVCaptureSessionWasInterrupted, true),
            (Notification.Name.AVCaptureSessionInterruptionEnded, false),
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                /// The microphone has a capture session of its own; only the camera session is a multi-cam one.
                guard note.object is AVCaptureMultiCamSession else {
                    return
                }
                MainActor.assumeIsolated {
                    daysCameraInterrupted = off
                    self.daysCameraOff(off)
                }
            }
        }
    }

    func daysCameraFilms() {
        daysLog("camera films again, full frame rate")
        daysCameraInterrupted = false
        daysCameraOff(false)
    }

    func daysObserveAudio() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 99
            let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt ?? 99
            daysLog("mic: audio session interruption type=\(type) reason=\(reason)")
            if type == AVAudioSession.InterruptionType.ended.rawValue {
                MainActor.assumeIsolated {
                    if self.isRecording {
                        self.daysReviveMic()
                    }
                }
            }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: nil, queue: .main) { _ in
            daysLog("mic: media services lost")
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            daysLog("mic: media services reset, setting the mic up again")
            MainActor.assumeIsolated {
                self.reloadAudioSession()
            }
        }
    }

    func daysObserveSubjectArea() {
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                guard let model = MoblinApp.globalModel,
                      model.camera.manualFocusPoint != nil, !model.camera.aeAfLocked
                else {
                    return
                }
                model.setAutoFocus()
            }
        }
    }

    func daysLogRecordingStart() {
        if daysCameraInterrupted && DaysPace.cameraSilent()
            || UIApplication.shared.applicationState == .background && pipController?.isPictureInPictureActive != true
        {
            daysCameraOff(true)
        }
        let recording = stream.recording
        let resolution = recording.overrideStream ? recording.resolution : stream.resolution
        let fps = recording.overrideStream ? recording.fps : stream.fps
        let info = DaysCaptureInfo.shared.summary
        let channels = media.getNumberOfAudioChannels()
        logger.info("""
        days: recording start \(resolution.shortString())\(fps) \
        codec \(recording.videoCodec == .h265hevc ? "hevc" : "h264") \
        recording \(recording.videoBitrate / 1000) kbps stream \(stream.bitrate / 1000) kbps \
        override \(recording.overrideStream) audio \(recording.audioBitrate / 1000) kbps \(channels) ch \
        camera \(info.format) stab \(info.stabilization)
        """)
    }
}

extension AVCaptureDevice {
    func daysConfigureContinuousFocus() {
        if isFocusModeSupported(.continuousAutoFocus) {
            focusMode = .continuousAutoFocus
        }
        if isExposureModeSupported(.continuousAutoExposure) {
            exposureMode = .continuousAutoExposure
        }
        if isFocusPointOfInterestSupported {
            focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
        }
        if isExposurePointOfInterestSupported {
            exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
        }
        if isAutoFocusRangeRestrictionSupported {
            autoFocusRangeRestriction = .none
        }
        if isSmoothAutoFocusSupported {
            isSmoothAutoFocusEnabled = false
        }
        if isFocusModeSupported(.continuousAutoFocus) {
            automaticallyAdjustsFaceDrivenAutoFocusEnabled = true
        }
        if isExposureModeSupported(.continuousAutoExposure) {
            automaticallyAdjustsFaceDrivenAutoExposureEnabled = true
        }
        isSubjectAreaChangeMonitoringEnabled = true
    }
}

@MainActor var daysClipActive = false
@MainActor private var daysFaceCooling = false
@MainActor var daysFaceAttached: UUID?
@MainActor private var daysClipAt = Date.distantPast

extension Model {
    /// user-req: a held clip is always 4K, like a quick Telegram video; the next take goes back to Auto.
    func daysClipStart() {
        guard !isRecording else {
            return
        }
        daysClipActive = true
        daysClipAt = Date()
        if DaysQuality.shared.applied != .max, statusOther.thermalState != .critical, daysCameraHas4K() {
            DaysQuality.shared.applied = .max
            DaysQuality.shared.reason = "clip"
            daysLog("quality clip -> 4K30")
            daysApplyPreset(.max)
        }
        daysLog("clip start")
        startRecording()
    }

    /// science-ref: mirror.py skips stems under 200 kB, so a clip runs at least 2 s.
    func daysClipStop() {
        guard daysClipActive else {
            return
        }
        let wait = max(0, 2 - Date().timeIntervalSince(daysClipAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard daysClipActive else {
                return
            }
            daysClipActive = false
            daysLog("clip stop \(String(format: "%.1f", Date().timeIntervalSince(daysClipAt)))s")
            self.stopRecording(reason: "clip end")
            DaysQuality.shared.applied = nil
            self.daysAutoPreset()
        }
    }
}

extension Model {
    /// user-req: face mode records the front camera as its own file; off during 4K clips and once heat forces it off.
    var daysFaceOn: Bool {
        DaysFace.wanted && !daysClipActive && !daysFaceCooling
    }

    /// user-req: 1x films with the main camera, not with a crop of the ultra wide one; 0.5x stays on the same zoom pill. With the
    /// face camera on the single ultra wide lens stays, because two cameras have less room for formats.
    func daysBackCamera(id: String) -> AVCaptureDevice? {
        if hasUltraWideBackCamera, id == widestBackCameraId, !daysFaceOn, let bestBackCameraDevice {
            return bestBackCameraDevice
        }
        return AVCaptureDevice(uniqueID: id)
    }

    /// user-req: the camera opens at 1x every time (KB, 2026-12-24); a running take keeps its zoom.
    func daysOpenAtOneX() {
        guard !isRecording else {
            return
        }
        zoom.backX = 1
        if cameraPosition == .back {
            setZoomX(x: 1)
        }
    }

    func daysFaceDevice(sceneDevice: AVCaptureDevice?) -> CaptureDevice? {
        guard daysFaceOn, sceneDevice?.position == .back, let front = preferredCamera(position: .front) else {
            return nil
        }
        return makeCaptureDevice(device: front)
    }

    /// user-req: toggling face mid-take never cuts the main take; off just stops the face file, on reuses an
    /// attached front camera or steps the take to 1080p (multi-cam has no 4K) before adding it.
    func daysSetFace(_ on: Bool) {
        var backToFront = false
        if let scene = getSelectedScene() {
            if on, scene.videoSource.cameraPosition == .front {
                scene.videoSource.cameraPosition = .back
                DaysPip.shared.swapped = true
                storeSettings()
            } else if !on, DaysPip.shared.swapped {
                scene.videoSource.cameraPosition = .front
                DaysPip.shared.swapped = false
                storeSettings()
                backToFront = true
            }
        }
        UserDefaults.standard.set(on, forKey: DaysFace.key)
        daysFaceCooling = false
        daysLog("face camera \(on)")
        guard isRecording else {
            DaysQuality.shared.applied = nil
            daysAutoPreset()
            attachCamera()
            return
        }
        guard on else {
            daysFacePause()
            if backToFront {
                sceneUpdated(attachCamera: true, updateRemoteScene: false)
            }
            return
        }
        if let id = daysFaceAttached {
            DaysFace.shared.use(camera: id)
            DaysPip.shared.face(attached: true)
            return
        }
        let applied = DaysQuality.shared.applied ?? .allDay
        guard applied.values.resolution != DaysPreset.allDay.values.resolution else {
            if applied != .allDay {
                DaysQuality.shared.applied = .allDay
                DaysQuality.shared.reason = "face camera"
                daysLog("fps \(stream.fps) -> 30 mid-take for face camera")
                stream.fps = 30
                setStreamFps()
            }
            attachCamera()
            return
        }
        DaysQuality.shared.applied = .allDay
        DaysQuality.shared.reason = "face camera"
        daysLog("quality step \(applied.short) -> \(DaysPreset.allDay.short) mid-take for face camera")
        daysApplyPreset(.allDay, reload: false)
        daysRollResolution { self.attachCamera() }
    }

    private func daysFacePause() {
        DaysFace.shared.use(camera: nil)
        DaysPip.shared.face(attached: false)
        daysCameraStale = true
    }
}

