import Collections
import Combine
import DequeModule
import Foundation
import HealthKit
import SwiftUI
import WatchConnectivity

// Remote control assistant polls status every 5 seconds.
private let previewTimeout = Duration.seconds(6)

private let healthKitTypes: Set<HKSampleType> = [
    heartRateType,
    distanceCyclingType,
    distanceWalkingRunningType,
    stepCountType,
    activeEnergyBurnedType,
    runningPowerType,
    cyclingPowerType,
    cyclingCadenceType,
]

struct WatchChatPostSegment: Identifiable {
    let id = UUID()
    let text: String?
    var url: URL?
}

enum ChatPostKind {
    case normal
    case redLine
    case info
}

enum ChatPostHighlightKind {
    case reply
    case redemption
    case other
    case moderator

    static func fromWatchProtocol(kind: WatchProtocolChatHighlightKind) -> ChatPostHighlightKind {
        switch kind {
        case .reply:
            .reply
        case .redemption:
            .redemption
        case .other:
            .other
        case .moderator:
            .moderator
        }
    }
}

struct ChatPostHighlight {
    let kind: ChatPostHighlightKind
    let barColor: Color
    let image: String
    let title: String?

    static func fromWatchProtocol(highlight: WatchProtocolChatHighlight) -> ChatPostHighlight {
        ChatPostHighlight(
            kind: ChatPostHighlightKind.fromWatchProtocol(kind: highlight.kind),
            barColor: highlight.barColor.color(),
            image: highlight.image,
            title: highlight.title
        )
    }
}

struct WatchChatPost: Identifiable {
    let id: Int
    let kind: ChatPostKind
    let displayName: String
    let userColor: Color
    let userBadges: [URL]
    let segments: [WatchChatPostSegment]
    let timestamp: String
    var highlight: ChatPostHighlight?

    func isRedemption() -> Bool {
        highlight?.kind == .redemption
    }
}

@MainActor
class WatchModel: NSObject, ObservableObject {
    let chat = Chat()
    let preview = Preview()
    let days = DaysWatch()
    let control = Control()
    let padel = Padel()
    let generic = Generic()
    @Published var scoreboardType: ScoreboardType?
    var scoreboardId: UUID?
    @Published var viaRemoteControl = false
    private var latestSpeedAndTotalTime = ContinuousClock.now
    private var latestRecordingLengthTime = ContinuousClock.now
    private var latestAudioLevelTime = ContinuousClock.now
    private var latestPreviewTime = ContinuousClock.now
    private var daysAlarm: Timer?
    var settings = WatchSettings()
    private var latestChatMessageTime = ContinuousClock.now
    private var numberOfNormalPostsInChat = 0
    private var nextExpectedWatchChatPostId = 1
    private var nextNonNormalChatLineId = -1
    var numberOfMessagesReceived = 0
    private var latestThermalStateTime = ContinuousClock.now
    private var healthStore = HKHealthStore()
    private var workoutSession: HKWorkoutSession?
    private var workoutBuilder: HKLiveWorkoutBuilder?

    private let phoneLink = DaysPhoneLink()
    private var askCount = 0

    func setup() {
        phoneLink.onMessage = { [weak self] message in
            guard message["type"] as? String == WatchMessageFromWatch.daysState.rawValue else {
                self?.received(message, route: .direct)
                return
            }
            if let data = message["data"] as? Data, let state = try? JSONDecoder().decode(WatchProtocolDaysState.self, from: data) {
                self?.handleDaysState(state, route: .direct)
            }
        }
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
        startPeriodicTimers()
    }

    private func startPeriodicTimers() {
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: { _ in
            MainActor.assumeIsolated {
                self.updatePreview()
                self.askDaysState()
            }
        })
    }

    private func updatePreview() {
        let deadline = ContinuousClock.now - previewTimeout
        if latestPreviewTime < deadline, !preview.showPreviewDisconnected {
            preview.showPreviewDisconnected = true
        }
        if latestSpeedAndTotalTime < deadline, preview.speedAndTotal != noValue {
            preview.speedAndTotal = noValue
        }
        if latestRecordingLengthTime < deadline, preview.recordingLength != noValue {
            preview.recordingLength = noValue
        }
        if latestAudioLevelTime < deadline, preview.audioLevel != defaultAudioLevel {
            preview.audioLevel = defaultAudioLevel
        }
        if latestThermalStateTime < deadline, preview.thermalState != ProcessInfo.ThermalState.nominal {
            preview.thermalState = ProcessInfo.ThermalState.nominal
        }
    }

    private func makeUrl(url: String?) -> URL? {
        guard let url else {
            return nil
        }
        return URL(string: url)
    }

    private func appendInfoMessage(message: WatchProtocolChatMessage, segments: [WatchChatPostSegment]) {
        nextNonNormalChatLineId -= 1
        chat.posts.prepend(WatchChatPost(id: nextNonNormalChatLineId,
                                         kind: .info,
                                         displayName: "",
                                         userColor: .white,
                                         userBadges: [],
                                         segments: segments,
                                         timestamp: message.timestamp))
    }

    private func appendRedLineMessage(message: WatchProtocolChatMessage) {
        nextNonNormalChatLineId -= 1
        chat.posts.prepend(WatchChatPost(id: nextNonNormalChatLineId,
                                         kind: .redLine,
                                         displayName: "",
                                         userColor: .red,
                                         userBadges: [],
                                         segments: [],
                                         timestamp: message.timestamp))
    }

    private func handleChatMessage(_ data: Any) throws {
        guard let data = data as? Data else {
            return
        }
        let message = try JSONDecoder().decode(WatchProtocolChatMessage.self, from: data)
        // Latest received message is often retransmitted. Just ignore it if so (or likely so).
        if message.id == chat.posts.first?.id {
            return
        }
        if message.id < nextExpectedWatchChatPostId {
            nextExpectedWatchChatPostId = message.id
            chat.posts.removeAll()
            numberOfNormalPostsInChat = 0
            latestChatMessageTime = .now
            appendInfoMessage(message: message, segments: [
                .init(text: "Reconnected."),
            ])
        }
        let numberOfDiscardedChatMessages = message.id - nextExpectedWatchChatPostId
        if numberOfDiscardedChatMessages > 0 {
            appendInfoMessage(message: message, segments: [
                .init(text: String(numberOfDiscardedChatMessages)),
                .init(text: numberOfDiscardedChatMessages == 1 ? "message" : "messages"),
                .init(text: "discarded."),
            ])
        }
        nextExpectedWatchChatPostId = message.id + 1
        let now = ContinuousClock.now
        if latestChatMessageTime.duration(to: now) > .seconds(settings.chat.notificationRate) {
            appendRedLineMessage(message: message)
            if settings.chat.notificationOnMessage {
                WKInterfaceDevice.current().play(.notification)
            }
        }
        latestChatMessageTime = now
        chat.posts.prepend(
            WatchChatPost(id: message.id,
                          kind: .normal,
                          displayName: message.displayName,
                          userColor: message.userColor.color(),
                          userBadges: message.userBadges,
                          segments: message.segments.map { WatchChatPostSegment(
                              text: $0.text,
                              url: makeUrl(url: $0.url)
                          ) },
                          timestamp: message.timestamp,
                          highlight: message.highlight
                              .map { ChatPostHighlight.fromWatchProtocol(highlight: $0) })
        )
        numberOfNormalPostsInChat += 1
        while numberOfNormalPostsInChat > maximumNumberOfWatchChatMessages {
            if chat.posts.popLast()?.kind == .normal {
                numberOfNormalPostsInChat -= 1
            }
        }
    }

    private func handleSpeedAndTotal(_ data: Any) throws {
        guard let speedAndTotal = data as? String else {
            return
        }
        preview.speedAndTotal = speedAndTotal
        latestSpeedAndTotalTime = .now
    }

    private func handleRecordingLength(_ data: Any) throws {
        guard let recordingLength = data as? String else {
            return
        }
        preview.recordingLength = recordingLength
        latestRecordingLengthTime = .now
    }

    private func handleAudioLevel(_ data: Any) throws {
        guard let audioLevel = data as? Float else {
            return
        }
        preview.audioLevel = audioLevel
        latestAudioLevelTime = .now
    }

    private func handleIsLive(_ data: Any) throws {
        guard let value = data as? Bool else {
            return
        }
        control.isLive = value
    }

    private func handleIsRecording(_ data: Any) throws {
        guard let value = data as? Bool else {
            return
        }
        control.isRecording = value
    }

    private func handleIsMuted(_ data: Any) throws {
        guard let value = data as? Bool else {
            return
        }
        control.isMuted = value
    }

    private func handleSettings(_ data: Any) throws {
        guard let settings = data as? Data else {
            return
        }
        self.settings = try JSONDecoder().decode(WatchSettings.self, from: settings)
        viaRemoteControl = self.settings.viaRemoteControl
    }

    private func handleThermalState(_ data: Any) throws {
        guard let value = data as? Int,
              let thermalState = ProcessInfo.ThermalState(rawValue: value)
        else {
            return
        }
        preview.thermalState = thermalState
        latestThermalStateTime = .now
    }

    private func handleDaysCameraOff(_ off: Bool) {
        preview.daysCameraOff = off
        daysAlarm?.invalidate()
        daysAlarm = nil
        guard off else {
            return
        }
        WKInterfaceDevice.current().play(.failure)
        daysAlarm = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            WKInterfaceDevice.current().play(.failure)
        }
    }

    private func handlePreview(_ data: Any) throws {
        guard let image = data as? Data else {
            return
        }
        preview.image = UIImage(data: image)
        preview.showPreviewDisconnected = false
        latestPreviewTime = .now
        days.pictureAt = .now
    }

    private func handleZoom(_ data: Any) throws {
        guard let x = data as? Float else {
            return
        }
        guard !preview.isZooming else {
            return
        }
        preview.zoomX = Double(x)
    }

    private func handleZoomPresets(_ data: Any) throws {
        guard let data = data as? Data else {
            return
        }
        preview.zoomPresets = try JSONDecoder().decode([WatchProtocolZoomPreset].self, from: data)
        updateZoomPresets()
    }

    private func handleZoomPreset(_ data: Any) throws {
        guard let data = data as? String else {
            return
        }
        guard let zoomPresetId = UUID(uuidString: data) else {
            return
        }
        preview.zoomPresetId = zoomPresetId
        updateZoomPresets()
    }

    private func updateZoomPresets() {
        if preview.zoomPresets.contains(where: { $0.id == preview.zoomPresetId }) {
            preview.zoomPresetIdPicker = preview.zoomPresetId
        } else {
            preview.zoomPresetIdPicker = nil
        }
    }

    private func handleScenes(_ data: Any) throws {
        guard let data = data as? Data else {
            return
        }
        preview.scenes = try JSONDecoder().decode([WatchProtocolScene].self, from: data)
    }

    private func handleScene(_ data: Any) throws {
        guard let data = data as? String else {
            return
        }
        guard let sceneId = UUID(uuidString: data) else {
            return
        }
        preview.sceneId = sceneId
        preview.sceneIdPicker = sceneId
    }

    private func askDaysState() {
        days.now = .now
        phoneLink.tick()
        if days.choose() {
            daysRouteChanged()
        }
        askCount += 1
        let message = WatchMessageFromWatch.pack(type: .daysState, data: true)
        let both = !days.linked || askCount % 4 == 0
        if both || days.route == .direct {
            phoneLink.send(message)
        }
        guard both || days.route == .paired, WCSession.default.activationState == .activated else {
            return
        }
        WCSession.default.sendMessage(message, replyHandler: { @Sendable reply in
            guard let data = reply["data"] as? Data,
                  let state = try? JSONDecoder().decode(WatchProtocolDaysState.self, from: data)
            else {
                return
            }
            DispatchQueue.main.async {
                self.handleDaysState(state, route: .paired)
            }
        }, errorHandler: { @Sendable _ in })
    }

    private func handleDaysState(_ state: WatchProtocolDaysState, route: DaysRoute) {
        if route == .paired, let key = state.linkKey {
            DaysLink.key = key
        }
        let before = days.answers[route]?.state
        days.answers[route] = .init(state: state, at: .now)
        if days.choose() {
            daysRouteChanged()
        }
        guard route == days.route else {
            return
        }
        if let before, before.recording != state.recording {
            WKInterfaceDevice.current().play(state.recording ? .start : .stop)
        }
        if days.wanted == state.recording {
            days.wanted = nil
        }
        days.startedAt = state.recording ? Date.now.addingTimeInterval(-state.seconds) : nil
        control.isRecording = state.recording
        if preview.daysCameraOff != (state.recording && state.cameraOff) {
            handleDaysCameraOff(state.recording && state.cameraOff)
        }
    }

    private func daysRouteChanged() {
        days.wanted = nil
        days.pictureAt = nil
        preview.image = nil
        preview.daysShot = ""
        let state = days.linked ? days.state : nil
        days.startedAt = state?.recording == true ? Date.now.addingTimeInterval(-(state?.seconds ?? 0)) : nil
        if preview.daysCameraOff {
            handleDaysCameraOff(false)
        }
    }

    func daysSwitchPhone() {
        guard days.switchPhone() else {
            return
        }
        WKInterfaceDevice.current().play(.click)
        daysRouteChanged()
    }

    func send(_ message: [String: Any]) {
        if days.route == .direct {
            phoneLink.send(message)
        } else {
            WCSession.default.sendMessage(message, replyHandler: nil)
        }
    }

    func daysRecord(_ on: Bool) {
        days.wanted = on
        days.wantedAt = .now
        setIsRecording(value: on)
    }

    func startWorkout(type: WatchProtocolWorkoutType) {
        guard workoutSession == nil else {
            return
        }
        authorizeHealthKit {
            DispatchQueue.main.async {
                self.startWorkoutAuthorized(type: type)
                self.control.workoutActive = self.workoutSession != nil
            }
        }
    }

    func stopWorkout() {
        guard let workoutSession else {
            control.workoutActive = false
            return
        }
        workoutSession.stopActivity(with: .now)
    }

    private func startWorkoutAuthorized(type: WatchProtocolWorkoutType) {
        let configuration = HKWorkoutConfiguration()
        var activityType: HKWorkoutActivityType
        let addStepCount: Bool
        let addCyclingMetrics: Bool
        switch type {
        case .walking:
            activityType = .walking
            preview.workoutType = "Walking"
            addStepCount = true
            addCyclingMetrics = false
        case .running:
            activityType = .running
            preview.workoutType = "Running"
            addStepCount = true
            addCyclingMetrics = false
        case .cycling:
            activityType = .cycling
            preview.workoutType = "Cycling"
            addStepCount = false
            addCyclingMetrics = true
        }
        configuration.activityType = activityType
        configuration.locationType = .outdoor
        workoutSession = try? HKWorkoutSession(healthStore: healthStore, configuration: configuration)
        guard let workoutSession else {
            return
        }
        workoutBuilder = workoutSession.associatedWorkoutBuilder()
        guard let workoutBuilder else {
            return
        }
        let dataSource = HKLiveWorkoutDataSource(
            healthStore: healthStore,
            workoutConfiguration: configuration
        )
        if addStepCount {
            dataSource.enableCollection(for: stepCountType, predicate: nil)
        }
        if addCyclingMetrics {
            dataSource.enableCollection(for: cyclingPowerType, predicate: nil)
            dataSource.enableCollection(for: cyclingCadenceType, predicate: nil)
        }
        workoutBuilder.dataSource = dataSource
        workoutSession.delegate = self
        workoutSession.startActivity(with: .now)
        workoutBuilder.delegate = self
        workoutBuilder.beginCollection(withStart: .now) { _, _ in }
    }

    private func authorizeHealthKit(completion: @escaping @Sendable () -> Void) {
        let typesToShare: Set = [
            HKQuantityType.workoutType(),
        ]
        healthStore.requestAuthorization(toShare: typesToShare, read: healthKitTypes) { _, _ in
            completion()
        }
    }

    private func handleViewerCount(_ data: Any) {
        guard let value = data as? String else {
            return
        }
        preview.viewerCount = value
    }

    private func isWorkoutRunning() -> Bool {
        workoutSession?.state == .running
    }

    func setIsLive(value: Bool) {
        let message = WatchMessageFromWatch.pack(type: .setIsLive, data: value)
        send(message)
    }

    func setIsRecording(value: Bool) {
        let message = WatchMessageFromWatch.pack(type: .setIsRecording, data: value)
        send(message)
    }

    func setIsMuted(value: Bool) {
        let message = WatchMessageFromWatch.pack(type: .setIsMuted, data: value)
        send(message)
    }

    func keepAlive() {
        let message = WatchMessageFromWatch.pack(type: .keepAlive, data: true)
        send(message)
    }

    func skipCurrentChatTextToSpeechMessage() {
        let message = WatchMessageFromWatch.pack(type: .skipCurrentChatTextToSpeechMessage, data: true)
        send(message)
    }

    func instantReplay(duration: Int) {
        let data = WatchProtocolInstantReplay(duration: duration)
        guard let data = try? JSONEncoder().encode(data) else {
            return
        }
        let message = WatchMessageFromWatch.pack(type: .instantReplay, data: data)
        send(message)
    }

    func saveReplay() {
        let message = WatchMessageFromWatch.pack(type: .saveReplay, data: true)
        send(message)
    }

    func setZoom(x: Double) {
        let message = WatchMessageFromWatch.pack(type: .setZoom, data: Float(x))
        send(message)
    }

    func setZoomPreset(id: UUID) {
        let message = WatchMessageFromWatch.pack(type: .setZoomPreset, data: id.uuidString)
        send(message)
    }

    func setScene(id: UUID) {
        let message = WatchMessageFromWatch.pack(type: .setScene, data: id.uuidString)
        send(message)
    }

    private func updateWorkoutStats(stats: WatchProtocolWorkoutStats) {
        guard let data = try? JSONEncoder().encode(stats) else {
            return
        }
        let message = WatchMessageFromWatch.pack(type: .updateWorkoutStats, data: data)
        send(message)
    }

    func isShowingStatusThermalState() -> Bool {
        settings.show.thermalState
    }

    func isShowingStatusAudioLevel() -> Bool {
        settings.show.audioLevel
    }

    func isShowingStatusBitrate() -> Bool {
        settings.show.speed && control.isLive
    }

    func isShowingStatusRecording() -> Bool {
        control.isRecording
    }

    func isShowingWorkout() -> Bool {
        isWorkoutRunning()
    }

    func createStreamMarker() {
        let message = WatchMessageFromWatch.pack(type: .createStreamMarker, data: true)
        send(message)
    }

    private func handleWorkoutStateChange(session: HKWorkoutSession,
                                          toState: HKWorkoutSessionState,
                                          date: Date)
    {
        guard session === workoutSession else {
            return
        }
        switch toState {
        case .stopped:
            guard let workoutBuilder else {
                return
            }
            workoutBuilder.endCollection(withEnd: date) { _, _ in
                workoutBuilder.finishWorkout { _, _ in
                    session.end()
                }
            }
        case .ended:
            finishedWorkout(session: session)
        default:
            break
        }
    }

    private func handleWorkoutError(session: HKWorkoutSession) {
        guard session === workoutSession else {
            return
        }
        session.end()
        finishedWorkout(session: session)
    }

    private func finishedWorkout(session _: HKWorkoutSession) {
        workoutSession = nil
        workoutBuilder = nil
        control.workoutActive = false
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(
        _: WCSession,
        activationDidCompleteWith _: WCSessionActivationState,
        error _: (any Error)?
    ) {}

    nonisolated func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let message = message
        DispatchQueue.main.async {
            self.received(message, route: .paired)
        }
    }

    private func received(_ message: [String: Any], route: DaysRoute) {
        guard route == days.route, let (type, data) = WatchMessageToWatch.unpack(message) else {
            return
        }
        numberOfMessagesReceived += 1
        do {
            switch type {
            case .speedAndTotal:
                try self.handleSpeedAndTotal(data)
            case .recordingLength:
                try self.handleRecordingLength(data)
            case .settings:
                try self.handleSettings(data)
            case .chatMessage:
                try self.handleChatMessage(data)
            case .preview:
                try self.handlePreview(data)
            case .daysShot:
                self.preview.daysShot = data as? String ?? ""
            case .daysCameraOff:
                self.handleDaysCameraOff(data as? Bool ?? false)
            case .audioLevel:
                try self.handleAudioLevel(data)
            case .isLive:
                try self.handleIsLive(data)
            case .isRecording:
                try self.handleIsRecording(data)
            case .isMuted:
                try self.handleIsMuted(data)
            case .thermalState:
                try self.handleThermalState(data)
            case .zoom:
                try self.handleZoom(data)
            case .zoomPresets:
                try self.handleZoomPresets(data)
            case .zoomPreset:
                try self.handleZoomPreset(data)
            case .scenes:
                try self.handleScenes(data)
            case .scene:
                try self.handleScene(data)
            case .viewerCount:
                self.handleViewerCount(data)
            case .padelScoreboard:
                try self.handlePadelScoreboard(data)
            case .genericScoreboard:
                try self.handleGenericScoreboard(data)
            case .removeScoreboard:
                try self.handleRemoveScoreboard(data)
            case .scoreboardPlayers:
                try self.handleScoreboardPlayers(data)
            }
        } catch {}
    }

    nonisolated func sessionReachabilityDidChange(_: WCSession) {}

    nonisolated func session(
        _: WCSession,
        didFinish _: WCSessionUserInfoTransfer,
        error _: (any Error)?
    ) {}
}

extension WatchModel: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(
        _ session: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from _: HKWorkoutSessionState,
        date: Date
    ) {
        DispatchQueue.main.async {
            self.handleWorkoutStateChange(session: session, toState: toState, date: date)
        }
    }

    nonisolated func workoutSession(_ session: HKWorkoutSession, didFailWithError _: any Error) {
        DispatchQueue.main.async {
            self.handleWorkoutError(session: session)
        }
    }
}

extension WatchModel: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder,
        didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        var stats = WatchProtocolWorkoutStats()
        for type in collectedTypes {
            guard let quantityType = type as? HKQuantityType else {
                continue
            }
            guard let statistics = workoutBuilder.statistics(for: quantityType) else {
                continue
            }
            stats.update(statistics: statistics)
        }
        guard stats != WatchProtocolWorkoutStats() else {
            return
        }
        DispatchQueue.main.async {
            self.updateWorkoutStats(stats: stats)
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_: HKLiveWorkoutBuilder) {}
}
