import AVFoundation
import CoreMedia
import QuartzCore

/// user-req: long takes are exposed for the brightest part, all the time and on every iPhone; a dark picture can be lifted by code later, a
/// burnt one cannot (KB, 2026-12-31). iOS keeps its own automatic exposure; this only pulls its target down while something burns out.
struct DaysLight {
    /// The darkest it may go. At -2.5 a middle grey still sits at about 45% of its level, which can be lifted; deeper shadows only turn to noise.
    static let floor = -2.5
    /// A lamp or the sun itself always burns out, so a small spot does not count.
    static let spot = 0.01
    /// Long enough for the camera to reach the last target, so one bright moment is not answered twice.
    static let settle = 0.8
    static let patience = 6.0
    /// What the camera really has: a new camera or format starts from zero again.
    var bias = 0.0
    private var changedAt = -1000.0
    private var loweredAt = -1000.0

    /// `burnt`: share of the picture at full white. `near`: share that would be there with a third of a stop more light.
    /// Down quickly, up slowly and only when that cannot burn again, so the picture does not breathe.
    mutating func step(burnt: Double, near: Double, now: Double) -> Double? {
        guard now - changedAt >= Self.settle else {
            return nil
        }
        var next = bias
        if burnt > Self.spot {
            next -= burnt > 0.1 ? 0.5 : burnt > 0.03 ? 0.3 : 0.15
            loweredAt = now
        } else if near < Self.spot / 2, now - loweredAt > Self.patience {
            next += 0.1
        }
        next = min(0, max(Self.floor, next))
        guard abs(next - bias) > 0.001 else {
            return nil
        }
        bias = next
        changedAt = now
        return next
    }

    mutating func reset() {
        self = DaysLight()
    }

    /// Shares over a 64 x 64 grid of the brightness plane.
    static func shares(_ image: CVPixelBuffer) -> (burnt: Double, near: Double)? {
        let format = CVPixelBufferGetPixelFormatType(image)
        let wide = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let bgra = format == kCVPixelFormatType_32BGRA
        let planar = CVPixelBufferIsPlanar(image)
        guard planar || bgra, CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image) else {
            return nil
        }
        let width = planar ? CVPixelBufferGetWidthOfPlane(image, 0) : CVPixelBufferGetWidth(image)
        let height = planar ? CVPixelBufferGetHeightOfPlane(image, 0) : CVPixelBufferGetHeight(image)
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let video = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let black = video ? 16.0 : 0, white = video ? 235.0 : 255
        let top = Int(black + (white - black) * 0.98), close = Int(black + (white - black) * 0.88)
        var burnt = 0, near = 0
        for gy in 0 ..< 64 {
            for gx in 0 ..< 64 {
                let x = (2 * gx + 1) * width / 128, y = (2 * gy + 1) * height / 128
                /// 10 bits lie in the upper part of two bytes: the second byte alone is the 8-bit value.
                let value = Int(bytes[y * stride + (wide ? x * 2 + 1 : bgra ? x * 4 + 1 : x)])
                burnt += value >= top ? 1 : 0
                near += value >= close ? 1 : 0
            }
        }
        return (Double(burnt) / 4096, Double(near) / 4096)
    }
}

final class DaysLightKeeper: @unchecked Sendable {
    static let shared = DaysLightKeeper()
    private let lock = NSLock()
    private var lookedAt = 0.0
    @MainActor private var light = DaysLight()
    @MainActor private var noted = 0.0

    /// Called with every recorded frame; looks at two of them a second.
    func offer(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        let due = lock.withLock {
            guard now - lookedAt >= 0.5 else {
                return false
            }
            lookedAt = now
            return true
        }
        guard due, !DaysPace.isCameraOff, let image = sampleBuffer.imageBuffer, let shares = DaysLight.shares(image) else {
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.look(burnt: shares.burnt, near: shares.near, now: now)
            }
        }
    }

    @MainActor private func look(burnt: Double, near: Double, now: Double) {
        /// A point or a brightness he set by hand is his.
        guard let model = MoblinApp.globalModel, model.isRecording, let device = model.cameraDevice, model.camera.bias == 0,
              !model.camera.aeAfLocked, device.exposureMode == .continuousAutoExposure
        else {
            return
        }
        light.bias = Double(device.exposureTargetBias)
        guard let bias = light.step(burnt: burnt, near: near, now: now) else {
            return
        }
        model.setExposureBias(bias: Float(bias))
        if abs(bias - noted) >= 0.45 || bias == 0 {
            noted = bias
            daysLog(String(format: "light: exposure %.1f, burnt %.1f%%", bias, burnt * 100))
            /// How many stops a later edit may add back.
            driveUploader.event(type: "exposure", detail: String(format: "%.2f", bias))
        }
    }

    @MainActor func takeStopped() {
        light.reset()
        noted = 0
        guard let model = MoblinApp.globalModel, model.camera.bias == 0, let device = model.cameraDevice, device.exposureTargetBias != 0 else {
            return
        }
        model.setExposureBias(bias: 0)
    }
}
