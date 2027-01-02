import AVFoundation
import ImageIO
import Photos

nonisolated(unsafe) var nativeLowLightBoost = false
nonisolated(unsafe) var externalCameraVideoRange = false
nonisolated(unsafe) var photosImageQuality = 0.95

struct CaptureDevice {
    let device: AVCaptureDevice
    let id: UUID
    let isVideoMirrored: Bool
}

struct CaptureDevices {
    var hasSceneDevice: Bool
    var devices: [CaptureDevice]

    func getSceneDevice() -> CaptureDevice? {
        hasSceneDevice ? devices.first : nil
    }
}

protocol VideoCaptureSessionDelegate: AnyObject {
    func videoCaptureSessionDidOutput(_ device: AVCaptureDevice,
                                      _ cameraId: UUID?,
                                      _ sampleBuffer: CMSampleBuffer)
    func videoCaptureSessionWasInterrupted()
}

private func pixelFormatComponentRange(_ pixelFormat: OSType) -> String? {
    guard let description = CVPixelFormatDescriptionCreateWithPixelFormatType(nil,
                                                                              pixelFormat) as? [String: Any]
    else {
        return nil
    }
    return description[kCVPixelFormatComponentRange as String] as? String
}

func isVideoRangePixelFormat(_ pixelFormat: OSType) -> Bool {
    pixelFormatComponentRange(pixelFormat) == kCVPixelFormatComponentRange_VideoRange as String
}

func isFullRangePixelFormat(_ pixelFormat: OSType) -> Bool {
    pixelFormatComponentRange(pixelFormat) == kCVPixelFormatComponentRange_FullRange as String
}

func filterFormatsByColorRange<Format: VideoFormat>(_ formats: [Format],
                                                    _ colorRange: SettingsStreamColorRange) -> [Format]
{
    let preferences: [(Format) -> Bool] = switch colorRange {
    case .full:
        [
            { isFullRangePixelFormat($0.pixelFormat) },
            { $0.pixelFormat != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange },
        ]
    case .limited:
        [{ isVideoRangePixelFormat($0.pixelFormat) }]
    }
    for isPreferred in preferences {
        let preferredFormats = formats.filter(isPreferred)
        if !preferredFormats.isEmpty {
            return preferredFormats
        }
    }
    return formats
}

protocol VideoFormat {
    var pixelFormat: OSType { get }
}

extension AVCaptureDevice.Format: VideoFormat {
    var pixelFormat: OSType {
        formatDescription.mediaSubType.rawValue
    }
}

#if targetEnvironment(macCatalyst)
final class FormatDescriptionMatcher {
    private var formatDescription: CMVideoFormatDescription?

    func match(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let imageBuffer = sampleBuffer.imageBuffer,
              let formatDescription = sampleBuffer.formatDescription,
              !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription, imageBuffer: imageBuffer)
        else {
            return sampleBuffer
        }
        if self.formatDescription.map({
            !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: imageBuffer)
        }) ?? true {
            self.formatDescription = CMVideoFormatDescription.create(imageBuffer: imageBuffer)
        }
        guard let formatDescription = self.formatDescription else {
            return nil
        }
        return CMSampleBuffer.create(imageBuffer,
                                     formatDescription,
                                     sampleBuffer.duration,
                                     sampleBuffer.presentationTimeStamp,
                                     sampleBuffer.decodeTimeStamp)
    }
}
#endif

private func isExternalCameraVideoRange(_ device: AVCaptureDevice,
                                        _ colorRange: SettingsStreamColorRange) -> Bool
{
    if #available(iOS 17.0, *) {
        return externalCameraVideoRange && device.deviceType == .external && colorRange == .limited
    }
    return false
}

private final class VideoRangeRelabeler {
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var formatDescription: CMVideoFormatDescription?
    private var logged = false

    func relabel(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let imageBuffer = sampleBuffer.imageBuffer,
              CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else {
            return sampleBuffer
        }
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        if pool == nil || poolSize != CGSize(width: width, height: height) {
            let attributes: [NSString: AnyObject] = [
                kCVPixelBufferPixelFormatTypeKey: NSNumber(
                    value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ),
                kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
                kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue,
                kCVPixelBufferWidthKey: NSNumber(value: width),
                kCVPixelBufferHeightKey: NSNumber(value: height),
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as NSDictionary, &pool)
            poolSize = CGSize(width: width, height: height)
            formatDescription = nil
        }
        guard let pool else {
            return nil
        }
        var outputImageBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputImageBuffer) == kCVReturnSuccess,
              let outputImageBuffer
        else {
            return nil
        }
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(outputImageBuffer, [])
        for plane in 0 ..< 2 {
            guard let source = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, plane),
                  let destination = CVPixelBufferGetBaseAddressOfPlane(outputImageBuffer, plane)
            else {
                continue
            }
            let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, plane)
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(outputImageBuffer, plane)
            let rows = CVPixelBufferGetHeightOfPlane(imageBuffer, plane)
            let bytes = min(sourceStride, destinationStride)
            for row in 0 ..< rows {
                memcpy(destination + row * destinationStride, source + row * sourceStride, bytes)
            }
        }
        CVPixelBufferUnlockBaseAddress(outputImageBuffer, [])
        CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly)
        CVBufferPropagateAttachments(imageBuffer, outputImageBuffer)
        CVBufferSetAttachment(outputImageBuffer,
                              kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                              .shouldPropagate)
        if formatDescription == nil {
            formatDescription = CMVideoFormatDescription.create(imageBuffer: outputImageBuffer)
            if !logged {
                logged = true
                logger.info("video-unit: Relabeled 420f to 420v: \(String(describing: formatDescription))")
            }
        }
        guard let formatDescription else {
            return nil
        }
        return CMSampleBuffer.create(outputImageBuffer,
                                     formatDescription,
                                     sampleBuffer.duration,
                                     sampleBuffer.presentationTimeStamp,
                                     sampleBuffer.decodeTimeStamp)
    }
}

private final class DeviceOutputHandler: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let device: AVCaptureDevice
    private let cameraId: UUID
    private weak var delegate: (any VideoCaptureSessionDelegate)?
    private let relabeler: VideoRangeRelabeler?
    #if targetEnvironment(macCatalyst)
    private let formatDescriptionMatcher = FormatDescriptionMatcher()
    #endif

    init(device: AVCaptureDevice,
         cameraId: UUID,
         delegate: (any VideoCaptureSessionDelegate)?,
         relabelToVideoRange: Bool)
    {
        self.device = device
        self.cameraId = cameraId
        self.delegate = delegate
        relabeler = relabelToVideoRange ? VideoRangeRelabeler() : nil
    }

    func captureOutput(
        _: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from _: AVCaptureConnection
    ) {
        if DaysPace.cameraFrame() {
            DispatchQueue.main.async {
                MoblinApp.globalModel?.daysCameraFilms()
            }
        }
        #if targetEnvironment(macCatalyst)
        guard let sampleBuffer = formatDescriptionMatcher.match(sampleBuffer) else {
            return
        }
        #endif
        if let relabeler {
            guard let sampleBuffer = relabeler.relabel(sampleBuffer) else {
                return
            }
            delegate?.videoCaptureSessionDidOutput(device, cameraId, sampleBuffer)
        } else {
            delegate?.videoCaptureSessionDidOutput(device, cameraId, sampleBuffer)
        }
    }

    func captureOutput(_: AVCaptureOutput, didDrop _: CMSampleBuffer, from _: AVCaptureConnection) {
        DaysGovernor.noteVideoFrame(written: false)
    }
}

private struct CaptureSessionDevice {
    let device: CaptureDevice
    let input: AVCaptureInput
    let output: AVCaptureVideoDataOutput
    let connection: AVCaptureConnection
    let photoOutput: AVCapturePhotoOutput?
    let photoConnection: AVCaptureConnection?
    let outputHandler: DeviceOutputHandler
}

private func makeCaptureSession() -> AVCaptureMultiCamSession {
    let session = AVCaptureMultiCamSession()
    session.automaticallyConfiguresCaptureDeviceForWideColor = false
    #if !targetEnvironment(macCatalyst)
    if session.isMultitaskingCameraAccessSupported {
        session.isMultitaskingCameraAccessEnabled = true
    }
    #endif
    return session
}

private func setOrientation(
    device: AVCaptureDevice?,
    isLandscapeStreamAndPortraitUi: Bool,
    connection: AVCaptureConnection,
    orientation: AVCaptureVideoOrientation
) {
    #if !targetEnvironment(macCatalyst)
    if #available(iOS 17.0, *), device?.deviceType == .external {
        connection.videoOrientation = .landscapeRight
    } else if useLandscapeStreamAndPortraitUi(device, isLandscapeStreamAndPortraitUi) {
        connection.videoOrientation = .portrait
    } else {
        connection.videoOrientation = orientation
    }
    #endif
}

private let daysFaceFormat = CGSize(width: 1280, height: 720)
private let daysFaceSmallFormat = CGSize(width: 640, height: 480)

private let daysFaceFrame = CMTime(value: 1, timescale: 30)

private enum VideoFormatResult {
    case found(format: AVCaptureDevice.Format, useAutoFrameRate: Bool, useLandscapeInPortrait: Bool)
    case notFound(String)
}

final class VideoCaptureSession: NSObject, @unchecked Sendable {
    weak var delegate: (any VideoCaptureSessionDelegate)?
    weak var processor: Processor?
    let session = makeCaptureSession()
    private var device: AVCaptureDevice?
    private var devices: [CaptureSessionDevice] = []
    /// The front camera of the running pair; nil with one camera.
    private var faceId: UUID?
    private var faceFormat = daysFaceFormat
    private var isRunning = false
    private var cameraControlsEnabled = false
    private var captureSize = CGSize(width: 1920, height: 1080)
    private var fps = VideoUnit.defaultFrameRate
    private var preferAutoFps = false
    private var colorSpace: AVCaptureColorSpace = .sRGB
    private var isLandscapeStreamAndPortraitUi = false
    private let colorRange: SettingsStreamColorRange

    var videoOrientation: AVCaptureVideoOrientation = .portrait {
        didSet {
            guard videoOrientation != oldValue else {
                return
            }
            session.beginConfiguration()
            for device in devices {
                updateOrientation(device: device)
            }
            session.commitConfiguration()
        }
    }

    var torch = false {
        didSet {
            guard let device else {
                if torch {
                    processor?.delegate.streamNoTorch()
                }
                return
            }
            setTorchMode(device, torch ? .on : .off)
        }
    }

    var torchLevel: Float = 1.0 {
        didSet {
            guard let device, torch else {
                return
            }
            setTorchMode(device, .on)
        }
    }

    init(colorRange: SettingsStreamColorRange) {
        self.colorRange = colorRange
        super.init()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleSessionRuntimeError),
                                               name: .AVCaptureSessionRuntimeError,
                                               object: session)
    }

    func startRunning() {
        isRunning = true
        addSessionObservers()
        session.startRunning()
    }

    func stopRunning() {
        isRunning = false
        removeSessionObservers()
        session.stopRunning()
    }

    func getFps() -> Double {
        fps
    }

    func setFps(fps: Float64, preferAutoFps: Bool) {
        self.fps = fps
        self.preferAutoFps = preferAutoFps
        updateDevicesFormat()
    }

    func setColorSpace(colorSpace: AVCaptureColorSpace) {
        self.colorSpace = colorSpace
        updateDevicesFormat()
    }

    func setCaptureSize(_ captureSize: CGSize) {
        self.captureSize = captureSize
        updateDevicesFormat()
    }

    func setCameraControl(enabled: Bool) {
        cameraControlsEnabled = enabled
        session.beginConfiguration()
        updateCameraControls()
        session.commitConfiguration()
    }

    func stopOutputtingSampleBuffers() {
        for device in devices {
            device.output.setSampleBufferDelegate(nil, queue: processorPipelineQueue)
        }
    }

    func attach(params: VideoUnitAttachParams) throws {
        isLandscapeStreamAndPortraitUi = params.isLandscapeStreamAndPortraitUi
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
        }
        removeDevices(session)
        var photoShootDevice: CaptureDevice?
        if params.attachPhotoShoot {
            photoShootDevice = params.devices.getSceneDevice() ?? params.devices.devices.first
        }
        var list = params.devices.devices
        let multiCam = list.count > 1
        if multiCam, !list.allSatisfy({ hasMultiCamFormat($0.device, daysFaceSize($0, params)) }) {
            daysLog("face camera skipped: no multi-cam format at \(Int(captureSize.width))x\(Int(captureSize.height))@\(Int(fps))")
            list = list.filter { daysFaceSize($0, params) == nil }
            DaysPip.refuse()
        }
        faceFormat = daysFaceFormat
        faceId = list.count > 1 ? list.first { daysFaceSize($0, params) != nil }?.id : nil
        for device in list {
            setDeviceFormat(device, multiCam: list.count > 1)
            try attachDevice(device, session, device.id == photoShootDevice?.id)
        }
        if list.count > 1 {
            daysLogCost()
            if session.hardwareCost > 1, let face = devices.first(where: { $0.device.id == faceId }) {
                faceFormat = daysFaceSmallFormat
                setDeviceFormat(face.device, multiCam: true)
                (face.input as? AVCaptureDeviceInput)?.videoMinFrameDurationOverride = daysFaceFrame
                daysLogCost()
            }
            if session.hardwareCost > 1 {
                daysLog("face camera skipped: hardwareCost over 1")
                DaysPip.refuse()
                for device in devices where device.device.device.position == .front {
                    removeConnection(session, device.connection)
                    removeInput(session, device.input)
                    removeOutput(session, device.output)
                }
                devices.removeAll { $0.device.device.position == .front }
                faceId = nil
            }
        }
        device = params.devices.getSceneDevice()?.device
        for device in devices {
            if device.connection.isVideoMirroringSupported {
                device.connection.isVideoMirrored = device.device.isVideoMirrored
            }
            if device.connection.isVideoStabilizationSupported {
                device.connection.preferredVideoStabilizationMode = params.preferredVideoStabilizationMode
            }
            DaysCaptureInfo.shared.attached(device.connection)
            updateOrientation(device: device)
            device.output.setSampleBufferDelegate(device.outputHandler, queue: processorPipelineQueue)
        }
        updateCameraControls()
        attachCameraPreviewLayers(params: params)
    }

    private func daysLogCost() {
        daysLog("multi-cam hardwareCost=\(String(format: "%.2f", session.hardwareCost)) pressure=\(String(format: "%.2f", session.systemPressureCost)) cameras=\(devices.count)")
    }

    func takePhoto(flash: Bool) {
        guard let photoOutput = devices.compactMap(\.photoOutput).first else {
            processor?.delegate.streamPhotoTaken()
            return
        }
        var codec = AVVideoCodecType.jpeg
        if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            codec = .hevc
        }
        let settings = AVCapturePhotoSettings(format: [
            AVVideoCodecKey: codec,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: photosImageQuality],
        ])
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        settings.photoQualityPrioritization = .balanced
        if flash, photoOutput.supportedFlashModes.contains(.on) {
            settings.flashMode = .on
        }
        settings.metadata = [
            kCGImagePropertyIPTCDictionary as String: [
                kCGImagePropertyIPTCKeywords as String: [String(localized: "Moblin photo shoot")],
            ],
        ]
        if #available(iOS 18, *) {
            settings.isShutterSoundSuppressionEnabled = true
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func updateOrientation(device: CaptureSessionDevice) {
        updateOrientation(device: device, connection: device.connection)
        if let photoConnection = device.photoConnection {
            updateOrientation(device: device, connection: photoConnection)
        }
    }

    private func updateOrientation(device: CaptureSessionDevice, connection: AVCaptureConnection) {
        guard connection.isVideoOrientationSupported else {
            return
        }
        setOrientation(device: device.device.device,
                       isLandscapeStreamAndPortraitUi: isLandscapeStreamAndPortraitUi,
                       connection: connection,
                       orientation: videoOrientation)
    }

    private func attachCameraPreviewLayers(params: VideoUnitAttachParams) {
        for (previewLayer, deviceId) in params.cameraPreviewLayers {
            guard params.attachCameraPreview,
                  let device = devices.first(where: { $0.device.id == deviceId }),
                  let port = device.input.ports.first(where: { $0.mediaType == .video })
            else {
                if previewLayer.session != nil {
                    previewLayer.session = nil
                }
                continue
            }
            if previewLayer.session !== session {
                previewLayer.setSessionWithNoConnection(session)
            }
            let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: previewLayer)
            guard session.canAddConnection(connection) else {
                continue
            }
            session.addConnection(connection)
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = device.device.isVideoMirrored
            }
        }
    }

    @objc
    private func handleSessionRuntimeError(_ notification: NSNotification) {
        guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError else {
            return
        }
        let message = error._nsError.localizedFailureReason ?? "\(error.code)"
        daysLog("camera: capture session error \(error._nsError), starting it again")
        processor?.delegate.streamVideoCaptureSessionError(message)
        processorControlQueue.asyncAfter(deadline: .now() + .milliseconds(500)) {
            if self.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func updateDevicesFormat() {
        for device in devices {
            setDeviceFormat(device.device, multiCam: devices.count > 1)
        }
    }

    private func addSessionObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionWasInterrupted),
            name: .AVCaptureSessionWasInterrupted,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionInterruptionEnded),
            name: .AVCaptureSessionInterruptionEnded,
            object: session
        )
    }

    private func removeSessionObservers() {
        NotificationCenter.default.removeObserver(
            self,
            name: .AVCaptureSessionWasInterrupted,
            object: session
        )
        NotificationCenter.default.removeObserver(
            self,
            name: .AVCaptureSessionInterruptionEnded,
            object: session
        )
    }

    @objc
    private func sessionWasInterrupted(_ notification: Notification) {
        logger.debug("video-unit: Session interruption started")
        daysLog("camera: capture session interrupted reason=\(notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int ?? -1)")
        driveUploader.event(type: "camera", detail: "off")
        delegate?.videoCaptureSessionWasInterrupted()
    }

    @objc
    private func sessionInterruptionEnded(_: Notification) {
        logger.debug("video-unit: Session interruption ended")
        daysLog("camera: capture session interruption ended")
        driveUploader.event(type: "camera", detail: "on")
    }

    private func findVideoFormat(
        device: AVCaptureDevice,
        width: Int32,
        height: Int32,
        fps: Float64,
        preferAutoFrameRate: Bool,
        colorSpace: AVCaptureColorSpace,
        multiCam: Bool = false,
        face: Bool = false
    ) -> VideoFormatResult {
        var useAutoFrameRate = false
        var useLandscapeInPortrait = false
        var formats = multiCam ? device.formats.filter(\.isMultiCamSupported) : device.formats
        formats = formats.filter { $0.isFrameRateSupported(fps) }
        if #available(iOS 18, *), preferAutoFrameRate {
            let autoFrameRateFormats = formats.filter(\.isAutoVideoFrameRateSupported)
            if !autoFrameRateFormats.isEmpty {
                formats = autoFrameRateFormats
                useAutoFrameRate = true
            }
        }
        formats = formats.filter { $0.formatDescription.dimensions.width == width }
        if #available(iOS 26, *), isLandscapeStreamAndPortraitUi {
            #if targetEnvironment(macCatalyst)
            let formatsWithRatio9x16: [AVCaptureDevice.Format] = []
            #else
            let formatsWithRatio9x16 = formats.filter { $0.supportedDynamicAspectRatios.contains(.ratio9x16) }
            #endif
            if !formatsWithRatio9x16.isEmpty {
                formats = formatsWithRatio9x16
                useLandscapeInPortrait = true
            } else {
                formats = formats.filter { $0.formatDescription.dimensions.height == height }
            }
        } else {
            formats = formats.filter { $0.formatDescription.dimensions.height == height }
        }
        formats = formats.filter { $0.supportedColorSpaces.contains(colorSpace) }
        if formats.isEmpty {
            return .notFound("No format found matching \(height)p\(Int(fps)), \(colorSpace)")
        }
        /// science-ref: WWDC19 session 249: on A12 every multi-cam format is binned but 1920x1080 and 1920x1440 at 30 fps, so the
        /// XS Max has no unbinned 720p for the face camera. The main camera never takes a binned format.
        let unbinned = formats.filter { !$0.isVideoBinned }
        formats = face && unbinned.isEmpty ? formats : unbinned
        if formats.isEmpty {
            return .notFound("No unbinned video format found")
        }
        let formatColorRange = isExternalCameraVideoRange(device, colorRange) ? .full : colorRange
        guard let format = filterFormatsByColorRange(formats, formatColorRange)
            .max(by: { $0.videoFieldOfView < $1.videoFieldOfView })
        else {
            return .notFound("Unsupported pixel format")
        }
        logger.info("days: format \(format.formatDescription.dimensions.width)x\(format.formatDescription.dimensions.height) fov \(format.videoFieldOfView)")
        return .found(format: format,
                      useAutoFrameRate: useAutoFrameRate,
                      useLandscapeInPortrait: useLandscapeInPortrait)
    }

    private func reportFormatNotFound(_ device: AVCaptureDevice, _ error: String) {
        let (minFps, maxFps) = device.fps
        let activeFormat = """
        Using default: \
        \(device.activeFormat.formatDescription.dimensions.height)p, \
        \(minFps)-\(maxFps) FPS, \
        \(device.activeColorSpace), \
        \(device.activeFormat.formatDescription.mediaSubType)
        """
        logger.info("video-unit: \(error)")
        logger.info("video-unit: \(activeFormat)")
        for format in device.formats {
            logger.info("video-unit: Available format: \(format)")
        }
    }

    /// user-req: in face mode the front camera is a second, smaller file; the back camera keeps the take's size.
    private func daysFaceSize(_ device: CaptureDevice, _ params: VideoUnitAttachParams) -> CGSize? {
        guard params.devices.devices.count > 1, device.device.position == .front,
              params.devices.getSceneDevice()?.device.position == .back
        else {
            return nil
        }
        return daysFaceFormat
    }

    private func hasMultiCamFormat(_ device: AVCaptureDevice, _ size: CGSize?) -> Bool {
        let face = size != nil
        let fps = face ? min(fps, 30) : fps
        let size = size ?? captureSize
        if case .found = findVideoFormat(device: device, width: Int32(size.width), height: Int32(size.height),
                                         fps: fps, preferAutoFrameRate: false, colorSpace: colorSpace, multiCam: true,
                                         face: face)
        {
            return true
        }
        let formats = device.formats.filter(\.isMultiCamSupported).map {
            "\($0.formatDescription.dimensions.width)x\($0.formatDescription.dimensions.height)@\(Int($0.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0))\($0.isVideoBinned ? "b" : "")"
        }
        daysLog("no multi-cam format on \(device.localizedName), it has \(Set(formats).sorted().joined(separator: " "))")
        return false
    }

    /// user-req: two cameras must not lag: the face camera runs at 30 fps at most (its file is a 30 fps side angle),
    /// the main camera keeps the take's frame rate.
    private func setDeviceFormat(_ captureDevice: CaptureDevice, multiCam: Bool) {
        let device = captureDevice.device
        let face = faceId == captureDevice.id
        let fps = face ? min(fps, 30) : fps
        let size = face ? faceFormat : captureSize
        switch findVideoFormat(
            device: device,
            width: Int32(size.width),
            height: Int32(size.height),
            fps: fps,
            preferAutoFrameRate: preferAutoFps && !multiCam,
            colorSpace: colorSpace,
            multiCam: multiCam,
            face: face
        ) {
        case let .found(format, useAutoFrameRate, useLandscapeInPortrait):
            applyDeviceFormat(device: device,
                              format: format,
                              fps: fps,
                              colorSpace: colorSpace,
                              useAutoFrameRate: useAutoFrameRate,
                              useLandscapeInPortrait: useLandscapeInPortrait)
        case let .notFound(error):
            if let (format, altFps) = findClosestVideoFormat(device: device, fps: fps, colorSpace: colorSpace, multiCam: multiCam) {
                applyDeviceFormat(device: device,
                                  format: format,
                                  fps: altFps,
                                  colorSpace: colorSpace,
                                  useAutoFrameRate: false,
                                  useLandscapeInPortrait: false)
            }
            DaysCaptureInfo.shared.formatMissing()
            reportFormatNotFound(device, error)
        }
    }

    private func findClosestVideoFormat(device: AVCaptureDevice,
                                        fps: Float64,
                                        colorSpace: AVCaptureColorSpace,
                                        multiCam: Bool) -> (AVCaptureDevice.Format, Float64)?
    {
        let maxWidth = Int32(captureSize.width)
        let formatColorRange = isExternalCameraVideoRange(device, colorRange) ? .full : colorRange
        for tryFps in [fps, 30.0] {
            var formats = device.formats.filter {
                (!multiCam || $0.isMultiCamSupported)
                    && $0.isFrameRateSupported(tryFps)
                    && $0.formatDescription.dimensions.width <= maxWidth
                    && !$0.isVideoBinned
                    && $0.supportedColorSpaces.contains(colorSpace)
            }
            formats = filterFormatsByColorRange(formats, formatColorRange)
            if let best = formats.max(by: {
                $0.formatDescription.dimensions.width < $1.formatDescription.dimensions.width
            }) {
                /// user-req: bright windows and sky must not burn out (KB, 2026-12-02): of the formats of that size take one
                /// with extended dynamic range when the camera has it.
                let width = best.formatDescription.dimensions.width
                let wide = formats.first { $0.formatDescription.dimensions.width == width && $0.isVideoHDRSupported }
                return (wide ?? best, tryFps)
            }
        }
        return nil
    }

    private func applyDeviceFormat(device: AVCaptureDevice,
                                   format: AVCaptureDevice.Format,
                                   fps: Float64,
                                   colorSpace: AVCaptureColorSpace,
                                   useAutoFrameRate: Bool,
                                   useLandscapeInPortrait: Bool)
    {
        logger.debug("video-unit: Selected format: \(format)")
        do {
            try device.lockForConfiguration()
            if device.activeFormat != format {
                /// A new format resets the zoom to the widest view, so 1x would turn into 0.5x.
                let zoom = device.videoZoomFactor
                device.activeFormat = format
                device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), format.videoMaxZoomFactor)
            }
            device.activeColorSpace = colorSpace
            if format.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = true
            }
            daysLog("camera \(format.formatDescription.dimensions.width)x\(format.formatDescription.dimensions.height) hdr \(format.isVideoHDRSupported ? "on" : "not supported") \(device.localizedName) \(Int(fps)) fps\(format.isVideoBinned ? " binned" : "")\(format.isMultiCamSupported ? " multi-cam" : "") zoom=\(String(format: "%.1f", device.videoZoomFactor))")
            device.setLowLightBoost(value: nativeLowLightBoost)
            device.daysConfigureContinuousFocus()
            if useAutoFrameRate {
                device.setAutoFps()
                processor?.delegate.streamSelectedFps(auto: true)
            } else {
                device.setFps(frameRate: fps)
                processor?.delegate.streamSelectedFps(auto: false)
            }
            if #available(iOS 26, *), useLandscapeInPortrait {
                #if !targetEnvironment(macCatalyst)
                if format.supportedDynamicAspectRatios.contains(.ratio9x16) {
                    device.setDynamicAspectRatio(.ratio9x16)
                }
                #endif
            }
            device.unlockForConfiguration()
            DaysCaptureInfo.shared.formatApplied(width: Int(format.formatDescription.dimensions.width),
                                                 height: Int(format.formatDescription.dimensions.height),
                                                 fps: useAutoFrameRate ? 0 : Int(fps))
        } catch {
            logger.info("video-unit: Error while locking device: \(error)")
        }
    }

    private func attachDevice(_ device: CaptureDevice,
                              _ session: AVCaptureMultiCamSession,
                              _ attachPhotoShoot: Bool) throws
    {
        let input = try AVCaptureDeviceInput(device: device.device)
        /// iOS counts a 60 fps format at 60 fps in hardwareCost, whatever rate runs, unless the input says otherwise.
        if device.id == faceId {
            input.videoMinFrameDurationOverride = daysFaceFrame
        }
        let output = AVCaptureVideoDataOutput()
        let relabelToVideoRange = isExternalCameraVideoRange(device.device, colorRange)
        // Should be removed? Forces extra conversion of HLG and AppleLog formats?
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: relabelToVideoRange
                ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                : colorRange.pixelFormatType(),
        ]
        var connection: AVCaptureConnection?
        if let port = input.ports.first(where: { $0.mediaType == .video }) {
            connection = AVCaptureConnection(inputPorts: [port], output: output)
        }
        var failed = false
        if session.canAddInput(input) {
            session.addInputWithNoConnections(input)
        } else {
            failed = true
        }
        if session.canAddOutput(output) {
            session.addOutputWithNoConnections(output)
        } else {
            failed = true
        }
        if let connection, session.canAddConnection(connection) {
            session.addConnection(connection)
        } else {
            failed = true
        }
        var photoOutput: AVCapturePhotoOutput?
        var photoConnection: AVCaptureConnection?
        if attachPhotoShoot {
            photoOutput = AVCapturePhotoOutput()
            if let port = input.ports.first(where: { $0.mediaType == .video }) {
                photoConnection = AVCaptureConnection(inputPorts: [port], output: photoOutput!)
            }
            if session.canAddOutput(photoOutput!) {
                session.addOutputWithNoConnections(photoOutput!)
            } else {
                failed = true
            }
            if let photoConnection, session.canAddConnection(photoConnection) {
                session.addConnection(photoConnection)
            } else {
                failed = true
            }
            photoOutput!.maxPhotoDimensions = device.device.activeFormat.supportedMaxPhotoDimensions.last!
            photoOutput!.maxPhotoQualityPrioritization = .balanced
        }
        if failed {
            processor?.delegate.streamVideoAttachCameraError()
        } else {
            devices.append(CaptureSessionDevice(
                device: device,
                input: input,
                output: output,
                connection: connection!,
                photoOutput: photoOutput,
                photoConnection: photoConnection,
                outputHandler: DeviceOutputHandler(
                    device: device.device,
                    cameraId: device.id,
                    delegate: delegate,
                    relabelToVideoRange: relabelToVideoRange
                )
            ))
        }
    }

    private func removeDevices(_ session: AVCaptureMultiCamSession) {
        for device in devices {
            removeConnection(session, device.photoConnection)
            removeOutput(session, device.photoOutput)
            removeConnection(session, device.connection)
            removeInput(session, device.input)
            removeOutput(session, device.output)
        }
        devices.removeAll()
    }

    private func removeConnection(_ session: AVCaptureMultiCamSession, _ connection: AVCaptureConnection?) {
        if let connection, session.connections.contains(connection) {
            session.removeConnection(connection)
        }
    }

    private func removeInput(_ session: AVCaptureMultiCamSession, _ input: AVCaptureInput?) {
        if let input, session.inputs.contains(input) {
            session.removeInput(input)
        }
    }

    private func removeOutput(_ session: AVCaptureMultiCamSession, _ output: AVCaptureOutput?) {
        if let output, session.outputs.contains(output) {
            session.removeOutput(output)
        }
    }

    private func setTorchMode(_ device: AVCaptureDevice, _ torchMode: AVCaptureDevice.TorchMode) {
        guard device.isTorchModeSupported(torchMode) else {
            if torchMode == .on {
                processor?.delegate.streamNoTorch()
            }
            return
        }
        do {
            try device.lockForConfiguration()
            if torchMode == .on {
                try device.setTorchModeOn(level: torchLevel.clamped(to: 0.01 ... 1.0))
            } else {
                device.torchMode = torchMode
            }
            device.unlockForConfiguration()
        } catch {
            logger.info("video-unit: Error while setting torch: \(error)")
        }
    }

    private func updateCameraControls() {
        guard #available(iOS 18, *) else {
            return
        }
        if session.supportsControls {
            removeCameraControls()
            addCameraControls()
        }
    }

    @available(iOS 18.0, *)
    func addCameraControls() {
        guard cameraControlsEnabled, let device else {
            return
        }
        let displayVideoZoomFactorMultiplier = device.displayVideoZoomFactorMultiplier
        let zoomSlider = AVCaptureSystemZoomSlider(device: device) { [weak self] zoomFactor in
            let x = Float(displayVideoZoomFactorMultiplier * zoomFactor)
            self?.processor?.delegate.streamSetZoomX(x: x)
        }
        if session.canAddControl(zoomSlider) {
            session.addControl(zoomSlider)
        }
        let exposureBiasSlider =
            AVCaptureSystemExposureBiasSlider(device: device) { [weak self] exposureBias in
                self?.processor?.delegate.streamSetExposureBias(bias: exposureBias)
            }
        if session.canAddControl(exposureBiasSlider) {
            session.addControl(exposureBiasSlider)
        }
        session.setControlsDelegate(self, queue: processorControlQueue)
    }

    @available(iOS 18.0, *)
    func removeCameraControls() {
        for control in session.controls {
            session.removeControl(control)
        }
        session.setControlsDelegate(nil, queue: nil)
    }
}

@available(iOS 18.0, *)
extension VideoCaptureSession: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_: AVCaptureSession) {}

    func sessionControlsWillEnterFullscreenAppearance(_: AVCaptureSession) {}

    func sessionControlsWillExitFullscreenAppearance(_: AVCaptureSession) {}

    func sessionControlsDidBecomeInactive(_: AVCaptureSession) {}
}

extension VideoCaptureSession: AVCapturePhotoCaptureDelegate {
    func photoOutput(_: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        processor?.delegate.streamPhotoTaken()
        if let error {
            logger.info("video-unit: Photo error: \(error)")
            return
        }
        if let photoData = photo.fileDataRepresentation() {
            PHPhotoLibrary.shared().performChanges {
                let creationRequest = PHAssetCreationRequest.forAsset()
                creationRequest.addResource(with: .photo, data: photoData, options: nil)
            } completionHandler: { _, error in
                if let error {
                    logger.info("video-unit: Error saving photo: \(error.localizedDescription)")
                    return
                }
            }
        }
    }
}
