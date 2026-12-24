import AVFoundation
import Foundation

@MainActor
class RecordingProvider: ObservableObject {
    @Published var length = noValue
}

private let daysTakeArmedKey = "daysTakeArmed"
nonisolated(unsafe) private var daysTestTakeLive = false
nonisolated(unsafe) var daysTorchDark = false

extension Model {
    func daysResumeTakeIfArmed() {
        let test = UserDefaults.standard.double(forKey: "daysTestTake")
        if test > 0 {
            daysLog("test take \(Int(test)) s")
            startRecording()
            daysTestTakeLive = true
            DispatchQueue.main.asyncAfter(deadline: .now() + test) { [weak self] in
                if daysTestTakeLive {
                    self?.stopRecording(reason: "test")
                }
            }
            return
        }
        guard !isRecording, UserDefaults.standard.bool(forKey: daysTakeArmedKey) else {
            return
        }
        daysLog("resume after kill")
        startRecording()
    }

    func startRecording() {
        guard !isChatPhone() else {
            return
        }
        applyDaysPendingPreset()
        if daysCameraParked {
            daysCameraParked = false
            attachCamera()
        }
        setIsRecording(value: true)
        NotificationCenter.default.post(name: .daysTakeStarts, object: nil)
        startDriveSessionIfNeeded()
        if !resumeRecording() {
            if stream.recording.isDefaultRecordingPath() {
                makeErrorToast(title: String(localized: "Failed to start recording"))
            } else {
                makeErrorToast(title: String(localized: "Failed to start recording"),
                               subTitle: String(localized: "Is the disk connected?"))
            }
            setIsRecording(value: false)
            driveUploader.disarm()
            UserDefaults.standard.set(false, forKey: daysTakeArmedKey)
            return
        }
        UserDefaults.standard.set(true, forKey: daysTakeArmedKey)
        macrosEventOccurred(MacroEvent(event: .startRecording))
        DaysPlace.shared.takeStarted()
        DaysShoot.shared.takeStarted()
        DaysTake.shared.begin()
        updateLiveActivity()
        /// user-req: the torch never stays lit after a take; it comes back with the next take if it was lit when the last one
        /// ended (KB, 2026-12-02).
        if DaysPrefs.bool(DaysPrefs.torchDefault, false) || UserDefaults.standard.bool(forKey: "daysTorchWasOn"),
           !streamOverlay.isTorchOn
        {
            setTorch(on: true)
        }
        startYouTubeIfPossible()
    }

    func stopRecording(toastTitle: String? = nil, toastSubTitle: String? = nil,
                       reason: String = "user", file: String = #fileID, line: Int = #line) {
        guard isRecording else {
            return
        }
        daysLog("stop: \(reason) from \(file):\(line)")
        daysTestTakeLive = false
        UserDefaults.standard.set(streamOverlay.isTorchOn || daysTorchDark, forKey: "daysTorchWasOn")
        daysTorchDark = false
        if streamOverlay.isTorchOn {
            setTorch(on: false)
        }
        UserDefaults.standard.set(false, forKey: daysTakeArmedKey)
        macrosEventOccurred(MacroEvent(event: .stopRecording))
        daysNextAttempt = 1
        DaysPlace.shared.takeStopped()
        DaysTake.shared.end()
        setIsRecording(value: false)
        driveUploader.event(type: "stop", detail: "\(reason) \(file):\(line)")
        stopDriveSession()
        stopYouTubeIfStreaming()
        if let toastTitle {
            makeToast(title: toastTitle, subTitle: toastSubTitle)
        }
        media.setRecordUrl(url: nil)
        suspendRecording()
        daysPickStereoMic()
        daysTakeEnded()
        DaysShoot.shared.takeStopped(self)
    }

    func resumeRecording() -> Bool {
        currentRecording = recordingsStorage.createRecording(recording: stream.recording.clone())
        if currentRecording == nil {
            return false
        }
        if stream.recording.uploadToDrive, let path = currentRecording?.url()?.path {
            driveUploader.localFile(path: path)
        }
        media.setRecordUrl(url: currentRecording?.url())
        startRecorderIfNeeded()
        return true
    }

    func suspendRecording() {
        stopRecorderIfNeeded()
        updateRecordingLength(now: Date())
        currentRecording = nil
    }

    func startRecorderIfNeeded() {
        guard !isRecorderRecording else {
            return
        }
        guard isRecording || stream.replay.enabled else {
            return
        }
        isRecorderRecording = true
        daysLogRecordingStart()
        let bitrate = Int(stream.recording.videoBitrate)
        let keyFrameInterval = Int(stream.recording.maxKeyFrameInterval)
        let audioBitrate = Int(stream.recording.audioBitrate)
        media.startRecording(
            url: isRecording ? currentRecording?.url() : nil,
            replay: stream.replay.enabled,
            videoCodec: stream.recording.videoCodec,
            videoBitrate: bitrate != 0 ? bitrate : nil,
            keyFrameInterval: keyFrameInterval != 0 ? keyFrameInterval : nil,
            audioBitrate: audioBitrate != 0 ? audioBitrate : nil,
            hdr: database.color.space == .hlgBt2020
        )
        daysWatchRecorder(attempt: daysNextAttempt)
        daysNextAttempt = 1
    }

    private func daysWatchRecorder(attempt: Int) {
        daysWatchGeneration += 1
        let generation = daysWatchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 1 ? 7 : attempt == 2 ? 4 : 15)) {
            guard generation == daysWatchGeneration, self.isRecording, self.isRecorderRecording else {
                return
            }
            guard !daysRecorderWriting else {
                self.daysWatchWriter(generation: generation)
                return
            }
            daysLog("recorder: not writing (attempt \(attempt), \(daysRecorderInputs))")
            switch attempt {
            case 1:
                self.reloadAudioSession()
            default:
                daysNextAttempt = attempt + 1
                self.daysRestartRecorder(attachCamera: attempt >= 3)
                return
            }
            self.daysWatchRecorder(attempt: attempt + 1)
        }
    }

    /// On 2026-12-17 the file writer failed five minutes into a take ("video append failed status=3"). Nothing restarted it:
    /// the take stayed on for 25 more minutes and recorded nothing. A writer that stops in the middle of a take now ends that
    /// take and starts a new one at once.
    private func daysWatchWriter(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard generation == daysWatchGeneration, self.isRecording, self.isRecorderRecording else {
                return
            }
            guard !daysRecorderWriting else {
                self.daysWatchMic()
                self.daysWatchWriter(generation: generation)
                return
            }
            daysLog("recorder: writer stopped in the middle of a take, starting a new take")
            self.stopRecording(reason: "writer stopped")
            self.startRecording()
        }
    }

    /// On 2026-12-17 the mic stopped twice in the middle of a take (07:17 and 12:22, a hot phone) and never came back: the
    /// take went on with silence. A mic that gives no sound for 6 s is now set up again, then every 20 s until sound returns.
    private func daysWatchMic() {
        guard daysRecorderSilent || Date().timeIntervalSince(daysMicHeardAt) > 6 else {
            daysMicSilentChecks = 0
            return
        }
        daysMicSilentChecks += 1
        guard daysMicSilentChecks >= 2, Date().timeIntervalSince(daysMicRestartAt) > 20 else {
            return
        }
        daysReviveMic()
    }

    func daysReviveMic() {
        daysMicRestartAt = Date()
        let audio = AVAudioSession.sharedInstance()
        let state = media.getProcessor()?.audio.daysState ?? "-"
        daysLog("mic: no sound in the take, setting the mic up again (\(state) inputs=\(audio.currentRoute.inputs.map(\.portType.rawValue)) other=\(audio.isOtherAudioPlaying) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) active=\(isAppActive))")
        guard !isAppActive else {
            reloadAudioSession()
            return
        }
        guard let unit = media.getProcessor()?.audio else {
            return
        }
        processorControlQueue.async {
            daysLog("mic: set up again in the background: \(unit.daysRevive())")
        }
    }

    func daysRestartRecorder(attachCamera: Bool) {
        let old = currentRecording?.url()
        stopRecorderIfNeeded(forceStop: true)
        if let old, old.fileSize == 0 {
            try? FileManager.default.removeItem(at: old)
        }
        if attachCamera {
            sceneUpdated(attachCamera: true, updateRemoteScene: false)
        }
        if !resumeRecording() {
            daysNextAttempt = 1
        }
    }
}

@MainActor private var daysNextAttempt = 1
@MainActor private var daysWatchGeneration = 0
@MainActor private var daysMicSilentChecks = 0
@MainActor private var daysMicRestartAt = Date.distantPast

extension Model {

    func stopRecorderIfNeeded(forceStop: Bool = false) {
        guard isRecorderRecording else {
            return
        }
        if forceStop || (!isRecording && !stream.replay.enabled) {
            daysLastRecordingUrl = currentRecording?.url()
            media.stopRecording()
            isRecorderRecording = false
        }
    }

    func daysRecordingFinishedWriting() {
        DaysPhotos.shared.process(url: daysLastRecordingUrl)
        daysLastRecordingUrl = nil
    }

    func updateRecordingLength(now: Date) {
        if let currentRecording {
            let elapsed = uptimeFormatter.string(from: now.timeIntervalSince(currentRecording.startTime))!
            let size = currentRecording.url()?.fileSize.formatBytes() ?? "-"
            recording.length = "\(elapsed) (\(size))"
            if stream.recording.uploadToDrive, !driveStatus.text.isEmpty {
                recording.length += " | \(driveStatus.text)"
            }
            if isWatchLocal() {
                sendRecordingLengthToWatch(recordingLength: recording.length)
            }
        } else if recording.length != noValue {
            recording.length = noValue
            if isWatchLocal() {
                sendRecordingLengthToWatch(recordingLength: recording.length)
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func setIsRecording(value: Bool) {
        isRecording = value
        updateScreenAutoOff()
        updateLiveActivity()
        updateMacStatusItem()
        setQuickButton(type: .record, isOn: value)
        updatePictureInPicture()
        if isWatchLocal() {
            sendIsRecordingToWatch(isRecording: isRecording)
        }
        remoteControlStateChanged(state: RemoteControlAssistantStreamerState(recording: isRecording))
    }

    func setCleanRecordings() {
        media.setCleanRecordings(enabled: stream.recording.cleanRecordings)
    }

    func isShowingStatusRecording() -> Bool {
        isRecording
    }
}
