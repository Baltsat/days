import AVFoundation
import SwiftUI

/// user-req: face mode shows the front camera in a small draggable window; a tap swaps it with the big view.
/// Preview only: both files keep their own angle whatever is on screen.
@MainActor
final class DaysPip: ObservableObject {
    static let shared = DaysPip()
    @Published private(set) var active = false {
        didSet { sync() }
    }

    @Published var swapped = false {
        didSet { sync() }
    }

    @Published private(set) var screenSharing = false {
        didSet { sync() }
    }

    @Published private(set) var live = false
    /// iOS did not take the second camera; the bubble says so instead of staying away.
    @Published private(set) var refused = false {
        didSet { sync() }
    }

    /// user-req: a fling hides the bubble while the screen is recorded; both cameras go on filming.
    @Published var hidden = false
    /// Over other apps iOS shows one small window. With two cameras it holds his face, not the back camera (KB, 2026-12-27).
    var window: PreviewView? {
        didSet { sync() }
    }

    var both: Bool {
        active && !refused
    }

    var visible = true {
        didSet { sync() }
    }

    let small = PreviewView()
    let big = PreviewView()

    nonisolated static func refuse() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                shared.refused = true
                shared.swapped = false
                shared.live = false
                /// The next tap on the button tries the camera again instead of waiting for one that was never attached.
                daysFaceAttached = nil
                DaysFace.shared.use(camera: nil)
            }
        }
    }

    func face(attached: Bool) {
        if refused {
            refused = false
        }
        guard active != attached else {
            return
        }
        active = attached
        hidden = false
        live = false
    }

    func faceDelivered() {
        live = both
    }

    func screenShareStarted() {
        guard !screenSharing else {
            return
        }
        screenSharing = true
        hidden = false
    }

    func screenShareStopped() {
        guard screenSharing else {
            return
        }
        screenSharing = false
        hidden = false
    }

    private func sync() {
        let on = both && visible
        small.layer.flushAndRemoveImage()
        big.layer.flushAndRemoveImage()
        let mirror = CGAffineTransform(scaleX: -1, y: 1)
        small.layer.setAffineTransform(!swapped ? mirror : .identity)
        big.layer.setAffineTransform(swapped ? mirror : .identity)
        daysPipFeed.set(face: on ? (swapped ? big : small) : nil,
                        scene: on && swapped ? small : nil,
                        window: both ? window : nil)
    }
}

final class DaysPipFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var face: PreviewView?
    private var scene: PreviewView?
    private var window: PreviewView?
    private var seen = false

    var faceInWindow: Bool {
        lock.withLock { window != nil }
    }

    func set(face: PreviewView?, scene: PreviewView?, window: PreviewView?) {
        lock.withLock {
            self.window = window
            self.face = face
            self.scene = scene
            seen = false
        }
    }

    /// user-req: the bubble never shows the shared screen: the screen holds the bubble, so it drew itself inside itself and lagged.
    func share(_: CMSampleBuffer) {}

    func face(_ buffer: CMSampleBuffer) {
        let (view, window, first) = lock.withLock {
            let first = face != nil && !seen
            seen = seen || face != nil
            return (face, window, first)
        }
        if let window {
            buffer.setAttachmentDisplayImmediately()
            window.enqueue(buffer, isFirstAfterAttach: false)
            return
        }
        guard let view else {
            return
        }
        if first {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DaysPip.shared.faceDelivered()
                }
            }
        }
        buffer.setAttachmentDisplayImmediately()
        view.enqueue(buffer, isFirstAfterAttach: false)
    }

    func scene(_ buffer: CMSampleBuffer) {
        guard let view = lock.withLock({ scene }) else {
            return
        }
        buffer.setAttachmentDisplayImmediately()
        view.enqueue(buffer, isFirstAfterAttach: false)
    }
}

let daysPipFeed = DaysPipFeed()

private struct DaysPipLayer: UIViewRepresentable {
    let view: PreviewView

    func makeUIView(context _: Context) -> PreviewView {
        view.videoGravity = .resizeAspectFill
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_: PreviewView, context _: Context) {}
}

struct DaysPipBigView: View {
    @ObservedObject var pip = DaysPip.shared

    var body: some View {
        if pip.both, pip.live, pip.swapped {
            DaysPipLayer(view: pip.big)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

struct DaysPipWindow: View {
    @ObservedObject var pip = DaysPip.shared
    @ObservedObject var dim: DaysDim
    let model: Model
    let screen: CGSize
    let portrait: Bool
    @AppStorage("daysPipCorner") private var corner = 1
    @State private var drag = CGSize.zero

    private var size: CGSize {
        CGSize(width: 116, height: 116)
    }

    private func point(_ corner: Int) -> CGPoint {
        let x = corner % 2 == 0 ? 14 + size.width / 2 : screen.width - 14 - size.width / 2
        let top = portrait ? 64.0 : 56.0
        let bottom = portrait ? 280.0 : 110.0
        let y = corner < 2 ? top + size.height / 2 : screen.height - bottom - size.height / 2
        return CGPoint(x: x, y: y)
    }

    var body: some View {
        ZStack {
            if pip.active || pip.screenSharing, !pip.hidden {
                let at = point(corner)
                ZStack {
                    if pip.live {
                        DaysPipLayer(view: pip.small)
                    } else {
                        Color.black.opacity(0.55)
                        /// user-req: with one camera the big view shows it already; a copy in the bubble is a double (KB, 2026-12-28).
                        if pip.screenSharing, !pip.both {
                            VStack(spacing: 6) {
                                Image(systemName: "rectangle.on.rectangle")
                                    .font(.system(size: 24, weight: .semibold))
                                Text("Screen is recorded")
                                    .font(.system(size: 12, weight: .semibold))
                                    .multilineTextAlignment(.center)
                            }
                            .foregroundStyle(.white)
                            .padding(12)
                        } else if pip.refused {
                            Text("Second camera unavailable")
                                .font(.system(size: 12, weight: .semibold))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                                .padding(12)
                        } else {
                            ProgressView().tint(.white)
                        }
                    }
                }
                    .frame(width: size.width, height: size.height)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(pip.screenSharing ? .red : .white.opacity(0.6), lineWidth: pip.screenSharing ? 4 : 2))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .contentShape(Circle())
                    .position(x: at.x + drag.width, y: at.y + drag.height)
                    .gesture(DragGesture(minimumDistance: 6)
                        .onChanged { drag = $0.translation }
                        .onEnded { value in
                            let end = CGPoint(x: at.x + value.predictedEndTranslation.width,
                                              y: at.y + value.predictedEndTranslation.height)
                            /// user-req: a fling past the screen edge closes the bubble instead of snapping.
                            let off = end.x < -60 || end.y < -60 || end.x > screen.width + 60 || end.y > screen.height + 60
                            if off {
                                drag = .zero
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                if pip.screenSharing {
                                    pip.hidden = true
                                } else {
                                    model.daysSetFace(false)
                                }
                                return
                            }
                            let next = (0 ..< 4).min {
                                hypot(point($0).x - end.x, point($0).y - end.y) < hypot(point($1).x - end.x, point($1).y - end.y)
                            } ?? corner
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                corner = next
                                drag = .zero
                            }
                        })
                    .simultaneousGesture(TapGesture().onEnded {
                        guard pip.both, pip.live else {
                            return
                        }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        pip.swapped.toggle()
                    })
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: (pip.active || pip.screenSharing) && !pip.hidden)
        .onAppear { pip.visible = !dim.dimmed }
        .onChange(of: dim.dimmed) { pip.visible = !$0 }
    }
}
