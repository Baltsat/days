import AVFoundation
import Combine
import Foundation
import SwiftUI

private let daysIndexFolderKey = "daysIndexFolderId"
private let daysIndexPhoneFileKey = "daysIndexPhoneFileId"
private let daysIndexMacFileKey = "daysIndexMacFileId"
private let daysIndexPhoneNameKey = "daysIndexPhoneName"

private var daysPhoneIndexName: String {
    if let name = UserDefaults.standard.string(forKey: daysIndexPhoneNameKey) {
        return name
    }
    var info = utsname()
    uname(&info)
    let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    let name = UserDefaults.standard.string(forKey: daysIndexPhoneFileKey) != nil
        ? "iphone.json"
        : "iphone-\(model.lowercased().replacingOccurrences(of: ",", with: "-")).json"
    UserDefaults.standard.set(name, forKey: daysIndexPhoneNameKey)
    return name
}
private let daysIndexSpritesKey = "daysIndexSprites"
private let daysSpriteTriesKey = "daysIndexSpriteTries"
private let daysIndexEndsKey = "daysIndexEnds2"
private let daysIndexDurationsKey = "daysIndexDurations"
private let daysIndexDurTriesKey = "daysIndexDurTries2"
private let daysIndexRepairedKey = "daysIndexRepaired1"
private let daysEstimateBitrate = 8_000_000.0
private let daysIndexThumbsKey = "daysIndexThumbs"
private let daysIndexHistoryKey = "daysIndexPhoneHistory"
private let daysThumbTriesKey = "daysIndexThumbTries2"
private let daysIndexThumbFolderKey = "daysIndexThumbFolderId"
private let daysPhoneTitlesKey = "daysPhoneTitles"
private let daysTitleTriesKey = "daysTitleTries"
private let daysFoundOnDriveKey = "daysFoundOnDrive"
private let daysStaleMs: Int64 = 180_000
private let daysMergeGapMs: Int64 = 10000
private let daysPremiere = (year: 2026, month: 10, day: 19)

private func daysNull(_ value: String?) -> Any {
    if let value {
        return value
    }
    return NSNull()
}

struct DaysLiveAngle {
    var angle: String
    var youtube: String?
    var thumbs: [String] = []
    var sprite: DaysSprite?
}

struct DaysAngle: Equatable {
    var angle: String
    var youtube: String?
    var youtubeOffset = 0
    /// Seconds of the take that the video leaves out: [from, to].
    var youtubeCuts: [[Int]] = []
    var driveId: String?
    var bytes: Int64
    var uploaded: Int64
    var thumbs: [String] = []
    var sprite: DaysSprite?
    var tag = ""

    var label: String {
        switch angle {
        case "screen": "Screen"
        case "face": "Face"
        default: "iPhone"
        }
    }
}

struct DaysPlaceTag: Equatable {
    var name: String
    var lat: Double
    var lon: Double

    init(name: String, lat: Double, lon: Double) {
        self.name = name
        self.lat = lat
        self.lon = lon
    }

    init?(_ dict: Any?) {
        guard let dict = dict as? [String: Any], let name = dict["name"] as? String,
              let lat = (dict["lat"] as? NSNumber)?.doubleValue, let lon = (dict["lon"] as? NSNumber)?.doubleValue
        else {
            return nil
        }
        self.init(name: name, lat: lat, lon: lon)
    }

    var dict: [String: Any] {
        ["name": name, "lat": lat, "lon": lon]
    }
}

let daysPlacesKey = "daysPlaces"

func daysStoredPlaces() -> [String: [DaysPlaceTag]] {
    (UserDefaults.standard.dictionary(forKey: daysPlacesKey) as? [String: [[String: Any]]] ?? [:])
        .mapValues { $0.compactMap(DaysPlaceTag.init) }
}

struct DaysRawScene {
    var session: String
    var startMs: Int64
    var endMs: Int64?
    var failed: Bool
    var angles: [DaysAngle]
    var endEst = false
    var places: [DaysPlaceTag] = []
}

struct DaysRawLive {
    var session: String
    var startMs: Int64
    var angles: [DaysLiveAngle]
}

private let daysYouTubeMapKey = "daysYouTubeVodMap"

private let daysYouTubeOffsetsKey = "daysYouTubeVodOffsets"

func daysVodKey(session: String, angle: String) -> String {
    let stream = angle == "face" ? "webcam" : angle
    return session.hasSuffix("_\(stream)") ? session : "\(session)_\(stream)"
}

func daysVodId(_ map: [String: String], session: String, angle: String) -> String? {
    map[daysVodKey(session: session, angle: angle)]
}

struct DaysLifeDay: Decodable, Equatable {
    let d: String
    let rec: Int
    let awake: Int
    let pct: Double
}

struct DaysAchievement: Decodable, Equatable {
    let id: String
    let t: String
    let sub: String
}

struct DaysLife: Decodable, Equatable {
    let days: [DaysLifeDay]
    let streak: Int
    let best: Double
    let today: Double
    let avg7: Double
    let prev7: Double
    let total_h: Int
    let ach: [DaysAchievement]
}

struct DaysRawIndex {
    var device: String
    var life: DaysLife?
    var tz: String
    var updatedMs: Int64
    var live: DaysRawLive?
    var scenes: [DaysRawScene]
    var titles: [String: String] = [:]

    init(device: String, tz: String, updatedMs: Int64, live: DaysRawLive?, scenes: [DaysRawScene]) {
        self.device = device
        self.tz = tz
        self.updatedMs = updatedMs
        self.live = live
        self.scenes = scenes
    }

    init?(data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        device = root["device"] as? String ?? ""
        titles = root["titles"] as? [String: String] ?? [:]
        life = root["life"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { try? JSONDecoder().decode(DaysLife.self, from: $0) }
        tz = root["tz"] as? String ?? TimeZone.current.identifier
        updatedMs = (root["updated_ms"] as? NSNumber)?.int64Value ?? 0
        if let live = root["live"] as? [String: Any] {
            self.live = DaysRawLive(
                session: live["session"] as? String ?? "",
                startMs: (live["start_ms"] as? NSNumber)?.int64Value ?? 0,
                angles: (live["angles"] as? [[String: Any]] ?? []).map {
                    DaysLiveAngle(angle: $0["angle"] as? String ?? "",
                                  youtube: $0["youtube"] as? String,
                                  thumbs: $0["thumbs"] as? [String] ?? [],
                                  sprite: ($0["sprite"] as? [String: Any]).flatMap { DaysSprite($0) })
                }
            )
        } else {
            live = nil
        }
        scenes = (root["scenes"] as? [[String: Any]] ?? []).map { scene in
            DaysRawScene(
                session: scene["session"] as? String ?? "",
                startMs: (scene["start_ms"] as? NSNumber)?.int64Value ?? 0,
                endMs: (scene["end_ms"] as? NSNumber)?.int64Value,
                failed: scene["failed"] as? Bool ?? false,
                angles: (scene["angles"] as? [[String: Any]] ?? []).map {
                    DaysAngle(angle: $0["angle"] as? String ?? "",
                              youtube: $0["youtube"] as? String,
                              driveId: $0["drive_id"] as? String,
                              bytes: ($0["bytes"] as? NSNumber)?.int64Value ?? 0,
                              uploaded: ($0["uploaded"] as? NSNumber)?.int64Value ?? 0,
                              thumbs: $0["thumbs"] as? [String] ?? [],
                              sprite: ($0["sprite"] as? [String: Any]).flatMap { DaysSprite($0) })
                },
                endEst: scene["end_est"] as? Bool ?? false,
                places: (scene["places"] as? [Any])?.compactMap(DaysPlaceTag.init)
                    ?? DaysPlaceTag(scene["place"]).map { [$0] } ?? []
            )
        }
    }

    func encoded() -> Data? {
        let null = NSNull()
        var root: [String: Any] = [
            "v": 1,
            "device": device,
            "tz": tz,
            "updated_ms": updatedMs,
            "live": null,
        ]
        if let live {
            root["live"] = [
                "session": live.session,
                "start_ms": live.startMs,
                "angles": live.angles.map { angle -> [String: Any] in
                    var out: [String: Any] = ["angle": angle.angle, "youtube": daysNull(angle.youtube), "thumbs": angle.thumbs]
                    if let sprite = angle.sprite {
                        out["sprite"] = sprite.dict
                    }
                    return out
                },
            ]
        }
        root["scenes"] = scenes.map { scene -> [String: Any] in
            var out: [String: Any] = [
                "session": scene.session,
                "start_ms": scene.startMs,
                "end_ms": scene.endMs ?? null,
                "failed": scene.failed,
                "angles": scene.angles.map { angle -> [String: Any] in
                    var out: [String: Any] = [
                        "angle": angle.angle,
                        "youtube": daysNull(angle.youtube),
                        "drive_id": daysNull(angle.driveId),
                        "thumbs": angle.thumbs,
                        "bytes": angle.bytes,
                        "uploaded": angle.uploaded,
                    ]
                    if let sprite = angle.sprite {
                        out["sprite"] = sprite.dict
                    }
                    return out
                },
            ]
            if scene.endEst {
                out["end_est"] = true
            }
            if let place = scene.places.first {
                out["place"] = place.dict
            }
            if scene.places.count > 1 {
                out["places"] = scene.places.map(\.dict)
            }
            return out
        }
        if !titles.isEmpty {
            root["titles"] = titles
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }
}

struct DaysScene: Identifiable {
    var id: String
    var startMs: Int64
    var endMs: Int64?
    var angles: [DaysAngle]
    var number = 0
    var live: Bool
    var sessions: [String] = []
    var title: String?

    func isShort(now: Int64) -> Bool {
        endMs != nil && durationMs(now: now) < 60000
    }

    var safe: Bool {
        endMs != nil && angles.allSatisfy { $0.bytes > 0 && $0.uploaded >= $0.bytes }
    }

    var leftBytes: Int64 {
        angles.reduce(0) { $0 + max($1.bytes - $1.uploaded, 0) }
    }

    func durationMs(now: Int64) -> Int64 {
        max((endMs ?? now) - startMs, 0)
    }

    func angle(_ name: String) -> DaysAngle? {
        angles.first { $0.angle == name }
    }

    var youtubeId: String? {
        ["screen", "face", "phone"].compactMap { angle($0)?.youtube }.first
    }

    var present: [DaysAngle] {
        ["screen", "face", "phone"].compactMap { angle($0) }
    }
}

struct DaysEpisode: Identifiable {
    var id: String
    var day: Date
    var season: Int
    var number: Int
    var scenes: [DaysScene]
    var failed: Int

    var leftBytes: Int64 {
        scenes.reduce(0) { $0 + $1.leftBytes }
    }

    func durationMs(now: Int64) -> Int64 {
        scenes.reduce(0) { $0 + $1.durationMs(now: now) }
    }

    var angleLabels: String {
        let names = ["screen", "face", "phone"].filter { name in
            scenes.contains { $0.angle(name) != nil }
        }
        return names.map { DaysAngle(angle: $0, bytes: 0, uploaded: 0).label }.joined(separator: " + ")
    }
}

struct DaysSeason: Identifiable {
    var n: Int
    var start: Date
    var episodes: [DaysEpisode]

    var id: Int {
        n
    }

    func totalMs(now: Int64) -> Int64 {
        episodes.reduce(0) { $0 + $1.durationMs(now: now) }
    }
}

struct DaysVerdict {
    enum Tone { case red, amber, green, quiet }

    var text: String
    var tone: Tone

    var color: Color {
        switch tone {
        case .red: DaysUI.red
        case .amber: DaysUI.amber
        case .green: DaysUI.green
        case .quiet: DaysUI.muted
        }
    }
}

@MainActor
final class DaysIndex: ObservableObject {
    private var requeued = Set<String>()
    private var lastHistory: Data?
    private var stallRestarts = 0
    private var lastStallRestart = Date.distantPast
    private var probed = Set<String>()
    private var sweptAt = Date.distantPast
    static let shared = DaysIndex()

    @Published private(set) var mac: DaysRawIndex?
    @Published private(set) var otherPhones: [DaysRawIndex] = []
    @Published private(set) var phone = DaysRawIndex(device: "iphone",
                                                     tz: TimeZone.current.identifier,
                                                     updatedMs: 0,
                                                     live: nil,
                                                     scenes: [])
    @Published private(set) var seasons: [DaysSeason] = []
    @Published private(set) var today = DaysEpisode(id: "", day: Date(), season: 1, number: 1, scenes: [], failed: 0)
    @Published private(set) var macLive: DaysRawLive?
    @Published private(set) var phoneRecording = false

    private let api = DriveApi()
    private var model: Model?
    private var cancellables: Set<AnyCancellable> = []
    private var pullTimer: Timer?
    private var pushTimer: Timer?
    private var recordingStartMs: Int64 = 0
    private var rate = 0.0
    private var lastLeft: (bytes: Int64, at: Date)?
    private var progressAt = Date()
    private var fixtures = false
    private var thumbTimer: Timer?
    private var frameTimer: Timer?
    private var liveFrames: [UIImage] = []
    private var spriteBusy = false
    private var wasRecording = false
    private var resolving = false
    private var thumbsMap: [String: [String]] = [:]
    private var youTubeOffsets = UserDefaults.standard.dictionary(forKey: daysYouTubeOffsetsKey) as? [String: Int] ?? [:]
    private var youTubeMap = UserDefaults.standard.dictionary(forKey: daysYouTubeMapKey) as? [String: String] ?? [:]
    private var seeded = false
    private var linkKeyFetched = false
    private var generating = false
    private var titling = false
    private var pulls = 0
    private(set) var tz = TimeZone.current

    var totalLeft: Int64 {
        seasons.flatMap(\.episodes).reduce(0) { $0 + $1.leftBytes }
    }

    var leftEta: String? {
        let left = totalLeft
        guard left > 0, rate > 1000 else {
            return nil
        }
        return "~\(max(Int((Double(left) / rate / 60).rounded(.up)), 1)) min"
    }

    var recordingNow: Bool {
        phoneRecording || macLive != nil
    }

    func attach(model: Model) {
        guard self.model == nil else {
            return
        }
        daysLog("build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") tz=\(TimeZone.current.identifier) season1=2026-10-19")
        daysLogBackgroundSettings()
        self.model = model
        #if DEBUG
            if UserDefaults.standard.bool(forKey: "DaysPortrait") {
                model.database.portrait = true
                model.updateIsPortrait()
                AppDelegate.orientationLock = .portrait
            }
            if let dir = UserDefaults.standard.string(forKey: "DaysFixtures") {
                loadFixtures(dir: dir)
                return
            }
        #endif
        Task.detached(priority: .utility) {
            let dir = URL.documentsDirectory.appending(component: "Recordings")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            var removed = 0
            for name in names where name.hasPrefix("Recording_") {
                let url = dir.appending(component: name)
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      (attributes[.size] as? Int) == 0,
                      let modified = attributes[.modificationDate] as? Date,
                      Date().timeIntervalSince(modified) > 120
                else {
                    continue
                }
                try? FileManager.default.removeItem(at: url)
                removed += 1
            }
            if removed > 0 {
                daysLog("index removed \(removed) empty recordings")
            }
        }
        NotificationCenter.default.publisher(for: .daysRecorderStalled).sink { [weak self, weak model] _ in
            guard let self, let model, model.isRecording, model.isRecorderRecording else {
                return
            }
            guard Date().timeIntervalSince(self.lastStallRestart) > (self.stallRestarts < 3 ? 45 : 600) else {
                daysLog("recorder: stall restart skipped (\(self.stallRestarts) this take)")
                return
            }
            self.stallRestarts += 1
            self.lastStallRestart = Date()
            model.daysRestartRecorder(attachCamera: false)
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .daysEmptyPause).receive(on: DispatchQueue.main).sink { [weak self, weak model] note in
            if let self, let item = self.lastTake() {
                var ends = UserDefaults.standard.dictionary(forKey: daysIndexEndsKey) as? [String: Int64] ?? [:]
                ends[item.name] = self.nowMs() - Int64((note.object as? Double ?? 0) * 1000)
                UserDefaults.standard.set(ends, forKey: daysIndexEndsKey)
            }
            guard let model, model.streamOverlay.isTorchOn else {
                return
            }
            daysTorchDark = true
            model.setTorch(on: false)
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .daysEmptyWake).sink { [weak model] _ in
            guard let model, model.isRecording, model.isRecorderRecording else {
                return
            }
            if daysTorchDark {
                daysTorchDark = false
                model.setTorch(on: true)
            }
            model.updateRecordingLength(now: Date())
            if !model.resumeRecording() {
                daysLog("sieve: could not create a new take, segments stay in the side file")
            }
        }.store(in: &cancellables)
        model.$isRecording.removeDuplicates().sink { [weak self] value in
            self?.recordingChanged(value)
        }.store(in: &cancellables)
        daysQueue.$items.dropFirst().throttle(for: .seconds(3), scheduler: DispatchQueue.main, latest: true).sink { [weak self] _ in
            self?.rebuildPhone()
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            self?.startPulling()
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification).sink { [weak self] _ in
            self?.pullTimer?.invalidate()
            self?.pullTimer = nil
        }.store(in: &cancellables)
        rebuildPhone()
        if driveAuth.isSignedIn, !UserDefaults.standard.bool(forKey: daysIndexRepairedKey) {
            UserDefaults.standard.set(true, forKey: daysIndexRepairedKey)
            push()
        }
        startPulling()
        pushTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model?.updateScreenAutoOff()
                guard let self, self.phoneRecording || daysQueue.items.contains(where: { !$0.driveDone }) else {
                    return
                }
                self.push()
            }
        }
    }

    #if DEBUG
        private func loadFixtures(dir: String) {
            fixtures = true
            let base = URL(fileURLWithPath: dir)
            DaysThumbs.shared.localDir = base.appendingPathComponent("thumbs")
            DaysSprites.shared.localDir = base.appendingPathComponent("sprites")
            if let data = try? Data(contentsOf: base.appendingPathComponent("youtube.json")),
               let map = try? JSONSerialization.jsonObject(with: data) as? [String: String]
            {
                youTubeMap = map
            }
            if let data = try? Data(contentsOf: base.appendingPathComponent("mac.json")) {
                mac = DaysRawIndex(data: data)
            }
            if let data = try? Data(contentsOf: base.appendingPathComponent("iphone.json")),
               let loaded = DaysRawIndex(data: data)
            {
                phone = loaded
            }
            rebuild()
        }
    #endif

    private func startPulling() {
        DaysRecaps.shared.expire()
        pullTimer?.invalidate()
        pull()
        pullTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pull() }
        }
    }

    private func recordingChanged(_ value: Bool) {
        guard value != wasRecording else {
            return
        }
        wasRecording = value
        stallRestarts = 0
        DaysPace.setRecording(value)
        if !value {
            model?.daysAutoPreset()
        }
        let now = nowMs()
        thumbTimer?.invalidate()
        thumbTimer = nil
        frameTimer?.invalidate()
        frameTimer = nil
        if value {
            liveFrames = []
            frameTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.collectFrame() }
            }
            recordingStartMs = now
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.captureThumb()
            }
            thumbTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.captureThumb()
                    self?.uploadLiveSprite()
                }
            }
        } else {
            captureThumb()
            finalizeSprite()
            var ends = UserDefaults.standard.dictionary(forKey: daysIndexEndsKey) as? [String: Int64] ?? [:]
            /// Only the last take of the recording ends now; the filter closed the others earlier. On 2027-01-01 three takes of 2 minutes got
            /// 130-250 minutes here.
            if let item = lastTake(), ends[item.name] == nil, recordingStartMs > 0, item.startMs >= recordingStartMs - 120_000 {
                ends[item.name] = now
            }
            UserDefaults.standard.set(ends, forKey: daysIndexEndsKey)
        }
        rebuildPhone()
        push()
    }

    private func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    func refreshAndPush() {
        rebuildPhone()
        push()
    }

    private func lastTake() -> DaysQueueItem? {
        daysQueue.items.filter { !$0.name.hasSuffix("_webcam") }.max { $0.startMs < $1.startMs }
    }

    private func rebuildPhone() {
        let recording = model?.isRecording ?? false
        phoneRecording = recording
        var ends = UserDefaults.standard.dictionary(forKey: daysIndexEndsKey) as? [String: Int64] ?? [:]
        /// A take cannot last into the next one: such an end is the old mistake, the length of the file decides then.
        let starts = (daysQueue.items.map { ($0.name, $0.startMs) } + storedHistory().scenes.map { ($0.session, $0.startMs) })
            .filter { !$0.0.hasSuffix("_webcam") }
        let wrong = starts.filter { take in
            ends[take.0].map { end in starts.contains { $0.1 > take.1 && $0.1 < end - 60_000 } } ?? false
        }
        if !wrong.isEmpty {
            wrong.forEach { ends[$0.0] = nil }
            UserDefaults.standard.set(ends, forKey: daysIndexEndsKey)
        }
        let phoneThumbs = UserDefaults.standard.dictionary(forKey: daysIndexThumbsKey) as? [String: [String]] ?? [:]
        let phoneSprites = (UserDefaults.standard.dictionary(forKey: daysIndexSpritesKey) as? [String: [String: Any]] ?? [:])
            .compactMapValues { DaysSprite($0) }
        let durations = UserDefaults.standard.dictionary(forKey: daysIndexDurationsKey) as? [String: Double] ?? [:]
        let places = daysStoredPlaces()
        func resolved(_ session: String, _ start: Int64, _ bytes: Int64) -> (Int64, Bool) {
            if let end = ends[session] {
                return (end, false)
            }
            if let seconds = durations[session] {
                return (start + Int64(seconds * 1000), false)
            }
            return (start + Int64(Double(bytes) * 8 / daysEstimateBitrate * 1000), true)
        }
        var scenes: [DaysRawScene] = []
        var live: DaysRawLive?
        var faces: [String: DaysAngle] = [:]
        for item in daysQueue.items where item.name.hasSuffix("_webcam") {
            faces[String(item.name.dropLast("_webcam".count)) + "_phone"] = DaysAngle(
                angle: "face", youtube: item.youTubeId, driveId: item.driveFileId, bytes: item.driveTotal,
                uploaded: item.driveDone ? item.driveTotal : min(item.driveAcked, item.driveTotal)
            )
        }
        for (index, item) in daysQueue.items.filter({ !$0.name.hasSuffix("_webcam") }).enumerated().reversed() {
            let isLive = recording && index == 0 && ends[item.name] == nil
            let bytes = item.driveTotal
            let estimate = resolved(item.name, item.startMs, bytes)
            let end: Int64? = isLive ? nil : estimate.0
            let uploaded = item.driveDone ? bytes : min(item.driveAcked, bytes)
            scenes.append(DaysRawScene(
                session: item.name,
                startMs: item.startMs,
                endMs: end,
                failed: end != nil && bytes == 0 && !item.driveDone,
                angles: [DaysAngle(angle: "phone",
                                   youtube: item.youTubeId,
                                   driveId: item.driveFileId,
                                   bytes: bytes,
                                   uploaded: uploaded,
                                   thumbs: phoneThumbs[item.name] ?? [],
                                   sprite: phoneSprites[item.name])] + (faces[item.name].map { [$0] } ?? []),
                endEst: !isLive && estimate.1,
                places: places[item.name] ?? []
            ))
            if isLive {
                live = DaysRawLive(session: item.name,
                                   startMs: item.startMs,
                                   angles: [DaysLiveAngle(angle: "phone",
                                                          youtube: item.youTubeId,
                                                          thumbs: phoneThumbs[item.name] ?? [],
                                                          sprite: phoneSprites[item.name])])
            }
        }
        let names = Set(scenes.map(\.session))
        for var old in storedHistory().scenes where !names.contains(old.session) {
            let estimate = resolved(old.session, old.startMs, old.angles.first?.bytes ?? 0)
            old.endMs = estimate.0
            old.endEst = estimate.1
            scenes.append(old)
        }
        scenes.sort { $0.startMs < $1.startMs }
        let found = UserDefaults.standard.dictionary(forKey: daysFoundOnDriveKey) as? [String: String] ?? [:]
        for index in scenes.indices {
            for angleIndex in scenes[index].angles.indices where scenes[index].angles[angleIndex].angle == "phone" && scenes[index].angles[angleIndex].driveId != nil {
                scenes[index].angles[angleIndex].uploaded = scenes[index].angles[angleIndex].bytes
            }
            for angleIndex in scenes[index].angles.indices where scenes[index].angles[angleIndex].angle == "phone" && scenes[index].angles[angleIndex].driveId == nil {
                if let id = found[scenes[index].session] {
                    scenes[index].angles[angleIndex].driveId = id
                    scenes[index].angles[angleIndex].uploaded = scenes[index].angles[angleIndex].bytes
                }
            }
            for angleIndex in scenes[index].angles.indices where scenes[index].angles[angleIndex].angle == "phone" && scenes[index].angles[angleIndex].thumbs.isEmpty {
                scenes[index].angles[angleIndex].thumbs = phoneThumbs[scenes[index].session] ?? []
            }
            for angleIndex in scenes[index].angles.indices where scenes[index].angles[angleIndex].angle == "phone" && scenes[index].angles[angleIndex].sprite == nil {
                scenes[index].angles[angleIndex].sprite = phoneSprites[scenes[index].session]
            }
        }
        phone = DaysRawIndex(device: "iphone",
                             tz: tz.identifier,
                             updatedMs: nowMs(),
                             live: live,
                             scenes: scenes)
        phone.titles = UserDefaults.standard.dictionary(forKey: daysPhoneTitlesKey) as? [String: String] ?? [:]
        if let data = phone.encoded(), data != lastHistory {
            lastHistory = data
            UserDefaults.standard.set(data, forKey: daysIndexHistoryKey)
        }
        rebuild()
        requeueMissing()
        sweepArchived()
    }

    /// user-req: a take whose upload finished but whose local file survived (crash between "done" and delete) must not keep eating phone space.
    private func sweepArchived() {
        guard !fixtures, Date().timeIntervalSince(sweptAt) > 600 else {
            return
        }
        sweptAt = Date()
        let files = localRecordings()
        let done = phone.scenes.compactMap { scene -> (String, URL, Int64)? in
            guard scene.endMs != nil, scene.session != phone.live?.session,
                  let angle = scene.angles.first(where: { $0.angle == "phone" }), angle.driveId != nil, angle.bytes > 0,
                  let url = localFile(for: scene, in: files)
            else {
                return nil
            }
            return (scene.session, url, angle.bytes)
        }
        guard !done.isEmpty else {
            return
        }
        Task.detached(priority: .utility) {
            for (session, url, bytes) in done {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      (attributes[.size] as? NSNumber)?.int64Value == bytes,
                      let modified = attributes[.modificationDate] as? Date,
                      Date().timeIntervalSince(modified) > 3600,
                      await !githubArchive.has(tag: session)
                else {
                    continue
                }
                try? FileManager.default.removeItem(at: url)
                daysLog("index removed archived \(session) \(url.lastPathComponent) \(bytes)")
            }
        }
    }

    private func requeueMissing() {
        guard !fixtures, driveAuth.isSignedIn else {
            return
        }
        let files = localRecordings()
        for scene in phone.scenes where scene.endMs != nil && scene.session != phone.live?.session && !requeued.contains(scene.session) {
            guard let angle = scene.angles.first(where: { $0.angle == "phone" }), angle.bytes > 0 else {
                continue
            }
            if angle.driveId != nil {
                guard let near = files.min(by: { abs($0.ms - scene.startMs) < abs($1.ms - scene.startMs) }),
                      abs(near.ms - scene.startMs) < 90000, Int64(near.url.fileSize) > angle.bytes + daysShortBytes,
                      !phone.scenes.contains(where: { $0.session != scene.session && abs($0.startMs - near.ms) <= abs(scene.startMs - near.ms) })
                else {
                    continue
                }
                daysLog("index short upload \(scene.session): \(angle.bytes) of \(near.url.fileSize)")
            }
            guard let url = localFile(for: scene, in: files) else {
                probeDrive(scene.session, bytes: angle.bytes)
                continue
            }
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date,
                  Date().timeIntervalSince(modified) > 120
            else {
                continue
            }
            requeued.insert(scene.session)
            daysLog("index requeue \(scene.session) \(url.lastPathComponent)")
            driveUploader.requeue(name: scene.session, startMs: scene.startMs, path: url.path)
        }
    }

    private func probeDrive(_ session: String, bytes: Int64) {
        guard !probed.contains(session) else {
            return
        }
        probed.insert(session)
        Task {
            guard let file = try? await api.findAnywhere(name: "\(session).mp4"), file.size >= bytes else {
                daysLog("index lost \(session): no local file and not on Drive")
                return
            }
            var found = UserDefaults.standard.dictionary(forKey: daysFoundOnDriveKey) as? [String: String] ?? [:]
            found[session] = file.id
            UserDefaults.standard.set(found, forKey: daysFoundOnDriveKey)
            daysLog("index found on Drive \(session) \(file.size)")
            rebuildPhone()
            push()
        }
    }

    private func storedHistory() -> DaysRawIndex {
        let data = UserDefaults.standard.data(forKey: daysIndexHistoryKey)
        return data.flatMap { DaysRawIndex(data: $0) }
            ?? DaysRawIndex(device: "iphone", tz: tz.identifier, updatedMs: 0, live: nil, scenes: [])
    }

    private func seedHistory(_ remote: DaysRawIndex) {
        var stored = storedHistory()
        let known = Set(stored.scenes.map(\.session)).union(daysQueue.items.map(\.name))
        let extra = remote.scenes.filter { !known.contains($0.session) }
        guard !extra.isEmpty else {
            return
        }
        stored.scenes += extra
        if let data = stored.encoded() {
            UserDefaults.standard.set(data, forKey: daysIndexHistoryKey)
        }
        var ids = UserDefaults.standard.dictionary(forKey: daysIndexThumbsKey) as? [String: [String]] ?? [:]
        for scene in extra {
            if let thumbs = scene.angles.first?.thumbs, !thumbs.isEmpty, ids[scene.session] == nil {
                ids[scene.session] = thumbs
            }
        }
        UserDefaults.standard.set(ids, forKey: daysIndexThumbsKey)
        rebuildPhone()
    }

    func rebuild() {
        let now = nowMs()
        if let identifier = mac?.tz, let zone = TimeZone(identifier: identifier) {
            tz = zone
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        cal.firstWeekday = 2
        var raw: [DaysRawScene] = []
        var failedStarts: [Int64] = []
        for file in [mac, phone].compactMap({ $0 }) + otherPhones {
            let live = file.live != nil && now - file.updatedMs < daysStaleMs
            for scene in file.scenes {
                if scene.failed {
                    failedStarts.append(scene.startMs)
                    continue
                }
                var scene = scene
                for index in scene.angles.indices {
                    scene.angles[index].tag = archiveTag(scene.session, scene.angles[index].angle)
                    if let id = daysVodId(youTubeMap, session: scene.session, angle: scene.angles[index].angle) {
                        scene.angles[index].youtube = id
                        let key = daysVodKey(session: scene.session, angle: scene.angles[index].angle)
                        scene.angles[index].youtubeOffset = youTubeOffsets[key] ?? 0
                        scene.angles[index].youtubeCuts = youTubeOffsets.compactMap { name, to in
                            name.hasPrefix(key + "#") ? Int(name.dropFirst(key.count + 1)).map { [$0, to] } : nil
                        }.sorted { $0[0] < $1[0] }
                    }
                }
                for index in scene.angles.indices where scene.angles[index].thumbs.isEmpty {
                    if let id = scene.angles[index].driveId, let ids = thumbsMap[id] {
                        scene.angles[index].thumbs = ids
                    }
                }
                if scene.endMs == nil, !live || scene.session != file.live?.session {
                    scene.endMs = file.updatedMs
                }
                if scene.endEst, let end = scene.endMs {
                    let bytes = scene.angles.map(\.bytes).max() ?? 0
                    let estimate = Int64(Double(bytes) * 8 / daysEstimateBitrate * 1000)
                    scene.endMs = min(end, scene.startMs + estimate)
                }
                raw.append(scene)
            }
        }
        macLive = mac.flatMap { file in
            now - file.updatedMs < daysStaleMs ? file.live : nil
        }
        raw.sort { $0.startMs < $1.startMs }
        var merged: [DaysScene] = []
        for scene in raw {
            let isLive = scene.endMs == nil
            /// Two angles of one moment are one scene. A piece that follows another of the same angle is a scene of its own, or the shorter
            /// of them could not be opened.
            if var last = merged.last, scene.startMs <= (last.endMs ?? now) + daysMergeGapMs,
               scene.startMs < (last.endMs ?? now) || !scene.angles.contains(where: { new in last.angles.contains { $0.angle == new.angle } })
            {
                for angle in scene.angles {
                    if let index = last.angles.firstIndex(where: { $0.angle == angle.angle }) {
                        if angle.bytes > last.angles[index].bytes {
                            last.angles[index] = angle
                        }
                    } else {
                        last.angles.append(angle)
                    }
                }
                if let end = scene.endMs, let lastEnd = last.endMs {
                    last.endMs = max(end, lastEnd)
                } else {
                    last.endMs = nil
                }
                last.live = last.live || isLive
                last.sessions.append(scene.session)
                merged[merged.count - 1] = last
            } else {
                merged.append(DaysScene(id: scene.session,
                                        startMs: scene.startMs,
                                        endMs: scene.endMs,
                                        angles: scene.angles,
                                        live: isLive,
                                        sessions: [scene.session]))
            }
        }
        let titles = phone.titles.merging(mac?.titles ?? [:]) { _, fromMac in fromMac }
        for index in merged.indices {
            merged[index].title = merged[index].sessions.compactMap { titles[$0] }.first { !$0.isEmpty }
        }
        var byDay: [Date: [DaysScene]] = [:]
        for scene in merged {
            let day = cal.startOfDay(for: Date(timeIntervalSince1970: Double(scene.startMs) / 1000))
            byDay[day, default: []].append(scene)
        }
        var failedByDay: [Date: Int] = [:]
        for start in failedStarts {
            let day = cal.startOfDay(for: Date(timeIntervalSince1970: Double(start) / 1000))
            failedByDay[day, default: 0] += 1
        }
        let premiere = cal.date(from: DateComponents(timeZone: tz,
                                                     year: daysPremiere.year,
                                                     month: daysPremiere.month,
                                                     day: daysPremiere.day)) ?? Date()
        let nowDate = Date()
        let todayStart = cal.startOfDay(for: nowDate)
        let weekStart = cal.dateInterval(of: .weekOfYear, for: nowDate)?.start ?? todayStart
        let seasonCount = max((cal.dateComponents([.day], from: premiere, to: weekStart).day ?? 0) / 7 + 1, 1)
        func episode(season: Int, offset: Int, start: Date) -> DaysEpisode? {
            guard let day = cal.date(byAdding: .day, value: offset, to: start), day <= todayStart else {
                return nil
            }
            var scenes = byDay[day] ?? []
            for index in scenes.indices {
                scenes[index].number = index + 1
            }
            return DaysEpisode(id: daysFormatter("yyyy-MM-dd", tz: tz, locale: "en_US_POSIX").string(from: day),
                               day: day,
                               season: season,
                               number: offset + 1,
                               scenes: scenes,
                               failed: failedByDay[day] ?? 0)
        }
        var result: [DaysSeason] = []
        for n in stride(from: seasonCount, through: 1, by: -1) {
            guard let start = cal.date(byAdding: .day, value: (n - 1) * 7, to: premiere) else {
                continue
            }
            let episodes = (0 ..< 7).reversed().compactMap { episode(season: n, offset: $0, start: start) }
            result.append(DaysSeason(n: n, start: start, episodes: episodes))
        }
        seasons = result
        if let current = result.first?.episodes.first {
            today = current
        }
        trackRate(left: totalLeft)
    }

    private func trackRate(left: Int64) {
        let now = Date()
        if let last = lastLeft, left < last.bytes {
            let seconds = now.timeIntervalSince(last.at)
            if seconds > 0.5 {
                let sample = Double(last.bytes - left) / seconds
                rate = rate == 0 ? sample : rate * 0.7 + sample * 0.3
            }
        }
        if left == 0 {
            rate = 0
        }
        if left == 0 || recordingNow || left < (lastLeft?.bytes ?? left) {
            progressAt = now
        }
        lastLeft = (left, now)
    }

    func verdict(_ episode: DaysEpisode) -> DaysVerdict {
        if episode.id == today.id, recordingNow {
            return DaysVerdict(text: "\u{25CF} Recording", tone: .red)
        }
        // user-req: no upload status on screen; uploads are the app's and the agent's job, not KB's (KB, 2026-12-12).
        if episode.failed > 0 {
            return DaysVerdict(text: "\u{26A0} \(episode.failed) failed start\(episode.failed == 1 ? "" : "s")",
                               tone: .amber)
        }
        return DaysVerdict(text: "", tone: .quiet)
    }

    func scene(_ id: String) -> (DaysScene, DaysEpisode)? {
        for season in seasons {
            for episode in season.episodes {
                if let scene = episode.scenes.first(where: { $0.id == id }) {
                    return (scene, episode)
                }
            }
        }
        return nil
    }

    func episode(_ id: String) -> DaysEpisode? {
        seasons.flatMap(\.episodes).first { $0.id == id }
    }

    private func pull() {
        Task {
            await pullNow()
        }
    }

    func pullNow() async {
        guard !fixtures, driveAuth.isSignedIn else {
            return
        }
        pulls += 1
        do {
            guard let folder = try? await indexFolderId() else {
                return
            }
            await pullExtras(folder: folder)
            await DaysRecaps.shared.refresh(download: DaysNet.shared.isOnline)
            generatePhoneThumbs()
            resolveDurations()
            generatePhoneSprite()
            if let files = try? await api.listFiles(prefix: "iphone", folderId: folder) {
                var others: [DaysRawIndex] = []
                for file in files where file.name != daysPhoneIndexName && file.name.hasSuffix(".json") {
                    if let data = try? await api.downloadMedia(fileId: file.id), let loaded = DaysRawIndex(data: data) {
                        others.append(loaded)
                    }
                }
                if others.map(\.scenes.count) != otherPhones.map(\.scenes.count) {
                    daysLog("index other phones \(files.map(\.name)) scenes \(others.map(\.scenes.count))")
                }
                otherPhones = others
                rebuild()
            }
            var fileId = UserDefaults.standard.string(forKey: daysIndexMacFileKey)
            if fileId == nil {
                fileId = try? await api.findFile(name: "mac.json", folderId: folder)
                UserDefaults.standard.set(fileId, forKey: daysIndexMacFileKey)
            }
            guard let fileId else {
                return
            }
            do {
                let data = try await api.downloadMedia(fileId: fileId)
                if let loaded = DaysRawIndex(data: data) {
                    if loaded.updatedMs != mac?.updatedMs {
                        DaysRecaps.shared.expire()
                    }
                    mac = loaded
                    rebuild()
                }
            } catch DriveError.sessionGone {
                UserDefaults.standard.removeObject(forKey: daysIndexMacFileKey)
            } catch {}
            generateTitles()
        }
    }

    private func generateTitles() {
        guard !fixtures, !titling, DaysTitleSecrets.shared != nil else {
            return
        }
        let now = nowMs()
        let macFresh = mac.map { now - $0.updatedMs < daysStaleMs } ?? false
        let phoneSessions = Set(phone.scenes.map(\.session))
        let scenes = seasons.flatMap(\.episodes).flatMap(\.scenes).sorted { $0.startMs < $1.startMs }
        var tries = UserDefaults.standard.dictionary(forKey: daysTitleTriesKey) as? [String: Int] ?? [:]
        let candidate = scenes.reversed().first { scene in
            guard let end = scene.endMs, scene.title == nil, end - scene.startMs >= 60000,
                  scene.sessions.contains(where: { phoneSessions.contains($0) }),
                  (tries[scene.id] ?? 0) < 3
            else {
                return false
            }
            return !macFresh || now - end > 15 * 60000
        }
        guard let candidate, let end = candidate.endMs else {
            return
        }
        let sprite = candidate.angles.first { $0.angle == "phone" }?.sprite
        let prev = Array(scenes.filter { $0.startMs < candidate.startMs }.compactMap(\.title).suffix(6))
        titling = true
        tries[candidate.id] = (tries[candidate.id] ?? 0) + 1
        UserDefaults.standard.set(tries, forKey: daysTitleTriesKey)
        Task {
            defer { titling = false }
            var jpeg: Data?
            if let id = sprite?.id {
                _ = await DaysSprites.shared.sheet(id, refresh: true)
                jpeg = DaysSprites.shared.cacheDirectory.flatMap { try? Data(contentsOf: $0.appendingPathComponent("\(id).jpg")) }
            }
            do {
                let place = candidate.sessions.lazy.compactMap { daysStoredPlaces()[$0]?.first?.name }.first
                let title = try await daysAskTitle(startMs: candidate.startMs, endMs: end, tz: tz, prev: prev, sprite: jpeg,
                                                   place: place)
                var stored = UserDefaults.standard.dictionary(forKey: daysPhoneTitlesKey) as? [String: String] ?? [:]
                for session in candidate.sessions {
                    stored[session] = title
                }
                UserDefaults.standard.set(stored, forKey: daysPhoneTitlesKey)
                daysLog("title \(candidate.id) \(title)")
                rebuildPhone()
                push()
                try? await Task.sleep(for: .seconds(2))
                generateTitles()
            } catch {
                daysLog("title failed \(candidate.id) \(error)")
            }
        }
    }

    private func pullExtras(folder: String) async {
        if !linkKeyFetched {
            linkKeyFetched = await (try? DaysWatchLink.fetchKey(api, folder: folder)) != nil
        }
        if !seeded {
            seeded = true
            var own = UserDefaults.standard.string(forKey: daysIndexPhoneFileKey)
            if own == nil {
                own = try? await api.findFile(name: daysPhoneIndexName, folderId: folder)
            }
            if let own, let data = try? await api.downloadMedia(fileId: own), let remote = DaysRawIndex(data: data) {
                seedHistory(remote)
            }
        }
        if let id = try? await api.findFile(name: "youtube_offsets.json", folderId: folder),
           let data = try? await api.downloadMedia(fileId: id),
           let offsets = try? JSONSerialization.jsonObject(with: data) as? [String: Int],
           offsets != youTubeOffsets
        {
            youTubeOffsets = offsets
            UserDefaults.standard.set(offsets, forKey: daysYouTubeOffsetsKey)
            rebuild()
        }
        if let id = try? await api.findFile(name: "youtube.json", folderId: folder),
           let data = try? await api.downloadMedia(fileId: id),
           let map = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           map != youTubeMap
        {
            youTubeMap = map
            UserDefaults.standard.set(map, forKey: daysYouTubeMapKey)
            rebuild()
        }
        guard pulls % 10 == 1 else {
            return
        }
        if let id = try? await api.findFile(name: "thumbs-phone.json", folderId: folder),
           let data = try? await api.downloadMedia(fileId: id),
           let map = try? JSONSerialization.jsonObject(with: data) as? [String: [String]]
        {
            thumbsMap = map
            rebuildPhone()
        }
    }

    private static let recordingFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Makassar")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        return formatter
    }()

    private func localRecordings() -> [(url: URL, ms: Int64)] {
        let dir = URL.documentsDirectory.appending(component: "Recordings")
        let formatter = Self.recordingFormatter
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.compactMap { name -> (URL, Int64)? in
            guard name.hasPrefix("Recording_"), name.hasSuffix(".mp4"),
                  let date = formatter.date(from: String(name.dropFirst(10).dropLast(4)))
            else {
                return nil
            }
            return (dir.appending(component: name), Int64(date.timeIntervalSince1970 * 1000))
        }
    }

    func localURL(startMs: Int64) -> URL? {
        localRecordings()
            .filter { abs($0.ms - startMs) < 90000 && $0.url.fileSize > 0 }
            .min { abs($0.ms - startMs) < abs($1.ms - startMs) }?.url
    }

    private func localFile(for scene: DaysRawScene, in files: [(url: URL, ms: Int64)]) -> URL? {
        files.first { abs($0.ms - scene.startMs) < 90000 }?.url
    }

    private func resolveDurations() {
        guard !(model?.isRecording ?? false) else {
            return
        }
        guard !fixtures, !resolving, driveAuth.isSignedIn else {
            return
        }
        let ends = UserDefaults.standard.dictionary(forKey: daysIndexEndsKey) as? [String: Int64] ?? [:]
        let durations = UserDefaults.standard.dictionary(forKey: daysIndexDurationsKey) as? [String: Double] ?? [:]
        var tries = UserDefaults.standard.dictionary(forKey: daysIndexDurTriesKey) as? [String: Int] ?? [:]
        let files = localRecordings()
        let candidate = phone.scenes.reversed().first { scene in
            guard let angle = scene.angles.first else {
                return false
            }
            let local = localFile(for: scene, in: files) != nil
            let remote = angle.driveId != nil && angle.bytes > 0 && angle.uploaded >= angle.bytes
            return scene.endMs != nil && scene.endEst && ends[scene.session] == nil
                && durations[scene.session] == nil && (local || remote) && (tries[scene.session] ?? 0) < 3
        }
        guard let candidate else {
            return
        }
        let local = localFile(for: candidate, in: files)
        let driveId = candidate.angles.first?.driveId
        resolving = true
        tries[candidate.session] = (tries[candidate.session] ?? 0) + 1
        UserDefaults.standard.set(tries, forKey: daysIndexDurTriesKey)
        Task {
            defer { resolving = false }
            guard let asset = await daysAsset(local: local, driveId: driveId),
                  let seconds = await daysAssetDuration(asset)
            else {
                return
            }
            var all = UserDefaults.standard.dictionary(forKey: daysIndexDurationsKey) as? [String: Double] ?? [:]
            all[candidate.session] = seconds
            UserDefaults.standard.set(all, forKey: daysIndexDurationsKey)
            daysLog("duration \(candidate.session) \(seconds)s local=\(local != nil)")
            rebuildPhone()
            push()
            resolveDurations()
        }
    }

    private func generatePhoneThumbs() {
        guard !(model?.isRecording ?? false) else {
            return
        }
        guard !fixtures, !generating, driveAuth.isSignedIn else {
            return
        }
        var tries = UserDefaults.standard.dictionary(forKey: daysThumbTriesKey) as? [String: Int] ?? [:]
        let files = localRecordings()
        let candidate = phone.scenes.reversed().first { scene in
            guard let angle = scene.angles.first else {
                return false
            }
            let local = localFile(for: scene, in: files) != nil
            let remote = angle.driveId != nil && angle.bytes > 0 && angle.uploaded >= angle.bytes
            return scene.endMs != nil && angle.thumbs.isEmpty && (local || remote)
                && (tries[scene.session] ?? 0) < 3 && thumbsMap[angle.driveId ?? ""] == nil
        }
        guard let candidate else {
            return
        }
        let local = localFile(for: candidate, in: files)
        let driveId = candidate.angles.first?.driveId
        generating = true
        tries[candidate.session] = (tries[candidate.session] ?? 0) + 1
        UserDefaults.standard.set(tries, forKey: daysThumbTriesKey)
        Task {
            defer { generating = false }
            guard let folder = try? await thumbFolderId(), let asset = await daysAsset(local: local, driveId: driveId) else {
                daysLog("thumbs \(candidate.session): no asset or folder")
                return
            }
            let frames = await daysAssetFrames(asset)
            var ids: [String] = []
            for (number, frame) in frames.enumerated() {
                if let id = try? await api.createFile(name: "\(candidate.session)_phone_\(number + 1).jpg",
                                                      folderId: folder,
                                                      content: frame,
                                                      mimeType: "image/jpeg")
                {
                    ids.append(id)
                }
            }
            daysLog("thumbs \(candidate.session): frames=\(frames.count) uploaded=\(ids.count) local=\(local != nil)")
            guard !ids.isEmpty else {
                return
            }
            var all = UserDefaults.standard.dictionary(forKey: daysIndexThumbsKey) as? [String: [String]] ?? [:]
            all[candidate.session] = ids
            UserDefaults.standard.set(all, forKey: daysIndexThumbsKey)
            rebuildPhone()
            push()
            generatePhoneThumbs()
        }
    }

    func push() {
        guard !fixtures, driveAuth.isSignedIn, let data = phone.encoded() else {
            return
        }
        Task {
            guard let folder = try? await indexFolderId() else {
                return
            }
            var fileId = UserDefaults.standard.string(forKey: daysIndexPhoneFileKey)
            if fileId == nil {
                fileId = try? await api.findFile(name: daysPhoneIndexName, folderId: folder)
            }
            do {
                if let fileId {
                    try await api.updateJson(fileId: fileId, content: data)
                    UserDefaults.standard.set(fileId, forKey: daysIndexPhoneFileKey)
                } else {
                    let created = try await api.createJson(name: daysPhoneIndexName, folderId: folder, content: data)
                    UserDefaults.standard.set(created, forKey: daysIndexPhoneFileKey)
                }
                daysLog("index pushed")
                await pushLog(folder: folder)
            } catch DriveError.sessionGone {
                UserDefaults.standard.removeObject(forKey: daysIndexPhoneFileKey)
            } catch {
                daysLog("index push failed \(error)")
            }
        }
    }

    private func collectFrame() {
        guard !fixtures, let model else {
            return
        }
        model.media.takeSnapshot(age: 0) { [weak self] image, _, _ in
            guard let self else {
                return
            }
            let scale = 320 / max(image.size.width, image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            self.liveFrames.append(small)
        }
    }

    private func uploadLiveSprite() {
        guard !fixtures, driveAuth.isSignedIn, let session = daysQueue.items.first?.name, !liveFrames.isEmpty,
              let sheet = daysComposeSprite(frames: liveFrames)
        else {
            return
        }
        uploadSprite(sheet, session: session, spanMs: Int64(liveFrames.count) * 30000)
    }

    private func finalizeSprite() {
        guard !fixtures, driveAuth.isSignedIn, let session = daysQueue.items.first?.name else {
            return
        }
        let frames = liveFrames
        let start = recordingStartMs
        Task {
            for attempt in 0 ..< 4 {
                try? await Task.sleep(for: .seconds(attempt == 0 ? 4 : 6))
                let files = localRecordings()
                if let local = files.first(where: { abs($0.ms - start) < 90000 })?.url,
                   let result = await daysAssetSpriteFrames(AVURLAsset(url: local), count: 48),
                   let sheet = daysComposeSprite(frames: result.frames)
                {
                    daysLog("sprite final \(session) from file")
                    uploadSprite(sheet, session: session, spanMs: result.spanMs)
                    return
                }
            }
            if let sheet = daysComposeSprite(frames: frames) {
                daysLog("sprite final \(session) from live frames")
                uploadSprite(sheet, session: session, spanMs: Int64(frames.count) * 30000)
            }
        }
    }

    private func uploadSprite(_ sheet: DaysSpriteSheet, session: String, spanMs: Int64) {
        Task {
            guard let folder = try? await thumbFolderId() else {
                return
            }
            var all = UserDefaults.standard.dictionary(forKey: daysIndexSpritesKey) as? [String: [String: Any]] ?? [:]
            var fileId = all[session]?["id"] as? String
            do {
                if let id = fileId {
                    try await api.updateMedia(fileId: id, content: sheet.data, mimeType: "image/jpeg")
                } else {
                    fileId = try await api.createFile(name: "\(session)_phone_sprite.jpg",
                                                      folderId: folder,
                                                      content: sheet.data,
                                                      mimeType: "image/jpeg")
                }
            } catch {
                daysLog("sprite upload failed \(session) \(error)")
                return
            }
            guard let fileId else {
                return
            }
            let sprite = DaysSprite(id: fileId, n: sheet.n, cols: sheet.cols, w: sheet.w, h: sheet.h, spanMs: spanMs)
            all[session] = sprite.dict
            UserDefaults.standard.set(all, forKey: daysIndexSpritesKey)
            if let dir = DaysSprites.shared.cacheDirectory {
                try? sheet.data.write(to: dir.appendingPathComponent("\(fileId).jpg"))
            }
            daysLog("sprite \(session) \(sheet.data.count) bytes n=\(sheet.n)")
            _ = await DaysSprites.shared.sheet(fileId, refresh: true)
            rebuildPhone()
            push()
        }
    }

    private func generatePhoneSprite() {
        guard !(model?.isRecording ?? false) else {
            return
        }
        guard !fixtures, !spriteBusy, driveAuth.isSignedIn else {
            return
        }
        var tries = UserDefaults.standard.dictionary(forKey: daysSpriteTriesKey) as? [String: Int] ?? [:]
        let files = localRecordings()
        let candidate = phone.scenes.reversed().first { scene in
            guard let angle = scene.angles.first else {
                return false
            }
            let local = localFile(for: scene, in: files) != nil
            let remote = angle.driveId != nil && angle.bytes > 0 && angle.uploaded >= angle.bytes
            return scene.endMs != nil && angle.sprite == nil && (local || remote) && (tries[scene.session] ?? 0) < 3
        }
        guard let candidate else {
            return
        }
        let local = localFile(for: candidate, in: files)
        let driveId = candidate.angles.first?.driveId
        spriteBusy = true
        tries[candidate.session] = (tries[candidate.session] ?? 0) + 1
        UserDefaults.standard.set(tries, forKey: daysSpriteTriesKey)
        Task {
            defer { spriteBusy = false }
            guard let asset = await daysAsset(local: local, driveId: driveId),
                  let result = await daysAssetSpriteFrames(asset, count: local != nil ? 48 : 24),
                  let sheet = daysComposeSprite(frames: result.frames)
            else {
                daysLog("sprite \(candidate.session): no frames local=\(local != nil)")
                return
            }
            uploadSprite(sheet, session: candidate.session, spanMs: result.spanMs)
            try? await Task.sleep(for: .seconds(2))
            generatePhoneSprite()
        }
    }

    private func captureThumb() {
        guard !fixtures, driveAuth.isSignedIn, let model, let session = daysQueue.items.first?.name else {
            return
        }
        model.media.takeSnapshot(age: 0) { [weak self] image, _, _ in
            guard let self, let jpeg = daysThumbJpeg(image) else {
                return
            }
            self.uploadThumb(jpeg, session: session)
        }
    }

    private func uploadThumb(_ jpeg: Data, session: String) {
        Task {
            guard let folder = try? await thumbFolderId() else {
                return
            }
            var all = UserDefaults.standard.dictionary(forKey: daysIndexThumbsKey) as? [String: [String]] ?? [:]
            let number = (all[session]?.count ?? 0) + 1
            guard let id = try? await api.createFile(name: "\(session)_phone_\(number).jpg",
                                                     folderId: folder,
                                                     content: jpeg,
                                                     mimeType: "image/jpeg")
            else {
                return
            }
            var ids = all[session] ?? []
            ids.append(id)
            if ids.count > 12 {
                ids.remove(at: ids.count / 2)
            }
            all[session] = ids
            UserDefaults.standard.set(all, forKey: daysIndexThumbsKey)
            rebuildPhone()
            push()
        }
    }

    private func thumbFolderId() async throws -> String {
        if let id = UserDefaults.standard.string(forKey: daysIndexThumbFolderKey) {
            return id
        }
        let root = daysQueue.rootFolderId ?? daysDefaultRootFolderId
        let id = try await api.findOrCreateFolder(name: "_thumbs", parentId: root)
        UserDefaults.standard.set(id, forKey: daysIndexThumbFolderKey)
        return id
    }

    private func pushLog(folder: String) async {
        guard let data = DaysLog.shared.tail(lines: 4000) else {
            return
        }
        let name = daysPhoneIndexName.replacingOccurrences(of: ".json", with: ".log")
        let key = "daysLogFileId"
        var fileId = UserDefaults.standard.string(forKey: key)
        if fileId == nil {
            fileId = try? await api.findFile(name: name, folderId: folder)
        }
        do {
            if let fileId {
                try await api.updateMedia(fileId: fileId, content: data, mimeType: "text/plain")
                UserDefaults.standard.set(fileId, forKey: key)
            } else {
                UserDefaults.standard.set(try await api.createFile(name: name, folderId: folder, content: data, mimeType: "text/plain"),
                                          forKey: key)
            }
        } catch {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func indexFolderId() async throws -> String {
        if let id = UserDefaults.standard.string(forKey: daysIndexFolderKey) {
            return id
        }
        let root = daysQueue.rootFolderId ?? daysDefaultRootFolderId
        let id = try await api.findOrCreateFolder(name: "_index", parentId: root)
        UserDefaults.standard.set(id, forKey: daysIndexFolderKey)
        return id
    }
}

func daysSize(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1_000_000_000
    if gb >= 1 {
        return String(format: "%.1f GB", gb)
    }
    return String(format: "%.0f MB", max(Double(bytes) / 1_000_000, 1))
}

func daysThumbJpeg(_ image: UIImage) -> Data? {
    let width: CGFloat = 480
    let size = CGSize(width: width, height: image.size.height * width / max(image.size.width, 1))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
    }
    return resized.jpegData(compressionQuality: 0.7)
}

@MainActor
final class DaysThumbs {
    static let shared = DaysThumbs()
    var localDir: URL?
    private let memory = NSCache<NSString, UIImage>()
    private let api = DriveApi()
    private let dir: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DaysThumbs")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        excludeFromBackup(url)
        return url
    }()

    init() {
        memory.countLimit = 40
    }

    func image(_ id: String) async -> UIImage? {
        if let image = memory.object(forKey: id as NSString) {
            return image
        }
        let file = (localDir ?? dir).appendingPathComponent("\(id).jpg")
        if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
            memory.setObject(image, forKey: id as NSString)
            return image
        }
        guard localDir == nil, driveAuth.isSignedIn,
              let data = try? await api.downloadMedia(fileId: id),
              let image = UIImage(data: data)
        else {
            return nil
        }
        try? data.write(to: file)
        memory.setObject(image, forKey: id as NSString)
        return image
    }
}

func daysAsset(local: URL?, driveId: String?) async -> AVURLAsset? {
    if let local {
        return AVURLAsset(url: local)
    }
    guard let driveId, let token = try? await driveAuth.accessToken(),
          let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(driveId)?alt=media")
    else {
        return nil
    }
    return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": "Bearer \(token)"]])
}

func daysAssetDuration(_ asset: AVURLAsset) async -> Double? {
    guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 1 else {
        return nil
    }
    return duration.seconds
}

func daysAssetFrames(_ asset: AVURLAsset) async -> [Data] {
    guard let seconds = await daysAssetDuration(asset) else {
        return []
    }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 480, height: 480)
    generator.requestedTimeToleranceBefore = .positiveInfinity
    generator.requestedTimeToleranceAfter = .positiveInfinity
    var frames: [Data] = []
    for fraction in [0.05, 0.5, 0.95] {
        let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
        if let (image, _) = try? await generator.image(at: time),
           let jpeg = await daysThumbJpeg(UIImage(cgImage: image))
        {
            frames.append(jpeg)
        }
    }
    return frames
}
