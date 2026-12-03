import SwiftUI
import UIKit

extension MeterView {
    func sheetDidDismiss() {
        if !hasSheet { sheetPresentationActive = false }
    }
    var hasSheet: Bool { showFilm || showSettings || showExposure || model.record != nil }
    var sheetColorScheme: ColorScheme? {
        model.appearance == "light" ? .light : (model.appearance == "dark" ? .dark : nil)
    }
    var hasFrame: Bool { model.isDemo || camera.status == .ready || model.reading != nil }
    var apertureLabel: String { model.setting.aperture.formatted(.number.precision(.fractionLength(0...1))) }
    var filmLabel: String {
        switch model.film { case .negative: return "负片"; case .slide: return "反转片"; case .blackAndWhite: return "黑白" }
    }
    var compensationLabel: String { abs(model.compensation) < 0.001 ? "±0.0" : String(format: "%+.1f", model.compensation) }
    var cameraPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "camera.aperture").font(.system(size: 32)).foregroundStyle(LF.amber).accessibilityHidden(true)
            Text(cameraTitle).font(.headline).multilineTextAlignment(.center)
            if camera.status == .denied {
                Button("前往系统设置") { openSettings() }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                    .frame(minHeight: 44).accessibilityIdentifier("cameraSettingsButton")
            } else {
                Button(camera.status == .requesting ? "正在准备…" : "启用相机") { Task { await camera.start() } }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black).frame(minHeight: 44).contentShape(Rectangle())
                    .disabled(camera.status == .requesting).accessibilityIdentifier("enableCamera")
            }
            Button("先体验演示") { Task { await model.setDemo(true) } }.frame(minHeight: 44).contentShape(Rectangle())
                .font(.subheadline).accessibilityIdentifier("demoModeButton")
        }.padding(.horizontal, 20).frame(maxWidth: .infinity)
    }
    private var cameraTitle: String {
        switch camera.status {
        case .denied: return "需要相机访问权限"
        case .unavailable: return "当前设备没有可用相机"
        case .failed(let detail): return detail
        default: return "让光格看见眼前的光"
        }
    }
    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
