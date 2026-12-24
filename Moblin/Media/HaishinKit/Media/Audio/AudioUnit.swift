import AVFoundation
import Collections
import CoreAudio
import UIKit

private class TalkbackPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private(set) var isRunning = false

    func start(format: AVAudioFormat) {
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            playerNode.play()
            isRunning = true
        } catch {
            logger.info("audio-unit: Failed to start talkback player engine: \(error)")
        }
    }

    func stop() {
        playerNode.stop()
        engine.stop()
        engine.detach(playerNode)
    }

    func appendSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pcmBuffer = makePcmBuffer(from: sampleBuffer) else {
            return
        }
        playerNode.scheduleBuffer(pcmBuffer)
    }

    private func makePcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = sampleBuffer.formatDescription,
              var asbd = formatDescription.audioStreamBasicDescription
        else {
            return nil
        }
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            return nil
        }
        let frameCount = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else {
            return nil
        }
        pcmBuffer.frameLength = frameCount
        do {
            try sampleBuffer.withAudioBufferList { srcList, _ in
                let dstList = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
                for i in 0 ..< min(srcList.count, dstList.count) {
                    guard let src = srcList[i].mData, let dst = dstList[i].mData else {
                        continue
                    }
                    let byteCount = Int(min(srcList[i].mDataByteSize, dstList[i].mDataByteSize))
                    dst.copyMemory(from: src, byteCount: byteCount)
                }
            }
        } catch {
            return nil
        }
        return pcmBuffer
    }
}

struct AudioUnitAttachParams: @unchecked Sendable {
    let device: AVCaptureDevice?
    let builtinDelay: Double
    let bufferedAudio: UUID?
}

func makeChannelMap(
    numberOfInputChannels: Int,
    numberOfOutputChannels: Int,
    outputToInputChannelsMap: [Int: Int]
) -> [NSNumber] {
    var channelMap = Array(repeating: -1, count: numberOfOutputChannels)
    for inputIndex in 0 ..< min(numberOfInputChannels, numberOfOutputChannels) {
        channelMap[inputIndex] = inputIndex
    }
    for outputIndex in 0 ..< numberOfOutputChannels {
        if let inputIndex = outputToInputChannelsMap[outputIndex], inputIndex < numberOfInputChannels {
            channelMap[outputIndex] = inputIndex
        }
    }
    return channelMap.map { NSNumber(value: $0) }
}

func calcAudioLevelPeakFloat32(samples: UnsafeMutablePointer<Float32>, count: Int) -> Float32 {
    var peak: Float32 = 0.0
    for index in 0 ..< count {
        peak = max(peak, abs(samples[index]))
    }
    return peak
}

func calcAudioLevelPeakInt16(samples: UnsafeMutablePointer<Int16>, count: Int) -> Float {
    var peak: UInt16 = 0
    for index in 0 ..< count {
        peak = max(peak, samples[index].magnitude)
    }
    return Float(peak) / (Float(Int16.max) + 1)
}

private class AudioMeasurement {
    private var currentPeak: Float = 0.0
    private var windowStart: Double = .nan
    private let windowDuration = 0.05
    private let windowInterval = 0.2

    func input(sampleBuffer: CMSampleBuffer) -> Float? {
        let now = sampleBuffer.presentationTimeStamp.seconds
        if windowStart.isNaN {
            windowStart = now
        }
        guard now >= windowStart else {
            return nil
        }
        _ = sampleBuffer.foreachAudioSample(float32: {
            currentPeak = max(currentPeak, calcAudioLevelPeakFloat32(samples: $0, count: $1))
        }, int16: {
            currentPeak = max(currentPeak, calcAudioLevelPeakInt16(samples: $0, count: $1))
        })
        guard now >= windowStart + windowDuration else {
            return nil
        }
        windowStart = windowStart + windowInterval
        defer {
            currentPeak = 0
        }
        return peak()
    }

    func reset() {
        currentPeak = 0.0
        windowStart = .nan
    }

    private func peak() -> Float {
        guard currentPeak > 0 else {
            return defaultAudioLevel
        }
        return 20 * log10(currentPeak)
    }
}

final class AudioUnit: NSObject, @unchecked Sendable {
    let encoder = AudioEncoder(lockQueue: processorPipelineQueue)
    var previewEncoder: AudioEncoder?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureAudioDataOutput?
    var muted = false
    var gain: Float = 1.0
    private var delay = 0.0
    weak var processor: Processor?
    private var selectedBufferedAudioId: UUID?
    private var bufferedAudios: [UUID: BufferedAudio] = [:]
    let session = AVCaptureSession()
    private var speechToTextEnabled = false
    private var bufferedBuiltinAudio: BufferedAudio?
    private var talkbackCameraId: UUID?
    private var talkbackPlayer: TalkbackPlayer?
    private var latestSampleBufferAppendTime: CMTime = .zero
    private var numberOfDiscardedSampleBuffers = 0
    private var measurement = AudioMeasurement()
    private let silenceTimer = SimpleTimer(queue: processorPipelineQueue)
    private var latestBuiltinSampleBuffer: CMSampleBuffer?
    private var latestBuiltinPresentationTimeStamp: CMTime = .invalid
    private var nextBuiltinPresentationTimeStamp: CMTime = .invalid
    private var isOutputtingSilence = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sessionWasInterrupted),
                                               name: .AVCaptureSessionWasInterrupted,
                                               object: session)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sessionInterruptionEnded),
                                               name: .AVCaptureSessionInterruptionEnded,
                                               object: session)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sessionRuntimeError),
                                               name: .AVCaptureSessionRuntimeError,
                                               object: session)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appCameBack),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appCameBack),
                                               name: .daysTakeStarts,
                                               object: nil)
    }

    @objc
    private func sessionRuntimeError(_ notification: NSNotification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
        processorControlQueue.async {
            if Date().timeIntervalSince(self.lastError) > 60 {
                self.errors = 0
            }
            self.lastError = Date()
            self.errors += 1
            /// On 2026-12-24 an iPhone in the background, with no take running, tried this twice a second for 98 minutes. iOS gives an idle
            /// app no mic there, so after 10 tries it waits for the app to come back; a take keeps trying, every 5 s at the slowest.
            guard self.errors <= 10 || DaysPace.isRecording else {
                daysLog("mic: capture session error, waiting for the app to come back")
                return
            }
            daysLog("mic: capture session error \(self.errors) \(String(describing: error)), starting it again")
            processorControlQueue.asyncAfter(deadline: .now() + (self.errors <= 10 ? 0.5 : 5)) {
                self.startIfStopped()
            }
        }
    }

    @objc
    private func appCameBack() {
        processorControlQueue.async {
            self.errors = 0
            self.startIfStopped()
        }
    }

    private func startIfStopped() {
        if wantsRunning, !session.isRunning {
            session.startRunning()
        }
    }

    /// On 2026-12-20 the mic was taken away one second after the phone was locked and never came back: 64 minutes of zeros. The old
    /// repair switched the audio session off first, and iOS does not let an app in the background switch it on again. This one
    /// never switches it off. Runs on processorControlQueue.
    func daysRevive() -> String {
        var result = "ok"
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            result = "\((error as NSError).code)"
        }
        if wantsRunning {
            session.stopRunning()
            session.startRunning()
        }
        return result
    }

    var daysState: String {
        "running=\(session.isRunning) interrupted=\(session.isInterrupted) inputs=\(session.inputs.count) dropped=\(numberOfDiscardedSampleBuffers)"
    }

    private var inputSourceFormat: AudioStreamBasicDescription? {
        didSet {
            guard inputSourceFormat != oldValue else {
                return
            }
            encoder.setInputSourceFormat(inputSourceFormat)
            previewEncoder?.setInputSourceFormat(inputSourceFormat)
        }
    }

    private var wantsRunning = false
    private var errors = 0
    private var lastError = Date.distantPast

    func startRunning() {
        wantsRunning = true
        session.startRunning()
        processorPipelineQueue.async {
            self.isOutputtingSilence = false
        }
    }

    func stopRunning() {
        wantsRunning = false
        session.stopRunning()
        processorPipelineQueue.async {
            self.silenceTimer.stop()
            self.latestBuiltinSampleBuffer = nil
        }
    }

    @objc
    private func sessionWasInterrupted(_ notification: NSNotification) {
        let reason = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        logger.info("audio-unit: Capture session interrupted with reason \(reason ?? -1)")
        daysLog("mic: capture session interrupted reason=\(reason ?? -1)")
        processorPipelineQueue.async { [weak self] in
            self?.silenceTimer.startPeriodic(interval: 0.1, initial: 0) { [weak self] in
                self?.outputSilenceWhileInterrupted()
            }
        }
    }

    @objc
    private func sessionInterruptionEnded(_: NSNotification) {
        logger.info("audio-unit: Capture session interruption ended")
        daysLog("mic: capture session interruption ended")
        processorPipelineQueue.async {
            self.silenceTimer.stop()
        }
    }

    private func outputSilenceWhileInterrupted() {
        if !isOutputtingSilence {
            guard let latestBuiltinSampleBuffer,
                  let sampleRate = latestBuiltinSampleBuffer.formatDescription?.audioStreamBasicDescription?
                  .mSampleRate
            else {
                return
            }
            nextBuiltinPresentationTimeStamp = latestBuiltinPresentationTimeStamp + CMTime(
                value: CMTimeValue(latestBuiltinSampleBuffer.numSamples),
                timescale: CMTimeScale(sampleRate)
            )
        }
        let end = currentPresentationTimeStamp() - CMTime(seconds: 0.1)
        guard end > nextBuiltinPresentationTimeStamp else {
            return
        }
        isOutputtingSilence = true
        outputBuiltinSilence(until: end)
    }

    private func outputBuiltinSilence(until end: CMTime) {
        guard selectedBufferedAudioId == nil,
              let processor,
              let formatDescription = latestBuiltinSampleBuffer?.formatDescription
        else {
            return
        }
        let builtinFormat = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        let sampleRate = builtinFormat.sampleRate
        let frames = ((end - nextBuiltinPresentationTimeStamp).seconds * sampleRate).rounded()
        guard frames > 0, frames < 10 * sampleRate else {
            return
        }
        let numberOfFrames = AVAudioFrameCount(frames)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: builtinFormat, frameCapacity: numberOfFrames)
        else {
            return
        }
        buffer.frameLength = numberOfFrames
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audioBuffer.mData else {
                continue
            }
            memset(data, 0, Int(audioBuffer.mDataByteSize))
        }
        let presentationTimeStamp = nextBuiltinPresentationTimeStamp
        nextBuiltinPresentationTimeStamp = presentationTimeStamp + CMTime(
            value: CMTimeValue(numberOfFrames),
            timescale: CMTimeScale(sampleRate)
        )
        guard let sampleBuffer = buffer.makeSampleBuffer(presentationTimeStamp) else {
            return
        }
        appendNewSampleBuffer(processor, sampleBuffer, presentationTimeStamp)
    }

    private func updateBuiltinAudio(_ sampleBuffer: CMSampleBuffer, _ presentationTimeStamp: CMTime) {
        if isOutputtingSilence {
            logger.info("audio-unit: Microphone audio resumed.")
            isOutputtingSilence = false
            outputBuiltinSilence(until: presentationTimeStamp)
        }
        latestBuiltinSampleBuffer = sampleBuffer
        latestBuiltinPresentationTimeStamp = presentationTimeStamp
    }

    func attach(params: AudioUnitAttachParams) throws {
        processorPipelineQueue.async {
            self.selectedBufferedAudioId = params.bufferedAudio
            self.bufferedBuiltinAudio = BufferedAudio(
                cameraId: UUID(),
                name: "builtin",
                latency: params.builtinDelay,
                manualOutput: true,
                driftTracker: nil
            )
        }
        if let device = params.device {
            try attachDevice(device)
        }
        measurement.reset()
    }

    func startEncoding(_ delegate: any AudioEncoderDelegate) {
        encoder.delegate = delegate
        encoder.startRunning()
    }

    func stopEncoding() {
        encoder.stopRunning()
        processorPipelineQueue.async {
            self.inputSourceFormat = nil
        }
    }

    func startPreviewEncoding(_ delegate: any AudioEncoderDelegate, settings: AudioEncoderSettings) {
        let encoder = AudioEncoder(lockQueue: processorPipelineQueue)
        encoder.setSettings(settings: settings)
        encoder.delegate = delegate
        encoder.startRunning()
        processorPipelineQueue.async {
            if let inputSourceFormat = self.inputSourceFormat {
                encoder.setInputSourceFormat(inputSourceFormat)
            }
            self.previewEncoder = encoder
        }
    }

    func stopPreviewEncoding() {
        processorPipelineQueue.async {
            self.previewEncoder?.stopRunning()
            self.previewEncoder = nil
        }
    }

    func setDelay(delay: Double) {
        processorPipelineQueue.async {
            self.delay = delay
        }
    }

    func setSpeechToText(enabled: Bool) {
        processorPipelineQueue.async {
            self.speechToTextEnabled = enabled
        }
    }

    func setTalkback(cameraId: UUID?) {
        processorPipelineQueue.async {
            self.setTalkbackInternal(cameraId: cameraId)
        }
    }

    func addBufferedAudio(cameraId: UUID, name: String, latency: Double) {
        processorPipelineQueue.async {
            self.addBufferedAudioInternal(cameraId: cameraId, name: name, latency: latency)
        }
    }

    func removeBufferedAudio(cameraId: UUID) {
        processorPipelineQueue.async {
            self.removeBufferedAudioInternal(cameraId: cameraId)
        }
    }

    func appendBufferedAudioSampleBuffer(cameraId: UUID, _ sampleBuffer: CMSampleBuffer) {
        processorPipelineQueue.async {
            self.appendBufferedAudioSampleBufferInternal(cameraId: cameraId, sampleBuffer)
        }
    }

    private func attachDevice(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
        }
        if let input, session.inputs.contains(input) {
            session.removeInput(input)
        }
        if let output, session.outputs.contains(output) {
            session.removeOutput(output)
        }
        input = try AVCaptureDeviceInput(device: device)
        if session.canAddInput(input!) {
            session.addInput(input!)
        }
        output = AVCaptureAudioDataOutput()
        output?.setSampleBufferDelegate(self, queue: processorPipelineQueue)
        if session.canAddOutput(output!) {
            session.addOutput(output!)
        }
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    private func setTalkbackInternal(cameraId: UUID?) {
        talkbackCameraId = cameraId
        talkbackPlayer?.stop()
        talkbackPlayer = nil
        if talkbackCameraId != nil {
            talkbackPlayer = TalkbackPlayer()
        }
    }

    private func addBufferedAudioInternal(cameraId: UUID, name: String, latency: Double) {
        let bufferedAudio = BufferedAudio(
            cameraId: cameraId,
            name: name,
            latency: latency,
            manualOutput: false,
            driftTracker: processor?.driftTracker(cameraId: cameraId, name: name)
        )
        bufferedAudio.delegate = self
        bufferedAudios[cameraId] = bufferedAudio
    }

    private func removeBufferedAudioInternal(cameraId: UUID) {
        bufferedAudios.removeValue(forKey: cameraId)?.stopOutput()
        processor?.removeDriftTracker(cameraId: cameraId)
    }

    private func appendBufferedAudioSampleBufferInternal(cameraId: UUID, _ sampleBuffer: CMSampleBuffer) {
        bufferedAudios[cameraId]?.appendSampleBuffer(sampleBuffer)
    }

    private func appendNewSampleBuffer(_ processor: Processor,
                                       _ sampleBuffer: CMSampleBuffer,
                                       _ presentationTimeStamp: CMTime)
    {
        guard let sampleBuffer = sampleBuffer.muted(muted)?.withGain(gain) else {
            return
        }
        let presentationTimeStamp = presentationTimeStamp + CMTime(
            seconds: delay,
            preferredTimescale: presentationTimeStamp.timescale
        )
        if presentationTimeStamp <= latestSampleBufferAppendTime {
            /// One sound buffer with a time far in the future made every later buffer "old", and the mic stayed dropped for
            /// the rest of the take with nothing in the log. A buffer over 1 s behind now moves the time back instead.
            let back = (latestSampleBufferAppendTime - presentationTimeStamp).seconds
            guard back > 1 else {
                numberOfDiscardedSampleBuffers += 1
                return
            }
            daysLog(String(format: "mic: sound time went back by %.1f s, going on from the new time", back))
        }
        if numberOfDiscardedSampleBuffers > 0 {
            logger.info(
                """
                audio-unit: Discarded \(numberOfDiscardedSampleBuffers) old buffers before \
                \(presentationTimeStamp.seconds)
                """
            )
            numberOfDiscardedSampleBuffers = 0
        }
        latestSampleBufferAppendTime = presentationTimeStamp
        if let audioLevel = measurement.input(sampleBuffer: sampleBuffer) {
            if muted || audioLevel > defaultAudioLevel {
                daysMicHeardAt = Date()
            }
            let numberOfAudioChannels = Int(
                sampleBuffer.formatDescription?.numberOfAudioChannels() ?? 0
            )
            updateAudioLevel(
                sampleBuffer: sampleBuffer,
                audioLevel: audioLevel,
                numberOfAudioChannels: numberOfAudioChannels
            )
        }
        if speechToTextEnabled {
            processor.delegate.streamAudio(sampleBuffer: sampleBuffer)
        }
        inputSourceFormat = sampleBuffer.formatDescription?.audioStreamBasicDescription
        encoder.appendSampleBuffer(sampleBuffer, presentationTimeStamp)
        processor.recorder.appendAudio(sampleBuffer, presentationTimeStamp)
        previewEncoder?.appendSampleBuffer(sampleBuffer, presentationTimeStamp)
    }

    private func appendBufferedBuiltinAudio(_ sampleBuffer: CMSampleBuffer,
                                            _ presentationTimeStamp: CMTime) -> BufferedAudio?
    {
        guard let bufferedBuiltinAudio, bufferedBuiltinAudio.latency > 0 else {
            return nil
        }
        let sampleBufferCopy: CMSampleBuffer = if bufferedBuiltinAudio.numberOfBuffers() > 4 {
            sampleBuffer.deepCopyAudioSampleBuffer() ?? sampleBuffer
        } else {
            sampleBuffer
        }
        let presentationTimeStamp = presentationTimeStamp + CMTime(seconds: bufferedBuiltinAudio.latency)
        guard let sampleBuffer = sampleBufferCopy.replacePresentationTimeStamp(presentationTimeStamp) else {
            return nil
        }
        bufferedBuiltinAudio.appendSampleBuffer(sampleBuffer)
        return bufferedBuiltinAudio
    }

    private func updateAudioLevel(
        sampleBuffer: CMSampleBuffer,
        audioLevel: Float,
        numberOfAudioChannels: Int
    ) {
        let sampleRate = sampleBuffer.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 0
        processor?.delegate.streamAudioLevel(audioLevel: audioLevel,
                                             numberOfAudioChannels: numberOfAudioChannels,
                                             sampleRate: sampleRate)
    }

    private func appendTalkback(sampleBuffer: CMSampleBuffer) {
        guard let talkbackPlayer else {
            return
        }
        if !talkbackPlayer.isRunning {
            guard let format = audioFormat(sampleBuffer: sampleBuffer) else {
                return
            }
            talkbackPlayer.start(format: format)
        }
        talkbackPlayer.appendSampleBuffer(sampleBuffer)
    }
}

// private var baseTimestamp: Double = .nan
// private var previousTimestamp: Double = 0.0
// private var previousSyncedTimestamp: Double = 0.0
// private var sampleCounter: Double = 0.0
// private var nowStart: ContinuousClock.Instant?

extension AudioUnit: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from _: AVCaptureConnection
    ) {
        guard let processor else {
            return
        }
        // Workaround for audio drift on iPhone 15 Pro Max running iOS 17. Probably issue on more models.
        let presentationTimeStamp = syncTimeToHost(processor: processor, sampleBuffer: sampleBuffer)
        updateBuiltinAudio(sampleBuffer, presentationTimeStamp)
        // if baseTimestamp.isNaN {
        //     baseTimestamp = sampleBuffer.presentationTimeStamp.seconds
        // }
        // if nowStart == nil {
        //     nowStart = .now
        // }
        // let timestamp = sampleBuffer.presentationTimeStamp.seconds - baseTimestamp
        // let syncedTimestamp = presentationTimeStamp.seconds - baseTimestamp
        // let delta = timestamp - previousTimestamp
        // let deltaSynced = syncedTimestamp - previousSyncedTimestamp
        // let sampleRate = sampleBuffer.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 0
        // let numSamples = sampleBuffer.numSamples
        // let hostTime = currentPresentationTimeStamp().seconds - baseTimestamp
        // let sampleTime = sampleCounter / sampleRate
        // let now = nowStart!.duration(to: .now).seconds
        // logger.info("""
        // xxx audio \
        // r: \(sampleRate) ns: \(numSamples) \
        // t: \(formatFourDecimals(timestamp)) ts: \(formatFourDecimals(syncedTimestamp)) \
        // d: \(formatFourDecimals(delta)) ds: \(formatFourDecimals(deltaSynced)) \
        // c: \(formatFourDecimals(sampleTime)) \
        // h: \(formatFourDecimals(hostTime)) n: \(formatFourDecimals(now))
        // """)
        // if delta > 0.03 || delta < 0.01 || deltaSynced > 0.03 || deltaSynced < 0.01 {
        //     logger.info("""
        //     xxx audio abnormal \
        //     r: \(sampleRate) ns: \(numSamples) \
        //     t: \(formatFourDecimals(timestamp)) ts: \(formatFourDecimals(syncedTimestamp)) \
        //     d: \(formatFourDecimals(delta)) ds: \(formatFourDecimals(deltaSynced)) \
        //     c: \(formatFourDecimals(sampleTime)) \
        //     h: \(formatFourDecimals(hostTime)) n: \(formatFourDecimals(now))
        //     """)
        // }
        // sampleCounter += Double(numSamples)
        // previousTimestamp = timestamp
        // previousSyncedTimestamp = syncedTimestamp
        var sampleBuffer = sampleBuffer
        if let bufferedAudio = appendBufferedBuiltinAudio(sampleBuffer, presentationTimeStamp) {
            sampleBuffer = bufferedAudio.getSampleBuffer(presentationTimeStamp.seconds) ?? sampleBuffer
        }
        guard selectedBufferedAudioId == nil else {
            return
        }
        appendNewSampleBuffer(processor, sampleBuffer, presentationTimeStamp)
    }
}

func audioFormat(sampleBuffer: CMSampleBuffer) -> AVAudioFormat? {
    guard var description = sampleBuffer.formatDescription?.audioStreamBasicDescription else {
        return nil
    }
    return AVAudioFormat(streamDescription: &description)
}

extension AudioUnit: BufferedAudioSampleBufferDelegate {
    func didOutputBufferedSampleBuffer(cameraId: UUID, sampleBuffer: CMSampleBuffer) {
        if cameraId == talkbackCameraId {
            appendTalkback(sampleBuffer: sampleBuffer)
        }
        guard selectedBufferedAudioId == cameraId, let processor else {
            return
        }
        appendNewSampleBuffer(processor, sampleBuffer, sampleBuffer.presentationTimeStamp)
    }
}

private func syncTimeToHost(processor: Processor, sampleBuffer: CMSampleBuffer) -> CMTime {
    var presentationTimeStamp = sampleBuffer.presentationTimeStamp
    if let audioClock = processor.audio.session.synchronizationClock {
        let audioTimescale = sampleBuffer.presentationTimeStamp.timescale
        let seconds = audioClock.convertTime(presentationTimeStamp, to: CMClockGetHostTimeClock()).seconds
        let value = CMTimeValue(seconds * Double(audioTimescale))
        presentationTimeStamp = CMTime(value: value, timescale: audioTimescale)
    }
    return presentationTimeStamp
}
