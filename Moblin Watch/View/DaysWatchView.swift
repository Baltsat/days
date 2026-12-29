import SwiftUI

private let red = Color(red: 0xE5 / 255, green: 0x09 / 255, blue: 0x14 / 255)
private let amber = Color(red: 0xF5 / 255, green: 0xA6 / 255, blue: 0x23 / 255)

enum DaysRoute {
    case paired
    case direct

    var other: DaysRoute {
        self == .paired ? .direct : .paired
    }
}

struct DaysAnswer {
    let state: WatchProtocolDaysState
    let at: Date
}

@MainActor
class DaysWatch: ObservableObject {
    @Published var now = Date.now
    @Published var answers: [DaysRoute: DaysAnswer] = [:]
    @Published private(set) var route = DaysRoute.paired
    @Published var wanted: Bool?
    private var picked: DaysRoute?
    var startedAt: Date?
    var pictureAt: Date?
    var wantedAt = Date.distantPast

    private func fresh(_ at: Date?, _ seconds: Double) -> Bool {
        at.map { now.timeIntervalSince($0) < seconds } ?? false
    }

    var state: WatchProtocolDaysState? {
        answers[route]?.state
    }

    private var answeredAt: Date? {
        answers[route]?.at
    }

    private func rank(_ route: DaysRoute) -> Int {
        guard let answer = answers[route], fresh(answer.at, 10) else {
            return 0
        }
        return answer.state.recording ? 3 : answer.state.onScreen ? 2 : 1
    }

    /// The phone that records comes first, then the one with Days open. His own choice stays while that phone answers.
    func choose() -> Bool {
        if let picked, rank(picked) == 0 {
            self.picked = nil
        }
        let best = picked ?? (rank(route.other) > rank(route) ? route.other : route)
        guard best != route else {
            return false
        }
        route = best
        return true
    }

    var otherPhone: String? {
        rank(route.other) > 0 ? answers[route.other]?.state.phone : nil
    }

    func switchPhone() -> Bool {
        guard otherPhone != nil else {
            return false
        }
        picked = route.other
        return choose()
    }

    var linked: Bool {
        fresh(answeredAt, 6)
    }

    var hasPicture: Bool {
        linked && fresh(pictureAt, 6)
    }

    var recording: Bool {
        linked && state?.recording == true
    }

    var blind: Bool {
        recording && !hasPicture && (state?.cameraOff == true || state?.onScreen == false)
    }

    var waiting: Bool {
        wanted != nil && fresh(wantedAt, 8)
    }

    var failed: Bool {
        wanted != nil && !waiting && fresh(wantedAt, 16)
    }

    var length: String {
        let seconds = Int(max(startedAt.map { now.timeIntervalSince($0) } ?? 0, 0))
        let tail = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds < 3600 ? tail : "\(seconds / 3600):\(tail)"
    }

    var lastSeen: String? {
        guard let answeredAt, let state else {
            return nil
        }
        let minutes = Int(now.timeIntervalSince(answeredAt) / 60)
        return (state.recording ? "It was recording" : "It was not recording")
            + (minutes < 1 ? " just now" : " \(minutes) min ago")
    }
}

/// user-req: one look tells what the iPhone films and whether it records; every empty screen says why and what to do
/// (KB, 2026-12-24).
struct DaysWatchView: View {
    @EnvironmentObject var model: WatchModel
    @ObservedObject var preview: Preview
    @ObservedObject var days: DaysWatch
    @State private var confirmStop = false
    @State private var large = false

    private func status(narrow: Bool = false) -> some View {
        HStack(spacing: 5) {
            if !days.linked {
                Image(systemName: "iphone.slash")
                Text("No link")
            } else if days.recording {
                if !narrow {
                    Circle().fill(.white).frame(width: 8, height: 8)
                }
                Text("REC \(days.length)").monospacedDigit()
            } else {
                if !narrow {
                    Image(systemName: "pause.fill")
                }
                Text("Not recording").lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .font(.system(size: narrow ? 14 : 15, weight: .bold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .padding(.horizontal, narrow ? 7 : 10)
        .padding(.vertical, 3)
        .frame(minHeight: 28)
        .background(days.recording ? red : Color(white: 0.25), in: Capsule())
    }

    private var details: String {
        guard let state = days.state else {
            return ""
        }
        var parts = [state.phone]
        if days.hasPicture {
            parts.append(state.front ? "front" : String(format: state.zoom < 1 ? "%.1f×" : "%g×", (state.zoom * 10).rounded() / 10))
        }
        if state.battery >= 0 {
            parts.append("\(state.battery)%\(state.charging ? "⚡" : "")")
        }
        if state.uploads > 0 {
            parts.append("↑\(state.uploads)")
        }
        return parts.joined(separator: " · ")
    }

    private var message: (icon: String, title: String, text: String, color: Color) {
        if !days.linked {
            return ("iphone.slash", "iPhone does not answer",
                    [days.lastSeen, DaysLink.key == nil ? "Open Days once on the iPhone paired with this watch." :
                        "Open Days on the iPhone and keep it close, with Bluetooth on."].compactMap { $0 }.joined(separator: ". "), .white)
        }
        if days.blind {
            return ("video.slash.fill", "Only sound records", "Unlock the iPhone and open Days.", red)
        }
        if days.state?.onScreen == false {
            return ("iphone", "Open Days on the \(days.state?.phone ?? "iPhone")",
                    "The camera starts only there.", amber)
        }
        return ("camera", "Camera is starting", "", .white)
    }

    private var empty: some View {
        VStack(spacing: 4) {
            Image(systemName: message.icon).font(.title3).foregroundStyle(message.color)
            Text(message.title).font(.system(size: 15, weight: .semibold))
            if !message.text.isEmpty {
                Text(message.text).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 8)
    }

    private var canPress: Bool {
        days.linked && !days.waiting && (days.recording || days.state?.onScreen == true)
    }

    private var button: some View {
        Button {
            if days.recording {
                confirmStop = true
            } else {
                model.daysRecord(true)
            }
        } label: {
            Group {
                if days.waiting {
                    ProgressView().frame(height: 20)
                } else {
                    Text(days.failed ? "Try again" : days.recording ? "Stop" : "Record")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(days.recording ? Color(white: 0.25) : red, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canPress)
        .opacity(canPress || days.waiting ? 1 : 0.4)
    }

    private var quiet: Bool {
        days.recording && days.state?.shot.hasPrefix("calm") == true
    }

    private func picture(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(days.recording ? red : .clear, lineWidth: 2))
            .onTapGesture { large.toggle() }
            .accessibilityLabel("Picture from the iPhone")
            .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var small: some View {
        let text = Text(details + (quiet ? " · quiet, saving space" : ""))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        if days.otherPhone != nil {
            Button {
                model.daysSwitchPhone()
            } label: {
                (Text(Image(systemName: "arrow.left.arrow.right")).font(.system(size: 11, weight: .bold)) + Text(" ") + text)
                    .minimumScaleFactor(0.7)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch to \(days.otherPhone ?? "")")
        } else {
            text.minimumScaleFactor(0.7)
        }
    }

    @ViewBuilder
    private var content: some View {
        if days.hasPicture, let image = preview.image {
            if large {
                picture(image)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { status() }
            } else if image.size.height > image.size.width {
                HStack(spacing: 8) {
                    picture(image)
                    VStack(spacing: 6) {
                        status(narrow: true)
                        small.multilineTextAlignment(.center)
                        Spacer(minLength: 0)
                        button
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 4) {
                    status()
                    picture(image).frame(maxWidth: .infinity, maxHeight: .infinity)
                    small.lineLimit(1)
                    button
                }
            }
        } else {
            VStack(spacing: 4) {
                status()
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
                if days.otherPhone != nil {
                    small.lineLimit(1)
                }
                button
            }
        }
    }

    var body: some View {
        content
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
            .ignoresSafeArea(edges: .bottom)
            .confirmationDialog("Stop recording?", isPresented: $confirmStop) {
                Button("Stop", role: .destructive) {
                    model.daysRecord(false)
                }
            }
    }
}
