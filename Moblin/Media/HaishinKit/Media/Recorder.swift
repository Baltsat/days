import AVFoundation
import CoreAudio
import VideoToolbox

struct RecorderDataSegment {
    let data: Data
    let startTime: Double
    let duration: Double
}

protocol RecorderDelegate: AnyObject {
    func recorderInitSegment(data: Data)
    func recorderDataSegment(segment: RecorderDataSegment)
    func recorderFinished()
}

private let maximumAudioPresentationTimeStampOffset = 0.01

private let queue = DispatchQueue(label: "com.eerimoq.recorder")
private let fileWriterQueue = DispatchQueue(label: "com.eerimoq.recorder-file-writer")

private enum RecorderError: Error {
    case appendFailed
}

private protocol WriterInput {
    func append(_ sampleBuffer: CMSampleBuffer) throws -> Bool
}

private final class LegacyWriterInput: WriterInput {
    private let input: AVAssetWriterInput

    init(_ writer: AVAssetWriter, _ input: AVAssetWriterInput) {
        self.input = input
        writer.add(input)
    }

    func append(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        guard input.isReadyForMoreMediaData else {
            return false
        }
        guard input.append(sampleBuffer) else {
            throw RecorderError.appendFailed
        }
        return true
    }
}

@available(iOS 26, *)
private final class ReceiverWriterInput: WriterInput {
    private let receiver: AVAssetWriterInput.SampleBufferReceiver

    init(_ writer: AVAssetWriter, _ input: AVAssetWriterInput) {
        receiver = writer.inputReceiver(for: input)
    }

    func append(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        try receiver.appendImmediately(CMReadySampleBuffer(unsafeBuffer: sampleBuffer))
    }
}

final class Recorder: NSObject, @unchecked Sendable {
    private var replay = false
    private var audioOutputSettings: [String: Any] = [:]
    private var videoOutputSettings: [String: Any] = [:]
    private var fileHandle: FileHandle?
    private var initSegment: Data?
    private var outputChannelsMap: [Int: Int] = [0: 0, 1: 1]
    private var writer: AVAssetWriter?
    private var audioWriterInput: (any WriterInput)?
    private var videoWriterInput: (any WriterInput)?
    private var firstVideoAt: CMTime = .invalid
    private var silentAudio = false {
        didSet {
            daysRecorderSilent = silentAudio
        }
    }
    private var silentStart = false
    private var micBackAt: Date?
    private var lastAudioAt: CMTime = .invalid
    private var audioConverter: AVAudioConverter?
    private var audioOutputFormat: AVAudioFormat?
    private var basePresentationTimeStamp: CMTime = .invalid
    private var calmKeptAt: CMTime = .invalid
    private var calm = false
    private var nextAudioPresentationTimeStamp: CMTime = .invalid
    private var isRecording: Bool = false
    private var finishing: [ObjectIdentifier: FileHandle?] = [:]
    private var parkedHandle: FileHandle?
    private var held: [(Data, AVAssetSegmentType, AVAssetSegmentReport?)] = []
    private let sieve = DaysSieve()
    private var wakeAskedAt = 0.0
    /// The host clock at the recorder's time zero.
    private var origin = 0.0
    private var fileIsNew = false
    weak var delegate: (any RecorderDelegate)?

    func setAudioChannelsMap(map: [Int: Int]) {
        queue.async {
            self.outputChannelsMap = map
        }
    }

    func startRunning(
        url: URL?,
        replay: Bool,
        audioOutputSettings: [String: Any],
        videoOutputSettings: [String: Any]
    ) {
        nonisolated(unsafe)
        let audioOutputSettings = audioOutputSettings
        nonisolated(unsafe)
        let videoOutputSettings = videoOutputSettings
        queue.async {
            self.startRunningInternal(
                url: url,
                replay: replay,
                audioOutputSettings: audioOutputSettings,
                videoOutputSettings: videoOutputSettings
            )
        }
        processorPipelineQueue.async {
            self.isRecording = true
        }
    }

    func stopRunning() {
        queue.async {
            self.stopRunningInternal()
        }
        processorPipelineQueue.async {
            self.isRecording = false
        }
    }

    func setUrl(url: URL?) {
        queue.async {
            self.setUrlInternal(url: url)
        }
    }

    private func setUrlInternal(url: URL?) {
        fileWriterQueue.async {
            self.parkedHandle = url == nil ? self.fileHandle : nil
            if let url {
                try? Data().write(to: url)
                self.fileHandle = FileHandle(forWritingAtPath: url.path)
                self.sieve.name = url.lastPathComponent
                if let initSegment = self.initSegment {
                    self.fileHandle?.write(initSegment)
                    let skipped = (self.sieve.skippedSeconds, self.sieve.skippedBytes, self.sieve.heldSeconds)
                    let heldStart = self.sieve.heldStart
                    let resumed = self.sieve.resume(opened: self.fileHandle != nil)
                    if !resumed.isEmpty {
                        driveUploader.backdate(seconds: heldStart.map(self.secondsAgo) ?? skipped.2)
                    }
                    driveUploader.segment(initSegment, initial: true)
                    self.fileIsNew = resumed.isEmpty
                    if !resumed.isEmpty, let heldStart {
                        self.noteFirstFrame(heldStart)
                    }
                    for data in resumed {
                        self.fileHandle?.write(data)
                        driveUploader.segment(data, initial: false)
                    }
                    if !resumed.isEmpty {
                        daysLog(String(format: "sieve: new take %@ after %.0f s empty (%d bytes not kept), %.0f s of pre-roll",
                                       url.lastPathComponent, skipped.0, skipped.1, skipped.2))
                        driveUploader.event(
                            type: "empty",
                            detail: String(format: "{\"skipped_s\":%.1f,\"skipped_bytes\":%d,\"preroll_s\":%.1f}", skipped.0, skipped.1, skipped.2)
                        )
                    }
                }
            } else {
                self.fileHandle = nil
                if self.replay {
                    driveUploader.recorderStopped()
                }
            }
        }
    }

    func setReplayBuffering(enabled: Bool) {
        fileWriterQueue.async {
            self.replay = enabled
            if let initSegment = self.initSegment {
                self.delegate?.recorderInitSegment(data: initSegment)
            }
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, _ presentationTimeStamp: CMTime) {
        guard isRecording else {
            return
        }
        DaysScorer.shared.offerAudio(sampleBuffer)
        queue.async {
            self.lastAudioAt = presentationTimeStamp
            if self.silentStart {
                if self.micBackAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true {
                    self.micBackAt = Date()
                    daysLog("recorder: mic is back, starting a fresh file with sound")
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: .daysRecorderStalled, object: nil)
                    }
                }
                return
            }
            if self.silentAudio {
                self.silentAudio = false
                daysLog("recorder: mic is back")
            }
            self.appendAudioInternal(sampleBuffer, presentationTimeStamp)
        }
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard isRecording else {
            return
        }
        DaysScorer.shared.offerVideo(sampleBuffer)
        DaysLightKeeper.shared.offer(sampleBuffer)
        queue.async {
            self.appendVideoInternal(sampleBuffer)
        }
    }

    private func appendAudioInternal(_ sampleBuffer: CMSampleBuffer, _ presentationTimeStamp: CMTime) {
        guard let writer,
              let convertedSampleBuffer = convertAudio(sampleBuffer, presentationTimeStamp),
              let input = getAudioWriterInput(sampleBuffer: convertedSampleBuffer),
              let duration = makeAudioDuration(numberOfFrames: convertedSampleBuffer.numSamples),
              isReadyForStartWriting(writer: writer),
              basePresentationTimeStamp.isValid
        else {
            return
        }
        let presentationTimeStamp = presentationTimeStamp - basePresentationTimeStamp
        guard presentationTimeStamp >= .zero else {
            return
        }
        if !nextAudioPresentationTimeStamp.isValid {
            nextAudioPresentationTimeStamp = .zero
        }
        let offset = (presentationTimeStamp - nextAudioPresentationTimeStamp).seconds
        if offset < -maximumAudioPresentationTimeStampOffset {
            return
        }
        if offset > maximumAudioPresentationTimeStampOffset, offset < 10 {
            appendAudioSilence(writer, input, nextAudioPresentationTimeStamp, presentationTimeStamp)
        }
        guard let sampleBuffer = convertedSampleBuffer.replacePresentationTimeStamp(presentationTimeStamp)
        else {
            return
        }
        guard appendAudioSampleBuffer(writer, input, sampleBuffer) else {
            return
        }
        nextAudioPresentationTimeStamp = presentationTimeStamp + duration
    }

    private func makeAudioDuration(numberOfFrames: Int) -> CMTime? {
        guard let outputFormat = audioConverter?.outputFormat else {
            return nil
        }
        return CMTime(value: CMTimeValue(numberOfFrames), timescale: CMTimeScale(outputFormat.sampleRate))
    }

    private func appendAudioSilence(_ writer: AVAssetWriter,
                                    _ input: any WriterInput,
                                    _ from: CMTime,
                                    _ to: CMTime)
    {
        guard let outputFormat = audioConverter?.outputFormat else {
            return
        }
        let numberOfFrames = UInt32(((to - from).seconds * outputFormat.sampleRate).rounded())
        guard numberOfFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: numberOfFrames)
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
        guard let sampleBuffer = buffer.makeSampleBuffer(from) else {
            return
        }
        logger.info("""
        recorder: audio: Inserting \(formatThreeDecimals((to - from).seconds)) seconds of silence at \
        \(formatThreeDecimals(from.seconds))
        """)
        _ = appendAudioSampleBuffer(writer, input, sampleBuffer)
    }

    private func appendAudioSampleBuffer(_ writer: AVAssetWriter,
                                         _ input: any WriterInput,
                                         _ sampleBuffer: CMSampleBuffer) -> Bool
    {
        do {
            let appended = try input.append(sampleBuffer)
            if !appended {
                DaysGovernor.noteDroppedFrame()
            }
            return appended
        } catch {
            logger.info("""
            recorder: audio: Append failed with \(writer.error?.localizedDescription ?? "") \
            (status: \(writer.status))
            """)
            daysLog("recorder audio append failed \(writer.error?.localizedDescription ?? "") status=\(writer.status.rawValue) \(String(describing: writer.error))")
            stopRunningInternal()
            return false
        }
    }

    private func fillSilence(_ sampleBuffer: CMSampleBuffer) {
        guard writer != nil else {
            return
        }
        let now = sampleBuffer.presentationTimeStamp
        if audioWriterInput == nil {
            if !firstVideoAt.isValid {
                firstVideoAt = now
            }
            guard (now - firstVideoAt).seconds > 3 else {
                return
            }
            silentAudio = true
            silentStart = true
            daysLog("recorder: no mic audio after 3 s, recording with silence")
        }
        guard silentAudio, let format = audioConverter?.inputFormat ?? AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1) else {
            return
        }
        let chunk = CMTime(value: 1024, timescale: CMTimeScale(format.sampleRate))
        let next = basePresentationTimeStamp.isValid && nextAudioPresentationTimeStamp.isValid
            ? basePresentationTimeStamp + nextAudioPresentationTimeStamp
            : now - chunk
        let start = max(next, now - CMTime(seconds: 0.5, preferredTimescale: 48000))
        let count = ((now - start).seconds * format.sampleRate).rounded()
        guard count >= 1, count < format.sampleRate,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))
        else {
            return
        }
        let frames = AVAudioFrameCount(count)
        buffer.frameLength = frames
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = audioBuffer.mData {
                memset(data, 0, Int(audioBuffer.mDataByteSize))
            }
        }
        if let silence = buffer.makeSampleBuffer(start) {
            appendAudioInternal(silence, start)
        }
    }

    private func appendVideoInternal(_ sampleBuffer: CMSampleBuffer) {
        if !silentAudio, audioWriterInput != nil, lastAudioAt.isValid,
           (sampleBuffer.presentationTimeStamp - lastAudioAt).seconds > 1.5
        {
            silentAudio = true
            daysLog("recorder: mic went quiet, filling silence")
        }
        if audioWriterInput == nil || silentAudio {
            fillSilence(sampleBuffer)
        }
        guard let writer,
              let input = getVideoWriterInput(sampleBuffer: sampleBuffer),
              isReadyForStartWriting(writer: writer)
        else {
            return
        }
        if !basePresentationTimeStamp.isValid {
            basePresentationTimeStamp = sampleBuffer.presentationTimeStamp
            origin = basePresentationTimeStamp.seconds
        }
        guard let sampleBuffer = sampleBuffer
            .replacePresentationTimeStamp(sampleBuffer.presentationTimeStamp - basePresentationTimeStamp)
        else {
            return
        }
        if DaysScorer.shared.calm != calm {
            calm.toggle()
            daysLog("recorder: calm \(calm)\(calm ? "" : " by " + DaysScorer.shared.woke)")
            driveUploader.event(type: "calm", detail: calm ? "on" : "off")
        }
        sieve.mark(sampleBuffer.presentationTimeStamp.seconds,
                   deep: !DaysPace.isCameraOff && (calm && DaysScorer.shared.droppable || DaysScorer.shared.trimmable)
                       || DaysScorer.shared.skippable,
                   doubt: DaysScorer.shared.inDoubt, margin: DaysScorer.shared.margin)
        let gap = DaysPace.isCameraOff ? 2 : DaysScorer.shared.thin
        if gap > 0 {
            if calmKeptAt.isValid, (sampleBuffer.presentationTimeStamp - calmKeptAt).seconds < gap {
                DaysGovernor.noteVideoFrame(written: true)
                return
            }
            calmKeptAt = sampleBuffer.presentationTimeStamp
        }
        do {
            try DaysGovernor.noteVideoFrame(written: input.append(sampleBuffer))
        } catch {
            logger.info("""
            recorder: video: Append failed with \(writer.error?.localizedDescription ?? "") \
            (status: \(writer.status))
            """)
            daysLog("recorder video append failed \(writer.error?.localizedDescription ?? "") status=\(writer.status.rawValue) \(String(describing: writer.error))")
            stopRunningInternal()
        }
    }

    private func convertAudio(_ sampleBuffer: CMSampleBuffer,
                              _ presentationTimeStamp: CMTime) -> CMSampleBuffer?
    {
        tryConvertAudio(sampleBuffer, presentationTimeStamp, makeConverter: false)
            ?? tryConvertAudio(sampleBuffer, presentationTimeStamp, makeConverter: true)
    }

    private func tryConvertAudio(_ sampleBuffer: CMSampleBuffer,
                                 _ presentationTimeStamp: CMTime,
                                 makeConverter: Bool) -> CMSampleBuffer?
    {
        if makeConverter {
            makeAudioConverter(sampleBuffer.formatDescription)
        }
        guard let converter = audioConverter else {
            return nil
        }
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: UInt32(sampleBuffer.numSamples)
        ) else {
            return nil
        }
        return try? sampleBuffer.withAudioBufferList { list, _ in
            guard let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat,
                bufferListNoCopy: list.unsafePointer
            ) else {
                logger.info("recorder: Failed to create input buffer")
                return nil
            }
            do {
                try converter.convert(to: outputBuffer, from: inputBuffer)
            } catch {
                logger.info("recorder: audio: Convert failed with \(error.localizedDescription)")
                return nil
            }
            return outputBuffer.makeSampleBuffer(presentationTimeStamp)
        }
    }

    private func createAudioWriterInput(sampleBuffer: CMSampleBuffer) -> (any WriterInput)? {
        let sourceFormatHint = sampleBuffer.formatDescription
        var outputSettings: [String: Any] = [:]
        if let sourceFormatHint, let inSourceFormat = sourceFormatHint.audioStreamBasicDescription {
            for (key, value) in audioOutputSettings {
                switch key {
                case AVSampleRateKey:
                    outputSettings[key] = isZero(value) ? inSourceFormat.mSampleRate : value
                case AVNumberOfChannelsKey:
                    outputSettings[key] = isZero(value) ? min(Int(inSourceFormat.mChannelsPerFrame), 2) :
                        value
                default:
                    outputSettings[key] = value
                }
            }
        }
        return makeWriterInput(.audio, outputSettings, sampleBuffer)
    }

    private func getAudioWriterInput(sampleBuffer: CMSampleBuffer) -> (any WriterInput)? {
        if audioWriterInput == nil {
            audioWriterInput = createAudioWriterInput(sampleBuffer: sampleBuffer)
        }
        return audioWriterInput
    }

    private func createVideoWriterInput(sampleBuffer: CMSampleBuffer) -> (any WriterInput)? {
        guard let pixelBuffer = sampleBuffer.imageBuffer else {
            return nil
        }
        var outputSettings: [String: Any] = [:]
        for (key, value) in videoOutputSettings {
            switch key {
            case AVVideoHeightKey:
                outputSettings[key] = isZero(value) ? pixelBuffer.height : value
            case AVVideoWidthKey:
                outputSettings[key] = isZero(value) ? pixelBuffer.width : value
            default:
                outputSettings[key] = value
            }
        }
        driveUploader.event(type: "quality", detail: String(format: "%.2f", daysRecordingQuality()))
        return makeWriterInput(.video, daysRecordingSettings(outputSettings), sampleBuffer)
    }

    private func daysRecordingSettings(_ settings: [String: Any]) -> [String: Any] {
        var settings = settings
        guard let fallback = settings.removeValue(forKey: daysFallbackBitrateKey) as? Int else {
            return settings
        }
        var properties = settings[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
        if let writer, writer.canApply(outputSettings: settings, forMediaType: .video) {
            logger.info("days: recording constant quality \(properties[AVVideoQualityKey] ?? "")")
            return settings
        }
        properties[AVVideoQualityKey] = nil
        properties[AVVideoAverageBitRateKey] = fallback
        properties[kVTCompressionPropertyKey_DataRateLimits as String] = [fallback / 4, 1]
        settings[AVVideoCompressionPropertiesKey] = properties
        logger.info("days: recording constant quality rejected, average \(fallback / 1000) kbps")
        return settings
    }

    private func getVideoWriterInput(sampleBuffer: CMSampleBuffer) -> (any WriterInput)? {
        if videoWriterInput == nil {
            videoWriterInput = createVideoWriterInput(sampleBuffer: sampleBuffer)
        }
        return videoWriterInput
    }

    private func makeWriterInput(_ mediaType: AVMediaType,
                                 _ outputSettings: [String: Any],
                                 _ sampleBuffer: CMSampleBuffer) -> (any WriterInput)?
    {
        guard let writer else {
            return nil
        }
        if let audioStreamBasicDescription = sampleBuffer.formatDescription?.audioStreamBasicDescription {
            logger.debug("""
            recorder: Make writer: Output: \(outputSettings), Input: \(audioStreamBasicDescription)
            """)
        }
        let input = AVAssetWriterInput(
            mediaType: mediaType,
            outputSettings: outputSettings,
            sourceFormatHint: sampleBuffer.formatDescription
        )
        input.expectsMediaDataInRealTime = true
        let writerInput: any WriterInput = if #available(iOS 26, *) {
            ReceiverWriterInput(writer, input)
        } else {
            LegacyWriterInput(writer, input)
        }
        if writer.inputs.count == 2 {
            writer.startWriting()
            writer.startSession(atSourceTime: .zero)
            daysRecorderWriting = true
        }
        return writerInput
    }

    private func makeAudioConverter(_ formatDescription: CMFormatDescription?) {
        guard var streamBasicDescription = formatDescription?.audioStreamBasicDescription else {
            return
        }
        logger.debug("recorder: Creating converter from \(streamBasicDescription)")
        guard let inputFormat = makeAudioFormat(&streamBasicDescription) else {
            return
        }
        if audioOutputFormat == nil {
            audioOutputFormat = AVAudioFormat(
                commonFormat: inputFormat.commonFormat,
                sampleRate: inputFormat.sampleRate,
                channels: min(inputFormat.channelCount, 2),
                interleaved: inputFormat.isInterleaved
            )
        }
        guard let audioOutputFormat else {
            return
        }
        logger.debug("recorder: Input: \(inputFormat), output: \(audioOutputFormat)")
        audioConverter = AVAudioConverter(from: inputFormat, to: audioOutputFormat)
        audioConverter?.channelMap = makeChannelMap(
            numberOfInputChannels: Int(inputFormat.channelCount),
            numberOfOutputChannels: Int(audioOutputFormat.channelCount),
            outputToInputChannelsMap: outputChannelsMap
        )
    }

    private func makeChannelLayout(_ numberOfChannels: UInt32) -> AVAudioChannelLayout? {
        guard numberOfChannels > 2 else {
            return nil
        }
        return AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | numberOfChannels)
    }

    private func makeAudioFormat(_ basicDescription: inout AudioStreamBasicDescription) -> AVAudioFormat? {
        if basicDescription.mFormatID == kAudioFormatLinearPCM,
           kLinearPCMFormatFlagIsBigEndian ==
           (basicDescription.mFormatFlags & kLinearPCMFormatFlagIsBigEndian)
        {
            // ReplayKit audioApp.
            guard basicDescription.mBitsPerChannel == 16 else {
                return nil
            }
            if let layout = makeChannelLayout(basicDescription.mChannelsPerFrame) {
                return AVAudioFormat(
                    commonFormat: .pcmFormatInt16,
                    sampleRate: basicDescription.mSampleRate,
                    interleaved: true,
                    channelLayout: layout
                )
            }
            return AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: basicDescription.mSampleRate,
                channels: basicDescription.mChannelsPerFrame,
                interleaved: true
            )
        }
        if let layout = makeChannelLayout(basicDescription.mChannelsPerFrame) {
            return AVAudioFormat(streamDescription: &basicDescription, channelLayout: layout)
        }
        return AVAudioFormat(streamDescription: &basicDescription)
    }

    private func startRunningInternal(
        url: URL?,
        replay: Bool,
        audioOutputSettings: [String: Any],
        videoOutputSettings: [String: Any]
    ) {
        fileWriterQueue.async {
            self.replay = replay
        }
        self.audioOutputSettings = audioOutputSettings
        self.videoOutputSettings = videoOutputSettings
        guard writer == nil else {
            logger.info("recorder: Will not start recording as it is already running or missing URL")
            return
        }
        reset()
        writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer?.shouldOptimizeForNetworkUse = true
        writer?.outputFileTypeProfile = .mpeg4AppleHLS
        writer?.preferredOutputSegmentInterval = CMTime(seconds: 2)
        writer?.delegate = self
        writer?.initialSegmentStartTime = .zero
        setUrlInternal(url: url)
    }

    private func stopRunningInternal() {
        guard let writer else {
            logger.info("recorder: Will not stop recording as it is not running")
            return
        }
        guard writer.status == .writing else {
            logger.info("recorder: Failed to finish writing \(writer.error?.localizedDescription ?? "")")
            reset()
            fileWriterQueue.async {
                self.keepDoubt(self.fileHandle ?? self.parkedHandle)
                driveUploader.recorderStopped()
                self.sieve.end()
                driveUploader.resume()
            }
            return
        }
        // mediaplaybackd iOS process leaks threads and uses a lot of CPU when calling
        // finishWriting when audio and video has not been appended.
        if hasAudioAndVideoBeenAppended() {
            fileWriterQueue.async {
                self.finishing[ObjectIdentifier(writer)] = self.fileHandle ?? self.parkedHandle
                self.parkedHandle = nil
            }
            writer.finishWriting {
                fileWriterQueue.async {
                    self.keepDoubt(self.finishing[ObjectIdentifier(writer)] ?? nil)
                    driveUploader.recorderStopped()
                    self.delegate?.recorderFinished()
                    self.finishing[ObjectIdentifier(writer)] = nil
                    self.sieve.end()
                    driveUploader.resume()
                    guard self.finishing.isEmpty else {
                        return
                    }
                    let held = self.held
                    self.held = []
                    for (data, type, report) in held {
                        self.output(data, type, report)
                    }
                }
            }
        } else {
            writer.cancelWriting()
            fileWriterQueue.async {
                self.keepDoubt(self.fileHandle ?? self.parkedHandle)
                driveUploader.recorderStopped()
                self.sieve.end()
                driveUploader.resume()
            }
        }
        reset()
    }

    /// The take ends while the filter was not sure yet: what waited belongs to it.
    private func keepDoubt(_ handle: FileHandle?) {
        let rest = sieve.release()
        if !rest.isEmpty {
            handle?.write(rest)
            driveUploader.segment(rest, initial: false)
        }
    }

    private func hasAudioAndVideoBeenAppended() -> Bool {
        nextAudioPresentationTimeStamp.seconds > 0
    }

    private func reset() {
        daysRecorderWriting = false
        DaysScorer.shared.reset()
        DaysFace.shared.stop()
        daysRecorderInputs = "video=\(videoWriterInput != nil) audio=\(audioWriterInput != nil)"
        firstVideoAt = .invalid
        lastAudioAt = .invalid
        silentAudio = false
        silentStart = false
        micBackAt = nil
        writer = nil
        audioWriterInput = nil
        videoWriterInput = nil
        audioConverter = nil
        audioOutputFormat = nil
        basePresentationTimeStamp = .invalid
        calmKeptAt = .invalid
        calm = false
        nextAudioPresentationTimeStamp = .invalid
        fileWriterQueue.async {
            self.fileHandle = nil
            self.initSegment = nil
        }
    }

    private func isReadyForStartWriting(writer: AVAssetWriter) -> Bool {
        writer.inputs.count == 2
    }
}

extension Recorder {
    fileprivate func secondsAgo(_ time: Double) -> Double {
        max(0, CACurrentMediaTime() - origin - time)
    }

    fileprivate func noteFirstFrame(_ time: Double) {
        driveUploader.firstFrame(ms: Int64((Date().timeIntervalSince1970 - secondsAgo(time)) * 1000))
    }

    fileprivate func askWake() {
        wakeAskedAt = CACurrentMediaTime()
        daysLog("sieve: wake, asking for a new take")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .daysEmptyWake, object: nil)
        }
    }
}

extension Notification.Name {
    /// A take can start with the app in the background; the mic is tried again then too.
    static let daysTakeStarts = Notification.Name("daysTakeStarts")
    static let daysEmptyWake = Notification.Name("daysEmptyWake")
    static let daysEmptyPause = Notification.Name("daysEmptyPause")
}

nonisolated(unsafe) var daysRecorderWriting = false
nonisolated(unsafe) var daysRecorderSilent = false
/// The last time the mic gave a sound that is not pure zeros. While iOS holds the mic, AudioUnit feeds zeros to the recorder, so
/// the recorder alone cannot tell a dead mic from a working one.
nonisolated(unsafe) var daysMicHeardAt = Date()
nonisolated(unsafe) var daysRecorderInputs = ""
let daysFallbackBitrateKey = "daysFallbackBitrate"

/// science-ref: Mac VT HEVC re-encode of a 4K phone take, 0.65 ≈ 22 Mbps SSIM 0.990 (Camera-app parity); DataRateLimits
/// makes VT ignore Quality, so there is no peak cap.
func daysRecordingQuality() -> Double {
    let value = UserDefaults.standard.double(forKey: "daysRecordingQuality")
    return value > 0 ? min(value, 1) : 0.65
}

extension Recorder: AVAssetWriterDelegate {
    /// user-req: a mid-take file switch loses no frames; the next writer starts at once and its segments wait
    /// until the finishing writer has flushed its tail into the old file and Drive session.
    func assetWriter(_ writer: AVAssetWriter,
                     didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?)
    {
        fileWriterQueue.async {
            if let handle = self.finishing[ObjectIdentifier(writer)] {
                if let data = self.replay ? segmentData : self.sieve.tail(segmentData, last: true) {
                    handle?.write(data)
                    driveUploader.segment(data, initial: false)
                }
            } else if !self.finishing.isEmpty {
                self.held.append((segmentData, segmentType, segmentReport))
            } else {
                self.output(segmentData, segmentType, segmentReport)
            }
        }
    }

    private func output(_ segmentData: Data, _ segmentType: AVAssetSegmentType, _ segmentReport: AVAssetSegmentReport?) {
        var segmentData = segmentData
        if segmentType == .initialization {
            fileIsNew = true
            sieve.sideDir = createAndGetDirectoryWithoutBackup(name: "DaysEmpty")
            sieve.begin(initSegment: segmentData)
        } else if !replay {
            /// science-ref: while the frames are thinned AVAssetWriter reports a segment with no video as video 0.00+0.00, so only tracks with a duration give the time.
            let reports = (segmentReport?.trackReports ?? []).filter { $0.duration.seconds > 0 }
            guard let start = reports.map(\.earliestPresentationTimeStamp.seconds).min(),
                  let end = reports.map({ $0.earliestPresentationTimeStamp.seconds + $0.duration.seconds }).max()
            else {
                if let data = sieve.tail(segmentData, last: false) {
                    fileHandle?.write(data)
                    driveUploader.segment(data, initial: false)
                }
                return
            }
            let firstWaiting = sieve.heldStart
            switch sieve.offer(segmentData, start: start, end: end) {
            case let .pass(data):
                segmentData = data
                if fileIsNew {
                    fileIsNew = false
                    noteFirstFrame(firstWaiting ?? start)
                }
            case .pause:
                let why = DaysScorer.shared.skippable ? "nobody or no picture, and no voice" : DaysScorer.shared.trimmable ? "still" : "empty"
                daysLog(String(format: "sieve: %@ since %.0f s, take closed, the rest is not kept", why, start))
                driveUploader.event(type: "empty", detail: why == "empty" ? "pause" : why)
                NotificationCenter.default.post(name: .daysEmptyPause, object: sieve.cutSeconds)
                driveUploader.recorderStopped(ago: sieve.cutSeconds)
                fileHandle = nil
                return
            case .hold:
                if sieve.state == .waking, CACurrentMediaTime() - wakeAskedAt > 10 {
                    askWake()
                }
                return
            case .wake:
                askWake()
                return
            }
        }
        fileHandle?.write(segmentData)
        driveUploader.segment(segmentData, initial: segmentType == .initialization)
        if segmentType == .initialization {
            initSegment = segmentData
        }
        if replay {
            switch segmentType {
            case .initialization:
                delegate?.recorderInitSegment(data: segmentData)
            case .separable:
                if let report = segmentReport?.trackReports.first {
                    delegate?.recorderDataSegment(segment: RecorderDataSegment(
                        data: segmentData,
                        startTime: report.earliestPresentationTimeStamp.seconds,
                        duration: report.duration.seconds
                    ))
                }
            default:
                break
            }
        }
    }
}
