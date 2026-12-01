import AVFoundation
import CoreMedia
import QuartzCore
import SoundAnalysis
import Vision

/// user-req: score every take on the fly, one record per minute (faces, people, speech, sharpness, motion, beauty) so later curation can rank
/// what matters; never block or heat up the recorder.
final class DaysScorer: NSObject, @unchecked Sendable {
    static let shared = DaysScorer()
    private static let grid = 48

    private let queue = DispatchQueue(label: "days.scorer", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var lastVideo = 0.0
    private var audioBacklog = 0
    private var skipped = 0
    private var checkedAt = 0.0
    private var audioEnabled = false
    private var lastActive = 0.0
    private var lastScored = 0.0
    private var seen: [String: Double] = [:]
    private var dark = false

    private var analyzer: SNAudioStreamAnalyzer?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var audioFrames: AVAudioFramePosition = 0
    private var previous: [Float] = []
    private var reference: [Float] = []
    private var noise: Float = 0
    private var lastVision = 0.0
    private var bucket = Bucket()
    private var minute = Cost()
    private var lastAesthetics = 0.0
    private var personAt = 0.0
    private var emptyAt = 0.0
    private var emptySince = 0.0
    private var emptyLooks = 0

    private struct Bucket {
        var start = 0.0
        var frames = 0
        var faces = 0
        var face: Float = 0
        var human: Float = 0
        var sharp: [Float] = []
        var luma: Float = 0
        var motion: Float = 0
        var speech = 0.0
        var faceHits = 0
        var personHits = 0
        var visions = 0
        var changes = 0
        var hot = false
        var speechHits = 0
        var speechWindows = 0
        var rms: Float = -120
        var aesthetics: Float?
        var utility: Bool?
    }

    private struct Cost {
        var start = 0.0
        var vision = 0.0
        var pixels = 0.0
        var aesthetics = 0.0
        var audio = 0.0
        var frames = 0
        var visions = 0
    }

    var calm: Bool {
        let now = CACurrentMediaTime()
        /// user-req: never thin the frames while someone is in the shot: calm needs 60 s of looks (4 or more, the last within 45 s)
        /// that all found no face and no body; one look with a person starts the count again.
        /// science-ref: replay on 56 h of KB's phone takes at a 10 s look: 60 s leaves 0.16 h of calm with a person clearly in frame (30 s: 0.39 h).
        return lock.withLock {
            lastActive > 0 && now - lastScored < 3 && now - lastActive > 20
                && emptySince > 0 && now - emptySince >= 60 && emptyLooks >= 4 && now - emptyAt < 45
        } && Self.enabled
    }

    var deepCalm: Bool {
        let now = CACurrentMediaTime()
        return calm && lock.withLock { now - lastActive > 180 }
    }

    var shot: String {
        if calm {
            return "calm · 2 fps"
        }
        let now = CACurrentMediaTime()
        let (seen, dark) = lock.withLock { (self.seen, self.dark) }
        let parts = ["face", "speech", "motion"].filter { now - (seen[$0] ?? 0) < 10 } + (dark ? ["dark"] : [])
        return parts.isEmpty ? "still" : parts.joined(separator: " · ")
    }

    private func saw(_ what: String, _ now: Double) {
        lock.withLock { seen[what] = now }
        active(now)
    }

    private func active(_ now: Double) {
        lock.withLock { lastActive = max(lastActive, now) }
    }

    static var enabled: Bool {
        !UserDefaults.standard.bool(forKey: "daysScorerOff") && ProcessInfo.processInfo.thermalState != .critical
    }

    func offerVideo(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        let take: Bool = lock.withLock {
            guard now - lastVideo >= 1 else {
                return false
            }
            lastVideo = now
            guard !busy else {
                skipped += 1
                return false
            }
            busy = true
            return true
        }
        guard take else {
            return
        }
        guard let image = sampleBuffer.imageBuffer, Self.enabled else {
            lock.withLock { busy = false }
            return
        }
        queue.async {
            self.scoreFrame(image, now: now)
            self.lock.withLock { self.busy = false }
        }
    }

    func offerAudio(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        let enabled: Bool = lock.withLock {
            if now - checkedAt >= 1 {
                checkedAt = now
                audioEnabled = Self.enabled
            }
            return audioEnabled
        }
        guard enabled, now.truncatingRemainder(dividingBy: 10) < 2 else {
            return
        }
        let accept: Bool = lock.withLock {
            guard audioBacklog < 8 else {
                skipped += 1
                return false
            }
            audioBacklog += 1
            return true
        }
        guard accept else {
            return
        }
        queue.async {
            if let pcm = self.pcm(sampleBuffer) {
                self.analyze(pcm)
            }
            self.lock.withLock { self.audioBacklog -= 1 }
        }
    }

    func reset() {
        lock.withLock {
            lastActive = CACurrentMediaTime()
            personAt = 0
            emptyAt = 0
            emptySince = 0
            emptyLooks = 0
        }
        queue.async {
            self.flush(force: true)
            self.analyzer = nil
            self.analyzerFormat = nil
            self.previous = []
            self.reference = []
            self.lastVision = 0
            self.bucket = Bucket()
        }
    }

    private func scoreFrame(_ image: CVPixelBuffer, now: Double) {
        if bucket.start == 0 {
            bucket.start = now
        }
        if minute.start == 0 {
            minute.start = now
        }
        var t = CACurrentMediaTime()
        var changed = reference.isEmpty
        if let (luma, sharp, samples) = Self.pixels(image) {
            bucket.luma += luma
            lock.withLock { dark = luma < 30 }
            bucket.sharp.append(sharp)
            if previous.count == samples.count {
                let step = Self.diff(samples, previous)
                bucket.motion = max(bucket.motion, step)
                if step > 10 {
                    saw("motion", now)
                }
                let fromReference = Self.diff(samples, reference)
                if fromReference > max(6, noise * 3) {
                    changed = true
                    bucket.changes += 1
                } else {
                    noise = noise * 0.9 + step * 0.1
                }
            }
            previous = samples
            if changed {
                reference = samples
            }
        }
        lock.withLock { lastScored = now }
        if changed {
            active(now)
        }
        minute.pixels += CACurrentMediaTime() - t
        bucket.frames += 1
        minute.frames += 1
        if !DaysGovernor.thermalCalm {
            bucket.hot = true
        }
        let quiet = lock.withLock { now - lastActive > 8 }
        guard quiet && now - lastVision >= 10
            || (DaysGovernor.thermalCalm ? changed && now - lastVision >= 2 || now - lastVision >= 15 : now - lastVision >= 30)
        else {
            flush(force: false)
            return
        }
        lastVision = now
        t = CACurrentMediaTime()
        let faces = VNDetectFaceRectanglesRequest()
        let humans = VNDetectHumanRectanglesRequest()
        var requests: [VNRequest] = [faces, humans]
        var aesthetics: VNRequest?
        if #available(iOS 18.0, *), now - lastAesthetics >= 60 {
            aesthetics = VNCalculateImageAestheticsScoresRequest()
            lastAesthetics = now
        }
        let looked = (try? VNImageRequestHandler(cvPixelBuffer: image, options: [:]).perform(requests)) != nil
        minute.vision += CACurrentMediaTime() - t
        minute.visions += 1
        bucket.visions += 1
        let faceBoxes = faces.results ?? []
        bucket.faces = max(bucket.faces, faceBoxes.count)
        bucket.faceHits += faceBoxes.isEmpty ? 0 : 1
        let face = faceBoxes.map { Float($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0
        bucket.face = max(bucket.face, face)
        if face >= 0.005 {
            saw("face", now)
        }
        let bodies = humans.results ?? []
        bucket.human = max(bucket.human, bodies.map { Float($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0)
        if !faceBoxes.isEmpty || !bodies.isEmpty {
            lock.withLock {
                personAt = now
                emptySince = 0
                emptyLooks = 0
            }
            bucket.personHits += 1
            active(now)
        } else if looked {
            lock.withLock {
                emptyAt = now
                emptySince = emptySince > 0 ? emptySince : now
                emptyLooks += 1
            }
        }
        if let aesthetics {
            t = CACurrentMediaTime()
            requests = [aesthetics]
            try? VNImageRequestHandler(cvPixelBuffer: image, options: [:]).perform(requests)
            minute.aesthetics += CACurrentMediaTime() - t
            if #available(iOS 18.0, *), let result = (aesthetics as? VNCalculateImageAestheticsScoresRequest)?.results?.first {
                bucket.aesthetics = result.overallScore
                bucket.utility = result.isUtility
            }
        }
        flush(force: false)
    }

    private static func diff(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else {
            return 0
        }
        var sum: Float = 0
        for i in a.indices {
            sum += abs(a[i] - b[i])
        }
        return sum / Float(a.count)
    }

    private func analyze(_ pcm: AVAudioPCMBuffer) {
        let t = CACurrentMediaTime()
        if analyzerFormat != pcm.format {
            analyzer = SNAudioStreamAnalyzer(format: pcm.format)
            analyzerFormat = pcm.format
            audioFrames = 0
            if let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) {
                request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 48000)
                try? analyzer?.add(request, withObserver: self)
            }
        }
        if let data = pcm.floatChannelData?[0] {
            var sum: Float = 0
            for i in 0 ..< Int(pcm.frameLength) {
                sum += data[i] * data[i]
            }
            let rms = 10 * log10(max(sum / Float(max(pcm.frameLength, 1)), 1e-12))
            bucket.rms = max(bucket.rms, rms)
        }
        analyzer?.analyze(pcm, atAudioFramePosition: audioFrames)
        audioFrames += AVAudioFramePosition(pcm.frameLength)
        minute.audio += CACurrentMediaTime() - t
    }

    private func flush(force: Bool) {
        let now = CACurrentMediaTime()
        if bucket.frames > 0, force || now - bucket.start >= 60 {
            let sharp = bucket.sharp.isEmpty ? -1 : bucket.sharp.sorted()[bucket.sharp.count / 2]
            var detail = String(format: "{\"faces\":%d,\"face\":%.4f,\"human\":%.4f,\"speech\":%.2f,\"rms\":%.0f,\"sharp\":%.1f,\"luma\":%.0f,\"motion\":%.1f,\"face_share\":%.2f,\"speech_share\":%.2f,\"changes\":%d,\"hot\":%@",
                                bucket.faces, bucket.face, bucket.human, bucket.speech, bucket.rms, sharp,
                                bucket.luma / Float(bucket.frames), bucket.motion,
                                Float(bucket.faceHits) / Float(max(bucket.visions, 1)),
                                Float(bucket.speechHits) / Float(max(bucket.speechWindows, 1)), bucket.changes,
                                bucket.hot ? "true" : "false")
            detail += String(format: ",\"person_share\":%.2f", Float(bucket.personHits) / Float(max(bucket.visions, 1)))
            if let aesthetics = bucket.aesthetics {
                detail += String(format: ",\"aesthetics\":%.2f,\"utility\":%@", aesthetics, bucket.utility == true ? "true" : "false")
            }
            driveUploader.event(type: "score", detail: detail + "}")
            bucket = Bucket(start: now)
        }
        if minute.frames > 0, now - minute.start >= 60 {
            let n = Double(minute.frames)
            let skipped = lock.withLock {
                let value = self.skipped
                self.skipped = 0
                return value
            }
            daysLog(String(format: "scorer frames=%d visions=%d vision=%.0fms pixels=%.1fms aesthetics=%.0fms/min audio=%.0fms/min skipped=%d",
                           minute.frames, minute.visions, minute.vision / Double(max(minute.visions, 1)) * 1000, minute.pixels / n * 1000,
                           minute.aesthetics * 1000, minute.audio * 1000, skipped))
            minute = Cost(start: now)
        }
    }

    private static func pixels(_ image: CVPixelBuffer) -> (Float, Float, [Float])? {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(image)
        let planar = CVPixelBufferIsPlanar(image)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image) else {
            return nil
        }
        let width = planar ? CVPixelBufferGetWidthOfPlane(image, 0) : CVPixelBufferGetWidth(image)
        let height = planar ? CVPixelBufferGetHeightOfPlane(image, 0) : CVPixelBufferGetHeight(image)
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let step = format == kCVPixelFormatType_32BGRA ? 4 : 1
        let channel = format == kCVPixelFormatType_32BGRA ? 1 : 0
        guard width > grid + 2, height > grid + 2, step == 4 || planar else {
            return nil
        }
        func value(_ x: Int, _ y: Int) -> Float {
            Float(bytes[y * stride + x * step + channel])
        }
        var samples: [Float] = []
        samples.reserveCapacity(grid * grid)
        var sum: Float = 0
        var laplacian: Float = 0
        for gy in 0 ..< grid {
            let y = 1 + gy * (height - 2) / grid
            for gx in 0 ..< grid {
                let x = 1 + gx * (width - 2) / grid
                let center = value(x, y)
                let edge = 4 * center - value(x - 1, y) - value(x + 1, y) - value(x, y - 1) - value(x, y + 1)
                laplacian += edge * edge
                sum += center
                samples.append(center)
            }
        }
        let count = Float(grid * grid)
        return (sum / count, laplacian / count, samples)
    }

    private func pcm(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sampleBuffer.formatDescription,
              var asbd = description.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: &asbd)
        else {
            return nil
        }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        source.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: source.mutableAudioBufferList) == noErr
        else {
            return nil
        }
        guard format.commonFormat != .pcmFormatFloat32 || format.channelCount != 1 else {
            return source
        }
        if converter?.inputFormat != format {
            converter = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)
                .flatMap { AVAudioConverter(from: format, to: $0) }
        }
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: frames) else {
            return nil
        }
        try? converter.convert(to: out, from: source)
        return out
    }
}

extension DaysScorer: SNResultsObserving {
    func request(_: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult, let speech = result.classification(forIdentifier: "speech") else {
            return
        }
        let confidence = speech.confidence
        if confidence > 0.5 {
            saw("speech", CACurrentMediaTime())
        }
        queue.async {
            self.bucket.speech = max(self.bucket.speech, confidence)
            self.bucket.speechWindows += 1
            self.bucket.speechHits += confidence > 0.5 ? 1 : 0
        }
    }
}
