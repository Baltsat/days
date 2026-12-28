import AVFoundation
import Foundation

/// user-req: the front camera records its own file next to the main take (angle "face", stem `<stamp>_webcam`),
/// never composited into the main frame; a failure here never touches the main take.
final class DaysFace: @unchecked Sendable {
    static let shared = DaysFace()
    static let key = "daysFaceCamera"
    static let bitrate = 2_500_000

    private let queue = DispatchQueue(label: "days.face", qos: .utility)
    private let lock = NSLock()
    private var camera: UUID?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var take: String?
    private var path: URL?
    private var size = CGSize.zero
    private var checkedAt = 0.0
    private var frames = 0
    private var dropped = 0
    private var used: Set<String> = []

    /// A take cut off by iOS leaves its face file here with no one to send it. It runs on the writer's queue before any new file.
    private init() {
        queue.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "mp4" {
                let name = file.deletingPathExtension().lastPathComponent
                driveUploader.requeue(name: name, startMs: daysScreenStartMs(name), path: file.path, width: 1280, height: 720)
            }
        }
    }

    private static let folder = URL.documentsDirectory.appending(component: "Face")

    static var supported: Bool {
        AVCaptureMultiCamSession.isMultiCamSupported
    }

    static var wanted: Bool {
        supported && UserDefaults.standard.bool(forKey: key)
    }

    /// Off in the middle of a take only stops the frames: the file stays open till the take ends, so on again goes on in it.
    func use(camera: UUID?) {
        lock.withLock { self.camera = camera }
    }

    func accepts(_ id: UUID?) -> Bool {
        guard let id else {
            return false
        }
        return lock.withLock { camera == id }
    }

    func append(_ buffer: CMSampleBuffer) {
        queue.async {
            self.write(buffer)
        }
    }

    func stop() {
        queue.async {
            self.close()
        }
    }

    private func write(_ buffer: CMSampleBuffer) {
        let now = buffer.presentationTimeStamp.seconds
        if now - checkedAt > 1 || writer == nil {
            checkedAt = now
            let current = DaysPace.isRecording ? UserDefaults(suiteName: moblinAppGroup)?.string(forKey: "daysTake") : nil
            if current != take {
                close()
                if let current, !used.contains(current) {
                    open(current, buffer)
                }
            }
        }
        guard let writer, let input else {
            return
        }
        if writer.status == .unknown {
            guard writer.startWriting() else {
                daysLog("face writer failed \(writer.error?.localizedDescription ?? "")")
                abandon()
                return
            }
            writer.startSession(atSourceTime: buffer.presentationTimeStamp)
        }
        guard writer.status == .writing else {
            daysLog("face writer status \(writer.status.rawValue) \(writer.error?.localizedDescription ?? "")")
            abandon()
            return
        }
        if input.isReadyForMoreMediaData, input.append(buffer) {
            frames += 1
        } else {
            dropped += 1
        }
    }

    private func open(_ phone: String, _ buffer: CMSampleBuffer) {
        guard phone.hasSuffix("_phone"), let format = buffer.formatDescription else {
            return
        }
        let dims = format.dimensions
        let name = String(phone.dropLast("_phone".count)) + "_webcam"
        let dir = Self.folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(component: "\(name).mp4")
        used.insert(phone)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            writer.shouldOptimizeForNetworkUse = false
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: Int(dims.width),
                AVVideoHeightKey: Int(dims.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: DaysFace.bitrate,
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoMaxKeyFrameIntervalDurationKey: 2,
                ],
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                daysLog("face writer cannot add input")
                return
            }
            writer.add(input)
            self.writer = writer
            self.input = input
            take = phone
            path = url
            size = CGSize(width: Int(dims.width), height: Int(dims.height))
            frames = 0
            dropped = 0
            daysLog("face start \(name) \(dims.width)x\(dims.height)")
        } catch {
            daysLog("face writer error \(error)")
        }
    }

    private func abandon() {
        writer?.cancelWriting()
        writer = nil
        input = nil
        take = nil
        if let path {
            try? FileManager.default.removeItem(at: path)
        }
        path = nil
    }

    private func close() {
        guard let writer, let input, let path, let take else {
            take = nil
            return
        }
        self.writer = nil
        self.input = nil
        self.path = nil
        self.take = nil
        let name = String(take.dropLast("_phone".count)) + "_webcam"
        let size = size
        let frames = frames
        let dropped = dropped
        guard writer.status == .writing else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: path)
            return
        }
        input.markAsFinished()
        writer.finishWriting {
            daysLog("face done \(name) frames=\(frames) dropped=\(dropped) status=\(writer.status.rawValue)")
            guard writer.status == .completed else {
                return
            }
            driveUploader.requeue(name: name, startMs: daysScreenStartMs(name), path: path.path,
                                  width: Int(size.width), height: Int(size.height))
        }
    }
}
