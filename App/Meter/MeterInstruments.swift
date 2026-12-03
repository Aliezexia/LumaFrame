import SwiftUI
import UIKit

extension MeterView {
    func instrumentPanel(compact: Bool) -> some View {
        VStack(spacing: compact ? 2 : 4) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 16))
            layout {
                parameterHero(.aperture, compact: compact)
                parameterHero(.shutter, compact: compact)
            }
            dial(compact: compact).padding(.top, 6)
            secondaryControls
        }.padding(.bottom, 2)
    }

    var statusRow: some View {
        HStack(spacing: 12) {
            if let ev100 = model.activeEV100 {
                HStack(spacing: 5) {
                    Text(String(format: "EV %.1f", ev100)).font(LF.mono)
                        .accessibilityIdentifier("viewfinderReading")
                    if model.reading == nil {
                        Text(model.isLiveStable ? "实时" : "稳定中").font(.caption2)
                            .accessibilityIdentifier("liveReadingStatus")
                    }
                }.foregroundStyle(LF.inkSecondary)
                    .opacity(model.reading == nil && !model.isLiveStable ? 0.6 : 1)
                    .accessibilityAddTraits(model.reading == nil ? .updatesFrequently : [])
                ExposureOffsetScale(delta: model.activeDelta ?? 0)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("曝光偏移")
                    .accessibilityValue(String(format: "%+.1f EV", model.activeDelta ?? 0))
                    .accessibilityAddTraits(model.reading == nil ? .updatesFrequently : [])
                    .accessibilityIdentifier("deltaValue")
                if model.reading != nil && (model.isLimited || model.risk?.isSevere == true) {
                    Button { showRisk = true } label: {
                        HStack(spacing: 4) {
                            Circle().fill(model.isLimited ? LF.warning : LF.critical).frame(width: 5, height: 5)
                            Text(model.isLimited ? "档位边界" : (model.risk == .highlights ? "高光风险" : "暗部风险"))
                                .font(.caption2)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("exposureRisk")
                        .popover(isPresented: $showRisk) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(model.isLimited ? "已到档位边界" : (model.risk?.title ?? "曝光提醒")).font(.headline)
                                Text(model.isLimited ? "当前参数已超出可用档位，请调整光圈、快门或 ISO 后查看曝光偏移。" : "当前参数与测光基准偏离较大。曝光提醒看胶片类型与整体曝光偏移；取景框截断提醒看测光区域像素。")
                                Button("知道了") { showRisk = false }.frame(minHeight: 44).contentShape(Rectangle())
                            }.padding(20).frame(idealWidth: 300).presentationCompactAdaptation(.popover)
                        }
                }
            } else {
                Text("对准主体，按下测光").font(LF.mono).foregroundStyle(LF.inkSecondary)
                    .accessibilityIdentifier("viewfinderReading")
                Spacer(minLength: 0)
            }
        }.frame(minHeight: 28).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func parameterHero(_ parameter: MeterModel.Parameter, compact: Bool) -> some View {
        let isAperture = parameter == .aperture
        let automatic = isAperture ? model.mode == .shutterPriority : model.mode == .aperturePriority
        let selected = !editingCompensation && !automatic && model.selectedParameter == parameter
        let label = isAperture ? "光圈" : "快门"
        let displaySetting = automatic ? (model.activeSolution?.setting ?? model.setting) : model.setting
        let liveAutomatic = automatic && model.reading == nil
        let value = automatic && model.activeEV100 == nil ? "—" : (isAperture ? "f/\(displaySetting.aperture.formatted(.number.precision(.fractionLength(0...1))))" : ExposureEngine.shutterLabel(displaySetting.shutterSeconds))
        return Button {
            if automatic { autoTap += 1 }
            else { editingCompensation = false; model.selectedParameter = parameter }
        } label: {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 3))
            layout {
                if typeSize.isAccessibilitySize {
                    Text(automatic ? "\(label) · 自动" : label).font(.body).foregroundStyle(LF.inkSecondary)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    Spacer(minLength: 0)
                }
                VStack(spacing: 1) {
                    Group {
                        if liveAutomatic { Text(value) }
                        else { Text(value).lfNumericText(value) }
                    }.font(LF.hero(typeSize.isAccessibilitySize ? 42 : (compact ? 36 : 42)))
                        .monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .foregroundStyle(selected ? LF.amber : (liveAutomatic ? LF.inkSecondary : LF.ink))
                        .opacity(liveAutomatic && !model.isLiveStable ? 0.6 : 1)
                    if !isAperture, let corrected = model.reciprocityResult {
                        Text("实际 \(ExposureEngine.shutterLabel(corrected.correctedSeconds))")
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(LF.inkSecondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .accessibilityLabel("倒易律修正后实际曝光 \(ExposureEngine.shutterLabel(corrected.correctedSeconds))")
                            .accessibilityIdentifier("reciprocityLabel")
                    }
                }
                if !typeSize.isAccessibilitySize {
                    Text(automatic ? "\(label) · 自动" : label).font(LF.label).foregroundStyle(LF.inkSecondary)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(selected ? LF.amber : .clear).frame(width: 18, height: 2).offset(y: 5)
                        }
                }
            }.frame(maxWidth: .infinity, minHeight: typeSize.isAccessibilitySize ? 60 : (compact ? 64 : 70))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("\(label)，\(value)，\(automatic ? "自动计算" : "点击调整")")
            .accessibilityAddTraits(liveAutomatic ? .updatesFrequently : [])
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(automatic ? (isAperture ? "automaticAperture" : "automaticShutter") : (isAperture ? "apertureParameter" : "shutterParameter"))
    }

    private func dial(compact: Bool) -> some View {
        let values = editingCompensation ? (0...18).map { String(format: "%+.1f", Double($0 - 9) / 3) }
            : model.stops.map { model.selectedParameter == .aperture ? $0.formatted(.number.precision(.fractionLength(0...1))) : ExposureEngine.shutterLabel($0) }
        let selection = Binding<Int>(get: {
            editingCompensation ? Int((model.compensation * 3).rounded()) + 9 : Int(model.currentIndex)
        }, set: { index in
            if editingCompensation { model.compensation = Double(index - 9) / 3 }
            else { model.changeIndex(Double(index)) }
        })
        return StopDial(values: values, selection: selection, spacing: compact ? 12 : 14,
                        enabled: editingCompensation || !model.isAutomaticSelection,
                        accessibilityLabel: editingCompensation ? "曝光补偿" : (model.selectedParameter == .aperture ? "光圈调节" : "快门调节"),
                        identifier: "parameterDial")
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .id(editingCompensation ? "compensation" : (model.selectedParameter == .aperture ? "aperture" : "shutter"))
    }

    private var secondaryControls: some View {
        LFGlassGroup {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    Menu {
                        ForEach(ExposureMode.allCases, id: \.self) { mode in
                            Button("\(mode.rawValue) \(mode.title)") { model.selectMode(mode) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(model.mode == .manual && model.reading != nil ? "M" : "\(model.mode.rawValue) \(model.mode.title)")
                            Image(systemName: "chevron.down").font(.caption2)
                        }.font(LF.chip).padding(.horizontal, 12).lfGlassControl()
                    }
                        .accessibilityLabel("曝光模式，\(model.mode.rawValue) \(model.mode.title)").accessibilityIdentifier("modePicker")
                    Button { editingCompensation = true } label: {
                        Text("\(compensationLabel) EV").font(LF.chip).lfNumericText(model.compensation)
                            .foregroundStyle(editingCompensation || abs(model.compensation) > 0.001 ? LF.amber : LF.inkSecondary)
                            .padding(.horizontal, 12).frame(minHeight: LF.chipHeight)
                            .meterGlassSurface(radius: 18, interactive: true)
                            .overlay(Capsule().stroke(abs(model.compensation) > 0.001 || editingCompensation ? LF.amber.opacity(0.8) : .clear, lineWidth: 1))
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .contextMenu {
                            Button("归零") { model.compensation = 0 }
                            Button("补偿说明") { showExposure = true }
                        }
                        .accessibilityLabel("目标曝光补偿 \(compensationLabel) EV，点击调整")
                        .accessibilityHint("长按可归零或查看补偿说明")
                        .accessibilityAddTraits(editingCompensation ? .isSelected : [])
                        .accessibilityIdentifier("compensationButton")
                if model.mode == .manual, model.reading != nil, let suggested = model.solution {
                    Button { model.useSuggestion() } label: {
                        Text("采用 f/\(suggested.setting.aperture.formatted(.number.precision(.fractionLength(0...1))))·\(ExposureEngine.shutterLabel(suggested.setting.shutterSeconds))")
                            .font(LF.chip).lineLimit(1).minimumScaleFactor(0.85)
                            .padding(.horizontal, 10).lfGlassControl()
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("useSuggestion")
                }
            }
        }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
