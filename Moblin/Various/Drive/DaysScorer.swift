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
    private var gate = DaysGate()
    private var seen: [String: Double] = [:]
    private var dark = false

    private var analyzer: SNAudioStreamAnalyzer?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var audioFrames: AVAudioFramePosition = 0
    private var previous: [Float] = []
    private var reference: [Float] = []
    private var noise: Float = 0
    private var soundFloor: Float = 0
    private var pose: [Bool] = []
    /// Sounds of someone doing something: a still person who makes one is not trimmed. Music is not in the list: a cafe's background music
    /// scored 0.65-0.92 (guitar up to 0.73) in 12 of 12 samples of KB's hour on the sofa, while singing stayed under 0.4.
    static let voices = ["speech", "whispering", "singing", "humming", "rapping", "laughter", "crying_sobbing", "shout", "typing",
                         "typing_computer_keyboard"]
    private var heardRms: Float = -120
    private var lastVision = 0.0
    private var lastFar = 0.0
    private var farCost = 0.0
    private var told = 4.0
    private var lag = 0.0
    private var bucket = Bucket()
    private var minute = Cost()
    private var lastAesthetics = 0.0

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
        return lock.withLock { gate.isEmpty(now) } && Self.enabled
    }

    var droppable: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { gate.canDrop(now) } && Self.enabled
    }

    var trimmable: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { gate.canTrim(now) } && Self.enabled
    }

    var skippable: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { gate.canSkip(now) || gate.canLeave(now) } && Self.enabled
    }

    var thin: Double {
        let now = CACurrentMediaTime()
        return Self.enabled ? lock.withLock { gate.thin(now) } : 0
    }

    var margin: Double {
        lock.withLock { gate.margin }
    }

    var inDoubt: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { gate.inDoubt(now) } && Self.enabled
    }

    var shot: String {
        if calm {
            return "calm"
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

    var woke: String {
        lock.withLock { seen.max { $0.value < $1.value }?.key ?? "-" }
    }

    private func active(_ now: Double) {
        lock.withLock { gate.active(now) }
    }

    static var enabled: Bool {
        !UserDefaults.standard.bool(forKey: "daysScorerOff") && ProcessInfo.processInfo.thermalState != .critical
            && !DaysGovernor.strained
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
        let (enabled, listening): (Bool, Bool) = lock.withLock {
            if now - checkedAt >= 1 {
                checkedAt = now
                audioEnabled = Self.enabled
            }
            return (audioEnabled, gate.listening(now))
        }
        /// user-req: an empty stretch is not uploaded, so once a scene is quiet every audio buffer is heard, not 2 s of each 10.
        guard enabled, listening || now.truncatingRemainder(dividingBy: 10) < 2 else {
            return
        }
        /// user-req: the filter must hear when the phone is hot (KB, 2026-12-09). On 2026-12-08 the hot XS Max heard nothing for whole
        /// takes (rms -120) because loudness was measured behind the same queue as the classifier, so no empty stretch could be cut.
        /// Loudness is now measured here, on every offered buffer, and wakes the gate by itself. A buffer the classifier had to skip
        /// counts as "not heard" only when it was louder than the room, or could not be measured.
        let level = Self.level(sampleBuffer)
        var loud = level == nil
        if let level {
            lock.withLock {
                heardRms = max(heardRms, level)
                if soundFloor == 0 {
                    soundFloor = level
                }
                loud = level > soundFloor + 6
                if level > soundFloor + 15, level > -70 {
                    seen["sound"] = now
                    gate.active(now)
                }
                soundFloor += (level - soundFloor) * (level < soundFloor ? 0.05 : 0.005)
            }
        }
        let accept: Bool = lock.withLock {
            guard audioBacklog < (listening ? 96 : 8) else {
                skipped += 1
                if listening, loud || gate.isBlind(now) {
                    gate.deaf(now)
                }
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
        lock.withLock { gate.reset(CACurrentMediaTime()) }
        queue.async {
            self.flush(force: true)
            self.analyzer = nil
            self.analyzerFormat = nil
            self.previous = []
            self.reference = []
            self.pose = []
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
            /// science-ref: frames of 187 phone takes: a covered lens or a pocket has 98% of the picture under 10 of 255, KB by one dim lamp has 18 and more.
            let blind = DaysPace.isCameraOff || samples.sorted()[samples.count * 98 / 100] < 10
            lock.withLock {
                dark = luma < 30
                gate.sight(now, blind: blind, dark: luma < 30)
            }
            bucket.sharp.append(sharp)
            if previous.count == samples.count {
                let step = Self.diff(samples, previous)
                bucket.motion = max(bucket.motion, step)
                if step > 10 {
                    saw("motion", now)
                }
                if step > 20 {
                    lock.withLock { gate.moved(now) }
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
        lock.withLock { gate.tick(now) }
        if changed {
            active(now)
        }
        minute.pixels += CACurrentMediaTime() - t
        bucket.frames += 1
        minute.frames += 1
        if !DaysGovernor.thermalCalm {
            bucket.hot = true
        }
        let last = lastVision
        guard lock.withLock({ gate.wantsLook(now, last: last) })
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
        // science-ref: KB's labels of 48 stretches, 2026-12-02: typing with only hands in frame is kept; hand pose finds hands in
        // 6 of 6 frames of it and in 0 of 42 frames of the 7 stretches he marked as junk. Body pose fires on empty rooms, so it is not used.
        let hands = VNDetectHumanHandPoseRequest()
        hands.maximumHandCount = 2
        if lock.withLock({ gate.listening(now) }) {
            requests.append(hands)
        }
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
        let hand = (hands.results ?? []).contains { $0.confidence > 0.5 }
        if hand {
            saw("hands", now)
        }
        var person = !faceBoxes.isEmpty || !bodies.isEmpty || hand
        /// user-req: KB films sunrises and sunsets on purpose and keeps them (his marks, 2026-12-02). Nobody is in such a picture and nobody speaks.
        /// science-ref: "sunset_sunrise" is 0.18-0.45 on his sunrise of 2026-11-17 and under 0.03 on the plain lawn under clouds.
        if looked, !person, lock.withLock({ gate.isLeft(now) || gate.isEmpty(now) }) {
            let scene = VNClassifyImageRequest()
            try? VNImageRequestHandler(cvPixelBuffer: image, options: [:]).perform([scene])
            if (scene.results ?? []).contains(where: { $0.identifier == "sunset_sunrise" && $0.confidence > 0.1 }) {
                person = true
                saw("sunset", now)
            }
        }
        if looked, lock.withLock({ person ? gate.wantsPose(now) : gate.listening(now) }) {
            t = CACurrentMediaTime()
            let (found, outline) = DaysPerson.look(VNImageRequestHandler(cvPixelBuffer: image, options: [:]))
            minute.vision += CACurrentMediaTime() - t
            if !person, found {
                person = true
                saw("body", now)
            }
            let same = DaysPerson.overlap(outline, pose) >= 0.5
            pose = same ? pose : outline
            lock.withLock { gate.pose(now, same: same) }
        }
        /// He can be a tenth of the picture high on the far side of a lawn: nobody is there only when the close search agrees.
        var sure = looked
        if looked, !person, !DaysPace.isCameraOff {
            sure = now - lastFar >= lock.withLock { gate.look } - 1
            if sure {
                lastFar = now
                t = CACurrentMediaTime()
                if DaysPerson.far(VNImageRequestHandler(cvPixelBuffer: image, options: [:]),
                                  tall: CVPixelBufferGetHeight(image) > CVPixelBufferGetWidth(image))
                {
                    person = true
                    saw("far body", now)
                }
                let cost = CACurrentMediaTime() - t
                minute.vision += cost
                farCost = farCost == 0 ? cost : farCost * 0.7 + cost * 0.3
                breathe(late: t - now)
            }
        }
        bucket.personHits += person ? 1 : 0
        lock.withLock { gate.look(now, person: person ? true : sure ? false : nil) }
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

    /// The close search may take a seventh of the time. When it gets slower the looks get rarer, on a hot phone by half again, and both
    /// come back by themselves. The XS Max needs about 0.6 s for one, the iPhone 13 0.15 s.
    /// `late`: a look waits behind the sound on the same queue, that is load too.
    private func breathe(late: Double) {
        let hot = ProcessInfo.processInfo.thermalState == .serious ? 1.5 : 1
        lag = lag * 0.7 + min(max(late - 1.5, 0), 30) * 0.3
        let pace = max(4, farCost * 7) * hot + lag
        lock.withLock { gate.pace(pace) }
        if abs(pace - told) > 1.5 {
            told = pace
            daysLog(String(format: "filter: a look every %.0f s, one close search takes %.2f s, thermal=%d", pace, farCost,
                           ProcessInfo.processInfo.thermalState.rawValue))
        }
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
        analyzer?.analyze(pcm, atAudioFramePosition: audioFrames)
        audioFrames += AVAudioFramePosition(pcm.frameLength)
        minute.audio += CACurrentMediaTime() - t
    }

    private func flush(force: Bool) {
        let now = CACurrentMediaTime()
        if bucket.frames > 0, force || now - bucket.start >= 60 {
            bucket.rms = lock.withLock { let v = heardRms; heardRms = -120; return v }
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
            daysLog(String(format: "scorer frames=%d visions=%d vision=%.0fms far=%.0fms pixels=%.1fms aesthetics=%.0fms/min audio=%.0fms/min skipped=%d",
                           minute.frames, minute.visions, minute.vision / Double(max(minute.visions, 1)) * 1000, farCost * 1000, minute.pixels / n * 1000,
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

    private static func level(_ sampleBuffer: CMSampleBuffer) -> Float? {
        guard let asbd = sampleBuffer.formatDescription?.audioStreamBasicDescription, asbd.mFormatID == kAudioFormatLinearPCM,
              let block = sampleBuffer.dataBuffer
        else {
            return nil
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer, length > 0
        else {
            return nil
        }
        var sum: Float = 0
        var count = 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        if isFloat, asbd.mBitsPerChannel == 32 {
            count = length / 4
            pointer.withMemoryRebound(to: Float.self, capacity: count) { p in
                for i in 0 ..< count {
                    sum += p[i] * p[i]
                }
            }
        } else if !isFloat, asbd.mBitsPerChannel == 16 {
            count = length / 2
            pointer.withMemoryRebound(to: Int16.self, capacity: count) { p in
                for i in 0 ..< count {
                    let v = Float(p[i]) / 32768
                    sum += v * v
                }
            }
        } else {
            return nil
        }
        return count > 0 ? 10 * log10(max(sum / Float(count), 1e-12)) : nil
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
        lock.withLock { gate.heard(CACurrentMediaTime()) }
        if confidence > 0.5 {
            saw("speech", CACurrentMediaTime())
        }
        if Self.voices.contains(where: { (result.classification(forIdentifier: $0)?.confidence ?? 0) > 0.5 }) {
            lock.withLock { gate.voice(CACurrentMediaTime()) }
        }
        queue.async {
            self.bucket.speech = max(self.bucket.speech, confidence)
            self.bucket.speechWindows += 1
            self.bucket.speechHits += confidence > 0.5 ? 1 : 0
        }
    }
}

/// science-ref: 2026-12-18 12:48, 17 minutes of KB lying on a sofa (face covered, later only legs) scored as "nobody". On frames of KB's
/// labelled stretches and of empty rooms the person mask is over 0.04 of the frame for a lying body and 0.000 in 18 of 18 junk frames;
/// it misses people far away, whom the whole-body search finds (over 0.55, none in junk). It runs only after the cheap search found nobody.
enum DaysPerson {
    static let grid = 48

    /// The outline is the mask on a 48 x 48 grid, empty when the person is too small or far for a mask.
    /// science-ref: KB's hour on the sofa (2026-12-18 13:12, a frame every 35 s): one pose overlaps itself 0.51-0.98, a new pose under 0.5.
    static func overlap(_ a: [Bool], _ b: [Bool]) -> Double {
        guard a.count == b.count, !a.isEmpty else {
            return 0
        }
        var both = 0, any = 0
        for i in a.indices {
            both += a[i] && b[i] ? 1 : 0
            any += a[i] || b[i] ? 1 : 0
        }
        return any == 0 ? 0 : Double(both) / Double(any)
    }

    /// science-ref: 2027-01-02 09:00, KB on a lawn 20 m away: the whole-picture search found him in 74 of 128 pictures, 21 overlapping
    /// windows in 128 of 128, and in none of the 150 empty ones.
    static func far(_ handler: VNImageRequestHandler, tall: Bool) -> Bool {
        let (columns, rows) = tall ? (3, 7) : (7, 3)
        let width = 2 / Double(columns + 1), height = 2 / Double(rows + 1)
        let windows = (0 ..< rows * columns).map { n in
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            request.regionOfInterest = CGRect(x: Double(n % columns) * width / 2, y: Double(n / columns) * height / 2, width: width, height: height)
            return request
        }
        try? handler.perform(windows)
        return windows.contains { ($0.results ?? []).contains { $0.confidence > 0.5 } }
    }

    static func look(_ handler: VNImageRequestHandler) -> (found: Bool, outline: [Bool]) {
        let whole = VNDetectHumanRectanglesRequest()
        whole.upperBodyOnly = false
        let mask = VNGeneratePersonSegmentationRequest()
        mask.qualityLevel = .balanced
        mask.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? handler.perform([whole, mask])
        let body = (whole.results ?? []).contains { $0.confidence > 0.5 }
        guard let buffer = mask.results?.first?.pixelBuffer else {
            return (body, [])
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            return (body, [])
        }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        var hits = 0
        for y in 0 ..< height {
            for x in 0 ..< width where base[y * stride + x] > 128 {
                hits += 1
            }
        }
        guard hits * 100 > width * height else {
            return (body, [])
        }
        var outline: [Bool] = []
        for y in 0 ..< grid {
            for x in 0 ..< grid {
                outline.append(base[(y * height + height / 2) / grid * stride + (x * width + width / 2) / grid] > 128)
            }
        }
        return (true, outline)
    }
}
