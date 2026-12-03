import SwiftUI
import AVFoundation
import Combine

@MainActor
final class MeterModel: ObservableObject {
    @Published var setting = ExposureSetting() { didSet { persist() } }
    @Published var mode: ExposureMode = .aperturePriority { didSet { solveAutomatic(); persist() } }
    @Published var film: FilmKind = .negative { didSet { persist() } }
    @Published var compensation: Double = 0 { didSet { solveAutomatic(); updateTrend(); camera.syncControlCompensation(compensation); persist() } }
    @Published private var lensCalibrations: [String: Double] = [:]
    private var legacyCalibration: Double = 0
    var calibration: Double {
        get { currentLensCalibration }
        set {
            guard newValue.isFinite else { return }
            lensCalibrations[currentLensID] = min(3, max(-3, newValue))
            invalidateReading(); persist()
        }
    }
    var currentLensCalibration: Double { lensCalibrations[currentLensID] ?? legacyCalibration }
    @Published var filterStops: Double = 0 {
        didSet {
            let bounded = filterStops.isFinite ? min(13, max(0, (filterStops * 3).rounded() / 3)) : 0
            if filterStops != bounded { filterStops = bounded }
            solveAutomatic(); updateTrend(); persist()
        }
    }
    @Published var reciprocityProfile: ReciprocityProfile = .none { didSet { persist() } }
    @Published var customReciprocityExponent: Double = 1.3 { didSet { persist() } }
    @Published private var cameraReading: LiveReading?
    @Published private var demoOffset = 0.0
    @Published private var demoClipping = ClippingAssessment.none
    private var demoAnalysis: DemoScene.DemoAnalysis?
    private var subscriptions = Set<AnyCancellable>()
    @Published var showGrid = true { didSet { persist() } }
    @Published var appearance = "system" { didSet { persist() } }
    @Published var frameNumber = 1 { didSet { persist() } }
    @Published var reading: CapturedReading?
    @Published var trendImage: UIImage?
    @Published var isMeasuring = false
    @Published var message: String?
    @Published var selectedParameter: Parameter = .aperture
    @Published var demoEV = 12.0
    @Published var isDemo: Bool
    @Published var record: RecordDraft?
    @Published var zoom = 1.0
    @Published private(set) var meteringMode: MeteringMode = .matrix
    @Published private(set) var meteringPoint = MeteringPoint.center
    @Published private(set) var selectedLensID = CameraLens.demoOptions[0].id
    @Published private(set) var isChangingLens = false
    @Published private(set) var demoPreview = DemoScene.preview(zoom: 1, aspect: 0.9) {
        didSet { demoAnalysis = DemoScene.analysis(image: demoPreview) }
    }
    let camera = CameraService()
    var viewfinderAspect: CGFloat = 0.9
    private let defaults: UserDefaults
    private var restoring = true
    private var measurementRevision = 0
    private var trendRevision = 0
    private var trendTask: Task<Void, Never>?
    private var pendingTrend: (image: UIImage, exposure: Double, revision: Int)?
    private var measurementAttempts = 0

    enum Parameter { case aperture, shutter }
    init() {
        let testing = ProcessInfo.processInfo.arguments.contains("-ui-testing")
        defaults = testing ? UserDefaults(suiteName: "LumaFrame.UITests")! : .standard
        if testing && !ProcessInfo.processInfo.arguments.contains("-ui-testing-preserve") {
            defaults.removePersistentDomain(forName: "LumaFrame.UITests")
        }
        #if targetEnvironment(simulator) || targetEnvironment(macCatalyst)
        isDemo = true
        #else
        isDemo = testing
        #endif
        if testing && ProcessInfo.processInfo.arguments.contains("-ui-testing-camera-placeholder") { isDemo = false }
        if let data = defaults.data(forKey: "exposure"), let saved = try? JSONDecoder().decode(ExposureSetting.self, from: data),
           saved.iso.isFinite, saved.iso > 0, saved.aperture.isFinite, saved.aperture > 0, saved.shutterSeconds.isFinite, saved.shutterSeconds > 0 {
            setting = saved
        }
        if let raw = defaults.string(forKey: "mode"), let value = ExposureMode(rawValue: raw) { mode = value }
        selectedParameter = mode == .shutterPriority ? .shutter : .aperture
        if let raw = defaults.string(forKey: "film"), let value = FilmKind(rawValue: raw) { film = value }
        if let raw = defaults.string(forKey: "meteringMode"), let value = MeteringMode(rawValue: raw) { meteringMode = value }
        compensation = min(3, max(-3, defaults.double(forKey: "compensation")))
        legacyCalibration = min(3, max(-3, defaults.double(forKey: "calibration")))
        if let data = defaults.data(forKey: "lensCalibrations"),
           let values = try? JSONDecoder().decode([String: Double].self, from: data) {
            lensCalibrations = values.filter { $0.value.isFinite && (-3...3).contains($0.value) }
        }
        filterStops = min(13, max(0, (defaults.double(forKey: "filterStops") * 3).rounded() / 3))
        if let raw = defaults.string(forKey: "reciprocityProfile"), let profile = ReciprocityProfile(rawValue: raw) { reciprocityProfile = profile }
        let exponent = defaults.double(forKey: "reciprocityExponent")
        customReciprocityExponent = (1...2).contains(exponent) ? exponent : 1.3
        frameNumber = max(1, defaults.integer(forKey: "frameNumber"))
        showGrid = defaults.object(forKey: "grid") as? Bool ?? true
        if let saved = defaults.string(forKey: "appearance"), ["system", "light", "dark"].contains(saved) { appearance = saved }
        if testing && ProcessInfo.processInfo.arguments.contains("-ui-testing-long-exposure") {
            // Dim scene where f/5.6 · 2 s at ISO 400 is close to the meter baseline.
            film = .blackAndWhite
            demoEV = 2
            mode = .manual
            setting.shutterSeconds = 2
            reciprocityProfile = .ilfordHP5
        }
        restoring = false
        camera.$liveReading.sink { [weak self] in self?.cameraReading = $0 }.store(in: &subscriptions)
        camera.$status.sink { [weak self] status in
            guard status == .ready else { return }
            Task { @MainActor [weak self] in self?.syncMetering() }
        }.store(in: &subscriptions)
        camera.onCompensationControl = { [weak self] value in
            guard let self, abs(self.compensation - value) > 0.001 else { return }
            self.compensation = min(3, max(-3, value))
        }
        syncMetering()
    }
    var liveEV100WithCalibration: Double? {
        if isDemo { return demoEV + demoOffset + calibration }
        return cameraReading.map { $0.ev100 + calibration }
    }
    var activeEV100: Double? { reading?.ev100 ?? liveEV100WithCalibration }
    var activeDelta: Double? {
        if reading != nil { return delta }
        // A/S show the live automatic setting in HERO; the offset must describe that same setting.
        guard let live = liveEV100WithCalibration else { return nil }
        let shown = mode == .manual ? setting : (liveSolution?.setting ?? setting)
        return ExposureEngine.deltaEV(ev100: live - filterStops, setting: shown)
    }
    var filterLabel: String { ExposureEngine.filterLabel(stops: filterStops) }
    var filterShortLabel: String { ExposureEngine.filterLabel(stops: filterStops, short: true) }
    var liveSolution: ExposureSolution? {
        liveEV100WithCalibration.map { ExposureEngine.solve(mode: mode, setting: setting, ev100: $0 - filterStops, compensationEV: compensation) }
    }
    var activeSolution: ExposureSolution? { reading != nil ? solution : liveSolution }
    var activeClipping: ClippingAssessment {
        if let reading { return reading.clipping }
        if let injected = testingClipping { return injected }
        if isDemo { return demoClipping }
        return cameraReading?.clipping ?? .none
    }
    var readingNotes: [ReadingNote] { reading?.notes ?? [] }
    var isLowLight: Bool {
        if let reading { return reading.notes.contains(.lowLight) }
        return testingLowLight || cameraReading?.isLowLight == true
    }
    private var testingLowLight: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("-ui-testing") && args.contains("-ui-testing-low-light")
    }
    private var testingClipping: ClippingAssessment? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-ui-testing") else { return nil }
        if arguments.contains("-ui-testing-clipping-highlights") { return ClippingAssessment(highlightFraction: 0.4, shadowFraction: 0) }
        if arguments.contains("-ui-testing-clipping-shadows") { return ClippingAssessment(highlightFraction: 0, shadowFraction: 0.4) }
        return nil
    }
    var clippingMessage: String? {
        switch activeClipping.warning {
        case .highlights: return "高光已截断 · 读数可能偏低"
        case .shadows: return "暗部已截断 · 读数可能偏高"
        case nil: return nil
        }
    }
    var isLiveStable: Bool { isDemo || cameraReading?.isStable == true }
    var reciprocityResult: ReciprocityResult? {
        guard activeEV100 != nil else { return nil }
        let seconds = reading != nil ? setting.shutterSeconds : (liveSolution?.setting.shutterSeconds ?? setting.shutterSeconds)
        return reciprocityProfile.correct(seconds: seconds, customExponent: customReciprocityExponent)
    }
    /// Returns a user-facing error; nil means the calibration was applied.
    func calibrate(referenceEV100: Double) -> String? {
        guard let reading else { return "请先锁定均匀灰卡读数" }
        guard referenceEV100.isFinite else { return "请输入有效的参考读数" }
        let corrected = calibration + referenceEV100 - reading.ev100
        guard (-3...3).contains(corrected) else { return "校准差值超出 ±3 EV，请检查参考读数" }
        calibration = corrected
        return nil
    }
    private func syncMetering() {
        if isDemo {
            if demoAnalysis == nil { demoAnalysis = DemoScene.analysis(image: demoPreview) }
            demoOffset = demoAnalysis?.offset(mode: meteringMode, point: meteringPoint) ?? 0
            demoClipping = demoAnalysis?.clipping(mode: meteringMode, point: meteringPoint) ?? .none
        }
        camera.updateMetering(mode: meteringMode, point: meteringPoint, aspectRatio: Double(viewfinderAspect))
        camera.syncControlCompensation(compensation)
        let missing = lensOptions.filter { lensCalibrations[$0.id] == nil }
        if !missing.isEmpty {
            for lens in missing { lensCalibrations[lens.id] = legacyCalibration }
            persist()
        }
    }
    var delta: Double? { reading.map { ExposureEngine.deltaEV(ev100: $0.ev100 - filterStops, setting: setting) } }
    var lensOptions: [CameraLens] { isDemo ? CameraLens.demoOptions : camera.lenses }
    var currentLensID: String { isDemo ? selectedLensID : camera.selectedLensID }
    var lensTitle: String { lensOptions.first(where: { $0.id == currentLensID })?.title ?? "1×" }
    var lensDetail: String { lensOptions.first(where: { $0.id == currentLensID })?.detail ?? "广角" }
    var isBusy: Bool { isMeasuring || isChangingLens || camera.isSwitchingLens }
    var risk: ExposureRisk? { delta.map { ExposureEngine.risk(deltaEV: $0, film: film) } }
    var solution: ExposureSolution? {
        reading.map { ExposureEngine.solve(mode: mode == .manual ? .aperturePriority : mode, setting: setting, ev100: $0.ev100 - filterStops, compensationEV: compensation) }
    }
    var isLimited: Bool { mode != .manual && solution?.isLimited == true }
    var isAutomaticSelection: Bool { (mode == .aperturePriority && selectedParameter == .shutter) || (mode == .shutterPriority && selectedParameter == .aperture) }
    var stops: [Double] { selectedParameter == .aperture ? ExposureEngine.apertureStops : ExposureEngine.shutterStops }
    var currentIndex: Double {
        let value = selectedParameter == .aperture ? setting.aperture : setting.shutterSeconds
        return Double(stops.indices.min(by: { abs(log2(stops[$0] / value)) < abs(log2(stops[$1] / value)) }) ?? 0)
    }
    func changeIndex(_ index: Double) {
        guard !isAutomaticSelection else { return }
        let i = min(stops.count - 1, max(0, Int(index.rounded())))
        if selectedParameter == .aperture { setting.aperture = stops[i] }
        else { setting.shutterSeconds = stops[i] }
        solveAutomatic()
        updateTrend()
    }
    func setISO(_ iso: Double) {
        setting.iso = iso
        solveAutomatic()
        updateTrend()
    }
    func applyEquivalent(aperture: Double, shutter: Double) {
        switch mode {
        case .manual: setting.aperture = aperture; setting.shutterSeconds = shutter
        case .aperturePriority: setting.aperture = aperture; selectedParameter = .aperture
        case .shutterPriority: setting.shutterSeconds = shutter; selectedParameter = .shutter
        }
        solveAutomatic()
        updateTrend()
    }
    func selectMode(_ next: ExposureMode) {
        mode = next
        if next == .aperturePriority { selectedParameter = .aperture }
        if next == .shutterPriority { selectedParameter = .shutter }
        updateTrend()
    }
    func measure() async {
        guard !isBusy else { return }
        invalidateReading()
        isMeasuring = true
        message = nil
        measurementAttempts += 1
        let revision = measurementRevision
        defer { isMeasuring = false }
        do {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-ui-testing"), arguments.contains("-ui-testing-fail-remeasure"), measurementAttempts == 2 {
                throw CameraFailure.unstable
            }
            let captured: CapturedReading
            if isDemo {
                captured = CapturedReading(ev100: demoEV + demoOffset + calibration, image: demoPreview, capturedAt: Date(), zoom: zoom,
                                          lensTitle: lensTitle, meteringMode: meteringMode, meteringPoint: meteringPoint,
                                          clipping: demoClipping,
                                          diagnostics: MeteringDiagnostics(source: .demo, aperture: 1.8,
                                              exposureSeconds: 1.8 * 1.8 / pow(2, demoEV), iso: 100,
                                              cameraEV100: demoEV, spatialCorrection: demoOffset,
                                              sceneEV100: demoEV + demoOffset, sampleCount: 1, sampleSpread: 0,
                                              targetOffset: 0, targetBias: 0, exposureLimit: nil,
                                              usesExposureRect: false, calibrationEV: calibration))
            } else {
                captured = try await camera.captureReading(calibrationEV: calibration, mode: meteringMode,
                                                           point: meteringPoint, aspectRatio: Double(viewfinderAspect))
            }
            guard revision == measurementRevision, captured.ev100.isFinite else { return }
            reading = CapturedReading(ev100: captured.ev100, image: DemoScene.crop(captured.image, aspect: viewfinderAspect),
                                      capturedAt: captured.capturedAt, zoom: captured.zoom, lensTitle: captured.lensTitle,
                                      meteringMode: captured.meteringMode, meteringPoint: captured.meteringPoint, clipping: testingClipping ?? captured.clipping,
                                      diagnostics: captured.diagnostics,
                                      notes: testingLowLight ? captured.notes.filter { $0 != .lowLight } + [.lowLight] : captured.notes)
            trendImage = reading?.image
            solveAutomatic()
            updateTrend()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch { if revision == measurementRevision { message = error.localizedDescription } }
    }
    func useSuggestion() {
        guard let solution else { return }
        setting = solution.setting
        updateTrend()
    }
    func invalidateReading() {
        measurementRevision += 1
        trendRevision += 1
        pendingTrend = nil
        reading = nil
        trendImage = nil
    }
    func selectMeteringMode(_ value: MeteringMode) {
        guard value != meteringMode, !isBusy else { return }
        meteringMode = value
        syncMetering()
        invalidateReading()
        persist()
    }
    func setMeteringPoint(_ point: MeteringPoint) {
        guard meteringMode == .spot, !isBusy else { return }
        meteringPoint = SpatialMetering.clampedPoint(point, aspectRatio: Double(viewfinderAspect))
        syncMetering()
        invalidateReading()
    }
    func updateViewfinderAspect(_ aspect: CGFloat) {
        guard aspect.isFinite, aspect > 0, abs(viewfinderAspect - aspect) > 0.001 else { return }
        viewfinderAspect = aspect
        meteringPoint = SpatialMetering.clampedPoint(meteringPoint, aspectRatio: Double(aspect))
        invalidateReading()
        if isDemo { demoPreview = DemoScene.preview(zoom: zoom, aspect: aspect) }
        syncMetering()
    }
    func selectLens(_ lens: CameraLens) async {
        guard !isBusy, lens.id != currentLensID else { return }
        isChangingLens = true
        invalidateReading()
        defer { isChangingLens = false }
        do {
            if isDemo {
                selectedLensID = lens.id
                zoom = lens.zoom
                demoPreview = DemoScene.preview(zoom: zoom, aspect: viewfinderAspect)
            } else {
                try await camera.selectLens(lens.id)
                zoom = camera.zoom
            }
            meteringPoint = .center
            syncMetering()
            UISelectionFeedbackGenerator().selectionChanged()
        } catch { message = error.localizedDescription }
    }
    func setDemo(_ enabled: Bool) async {
        guard !isBusy else { return }
        isDemo = enabled
        invalidateReading()
        meteringPoint = .center
        if enabled {
            camera.stop()
            selectedLensID = CameraLens.demoOptions[0].id
            zoom = CameraLens.demoOptions[0].zoom
            demoPreview = DemoScene.preview(zoom: zoom, aspect: viewfinderAspect)
        } else { await camera.start() }
        syncMetering()
    }
    func resume() async {
        guard !isDemo else { return }
        if AVCaptureDevice.authorizationStatus(for: .video) == .authorized { await camera.start() }
    }
    func background() {
        camera.stop()
        if !isDemo { invalidateReading() }
    }
    func prepareRecord() {
        guard let reading else { return }
        let date = reading.capturedAt.formatted(date: .abbreviated, time: .shortened)
        let amount = delta ?? 0
        let lines = [
            "\(film.title) · ISO \(Int(setting.iso)) · \(mode.rawValue)模式",
            "f/\(setting.aperture.formatted(.number.precision(.fractionLength(0...1))))   \(ExposureEngine.shutterLabel(setting.shutterSeconds))   \(String(format: "%+.1f EV", amount))",
            "\(reading.meteringMode.title) · \(reading.lensTitle) · EV100 \(String(format: "%.1f", reading.ev100))",
            "\(date)\(reading.meteringMode == .spot ? String(format: " · 取样位置 %.0f%% / %.0f%%", reading.meteringPoint.x * 100, reading.meteringPoint.y * 100) : "")",
            isDemo ? "演示数据 · 不可用于实际测光" : "取景参考图 · 非胶片成片模拟"
        ]
        let spotSummary = reading.meteringMode == .spot ? String(format: "取样位置：横向 %.0f%%，纵向 %.0f%%。", reading.meteringPoint.x * 100, reading.meteringPoint.y * 100) : ""
        let summary = "\(film.title)，ISO \(Int(setting.iso))，\(mode.title)。光圈 f/\(setting.aperture.formatted(.number.precision(.fractionLength(0...1))))，快门 \(ExposureEngine.shutterLabel(setting.shutterSeconds))，曝光偏移 \(String(format: "%+.1f", amount)) EV。\(reading.meteringMode.title)，\(reading.lensTitle)取景。\(spotSummary)场景 EV100 \(String(format: "%.1f", reading.ev100))，\(date)。"
        let parameters = RecordParameter.capture(from: self)
        let extraSummary = parameters.filter { ["filter", "reciprocity", "clipping", "readingNote"].contains($0.id) }.map { "\($0.label)：\($0.value)。" }.joined()
        record = RecordDraft(image: RecordExporter.compose(image: reading.image, lines: lines, title: String(format: "LUMAFRAME  /  #%03d", frameNumber), parameters: parameters), frame: frameNumber, risk: risk, isDemo: isDemo, parameterSummary: summary + extraSummary, parameters: parameters)
    }
    func recordSaved(_ draft: RecordDraft) {
        guard !draft.saved else { return }
        draft.saved = true
        frameNumber = max(frameNumber, draft.frame + 1)
        invalidateReading()
    }
    private func solveAutomatic() {
        guard !restoring, let reading, mode != .manual else { return }
        let result = ExposureEngine.solve(mode: mode, setting: setting, ev100: reading.ev100 - filterStops, compensationEV: compensation)
        if result.setting != setting { setting = result.setting }
    }
    private func updateTrend() {
        guard let reading else { return }
        trendRevision += 1
        pendingTrend = (reading.image, delta ?? 0, trendRevision)
        guard trendTask == nil else { return }
        trendTask = Task { [weak self] in
            // One render in flight; slider updates replace one pending request.
            // An invalidated render may finish, but cannot publish or overlap another render.
            while true {
                try? await Task.sleep(nanoseconds: 30_000_000)
                guard let self else { return }
                guard let request = self.pendingTrend else { self.trendTask = nil; return }
                self.pendingTrend = nil
                let rendered = await Task.detached(priority: .userInitiated) {
                    TrendRenderer.image(request.image, deltaEV: request.exposure)
                }.value
                if self.trendRevision == request.revision { self.trendImage = rendered }
                if self.pendingTrend == nil { self.trendTask = nil; return }
            }
        }
    }
    private func persist() {
        guard !restoring else { return }
        defaults.set(try? JSONEncoder().encode(setting), forKey: "exposure")
        defaults.set(mode.rawValue, forKey: "mode")
        defaults.set(film.rawValue, forKey: "film")
        defaults.set(meteringMode.rawValue, forKey: "meteringMode")
        defaults.set(compensation, forKey: "compensation")
        defaults.set(try? JSONEncoder().encode(lensCalibrations), forKey: "lensCalibrations")
        defaults.set(filterStops, forKey: "filterStops")
        defaults.set(reciprocityProfile.rawValue, forKey: "reciprocityProfile")
        defaults.set(customReciprocityExponent, forKey: "reciprocityExponent")
        defaults.set(frameNumber, forKey: "frameNumber")
        defaults.set(showGrid, forKey: "grid")
        defaults.set(appearance, forKey: "appearance")
    }
}

@MainActor
final class RecordDraft: ObservableObject, Identifiable {
    let id = UUID()
    let image: UIImage
    let frame: Int
    let risk: ExposureRisk?
    let isDemo: Bool
    let parameterSummary: String
    let parameters: [RecordParameter]
    @Published var saved = false
    init(image: UIImage, frame: Int, risk: ExposureRisk?, isDemo: Bool, parameterSummary: String, parameters: [RecordParameter] = []) {
        self.image = image; self.frame = frame; self.risk = risk; self.isDemo = isDemo
        self.parameterSummary = parameterSummary
        self.parameters = parameters
    }
}

