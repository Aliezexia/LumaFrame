import AVFoundation
import Combine
import CoreImage
import ImageIO
import UIKit

enum CameraStatus: Equatable {
    case idle, requesting, ready, denied, unavailable
    case failed(String)
}

struct CameraLens: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let zoom: Double

    static let demoOptions = [
        CameraLens(id: "demo-wide", title: "1×", detail: "演示广角", zoom: 1),
        CameraLens(id: "demo-tele", title: "2×", detail: "演示数码裁切", zoom: 2)
    ]
}

struct LiveReading: Equatable {
    let ev100: Double
    let clipping: ClippingAssessment
    let meteringMode: MeteringMode
    let isStable: Bool
    let capturedAt: Date
    /// AE is at its dark limit or the metered area is very dark.
    var isLowLight = false
}

struct CapturedReading {
    let clipping: ClippingAssessment
    let ev100: Double
    let image: UIImage
    let capturedAt: Date
    let zoom: Double
    let lensTitle: String
    let meteringMode: MeteringMode
    let meteringPoint: MeteringPoint
    let diagnostics: MeteringDiagnostics?
    let notes: [ReadingNote]

    init(ev100: Double, image: UIImage, capturedAt: Date, zoom: Double,
         lensTitle: String = "广角", meteringMode: MeteringMode = .matrix,
         meteringPoint: MeteringPoint = .center, clipping: ClippingAssessment = .none,
         diagnostics: MeteringDiagnostics? = nil, notes: [ReadingNote] = []) {
        self.clipping = clipping
        self.ev100 = ev100; self.image = image; self.capturedAt = capturedAt; self.zoom = zoom
        self.lensTitle = lensTitle; self.meteringMode = meteringMode; self.meteringPoint = meteringPoint
        self.diagnostics = diagnostics; self.notes = notes
    }
}

enum CameraFailure: LocalizedError {
    case noCamera, configuration, unstable, interrupted, invalidCalibration, rendering, sceneChanged
    case lensUnavailable, lensSwitch, meteringUnavailable, tooDark

    var errorDescription: String? {
        switch self {
        case .noCamera: return "这台设备没有可用的后置相机。可使用演示模式体验交互。"
        case .configuration: return "相机暂时无法启动，请稍后重试。"
        case .unstable: return "光线还不稳定，请保持手机不动后重新测光。"
        case .interrupted: return "相机被其他应用或系统暂时占用，请返回取景后重试。"
        case .invalidCalibration: return "校准值无效，请在设置中重新输入。"
        case .rendering: return "未能生成取景参考图，请重新测光。"
        case .sceneChanged: return "取景状态已改变，请重新测光。"
        case .lensUnavailable: return "当前设备没有这个可用镜头。"
        case .lensSwitch: return "未能切换镜头，已保留原镜头，请重试。"
        case .meteringUnavailable: return "当前画面无法生成分区读数，请调整取景后重试。"
        case .tooDark: return "光线低于可测范围。请增加光线，或改用入射式测光表。"
        }
    }
}

/// UI state lives on the main actor; all capture mutations run on the pipeline queue.
@MainActor
final class CameraService: ObservableObject {
    @Published private(set) var status: CameraStatus = .idle
    @Published private(set) var liveEV100: Double?
    @Published private(set) var liveReading: LiveReading?
    var onCompensationControl: ((Double) -> Void)?
    @Published private(set) var isStable = false
    @Published private(set) var zoom: Double = 1
    @Published private(set) var lenses: [CameraLens] = []
    @Published private(set) var selectedLensID = ""
    @Published private(set) var isSwitchingLens = false

    let session: AVCaptureSession
    private let pipeline: CameraPipeline
    private var desiredRunning = false
    private var starting = false
    private var lifecycleRevision = 0
    private var meteringRevision = 0
    private var metering = MeteringConfiguration()
    private var capturing = false

    init() {
        let pipeline = CameraPipeline()
        self.pipeline = pipeline
        session = pipeline.session
        pipeline.onLiveReading = { [weak self] generation, revision, reading in
            Task { @MainActor [weak self] in
                guard let self, self.desiredRunning, self.status == .ready,
                      generation == self.lifecycleRevision, revision == self.meteringRevision else { return }
                self.liveReading = reading
            }
        }
        pipeline.onCompensationControl = { [weak self] value in
            Task { @MainActor [weak self] in self?.onCompensationControl?(value) }
        }
        pipeline.onSample = { [weak self] generation, revision, ev, stable, zoom in
            Task { @MainActor [weak self] in
                guard let self, self.desiredRunning, generation == self.lifecycleRevision,
                      revision == self.meteringRevision, self.status == .ready else { return }
                self.liveEV100 = ev
                self.isStable = stable
                self.zoom = zoom
            }
        }
        pipeline.onStatus = { [weak self] generation, status in
            Task { @MainActor [weak self] in
                guard let self, self.desiredRunning, generation == self.lifecycleRevision else { return }
                self.status = status
                if status != .ready {
                    self.isStable = false
                    self.liveEV100 = nil
                    self.liveReading = nil
                }
            }
        }
    }

    func start() async {
        desiredRunning = true
        guard status != .ready, !starting else { return }
        starting = true
        defer { starting = false }

        // One startup owns the loop. A start received while it is awaiting permission
        // or the capture queue updates the intent instead of being lost.
        while desiredRunning {
            let revision = lifecycleRevision
            status = .requesting
            let authorized: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: authorized = true
            case .notDetermined:
                authorized = await AVCaptureDevice.requestAccess(for: .video)
            default: authorized = false
            }
            // A permission sheet may outlive the scene that requested it. Only an
            // explicit later start can restore desiredRunning after stop().
            guard desiredRunning else { return }
            guard revision == lifecycleRevision else { continue }
            guard authorized else { status = .denied; return }

            do {
                let snapshot = try await pipeline.start(generation: revision)
                guard desiredRunning, revision == lifecycleRevision else {
                    pipeline.stop(generation: lifecycleRevision)
                    continue
                }
                apply(snapshot)
                status = .ready
                return
            } catch {
                guard desiredRunning else { return }
                guard revision == lifecycleRevision else { continue }
                switch error {
                case CameraFailure.noCamera: status = .unavailable
                default: status = .failed(error.localizedDescription)
                }
                return
            }
        }
    }

    func stop() {
        desiredRunning = false
        lifecycleRevision += 1
        pipeline.stop(generation: lifecycleRevision)
        status = .idle
        liveEV100 = nil
        liveReading = nil
        isStable = false
    }

    func updateMetering(mode: MeteringMode, point: MeteringPoint, aspectRatio: Double) {
        guard aspectRatio.isFinite, aspectRatio > 0 else { return }
        let next = MeteringConfiguration(mode: mode,
            point: SpatialMetering.clampedPoint(point, aspectRatio: aspectRatio), aspectRatio: aspectRatio)
        guard next != metering else { return }
        metering = next
        meteringRevision += 1
        isStable = false
        pipeline.updateMetering(next, revision: meteringRevision)
    }

    func syncControlCompensation(_ value: Double) {
        guard value.isFinite else { return }
        pipeline.syncControlCompensation(value)
    }

    func setZoom(_ factor: Double) {
        guard factor.isFinite else { return }
        // Compatibility for the original 1×/2× control. New UI selects explicit routes.
        guard let lens = lenses.first(where: { abs($0.zoom - factor) < 0.05 }) else { return }
        Task { try? await selectLens(lens.id) }
    }

    func selectLens(_ id: String) async throws {
        guard desiredRunning, status == .ready, !isSwitchingLens else { throw CameraFailure.interrupted }
        guard lenses.contains(where: { $0.id == id }) else { throw CameraFailure.lensUnavailable }
        guard id != selectedLensID else { return }
        lifecycleRevision += 1
        let revision = lifecycleRevision
        isSwitchingLens = true
        isStable = false
        liveEV100 = nil
        liveReading = nil
        defer { isSwitchingLens = false }
        do {
            let snapshot = try await pipeline.selectLens(id, generation: revision)
            guard desiredRunning, revision == lifecycleRevision else { throw CameraFailure.sceneChanged }
            apply(snapshot)
        } catch {
            guard desiredRunning, revision == lifecycleRevision else { throw CameraFailure.sceneChanged }
            // Recoverable switching failures leave the original input and selection intact.
            if case CameraFailure.configuration = error { status = .failed(error.localizedDescription) }
            throw error
        }
    }

    private func apply(_ snapshot: CameraLensSnapshot) {
        lenses = snapshot.lenses
        selectedLensID = snapshot.selectedID
        zoom = snapshot.zoom
    }

    func captureReading(calibrationEV: Double, mode: MeteringMode = .matrix,
                        point: MeteringPoint = .center, aspectRatio: Double = 0.75) async throws -> CapturedReading {
        guard calibrationEV.isFinite else { throw CameraFailure.invalidCalibration }
        guard aspectRatio.isFinite, aspectRatio > 0 else { throw CameraFailure.meteringUnavailable }
        guard status == .ready, !isSwitchingLens else { throw CameraFailure.interrupted }
        guard !capturing else { throw CameraFailure.unstable }
        capturing = true
        defer { capturing = false }
        let revision = lifecycleRevision
        let regionRevision = meteringRevision
        // Only a capture that requested a protection bias needs to restore it; restoring
        // unconditionally would reset the live stability gate after every lock.
        var biasRequested = false
        do {
            let first = try await waitForReading(calibrationEV: calibrationEV, mode: mode, point: point,
                                                 aspectRatio: aspectRatio, revision: revision)
            var result = first
            // A bias cannot move AE beyond a range end it has already reached.
            let limit = first.diagnostics?.exposureLimit
            if let warning = first.clipping.warning,
               !(warning == .shadows && limit == .dark), !(warning == .highlights && limit == .bright) {
                do {
                    biasRequested = true
                    try await pipeline.setTargetBias(warning == .highlights ? -2 : 2, generation: revision)
                    let second = try await waitForReading(calibrationEV: calibrationEV, mode: mode, point: point,
                                                         aspectRatio: aspectRatio, revision: revision)
                    let improved = warning == .highlights
                        ? second.clipping.highlightFraction < first.clipping.highlightFraction
                        : second.clipping.shadowFraction < first.clipping.shadowFraction
                    if improved {
                        result = CapturedReading(ev100: second.ev100, image: first.image,
                            capturedAt: second.capturedAt, zoom: second.zoom, lensTitle: second.lensTitle,
                            meteringMode: second.meteringMode, meteringPoint: second.meteringPoint,
                            clipping: second.clipping, diagnostics: second.diagnostics,
                            notes: second.notes + [warning == .highlights ? .highlightRemetered : .shadowRemetered])
                    }
                } catch {
                    // Protection is best-effort; cancellation and scene changes still propagate below.
                }
            }
            if biasRequested { await pipeline.restoreTargetBias(generation: revision) }
            try Task.checkCancellation()
            guard status == .ready, revision == lifecycleRevision,
                  regionRevision == meteringRevision else { throw CameraFailure.sceneChanged }
            return result
        } catch {
            if biasRequested { await pipeline.restoreTargetBias(generation: revision) }
            throw error
        }
    }

    private func waitForReading(calibrationEV: Double, mode: MeteringMode, point: MeteringPoint,
                                aspectRatio: Double, revision: Int) async throws -> CapturedReading {
        // The bounded wait allows AE to settle without freezing the UI.
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            try Task.checkCancellation()
            guard status == .ready, !isSwitchingLens else { throw CameraFailure.interrupted }
            guard revision == lifecycleRevision else { throw CameraFailure.sceneChanged }
            if let reading = try await pipeline.captureIfStable(calibrationEV: calibrationEV, mode: mode,
                                                               point: point, aspectRatio: aspectRatio) {
                guard status == .ready, revision == lifecycleRevision else { throw CameraFailure.sceneChanged }
                return reading
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw CameraFailure.unstable
    }
}

private struct MeteringConfiguration: Equatable, Sendable {
    var mode: MeteringMode = .matrix
    var point: MeteringPoint = .center
    var aspectRatio: Double = 0.75
}

private struct CameraLensSnapshot: Sendable {
    let lenses: [CameraLens]
    let selectedID: String
    let zoom: Double
}

// Mutable capture state is confined to `queue`. Callbacks are installed before first
// start and subsequently only read on that queue; the capture session is shared solely
// with AVFoundation's preview layer, which is designed for this use.
private final class CameraPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    var onSample: ((Int, Int, Double?, Bool, Double) -> Void)?
    var onLiveReading: ((Int, Int, LiveReading?) -> Void)?
    var onCompensationControl: ((Double) -> Void)?
    private var metering = MeteringConfiguration()
    private var meteringRevision = 0
    private var pendingExposurePoint = true
    private var hasPublishedReading = false
    private var compensationValue: Double = 0
    // Store behind NSObject so the enclosing pipeline remains available on iOS 17.
    private var compensationControl: NSObject?
    var onStatus: ((Int, CameraStatus) -> Void)?

    private let queue = DispatchQueue(label: "com.lumaframe.camera", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var device: AVCaptureDevice?
    private var activeInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var discoveredDevices: [AVCaptureDevice] = []
    private var routes: [LensRoute] = []
    private var selectedLensID = "wide"
    private var configured = false
    private var wantsRunning = false
    private var generation = 0
    private var interrupted = false
    private var sample: FrameSample?
    private var stableCount = 0
    private var previousEV: Double?
    private var lastPublish = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private var minimumFrameTime = CMTime.invalid
    private var usesExposureRect = false
    private var needsNeutralBias = false
    private var extendedExposure = false
    private var darkFrames = 0
    private var brightFrames = 0
    private var fusion: [FusionSample] = []

    private struct FusionSample {
        let ev: Double
        let time: Date
        let revision: Int
        let configuration: MeteringConfiguration
    }

    private struct LensRoute {
        let lens: CameraLens
        let device: AVCaptureDevice
        let deviceZoom: Double
    }

    private struct FrameSample {
        let buffer: CVPixelBuffer
        let ev100: Double
        let capturedAt: Date
        let zoom: Double
        let stable: Bool
        let lensTitle: String
        let aperture: Double
        let shutter: Double
        let iso: Double
        let source: MeteringDiagnostics.Source
        let offset: Double
        let bias: Double
        let limit: MeteringDiagnostics.ExposureLimit?
    }

    override init() {
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                             object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.wantsRunning else { return }
                self.interrupted = true
                self.restoreDeviceDefaults()
                self.clearSample()
                self.onStatus?(self.generation, .failed(CameraFailure.interrupted.localizedDescription))
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                             object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.interrupted = self.session.isInterrupted
                self.clearSample()
                if self.wantsRunning {
                    self.recoverRunningSession()
                }
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                             object: session, queue: nil) { [weak self] notification in
            guard let self else { return }
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self.queue.async {
                guard self.wantsRunning else { return }
                self.restoreDeviceDefaults()
                self.clearSample()
                self.interrupted = self.session.isInterrupted
                if error?.code == .mediaServicesWereReset && self.wantsRunning {
                    self.recoverRunningSession()
                } else {
                    let failure: CameraFailure = self.interrupted ? .interrupted : .configuration
                    self.onStatus?(self.generation, .failed(failure.localizedDescription))
                }
            }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start(generation: Int) async throws -> CameraLensSnapshot {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CameraLensSnapshot, Error>) in
            queue.async {
                self.generation = generation
                do {
                    try self.configureIfNeeded()
                    self.restoreDeviceDefaults()
                    self.wantsRunning = true
                    self.clearSample()
                    try self.startRunningIfAvailable()
                    self.refreshRoutes()
                    continuation.resume(returning: self.lensSnapshot())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// isRunning does not mean the camera hardware is available during an interruption.
    /// Keep the running intent so interruptionEnded can complete the same request.
    private func startRunningIfAvailable() throws {
        interrupted = session.isInterrupted
        guard !interrupted else { throw CameraFailure.interrupted }
        guard configured else { throw CameraFailure.configuration }
        if !session.isRunning { session.startRunning() }
        interrupted = session.isInterrupted
        guard !interrupted else { throw CameraFailure.interrupted }
        guard session.isRunning else { throw CameraFailure.configuration }
    }

    private func recoverRunningSession() {
        do {
            restoreDeviceDefaults()
            try startRunningIfAvailable()
            onStatus?(generation, .ready)
        } catch {
            onStatus?(generation, .failed(error.localizedDescription))
        }
    }

    func stop(generation: Int) {
        queue.async {
            self.generation = generation
            self.wantsRunning = false
            self.restoreDeviceDefaults()
            if self.session.isRunning { self.session.stopRunning() }
            self.clearSample()
        }
    }

    func selectLens(_ id: String, generation: Int) async throws -> CameraLensSnapshot {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CameraLensSnapshot, Error>) in
            queue.async {
                self.generation = generation
                self.restoreDeviceDefaults()
                self.clearSample()
                guard self.wantsRunning, self.session.isRunning, !self.interrupted, !self.session.isInterrupted else {
                    continuation.resume(throwing: CameraFailure.interrupted)
                    return
                }
                guard let route = self.routes.first(where: { $0.lens.id == id }) else {
                    continuation.resume(throwing: CameraFailure.lensUnavailable)
                    return
                }
                do {
                    try self.switchInput(to: route)
                    self.refreshRoutes()
                    self.clearSample()
                    continuation.resume(returning: self.lensSnapshot())
                } catch {
                    self.clearSample()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func captureIfStable(calibrationEV: Double, mode: MeteringMode,
                         point: MeteringPoint, aspectRatio: Double) async throws -> CapturedReading? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.interrupted, !self.session.isInterrupted else {
                    continuation.resume(throwing: CameraFailure.interrupted)
                    return
                }
                guard self.wantsRunning, self.session.isRunning,
                      let sample = self.sample, sample.stable,
                      Date().timeIntervalSince(sample.capturedAt) < 0.5 else {
                    continuation.resume(returning: nil)
                    return
                }
                let ciImage = CIImage(cvPixelBuffer: sample.buffer)
                let crop = self.visibleRect(width: CVPixelBufferGetWidth(sample.buffer),
                                            height: CVPixelBufferGetHeight(sample.buffer), aspectRatio: aspectRatio)
                let measuredPoint = SpatialMetering.clampedPoint(point, aspectRatio: aspectRatio)
                guard let luminances = self.luminanceGrid(sample.buffer, crop: crop),
                      let correction = SpatialMetering.correction(luminances: luminances, columns: 48, rows: 64,
                          mode: mode, point: measuredPoint, aspectRatio: aspectRatio) else {
                    continuation.resume(throwing: CameraFailure.meteringUnavailable)
                    return
                }
                // Center crop is symmetric in the buffer's top-left coordinates and CI's
                // bottom-left coordinates. The returned reference uses exactly this crop.
                guard let cgImage = self.context.createCGImage(ciImage, from: crop) else {
                    continuation.resume(throwing: CameraFailure.rendering)
                    return
                }
                if sample.limit == .dark && correction < -8.5 {
                    continuation.resume(throwing: CameraFailure.tooDark)
                    return
                }
                let configuration = MeteringConfiguration(mode: mode, point: measuredPoint, aspectRatio: aspectRatio)
                // Current frame contributes exactly once, even if it was just published at 5 Hz.
                let values = (self.fusion.filter {
                    $0.revision == self.meteringRevision && $0.configuration == configuration &&
                    sample.capturedAt.timeIntervalSince($0.time) >= 0 &&
                    sample.capturedAt.timeIntervalSince($0.time) <= 1.2 && $0.time != sample.capturedAt
                }.map(\.ev) + [sample.ev100 + correction]).sorted()
                let middle = values.count / 2
                let sceneEV = values.count.isMultiple(of: 2) ? (values[middle - 1] + values[middle]) / 2 : values[middle]
                let diagnostics = MeteringDiagnostics(source: sample.source, aperture: sample.aperture,
                    exposureSeconds: sample.shutter, iso: sample.iso, cameraEV100: sample.ev100,
                    spatialCorrection: correction, sceneEV100: sceneEV, sampleCount: values.count,
                    sampleSpread: values.last! - values.first!, targetOffset: sample.offset, targetBias: sample.bias,
                    exposureLimit: sample.limit, usesExposureRect: self.usesExposureRect, calibrationEV: calibrationEV)
                continuation.resume(returning: CapturedReading(
                    ev100: sceneEV + calibrationEV,
                    image: UIImage(cgImage: cgImage),
                    capturedAt: sample.capturedAt,
                    zoom: sample.zoom,
                    lensTitle: sample.lensTitle,
                    meteringMode: mode,
                    meteringPoint: measuredPoint,
                    clipping: self.clipping(sample.buffer, crop: crop, mode: mode, point: measuredPoint, aspectRatio: aspectRatio) ?? .none,
                    diagnostics: diagnostics,
                    notes: sample.limit == .dark || correction < log2(0.002 / 0.18) ? [.lowLight] : []
                ))
            }
        }
    }

    private func configureIfNeeded() throws {
        guard !configured else { return }
        discoveredDevices = AVCaptureDevice.DiscoverySession(deviceTypes:
            [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back).devices
        guard let device = discoveredDevices.first(where: { $0.deviceType == .builtInWideAngleCamera }) else {
            throw CameraFailure.noCamera
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddInput(input) else { throw CameraFailure.configuration }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            session.removeInput(input)
            throw CameraFailure.configuration
        }
        session.addOutput(output)
        do {
            try configureDevice(device, zoom: 1)
        } catch {
            session.removeOutput(output)
            session.removeInput(input)
            throw error
        }
        self.device = device
        activeInput = input
        videoOutput = output
        selectedLensID = "wide"
        orientOutput()
        if #available(iOS 18.0, *) { configureControls() }
        configured = true
    }

    private func configureDevice(_ device: AVCaptureDevice, zoom: Double) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        let lower = device.minAvailableVideoZoomFactor
        let upper = device.maxAvailableVideoZoomFactor
        guard zoom.isFinite, CGFloat(zoom) >= lower, CGFloat(zoom) <= upper else {
            throw CameraFailure.lensUnavailable
        }
        // Disable face-dependent metering and restore a neutral AE target. 待真机验证.
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false
            device.isFaceDrivenAutoExposureEnabled = false
            device.exposureMode = .continuousAutoExposure
        }
        resetDeviceDefaultsLocked(device)
        usesExposureRect = false
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        // The selected AE point is reapplied from the next correctly oriented frame.
        pendingExposurePoint = true
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if device.activeFormat.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        device.videoZoomFactor = CGFloat(zoom)
        // Reduce local/adaptive processing before spatial sampling; 待真机验证.
        device.automaticallyAdjustsVideoHDREnabled = false
        if device.activeFormat.isVideoHDRSupported { device.isVideoHDREnabled = false }
        if device.activeFormat.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = true }
    }

    private func canSetFrameDuration(_ device: AVCaptureDevice) -> Bool {
        if #available(iOS 18.0, *), device.isAutoVideoFrameRateEnabled { return false }
        if #available(iOS 26.0, *), device.isVideoFrameDurationLocked || device.isFollowingExternalSyncDevice { return false }
        return true
    }

    private func resetDeviceDefaultsLocked(_ device: AVCaptureDevice) {
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.activeMaxExposureDuration = .invalid
            if device.minExposureTargetBias <= 0, device.maxExposureTargetBias >= 0 {
                device.setExposureTargetBias(0, completionHandler: nil)
            }
        }
        if canSetFrameDuration(device) { device.activeVideoMaxFrameDuration = .invalid }
        extendedExposure = false; darkFrames = 0; brightFrames = 0
        needsNeutralBias = false
    }

    private func restoreDeviceDefaults() {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            resetDeviceDefaultsLocked(device)
        } catch {
            // Device may be unavailable during interruption; retry before accepting another frame.
            needsNeutralBias = true
        }
    }

    func restoreTargetBias(generation: Int) async {
        // Await the queue even when the caller is cancelled. An older capture must never
        // reset a newer lens/session's target; lifecycle changes already restore defaults.
        do { try await setTargetBias(0, generation: generation) }
        catch {
            await withCheckedContinuation { continuation in
                queue.async {
                    if self.generation == generation { self.restoreDeviceDefaults() }
                    continuation.resume()
                }
            }
        }
    }

    func setTargetBias(_ requested: Float, generation: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.generation == generation, let device = self.device,
                      device.isExposureModeSupported(.continuousAutoExposure), requested.isFinite else {
                    continuation.resume(throwing: CameraFailure.sceneChanged); return
                }
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    let bias = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, requested))
                    guard bias.isFinite else { throw CameraFailure.configuration }
                    // Callback and timeout both resolve on the pipeline queue. 待真机验证.
                    var completed = false
                    device.setExposureTargetBias(bias) { _ in
                        self.queue.async {
                            guard !completed else { return }
                            completed = true
                            guard self.generation == generation else {
                                continuation.resume(throwing: CameraFailure.sceneChanged); return
                            }
                            self.resetStability()
                            continuation.resume()
                        }
                    }
                    self.queue.asyncAfter(deadline: .now() + 1) {
                        guard !completed else { return }
                        completed = true
                        if self.generation == generation {
                            self.resetStability()
                            // A missing completion cannot leave a protection bias behind.
                            self.restoreDeviceDefaults()
                        }
                        continuation.resume(throwing: CameraFailure.unstable)
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Hysteresis keeps normal preview cadence; supported hardware limits always win. 待真机验证.
    private func adaptExposure(_ device: AVCaptureDevice, offset: Double) -> Bool {
        guard device.isExposureModeSupported(.continuousAutoExposure) else { return false }
        let duration = CMTimeGetSeconds(device.exposureDuration)
        let ceiling = CMTimeGetSeconds(device.activeMaxExposureDuration)
        darkFrames = offset < -0.5 && duration >= 0.9 * ceiling &&
            device.iso >= 0.9 * device.activeFormat.maxISO ? darkFrames + 1 : 0
        brightFrames = duration < 1.0 / 60 ? brightFrames + 1 : 0
        guard (!extendedExposure && darkFrames >= 6) || (extendedExposure && brightFrames >= 15) else { return false }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if extendedExposure {
                device.activeMaxExposureDuration = .invalid
                if canSetFrameDuration(device) { device.activeVideoMaxFrameDuration = .invalid }
                extendedExposure = false
            } else {
                guard canSetFrameDuration(device) else { return false }
                let ranges = device.activeFormat.videoSupportedFrameRateRanges
                let longest = ranges.map { CMTimeGetSeconds($0.maxFrameDuration) }.filter { $0.isFinite && $0 > 0 }.max() ?? 0
                let current = CMTimeGetSeconds(device.activeVideoMaxFrameDuration)
                let target = min(0.25, longest)
                let time = CMTime(seconds: target, preferredTimescale: 1_000_000_000)
                if target > current, ranges.contains(where: {
                    CMTimeCompare(time, $0.minFrameDuration) >= 0 && CMTimeCompare(time, $0.maxFrameDuration) <= 0
                }), CMTimeCompare(time, device.activeVideoMinFrameDuration) >= 0 {
                    device.activeVideoMaxFrameDuration = time
                }
                let minimum = device.activeFormat.minExposureDuration
                let maximum = device.activeFormat.maxExposureDuration
                let frame = device.activeVideoMaxFrameDuration
                guard frame.isNumeric, minimum.isNumeric, maximum.isNumeric else { return false }
                let desired = CMTimeMinimum(CMTime(seconds: 0.25, preferredTimescale: 1_000_000_000), frame)
                let exposure = CMTimeMaximum(minimum, CMTimeMinimum(maximum, desired))
                guard CMTimeCompare(exposure, frame) <= 0 else { return false }
                device.activeMaxExposureDuration = exposure
                extendedExposure = true
            }
            darkFrames = 0; brightFrames = 0
            resetStability()
            return true
        } catch { return false }
    }

    private func orientOutput() {
        if let connection = videoOutput?.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }

    private func switchInput(to route: LensRoute) throws {
        guard let oldInput = activeInput, let oldDevice = device else { throw CameraFailure.configuration }
        if oldDevice.uniqueID == route.device.uniqueID {
            do { try configureDevice(oldDevice, zoom: route.deviceZoom) }
            catch { throw CameraFailure.lensSwitch }
            selectedLensID = route.lens.id
            return
        }
        let nextInput: AVCaptureDeviceInput
        do { nextInput = try AVCaptureDeviceInput(device: route.device) }
        catch { throw CameraFailure.lensSwitch }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.removeInput(oldInput)
        do {
            guard session.canAddInput(nextInput) else { throw CameraFailure.lensSwitch }
            session.addInput(nextInput)
            try configureDevice(route.device, zoom: route.deviceZoom)
            device = route.device
            activeInput = nextInput
            selectedLensID = route.lens.id
            orientOutput()
        } catch {
            if session.inputs.contains(where: { $0 === nextInput }) { session.removeInput(nextInput) }
            guard session.canAddInput(oldInput) else {
                // Leave a clean, retryable configuration if the OS cannot restore the input.
                session.inputs.forEach { session.removeInput($0) }
                session.outputs.forEach { session.removeOutput($0) }
                device = nil; activeInput = nil; videoOutput = nil; configured = false
                throw CameraFailure.configuration
            }
            session.addInput(oldInput)
            orientOutput()
            throw CameraFailure.lensSwitch
        }
    }

    private func refreshRoutes() {
        guard let wide = discoveredDevices.first(where: { $0.deviceType == .builtInWideAngleCamera }) else { return }
        var next: [LensRoute] = []
        var counts: [String: Int] = [:]
        for camera in discoveredDevices {
            let baseID = camera.deviceType == .builtInWideAngleCamera ? "wide" :
                (camera.deviceType == .builtInUltraWideCamera ? "ultra" : "tele")
            let kind = baseID == "wide" ? "广角" : (baseID == "ultra" ? "超广角" : "长焦")
            counts[baseID, default: 0] += 1
            let id = counts[baseID] == 1 ? baseID : "\(baseID)\(counts[baseID]!)"
            let focal = nominalFocalLength(camera)
            let wideFocal = nominalFocalLength(wide)
            let field = Double(camera.activeFormat.videoFieldOfView)
            let wideField = Double(wide.activeFormat.videoFieldOfView)
            let ratio: Double
            var approximate = false
            if camera.uniqueID == wide.uniqueID { ratio = 1 }
            else if let focal, let wideFocal { ratio = focal / wideFocal }
            else if field > 0, field < 180, wideField > 0, wideField < 180 {
                ratio = tan(wideField * .pi / 360) / tan(field * .pi / 360)
                approximate = true
            } else {
                // No guessed focal lengths or fabricated relative zoom for unknown formats.
                continue
            }
            guard ratio.isFinite, ratio > 0 else { continue }
            let label = ratio.formatted(.number.precision(.fractionLength(0...1))) + "×"
            let focalText = focal.map { " · \(Int($0.rounded()))mm（设备标称）" } ?? ""
            let descriptor = CameraLens(id: id, title: (approximate ? "约" : "") + label,
                detail: "\(kind) · 硬件镜头\(focalText)", zoom: ratio)
            next.append(LensRoute(lens: descriptor, device: camera, deviceZoom: 1))
        }
        if wide.maxAvailableVideoZoomFactor >= 2,
           selectedLensID == "crop2x" || !next.contains(where: { $0.lens.id != "wide" && abs($0.lens.zoom - 2) < 0.15 }) {
            next.append(LensRoute(lens: CameraLens(id: "crop2x", title: "2×裁切", detail: "广角数码裁切", zoom: 2),
                                  device: wide, deviceZoom: 2))
        }
        routes = next.sorted { $0.lens.zoom < $1.lens.zoom }
    }

    private func nominalFocalLength(_ device: AVCaptureDevice) -> Double? {
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            let value = Double(device.nominalFocalLengthIn35mmFilm)
            if value.isFinite, value > 0 { return value }
        }
        #endif
        return nil
    }

    private func lensSnapshot() -> CameraLensSnapshot {
        CameraLensSnapshot(lenses: routes.map(\.lens), selectedID: selectedLensID, zoom: relativeZoom)
    }

    private var relativeZoom: Double {
        guard let route = routes.first(where: { $0.lens.id == selectedLensID }), let device else { return 1 }
        return route.lens.zoom * Double(device.videoZoomFactor) / route.deviceZoom
    }

    private var lensTitle: String {
        guard let route = routes.first(where: { $0.lens.id == selectedLensID }) else { return "广角" }
        return "\(route.lens.title) · \(route.lens.detail)"
    }

    private func visibleRect(width: Int, height: Int, aspectRatio: Double) -> CGRect {
        let w = min(Double(width), Double(height) * aspectRatio)
        let h = min(Double(height), Double(width) / aspectRatio)
        // Whole-pixel, symmetric bounds keep the sampler and exported reference aligned
        // in both the buffer's top-left and Core Image's bottom-left coordinates.
        let insetX = Int(((Double(width) - w) / 2).rounded(.down))
        let insetY = Int(((Double(height) - h) / 2).rounded(.down))
        return CGRect(x: insetX, y: insetY, width: width - 2 * insetX, height: height - 2 * insetY)
    }

    private func luminanceGrid(_ buffer: CVPixelBuffer, crop: CGRect) -> [Double]? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self),
                                         count: CVPixelBufferGetDataSize(buffer))
        return LuminanceSampler.grid(bgra: pixels, width: width, height: height, bytesPerRow: stride,
            crop: PixelCrop(x: Int(crop.minX), y: Int(crop.minY), width: Int(crop.width), height: Int(crop.height)),
            columns: 48, rows: 64)
    }

    func updateMetering(_ configuration: MeteringConfiguration, revision: Int) {
        queue.async {
            self.metering = configuration
            self.meteringRevision = revision
            self.pendingExposurePoint = true
            self.resetStability()
        }
    }

    private func applyExposurePoint(width: Int, height: Int, rotation: CGFloat) {
        usesExposureRect = false
        guard let device, width > 0, height > 0 else { return }
        let crop = visibleRect(width: width, height: height, aspectRatio: metering.aspectRatio)
        let selected = metering.mode == .spot
            ? SpatialMetering.clampedPoint(metering.point, aspectRatio: metering.aspectRatio) : .center
        let x = (crop.minX + selected.x * crop.width) / Double(width)
        let y = (crop.minY + selected.y * crop.height) / Double(height)
        // Apple exposurePointOfInterest uses landscape-right normalized picture coordinates:
        // https://developer.apple.com/documentation/avfoundation/avcapturedevice/exposurepointofinterest
        // WWDC 2013 session 610, "What's New in Camera Capture": device POIs stay
        // relative to the visible image when zooming. The output already includes
        // Archived Apple slides (official old session URL is no longer available):
        // https://docs.huihoo.com/apple/wwdc/2013/session_610__whats_new_in_camera_capture.pdf
        // videoZoomFactor: do NOT divide by zoom again (would target outside the tapped area).
        // Undo the output's clockwise portrait rotation after undoing the visible crop.
        let devicePoint = abs(rotation - 90) < 1 ? CGPoint(x: y, y: 1 - x) : CGPoint(x: x, y: y)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // Rectangles use the same crop → output rotation inverse as POI. 待真机验证.
            if #available(iOS 26.0, *), metering.mode == .spot,
               device.isExposureRectOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                let rx = SpatialMetering.spotDiameterFraction / 2 / max(1, metering.aspectRatio)
                let ry = SpatialMetering.spotDiameterFraction / 2 / max(1, 1 / metering.aspectRatio)
                let corners = [-1.0, 1.0].flatMap { dx in
                    [-1.0, 1.0].map { dy -> CGPoint in
                        let bx = (crop.minX + (selected.x + dx * rx) * crop.width) / Double(width)
                        let by = (crop.minY + (selected.y + dy * ry) * crop.height) / Double(height)
                        return abs(rotation - 90) < 1 ? CGPoint(x: by, y: 1 - bx) : CGPoint(x: bx, y: by)
                    }
                }
                let minX = corners.map(\.x).min()!, maxX = corners.map(\.x).max()!
                let minY = corners.map(\.y).min()!, maxY = corners.map(\.y).max()!
                let minimum = device.minExposureRectOfInterestSize
                let w = maxX - minX, h = maxY - minY
                if w > 0, h > 0, minimum.width.isFinite, minimum.height.isFinite,
                   minimum.width >= 0, minimum.height >= 0, minimum.width <= 1, minimum.height <= 1 {
                    let scale = max(1, minimum.width / w, minimum.height / h)
                    let rw = min(1, max(minimum.width, w * scale))
                    let rh = min(1, max(minimum.height, h * scale))
                    let rect = CGRect(x: min(1 - rw, max(0, (minX + maxX - rw) / 2)),
                                      y: min(1 - rh, max(0, (minY + maxY - rh) / 2)), width: rw, height: rh)
                    if rect.minX.isFinite, rect.minY.isFinite {
                        device.exposureRectOfInterest = rect
                        usesExposureRect = true
                    }
                }
            }
            if !usesExposureRect, device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = CGPoint(x: min(1, max(0, devicePoint.x)),
                                                        y: min(1, max(0, devicePoint.y)))
            }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        } catch { /* Keep sampling; hardware point support is best-effort. 待真机验证. */ }
    }

    private func clipping(_ buffer: CVPixelBuffer, crop: CGRect, mode: MeteringMode,
                          point: MeteringPoint, aspectRatio: Double) -> ClippingAssessment? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let grid = LuminanceSampler.clippingGrid(
                bgra: UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self),
                                          count: CVPixelBufferGetDataSize(buffer)),
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                crop: PixelCrop(x: Int(crop.minX), y: Int(crop.minY), width: Int(crop.width), height: Int(crop.height)),
                columns: 48, rows: 64) else { return nil }
        return ClippingAssessment.assess(highlights: grid.highlights, shadows: grid.shadows,
            columns: 48, rows: 64, mode: mode, point: point, aspectRatio: aspectRatio)
    }

    func syncControlCompensation(_ value: Double) {
        queue.async {
            self.compensationValue = min(3, max(-3, (value * 3).rounded() / 3))
            if #available(iOS 18.0, *), let slider = self.compensationControl as? AVCaptureSlider {
                slider.value = Float(self.compensationValue)
            }
        }
    }

    @available(iOS 18.0, *)
    private func configureControls() {
        guard session.supportsControls else { return }
        session.setControlsDelegate(self, queue: queue)
        if let existing = compensationControl as? AVCaptureSlider, session.controls.contains(existing) { return }
        let slider = AVCaptureSlider("曝光补偿", symbolName: "plusminus", in: -3...3, step: 1.0 / 3.0)
        slider.value = Float(compensationValue)
        slider.setActionQueue(queue) { [weak self] value in
            guard let self else { return }
            self.compensationValue = Double(value)
            self.onCompensationControl?(Double(value))
        }
        guard session.canAddControl(slider) else { return }
        session.addControl(slider)
        compensationControl = slider
    }

    /// Changes of measurement region retain the previous display until the next 5Hz result.
    private func resetStability() {
        fusion.removeAll(keepingCapacity: true)
        sample = nil
        stableCount = 0
        previousEV = nil
        minimumFrameTime = CMClockGetTime(CMClockGetHostTimeClock())
    }

    private func invalidatePublishedReading() {
        guard hasPublishedReading else { return }
        hasPublishedReading = false
        onLiveReading?(generation, meteringRevision, nil)
        onSample?(generation, meteringRevision, nil, false, relativeZoom)
    }

    private func clearSample() {
        resetStability()
        invalidatePublishedReading()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard wantsRunning, !interrupted, !session.isInterrupted, let device,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if needsNeutralBias {
            restoreDeviceDefaults()
            resetStability()
            return
        }

        if pendingExposurePoint {
            applyExposurePoint(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                               rotation: connection.videoRotationAngle)
            pendingExposurePoint = false
            resetStability()
            return
        }

        // Check sensor presentation time, not merely callback arrival time. This rejects
        // an old queued frame after a long configuration or rendering operation.
        let hostClock = CMClockGetHostTimeClock()
        let sourceClock = session.synchronizationClock ?? hostClock
        let presentationTime = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                                 from: sourceClock, to: hostClock)
        let frameAge = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(hostClock), presentationTime))
        guard frameAge.isFinite, frameAge >= -0.1, frameAge < 0.5 else { clearSample(); return }
        guard !minimumFrameTime.isValid || CMTimeCompare(presentationTime, minimumFrameTime) >= 0 else { return }

        // Prefer per-frame metadata when supplied by the hardware. Some devices omit it;
        // in that case the AE-stability gate bounds the device-value / frame-time mismatch.
        let metadata = CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault,
                         target: sampleBuffer, attachmentMode: kCMAttachmentMode_ShouldPropagate) as? [String: Any]
        let exif = metadata?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let aperture = (exif?[kCGImagePropertyExifFNumber as String] as? NSNumber)?.doubleValue ?? Double(device.lensAperture)
        let shutter = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? CMTimeGetSeconds(device.exposureDuration)
        let isoValues = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber]
        let iso = isoValues?.first?.doubleValue ?? Double(device.iso)
        guard aperture.isFinite, shutter.isFinite, iso.isFinite,
              aperture > 0, shutter > 0, iso > 0 else { clearSample(); return }
        let ev = log2(aperture * aperture / shutter) - log2(iso / 100)
        let offset = Double(device.exposureTargetOffset)
        if adaptExposure(device, offset: offset) { return }
        let duration = CMTimeGetSeconds(device.exposureDuration)
        let limit: MeteringDiagnostics.ExposureLimit?
        if offset < -0.3, duration >= 0.9 * CMTimeGetSeconds(device.activeMaxExposureDuration),
           device.iso >= 0.9 * device.activeFormat.maxISO { limit = .dark }
        else if offset > 0.3, duration <= 1.1 * CMTimeGetSeconds(device.activeFormat.minExposureDuration),
                device.iso <= 1.1 * device.activeFormat.minISO { limit = .bright }
        else { limit = nil }
        let exposureStable = (!device.isAdjustingExposure && offset.isFinite && abs(offset) < 0.3) || limit != nil
        let similar = previousEV.map { abs($0 - ev) < 0.15 } ?? false
        stableCount = exposureStable && similar ? stableCount + 1 : 0
        previousEV = ev
        let stable = stableCount >= 4
        if !stable { fusion.removeAll(keepingCapacity: true) }
        let now = Date()
        let source: MeteringDiagnostics.Source = exif?[kCGImagePropertyExifFNumber as String] is NSNumber &&
            exif?[kCGImagePropertyExifExposureTime as String] is NSNumber && isoValues?.first != nil
            ? .frameMetadata : .deviceFallback
        sample = FrameSample(buffer: buffer, ev100: ev, capturedAt: now.addingTimeInterval(-max(0, frameAge)),
                             zoom: relativeZoom, stable: stable, lensTitle: lensTitle,
                             aperture: aperture, shutter: shutter, iso: iso, source: source, offset: offset,
                             bias: Double(device.exposureTargetBias), limit: limit)
        if now.timeIntervalSince(lastPublish) >= 0.2 {
            lastPublish = now
            let crop = visibleRect(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                   aspectRatio: metering.aspectRatio)
            if let values = luminanceGrid(buffer, crop: crop),
               let correction = SpatialMetering.correction(luminances: values, columns: 48, rows: 64,
                   mode: metering.mode, point: metering.point, aspectRatio: metering.aspectRatio),
               let assessment = clipping(buffer, crop: crop, mode: metering.mode,
                                         point: metering.point, aspectRatio: metering.aspectRatio) {
                onSample?(generation, meteringRevision, ev, stable, relativeZoom)
                hasPublishedReading = true
                if stable {
                    fusion.append(FusionSample(ev: ev + correction, time: sample!.capturedAt,
                                               revision: meteringRevision, configuration: metering))
                    if fusion.count > 4 { fusion.removeFirst(fusion.count - 4) }
                }
                onLiveReading?(generation, meteringRevision, LiveReading(ev100: ev + correction,
                    clipping: assessment, meteringMode: metering.mode, isStable: stable,
                    capturedAt: sample!.capturedAt, isLowLight: limit == .dark || correction < log2(0.002 / 0.18)))
            } else { invalidatePublishedReading() }
        }
    }
}

@available(iOS 18.0, *)
extension CameraPipeline: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
