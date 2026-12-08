import ReplayKit
import AlertToast
import AVKit
import SwiftUI

func daysToastStyle(titleColor: Color = .white, titleFont: Font? = nil) -> AlertToast.AlertStyle {
    .style(backgroundColor: DaysUI.surface,
           titleColor: titleColor,
           subTitleColor: DaysUI.muted,
           titleFont: titleFont ?? .system(size: 15, weight: .semibold),
           subTitleFont: .system(size: 13))
}

private var daysFakeRecording: Bool {
    #if DEBUG
        UserDefaults.standard.bool(forKey: "DaysFakeRecording")
    #else
        false
    #endif
}

@MainActor private var daysQueueLeft: (bytes: Int64, rate: Double) {
    #if DEBUG
        if UserDefaults.standard.bool(forKey: "DaysFakeUpload") {
            return (13_900_000_000, 2_100_000)
        }
    #endif
    return (daysNetStatus.queueBytes, daysNetStatus.rate)
}

@MainActor private func daysUploadText(_ drive: DriveStatus) -> String? {
    guard let reason = daysUploadReason(drive: drive),
          reason == "Sign in to Google" || reason == "Drive storage is full"
    else {
        return nil
    }
    return reason
}

private extension View {
    /// user-req: controls sit on Liquid Glass like the native Camera app; older iOS gets dark material.
    func daysGlass() -> some View {
        daysGlass(Capsule())
    }

    @ViewBuilder
    func daysGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            background(.ultraThinMaterial, in: shape)
                .environment(\.colorScheme, .dark)
        }
    }
}

@MainActor private func daysSceneLabel(_ index: DaysIndex, recording: Bool) -> String {
    let today = index.today
    let count = today.scenes.count
    let number = recording ? max(count, 1) : count + 1
    return "S\(today.season):E\(today.number) \u{00B7} Scene \(number)"
}

struct DaysPillView: View {
    @ObservedObject var recording: RecordingProvider
    @ObservedObject var drive: DriveStatus
    @ObservedObject var battery: Battery
    @ObservedObject var status: StatusOther
    @ObservedObject private var index = DaysIndex.shared
    @ObservedObject private var quality = DaysQuality.shared
    let isRecording: Bool
    let isLive: Bool
    let onReconnect: () -> Void

    private var recordingNote: String {
        quality.label + (DaysNet.shared.current == .wifi ? "" : " \u{00B7} uploads after Cut")
    }

    private var rec: Bool {
        isRecording || daysFakeRecording
    }

    private var timer: String {
        if daysFakeRecording, !isRecording {
            return "12:33"
        }
        return recording.length.split(separator: " ").first.map(String.init) ?? "0:00"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if rec {
                HStack(spacing: 10) {
                    Circle().fill(DaysUI.red).frame(width: 10, height: 10)
                    Text(timer)
                        .font(.system(size: 24, weight: .light))
                        .monospacedDigit()
                    Text(recordingNote)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 42)
                .daysGlass()
                Text(daysSceneLabel(index, recording: true))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    .padding(.leading, 14)
            } else {
                HStack(spacing: 8) {
                    Circle().fill(index.verdict(index.today).color).frame(width: 7, height: 7)
                    Text(daysSceneLabel(index, recording: false))
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 14)
                .frame(height: 34)
                .daysGlass()
                if drive.signedIn, !drive.hasYouTube {
                    Button(action: onReconnect) {
                        Text("Reconnect Google")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DaysUI.amber)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .daysGlass()
                    }
                    .buttonStyle(.plain)
                } else if let text = daysUploadText(drive) {
                    Text(text)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.leading, 14)
                }
            }
        }
    }
}

struct DaysStatusPill: View {
    @ObservedObject var drive: DriveStatus
    @ObservedObject var battery: Battery
    @ObservedObject var status: StatusOther
    let isLive: Bool

    private var lowBattery: Bool {
        battery.level >= 0 && battery.level < 0.2 && battery.state != .charging && battery.state != .full
    }

    private var hot: Bool {
        status.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    var body: some View {
        if isLive || daysFakeRecording || daysUploadText(drive) != nil || lowBattery || hot {
            pill
        }
    }

    private var pill: some View {
        HStack(spacing: 8) {
            if isLive || daysFakeRecording {
                Text("LIVE")
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(DaysUI.red, in: RoundedRectangle(cornerRadius: 6))
            }
            if let text = daysUploadText(drive) {
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DaysUI.amber)
            }
            if lowBattery {
                Image(systemName: "battery.25").foregroundStyle(DaysUI.amber)
                Text("\(Int(battery.level * 100))%").font(.system(size: 12)).monospacedDigit()
            }
            if hot {
                Image(systemName: "thermometer.high")
                    .foregroundStyle(status.thermalState == .critical ? DaysUI.red : DaysUI.amber)
                Text(status.thermalState == .critical ? "Critical" : "Hot").font(.system(size: 12))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .daysGlass()
    }
}

private struct DaysQualityChip: View {
    let model: Model
    @ObservedObject private var quality = DaysQuality.shared

    var body: some View {
        Button {
            model.cycleQuality()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Text(quality.label)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .daysGlass(Capsule(), interactive: true)
    }
}

private struct DaysRoundButton: View {
    let systemName: String
    var size: CGFloat = 52
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.38, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .daysGlass(Circle(), interactive: true)
    }
}

private struct DaysTrayIcon: View {
    let systemName: String
    var on = false
    let action: () -> Void

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(on ? .black : .white)
                .frame(width: 40, height: 40)
                .background(on ? Color.yellow : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

private struct DaysTorchButton: View {
    let model: Model
    @ObservedObject var overlay: StreamOverlay

    var body: some View {
        DaysTrayIcon(systemName: overlay.isTorchOn ? "bolt.fill" : "bolt.slash", on: overlay.isTorchOn) {
            model.toggleTorch()
        }
    }
}

private final class DaysScreenPicker: RPSystemBroadcastPickerView {
    override func layoutSubviews() {
        super.layoutSubviews()
        for case let button as UIButton in subviews {
            button.frame = bounds
            button.setImage(UIImage(), for: .normal)
        }
    }
}

private struct DaysScreenPickerView: UIViewRepresentable {
    func makeUIView(context _: Context) -> DaysScreenPicker {
        let picker = DaysScreenPicker(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = "\(Bundle.main.bundleIdentifier ?? "").Moblin-Capture"
        picker.showsMicrophoneButton = true
        return picker
    }

    func updateUIView(_: DaysScreenPicker, context _: Context) {}
}

private struct DaysScreenButton: View {
    var body: some View {
        DaysTrayIcon(systemName: "rectangle.on.rectangle") {}
            .allowsHitTesting(false)
            .overlay(DaysScreenPickerView())
    }
}

private struct DaysFlipButton: View {
    let model: Model

    var body: some View {
        DaysRoundButton(systemName: "arrow.triangle.2.circlepath") {
            model.daysFlipCamera()
        }
    }
}

private struct DaysZoomIfBack: View {
    let model: Model
    @ObservedObject var overlay: StreamOverlay

    var body: some View {
        if !overlay.isFrontCameraSelected {
            DaysZoomPillView(model: model, zoom: model.zoom)
        }
    }
}

private struct DaysLockBadge: View {
    @ObservedObject var camera: CameraState

    var body: some View {
        if camera.aeAfLocked {
            Label("AE/AF LOCK", systemImage: "lock.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.yellow)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .daysGlass()
        }
    }
}

private struct DaysFaceButton: View {
    let model: Model
    @AppStorage(DaysFace.key) private var on = false

    var body: some View {
        DaysTrayIcon(systemName: on ? "person.crop.rectangle.stack.fill" : "person.crop.rectangle.stack", on: on) {
            model.daysSetFace(!on)
        }
    }
}

private struct DaysRecordButton: View {
    let isRecording: Bool
    let onStart: () -> Void
    let onStop: () -> Void
    let onClipStart: () -> Void
    let onClipEnd: () -> Void
    @State private var progress = 0.0
    @State private var pressAt: Date?
    @State private var hold: DispatchWorkItem?
    @State private var clipping = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().stroke(.white.opacity(0.9), lineWidth: 3).frame(width: 76, height: 76)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(DaysUI.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: isRecording ? 6 : 30)
                    .fill(DaysUI.red)
                    .frame(width: isRecording ? 28 : 60, height: isRecording ? 28 : 60)
            }
            .frame(width: 84, height: 84)
            .scaleEffect(clipping ? 1.15 : 1)
            .contentShape(Circle())
            .animation(.easeInOut(duration: 0.2), value: isRecording)
            .animation(.easeInOut(duration: 0.2), value: clipping)
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in pressed() }.onEnded { _ in released() })
            Text(clipping ? "Release to save" : isRecording ? "Hold to cut" : "Roll · hold for clip")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
        }
    }

    /// user-req: tap starts a take, hold while idle records a 4K clip until release, hold 1.5 s while recording cuts.
    private func pressed() {
        guard pressAt == nil else {
            return
        }
        pressAt = Date()
        let recording = isRecording
        if recording {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.linear(duration: 1.5)) {
                progress = 1
            }
        }
        let work = DispatchWorkItem {
            if recording {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                progress = 0
                onStop()
            } else {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                clipping = true
                onClipStart()
            }
        }
        hold = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (recording ? 1.5 : 0.35), execute: work)
    }

    private func released() {
        let held = Date().timeIntervalSince(pressAt ?? Date())
        hold?.cancel()
        hold = nil
        pressAt = nil
        withAnimation(.easeOut(duration: 0.15)) {
            progress = 0
        }
        if clipping {
            clipping = false
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onClipEnd()
        } else if !isRecording, held < 0.35 {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onStart()
        }
    }
}

private struct DaysZoomPillView: View {
    let model: Model
    @ObservedObject var zoom: Zoom
    @State private var from: Float?
    @State private var dial = false
    @State private var hide = 0

    private var low: Float { model.cameraZoomXMinimum }
    private var high: Float { min(model.cameraZoomXMaximum, 10) }
    private var stops: [Float] { ([0.5, 1, 2, 3, 5, 10] as [Float]).filter { $0 >= low - 0.01 && $0 <= high + 0.01 } }

    private func name(_ x: Float) -> String {
        (x < 1 ? String(format: "%.1f", x).replacingOccurrences(of: "0.", with: ".") : String(format: "%g", (x * 10).rounded() / 10))
            + "\u{00D7}"
    }

    private func button(_ x: Float) -> some View {
        let active = abs(zoom.x - x) < (x < 1 ? 0.2 : 0.25)
        return Text(active ? name(zoom.x) : name(x).replacingOccurrences(of: "\u{00D7}", with: ""))
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(active ? .yellow : .white.opacity(0.75))
            .frame(width: 38, height: 38)
            .background(active ? Color.white.opacity(0.22) : .clear, in: Circle())
            .contentShape(Circle())
            .onTapGesture {
                model.setZoomX(x: x, rate: 8)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
    }

    private func drag(_ width: CGFloat) {
        let start = from ?? zoom.x
        if from == nil {
            from = start
            withAnimation(.easeOut(duration: 0.15)) { dial = true }
        }
        hide += 1
        let x = min(max(start * Float(pow(2, -width / 90)), low), high)
        let snapped = stops.first { abs(log2($0 / x)) < 0.06 } ?? x
        if snapped != x, abs(zoom.x - snapped) > 0.001 {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        }
        model.setZoomX(x: snapped)
    }

    private func drop() {
        from = nil
        hide += 1
        let mine = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if mine == hide {
                withAnimation(.easeIn(duration: 0.2)) { dial = false }
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(stops.filter { $0 <= 2 }, id: \.self) { button($0) }
        }
        .padding(4)
        .daysGlass()
        .overlay(alignment: .bottom) {
            if dial {
                DaysZoomDial(x: zoom.x, low: low, high: high, stops: stops, label: name(zoom.x))
                    .offset(y: -54)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        /// user-req: sliding on the zoom pill opens a zoom wheel like the iPhone Camera has (KB, 2026-12-08).
        .simultaneousGesture(DragGesture(minimumDistance: 6)
            .onChanged { drag($0.translation.width) }
            .onEnded { _ in drop() })
    }
}

private struct DaysZoomDial: View {
    let x: Float
    let low: Float
    let high: Float
    let stops: [Float]
    let label: String

    private let radius: CGFloat = 700
    private let perOctave = 7.37

    private func angle(_ v: Float) -> Double {
        Double(log2(v / x)) * perOctave
    }

    private var ticks: [Float] {
        let first = Int((log2(low) * 10).rounded(.up))
        let last = Int((log2(high) * 10).rounded(.down))
        return first > last ? [] : (first...last).map { pow(2, Float($0) / 10) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            ForEach(ticks, id: \.self) { v in
                Rectangle()
                    .fill(.white.opacity(0.55))
                    .frame(width: 1, height: 7)
                    .offset(y: 26)
                    .rotationEffect(.degrees(angle(v)), anchor: UnitPoint(x: 0.5, y: radius / 7))
            }
            ForEach(stops, id: \.self) { v in
                VStack(spacing: 2) {
                    Text(v < 1 ? ".5" : String(format: "%g", v))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Rectangle().fill(.white).frame(width: 2, height: 11)
                }
                .offset(y: 8)
                .rotationEffect(.degrees(angle(v)), anchor: UnitPoint(x: 0.5, y: radius / 27))
            }
            Rectangle().fill(.yellow).frame(width: 2, height: 30).offset(y: 6)
            Text(label)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.yellow)
                .offset(y: -14)
        }
        .frame(width: 300, height: 54, alignment: .top)
        .background(.black.opacity(0.45), in: Capsule())
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                     .init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing).padding(.top, -30))
    }
}

struct DaysBlackView: View {
    let model: Model
    @State private var hint = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if hint {
                Text("Double-tap to wake")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.setStealthMode(on: false)
        }
        .onAppear {
            model.disableScreenPreview()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                hint = false
            }
        }
        .onDisappear {
            model.maybeEnableScreenPreview()
        }
    }
}

@MainActor private var daysAutoStartDone = false

struct DaysOverlayView: View {
    @EnvironmentObject var model: Model
    @ObservedObject var orientation: Orientation
    @ObservedObject var recording: RecordingProvider
    @ObservedObject var drive: DriveStatus
    let isRecording: Bool
    @ObservedObject private var daysIndex = DaysIndex.shared
    @State private var showHome = false
    @ObservedObject private var prompter = DaysPrompter.shared

    private var rec: Bool {
        isRecording || daysFakeRecording
    }

    private var pill: some View {
        DaysPillView(recording: recording,
                     drive: drive,
                     battery: model.battery,
                     status: model.statusOther,
                     isRecording: isRecording,
                     isLive: model.isLive) {
            model.driveSignIn()
        }
    }

    private var statusPill: some View {
        DaysStatusPill(drive: drive, battery: model.battery, status: model.statusOther, isLive: model.isLive)
    }

    private var topRight: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if rec {
                statusPill
            } else {
                DaysQualityChip(model: model)
            }
        }
    }

    private var library: some View {
        DaysRoundButton(systemName: "film.stack") {
            showHome = true
        }
    }

    /// user-req: one glass tray for the toggles, like the native Camera's control strip; it must fit a 375 pt screen.
    private var tray: some View {
        HStack(spacing: 2) {
            DaysTrayIcon(systemName: "moon") {
                model.setStealthMode(on: true)
            }
            if DaysFace.supported {
                DaysFaceButton(model: model)
            }
            DaysScreenButton()
            DaysTorchButton(model: model, overlay: model.streamOverlay)
            DaysTrayIcon(systemName: "text.alignleft", on: prompter.shown) {
                if prompter.shown {
                    prompter.close()
                } else {
                    prompter.shown = true
                }
            }
        }
        .padding(4)
        .daysGlass()
    }

    private var record: some View {
        DaysRecordButton(isRecording: rec,
                         onStart: { model.startRecording() },
                         onStop: { model.stopRecording() },
                         onClipStart: { model.daysClipStart() },
                         onClipEnd: { model.daysClipStop() })
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                DaysPipBigView()
                DaysPrompterOverlay(screen: geometry.size, recording: rec)
                content(portrait: geometry.size.height >= geometry.size.width)
                DaysPipWindow(dim: daysDim, model: model, screen: geometry.size, portrait: geometry.size.height >= geometry.size.width)
            }
        }
        .onChange(of: isRecording) { recording in
            if recording {
                prompter.takeStarted()
            } else {
                prompter.takeStopped()
            }
        }
        .fullScreenCover(isPresented: $showHome) {
            DaysHomeView(index: daysIndex).environmentObject(model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .daysCloseCovers)) { _ in
            if showHome {
                showHome = false
                daysLog("dim: closed home to dim")
            }
        }
        .onAppear {
            daysIndex.attach(model: model)
            #if DEBUG
                if UserDefaults.standard.bool(forKey: "DaysOpenHome") {
                    showHome = true
                }
            #endif
            model.completePendingYouTube()
            guard UserDefaults.standard.bool(forKey: DaysPrefs.autoStart), !daysAutoStartDone else {
                return
            }
            daysAutoStartDone = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if !model.isRecording {
                    model.startRecording()
                }
            }
        }
    }

    @ViewBuilder
    private func content(portrait: Bool) -> some View {
        if portrait {
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    pill
                    Spacer()
                    topRight
                }
                Spacer()
                DaysLockBadge(camera: model.camera)
                    .padding(.bottom, 10)
                DaysZoomIfBack(model: model, overlay: model.streamOverlay)
                    .padding(.bottom, 12)
                tray
                    .padding(.bottom, 18)
                HStack(alignment: .top) {
                    library
                        .padding(.top, 16)
                    Spacer()
                    record
                    Spacer()
                    DaysFlipButton(model: model)
                        .padding(.top, 16)
                }
                .padding(.horizontal, 12)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 10)
        } else {
            HStack(alignment: .top) {
                VStack(alignment: .leading) {
                    pill
                    Spacer()
                    HStack(spacing: 12) {
                        tray
                        DaysZoomIfBack(model: model, overlay: model.streamOverlay)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 16) {
                    topRight
                    Spacer()
                    DaysLockBadge(camera: model.camera)
                    DaysFlipButton(model: model)
                        .padding(.trailing, 16)
                    record
                    library
                        .padding(.trailing, 16)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

@MainActor
final class DaysDim: ObservableObject {
    @Published var dimmed = false
    private var lastTouch = Date()
    private var savedBrightness: CGFloat?

    private var statusCover: UIWindow?
    var touching = false

    init() {
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification,
                     UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification]
        {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let event = note.name.rawValue
                MainActor.assumeIsolated {
                    self?.wake()
                }
            }
        }
    }

    func touch() {
        lastTouch = Date()
    }

    private(set) var dimmedAt = Date()

    /// user-req: on the charger the dimmed screen shows the upload like a charging animation: 20 s after dimming, then 10 s every 5 min.
    func glowVisible(at now: Date) -> Bool {
        let t = Int(now.timeIntervalSince(dimmedAt))
        return t < 20 || t % 300 < 10
    }

    func setGlow(_ on: Bool) {
        guard dimmed else {
            return
        }
        UIScreen.main.brightness = on ? 0.25 : 0.02
    }

    /// user-req: while Days is open the system never dims or locks the screen on its own; Days dims itself. After 10 min with no touch, iOS may lock again.
    var keepAwake: Bool {
        Date().timeIntervalSince(lastTouch) < 600
    }

    private func coverStatusBar(_ on: Bool) {
        guard on else {
            statusCover?.isHidden = true
            statusCover = nil
            return
        }
        guard let scene = UIApplication.shared.connectedScenes.first(where: {
            $0.activationState == .foregroundActive
        }) as? UIWindowScene else {
            return
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .statusBar + 1
        window.backgroundColor = .black
        window.isUserInteractionEnabled = false
        let height = max(scene.statusBarManager?.statusBarFrame.height ?? 0, scene.windows.first?.safeAreaInsets.top ?? 0)
        window.frame = CGRect(x: 0, y: 0, width: scene.screen.bounds.width, height: height)
        window.isHidden = false
        statusCover = window
    }

    private var lastWhy = ""

    func tick(active: Bool, why: String) {
        let idle = Int(Date().timeIntervalSince(lastTouch))
        let state = dimmed ? "dimmed" : !active ? "off: \(why)" : touching && idle <= 30 ? "off: finger down" : "waiting"
        if state != lastWhy {
            lastWhy = state
            daysLog("dim \(state) idle=\(idle)s delay=\(DaysPrefs.dimSeconds)s")
        }
        if !active {
            if dimmed {
                wake()
            }
        } else if !dimmed, !touching || Date().timeIntervalSince(lastTouch) > 30, DaysPrefs.dimSeconds > 0,
                  Date().timeIntervalSince(lastTouch) > Double(DaysPrefs.dimSeconds)
        {
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0.02
            dimmedAt = Date()
            dimmed = true
            coverStatusBar(true)
        }
    }

    func wake() {
        if dimmed {
            daysLog("dim wake")
        }
        if let savedBrightness {
            UIScreen.main.brightness = savedBrightness
        }
        savedBrightness = nil
        coverStatusBar(false)
        dimmed = false
        lastTouch = Date()
    }
}

@MainActor
let daysDim = DaysDim()

/// user-req: an idle open app costs almost nothing — while dimmed and not recording the camera is detached, like the remote-control power saver.
@MainActor var daysCameraParked = false

@MainActor private var daysPlayerOnTop: Bool {
    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.contains { root in
        var next = root.presentedViewController
        while let shown = next {
            if shown is AVPlayerViewController, !shown.isBeingDismissed {
                return true
            }
            next = shown.presentedViewController
        }
        return false
    }
}

extension Notification.Name {
    static let daysCloseCovers = Notification.Name("daysCloseCovers")
}

@MainActor private let daysDimTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

private final class DaysTouchObserver: UIGestureRecognizer {
    private func seen(_ event: UIEvent) {
        let active = event.allTouches?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        MainActor.assumeIsolated {
            daysDim.touch()
            daysDim.touching = active
        }
        if !active {
            state = .failed
        }
    }

    override func touchesBegan(_: Set<UITouch>, with event: UIEvent) {
        seen(event)
    }

    override func touchesMoved(_: Set<UITouch>, with event: UIEvent) {
        seen(event)
    }

    override func touchesEnded(_: Set<UITouch>, with event: UIEvent) {
        seen(event)
    }

    override func touchesCancelled(_: Set<UITouch>, with event: UIEvent) {
        seen(event)
    }
}

private final class DaysTouchDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool
    {
        true
    }
}

@MainActor private let daysTouchDelegate = DaysTouchDelegate()

@MainActor
func daysInstallTouchObserver() {
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
        for window in scene.windows
            where !(window.gestureRecognizers ?? []).contains(where: { $0 is DaysTouchObserver })
        {
            let observer = DaysTouchObserver(target: nil, action: nil)
            observer.cancelsTouchesInView = false
            observer.delaysTouchesBegan = false
            observer.delaysTouchesEnded = false
            observer.delegate = daysTouchDelegate
            window.addGestureRecognizer(observer)
        }
    }
}

struct DaysDimView: View {
    @EnvironmentObject var model: Model
    @ObservedObject var dim: DaysDim
    @ObservedObject var recording: RecordingProvider
    @ObservedObject var drive: DriveStatus
    @State private var keepAwake = true
    @State private var glow = false
    @State private var shift = CGSize.zero

    var body: some View {
        ZStack {
            if dim.dimmed {
                Color.black
                    .ignoresSafeArea()
                if !model.isRecording, daysQueueLeft.bytes > 0, glow {
                    DaysUploadGlow(net: daysNetStatus, index: DaysIndex.shared)
                        .offset(shift)
                        .transition(.opacity)
                }
                VStack {
                    HStack(alignment: .top) {
                        DaysPillView(recording: recording,
                                     drive: drive,
                                     battery: model.battery,
                                     status: model.statusOther,
                                     isRecording: model.isRecording,
                                     isLive: model.isLive) {}
                        Spacer()
                        DaysStatusPill(drive: drive,
                                       battery: model.battery,
                                       status: model.statusOther,
                                       isLive: model.isLive)
                    }
                    .opacity(0.6)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .offset(shift)
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture {
                        dim.wake()
                    }
                    .gesture(DragGesture(minimumDistance: 0).onEnded { _ in
                        dim.wake()
                    })
            }
        }
        .statusBarHidden(dim.dimmed)
        .onChange(of: dim.dimmed) { dimmed in
            if dimmed {
                NotificationCenter.default.post(name: .daysCloseCovers, object: nil)
                model.disableScreenPreview()
                if !model.isRecording {
                    daysCameraParked = true
                    model.detachCamera()
                    daysLog("dim: camera parked")
                }
            } else {
                model.maybeEnableScreenPreview()
                if daysCameraParked {
                    daysCameraParked = false
                    model.attachCamera()
                }
            }
        }
        .onReceive(daysDimTimer) { _ in
            let why = [
                model.showingPanel == .none ? nil : "panel \(model.showingPanel)",
                model.showStealthMode ? "stealth" : nil,
                DaysPrompter.shared.shown ? "prompter" : nil,
                UIApplication.shared.applicationState == .background ? "app not on screen" : nil,
                daysPlayerOnTop ? "player on top" : nil,
            ].compactMap { $0 }
            dim.tick(active: why.isEmpty, why: why.joined(separator: ", "))
            if dim.keepAwake != keepAwake {
                keepAwake = dim.keepAwake
                model.updateScreenAutoOff()
            }
            let wantGlow = dim.dimmed && !model.isRecording && daysQueueLeft.bytes > 0 && dim.glowVisible(at: Date())
            if wantGlow != glow {
                withAnimation(.easeInOut(duration: 1.2)) {
                    glow = wantGlow
                }
                dim.setGlow(wantGlow)
            }
            if dim.dimmed, Int(Date().timeIntervalSince1970) % 60 == 0 {
                shift = CGSize(width: .random(in: -6 ... 6), height: .random(in: 0 ... 10))
            }
        }
    }
}

private struct DaysUploadGlow: View {
    @ObservedObject var net: DaysNetStatus
    @ObservedObject var index: DaysIndex
    @State private var spin = false
    @State private var breathe = false

    private var fraction: Double {
        let angles = index.seasons.flatMap(\.episodes).flatMap(\.scenes).flatMap(\.present).filter { $0.bytes > $0.uploaded }
        let total = angles.reduce(Int64(0)) { $0 + $1.bytes }
        #if DEBUG
            if UserDefaults.standard.bool(forKey: "DaysFakeUpload") {
                return 0.46
            }
        #endif
        return total > 0 ? Double(angles.reduce(Int64(0)) { $0 + $1.uploaded }) / Double(total) : 0
    }

    private var eta: String {
        let (left, rate) = daysQueueLeft
        guard rate > 1000 else {
            return "waiting for Wi-Fi"
        }
        let minutes = Int(Double(left) / rate / 60)
        let time = minutes < 60 ? "\(max(minutes, 1)) min" : "\(minutes / 60) h \(minutes % 60) min"
        return "\(UInt64(rate).formatBytes())/s \u{00B7} \(time)"
    }

    var body: some View {
        VStack(spacing: 26) {
            ZStack {
                Circle().stroke(DaysUI.green.opacity(0.15), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: max(fraction, 0.02))
                    .stroke(AngularGradient(colors: [DaysUI.green.opacity(0.35), DaysUI.green], center: .center),
                            style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Circle()
                    .trim(from: 0, to: 0.08)
                    .stroke(.white.opacity(0.8), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .padding(16)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                VStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 34, weight: .semibold))
                        .offset(y: breathe ? -6 : 4)
                    Text("\(Int(fraction * 100))%")
                        .font(.system(size: 52, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(DaysUI.green)
            }
            .frame(width: 230, height: 230)
            .scaleEffect(breathe ? 1.02 : 0.98)
            VStack(spacing: 6) {
                Text("\(UInt64(daysQueueLeft.bytes).formatBytes()) left to upload")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text(eta)
                    .font(.system(size: 15, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
        }
        .onAppear {
            withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) {
                spin = true
            }
            withAnimation(.easeInOut(duration: 1.6).repeatForever()) {
                breathe = true
            }
        }
    }
}
