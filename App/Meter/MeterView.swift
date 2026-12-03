import SwiftUI
import UIKit

struct MeterView: View {
    @ObservedObject var model: MeterModel
    @ObservedObject var camera: CameraService
    @State var showFilm = false
    @State var showSettings = false
    @State var showExposure = false
    @State var showRisk = false
    @State var sheetPresentationActive = false
    @State var editingCompensation = false
    @State var lensToast: String?
    @State var lensToastTask: Task<Void, Never>?
    @State var recordParameters: [RecordParameter] = []
    @State var autoTap = 0
    @State var pointFeedback = 0
    @State private var measureSuccess = 0
    @State private var measureFailure = 0
    @State var failureOffset: CGFloat = 0
    @Namespace private var glassNamespace
    @Namespace var lensNamespace
    @Environment(\.dynamicTypeSize) var typeSize
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    var reduceMotion: Bool { systemReduceMotion || LF.testReduceMotion }

    var body: some View {
        GeometryReader { geometry in
            let top = geometry.safeAreaInsets.top
            let available = geometry.size.height + top
            let compact = geometry.size.width < 390 || available < 740
            let height = typeSize.isAccessibilitySize ? 260 : min(geometry.size.width * 4 / 3, max(260, available - (compact ? 328 : 344)))
            VStack(spacing: 0) {
                viewfinder(height: height, topInset: top)
                statusRow.padding(.horizontal, LF.gutter).padding(.top, 4)
                ScrollView(.vertical) {
                    instrumentPanel(compact: compact)
                        .padding(.horizontal, LF.gutter).padding(.bottom, 16)
                }
                .scrollIndicators(.visible)
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("meterScrollView")
                actions(compact: compact)
            }
            .frame(width: geometry.size.width, height: available)
            .offset(y: -top)
            .environment(\.colorScheme, .dark)
        }
        .background(LF.canvas.ignoresSafeArea())
        .foregroundStyle(LF.ink).tint(LF.amber)
        .preferredColorScheme(hasSheet ? sheetColorScheme : .dark)
        .sheet(isPresented: $showFilm, onDismiss: sheetDidDismiss) { FilmSheet(model: model) }
        .sheet(isPresented: $showSettings, onDismiss: sheetDidDismiss) { SettingsSheet(model: model) }
        .sheet(isPresented: $showExposure, onDismiss: sheetDidDismiss) { ExposureAdjustmentSheet(model: model) }
        .sheet(item: $model.record, onDismiss: sheetDidDismiss) { draft in
            RecordSheet(model: model, draft: draft, parameters: recordParameters)
        }
        .onChange(of: hasSheet) { _, presented in
            if presented { sheetPresentationActive = true }
        }
        .onChange(of: camera.status) { _, status in
            guard !model.isDemo else { return }
            switch status {
            case .denied, .unavailable, .failed: model.invalidateReading()
            default: break
            }
        }
        .onChange(of: camera.zoom) { _, zoom in if !model.isDemo { model.zoom = zoom } }
        .onChange(of: model.mode) { _, _ in editingCompensation = false }
        .onChange(of: model.reading != nil) { _, locked in if locked { measureSuccess += 1 } }
        .onChange(of: model.message) { _, message in
            guard message != nil else { return }
            measureFailure += 1
            guard !reduceMotion else { return }
            Task { @MainActor in
                for offset: CGFloat in [-5, 5, -3, 0] {
                    withAnimation(.easeInOut(duration: 0.07)) { failureOffset = offset }
                    try? await Task.sleep(for: .milliseconds(70))
                }
            }
        }
        .sensoryFeedback(.success, trigger: measureSuccess)
        .sensoryFeedback(.warning, trigger: measureFailure)
        .sensoryFeedback(.impact(weight: .light), trigger: autoTap)
        .sensoryFeedback(.selection, trigger: pointFeedback)
        .sensoryFeedback(.selection, trigger: model.meteringMode)
        .sensoryFeedback(.selection, trigger: model.currentLensID)
        .onDisappear { lensToastTask?.cancel() }
        .alert("暂时无法测光", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("知道了") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }
}
