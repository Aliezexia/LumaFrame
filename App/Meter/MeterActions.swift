import SwiftUI
import UIKit

extension MeterView {
    func actions(compact: Bool) -> some View {
        HStack {
            Button {
                recordParameters = RecordParameter.capture(from: model)
                model.prepareRecord()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).stroke(LF.inkTertiary, lineWidth: 1)
                    if let image = model.reading?.image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").font(.system(size: 20)).foregroundStyle(LF.inkTertiary)
                    }
                }.frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).disabled(model.reading == nil || model.isBusy)
                .accessibilityLabel("记录").accessibilityIdentifier("recordButton")
            Spacer()
            Button { Task { await model.measure() } } label: {
                ShutterControl(measuring: model.isMeasuring, locked: model.reading != nil, size: compact ? 64 : LF.shutter)
            }.buttonStyle(.plain).offset(x: failureOffset)
                .disabled(sheetPresentationActive || model.isBusy || (!model.isDemo && camera.status != .ready))
                .accessibilityLabel(model.isMeasuring ? "正在测光" : (model.reading == nil ? "锁定测光读数" : "重新测光"))
                .accessibilityIdentifier("measureButton")
            Spacer()
            Group {
                if model.reading != nil {
                    Button { model.invalidateReading() } label: {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 16, weight: .medium)).frame(width: 34)
                            .lfGlassControl(radius: 17).frame(width: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("返回实时取景").accessibilityIdentifier("liveButton")
                } else if model.meteringMode == .spot { spotPositionMenu }
                else { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
            }.frame(width: 44)
        }.padding(.horizontal, 32).padding(.vertical, 6).background(LF.canvas)
    }

    private var spotPositionMenu: some View {
        Menu { spotPositionOptions } label: {
            Image(systemName: "scope").font(.system(size: 16, weight: .medium)).frame(width: 34)
                .lfGlassControl(radius: 17).frame(width: 44).contentShape(Rectangle())
        }.disabled(model.isBusy)
            .accessibilityLabel("测光点位置")
            .accessibilityValue(String(format: "横向 %.0f%%，纵向 %.0f%%", model.meteringPoint.x * 100, model.meteringPoint.y * 100))
            .accessibilityHint("选择预设位置，也可在取景画面点按或拖动")
            .accessibilityIdentifier("spotPositionMenu")
    }

    @ViewBuilder var spotPositionOptions: some View {
        Button("中心") { model.setMeteringPoint(.center) }
        Button("上方") { model.setMeteringPoint(MeteringPoint(x: 0.5, y: 0.25)) }
        Button("下方") { model.setMeteringPoint(MeteringPoint(x: 0.5, y: 0.75)) }
        Button("左侧") { model.setMeteringPoint(MeteringPoint(x: 0.25, y: 0.5)) }
        Button("右侧") { model.setMeteringPoint(MeteringPoint(x: 0.75, y: 0.5)) }
    }
}
