import SwiftUI
import UIKit

extension MeterView {
    func viewfinder(height: CGFloat, topInset: CGFloat) -> some View {
        GeometryReader { proxy in
            ZStack {
                if hasFrame {
                    // Keep the gesture host stable when moving a point clears the frozen image.
                    ZStack { cameraImage }
                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { event in movePoint(event.location, in: proxy.size) }
                            .onEnded { event in
                                guard model.meteringMode == .spot, !model.isBusy else { return }
                                movePoint(event.location, in: proxy.size)
                                pointFeedback += 1
                            })
                    if model.showGrid {
                        GridOverlay().stroke(.white.opacity(0.18), lineWidth: 0.6)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    meteringReticle(size: proxy.size)
                    LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0),
                                           .init(color: .clear, location: 0.3),
                                           .init(color: .clear, location: 0.65),
                                           .init(color: .black.opacity(0.45), location: 1)], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                    if model.reading != nil {
                        Rectangle().strokeBorder(LF.amber, lineWidth: 2).allowsHitTesting(false)
                            .padding(.top, topInset + 2).padding(.horizontal, 2)
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                } else {
                    LF.surface
                    ScrollView {
                        cameraPlaceholder.padding(.bottom, 12)
                    }.padding(.top, topInset + 60).accessibilityIdentifier("cameraHelpScrollView")
                }
                VStack(spacing: 0) {
                    topControls.padding(.top, topInset + 8)
                    Spacer(minLength: 8)
                    if hasFrame { lowerViewfinderControls.dynamicTypeSize(...DynamicTypeSize.large) }
                }.padding(.horizontal, LF.gutter).padding(.bottom, 10)
            }
            .frame(width: proxy.size.width, height: proxy.size.height).clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.reading != nil)
            .accessibilityElement(children: .contain).accessibilityIdentifier("viewfinder")
            .onAppear { model.updateViewfinderAspect(proxy.size.width / max(1, proxy.size.height)) }
            .onChange(of: proxy.size) { _, size in model.updateViewfinderAspect(size.width / max(1, size.height)) }
        }
        .frame(height: height)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    @ViewBuilder private var cameraImage: some View {
        if let image = model.trendImage { Image(uiImage: image).resizable().scaledToFill() }
        else if model.isDemo { Image(uiImage: model.demoPreview).resizable().scaledToFill() }
        else { CameraPreview(session: camera.session) }
    }

    @ViewBuilder private func meteringReticle(size: CGSize) -> some View {
        if model.meteringMode == .spot {
            let diameter = min(size.width, size.height) * SpatialMetering.spotDiameterFraction
            Circle().stroke(LF.amber, lineWidth: 1.5)
                .background(Circle().fill(.black.opacity(0.06)))
                .overlay { Circle().fill(LF.amber).frame(width: 4, height: 4) }
                .frame(width: diameter, height: diameter)
                .shadow(color: .black.opacity(0.5), radius: 1)
                .position(x: size.width * model.meteringPoint.x, y: size.height * model.meteringPoint.y)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                .allowsHitTesting(false).accessibilityHidden(true)
        } else if model.meteringMode == .centerWeighted {
            Circle().stroke(.white.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                .frame(width: min(size.width, size.height) * 0.55)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func movePoint(_ location: CGPoint, in size: CGSize) {
        guard model.meteringMode == .spot, !model.isBusy else { return }
        model.setMeteringPoint(MeteringPoint(x: location.x / max(1, size.width), y: location.y / max(1, size.height)))
    }

    private var topControls: some View {
        LFGlassGroup {
            HStack {
                Button { showFilm = true } label: {
                    Label("\(filmLabel) · \(Int(model.setting.iso))", systemImage: "film")
                        .font(LF.chip).lfNumericText(model.setting.iso).padding(.horizontal, 12).lfGlassControl()
                }.buttonStyle(.plain)
                    .accessibilityLabel("胶卷设置，\(model.film.title)，ISO \(Int(model.setting.iso))")
                    .accessibilityIdentifier("filmButton")
                if model.filterStops > 0 {
                    Button { showFilm = true } label: {
                        Text(model.filterShortLabel).font(LF.chip)
                            .padding(.horizontal, 10).lfGlassControl()
                    }.buttonStyle(.plain)
                        .accessibilityLabel("滤镜，\(model.filterLabel)，点击调整")
                        .accessibilityIdentifier("filterChip")
                }
                Spacer(minLength: 8)
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape").font(.system(size: 18)).frame(width: 34)
                        .lfGlassControl(radius: 17).frame(width: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("设置").accessibilityIdentifier("settingsButton")
            }
        }
    }

    private var lowerViewfinderControls: some View {
        VStack(spacing: 6) {
            LFGlassGroup {
                HStack(spacing: 8) {
                    meteringMenu.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            clippingBadge
                            if model.isLowLight {
                                Label("暗光", systemImage: "moon.stars.fill")
                                    .font(.system(size: 9, weight: .medium))
                                    .padding(.horizontal, 7).frame(height: 22).foregroundStyle(LF.warning)
                                    .background(.black.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().stroke(LF.warning.opacity(0.7), lineWidth: 0.7))
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("暗光，读数仅供参考")
                                    .accessibilityIdentifier("lowLightBadge")
                            }
                        }.fixedSize()
                        clippingBadge
                    }
                    if model.isDemo {
                        Text("DEMO").font(.system(size: 9, weight: .bold)).tracking(0.8)
                            .padding(.horizontal, 7).frame(height: 22)
                            .meterGlassSurface(radius: 11)
                            .overlay(Capsule().stroke(LF.amber.opacity(0.7), lineWidth: 0.7))
                            .accessibilityLabel("演示场景，非实测").accessibilityIdentifier("demoBadge")
                    }
                    if model.reading != nil {
                        Label("AE-L", systemImage: "lock.fill").font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 7).frame(height: 22).foregroundStyle(LF.amber)
                            .background(.black.opacity(0.16), in: Capsule())
                            .overlay(Capsule().stroke(LF.amber.opacity(0.7), lineWidth: 0.7))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("AE-L，读数已锁定")
                            .accessibilityIdentifier("aeLockStatus")
                    }
                }
            }
            lensPicker
        }
    }

    @ViewBuilder private var clippingBadge: some View {
        if let warning = model.activeClipping.warning {
            Label(warning == .highlights ? "高光截断" : "暗部截断",
                  systemImage: warning == .highlights ? "sun.max.fill" : "moon.fill")
                .font(.system(size: 9, weight: .medium))
                .padding(.horizontal, 7).frame(height: 22).foregroundStyle(LF.warning)
                .background(.black.opacity(0.16), in: Capsule())
                .overlay(Capsule().stroke(LF.warning.opacity(0.7), lineWidth: 0.7))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.clippingMessage ?? "")
                .accessibilityIdentifier("clippingBadge")
        }
    }
    private var meteringMenu: some View {
        Menu {
            Picker("测光方式", selection: Binding(get: { model.meteringMode }, set: { value in
                withAnimation(reduceMotion ? nil : .spring(duration: 0.22)) { model.selectMeteringMode(value) }
            })) {
                ForEach(MeteringMode.allCases, id: \.self) { item in
                    Label(item.title, systemImage: item.systemImage).tag(item)
                        .accessibilityIdentifier("metering_\(item.rawValue)")
                }
            }
            if model.meteringMode == .spot { Section("测光点位置") { spotPositionOptions } }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: model.meteringMode.systemImage)
                Text(model.meteringMode.shortTitle)
                Image(systemName: "chevron.down").font(.caption2)
            }.font(LF.chip).padding(.horizontal, 10).lfGlassControl()
        }.disabled(model.isBusy)
            .accessibilityLabel("测光方式，\(model.meteringMode.title)")
            .accessibilityHint("矩阵、中央重点或点测光；独立于曝光模式")
            .accessibilityIdentifier("meteringMenu")
    }

    private var lensPicker: some View {
        HStack(spacing: 2) {
            ForEach(model.lensOptions) { lens in
                Button {
                    Task {
                        await model.selectLens(lens)
                        guard model.currentLensID == lens.id else { return }
                        lensToastTask?.cancel()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { lensToast = lens.detail }
                        lensToastTask = Task { @MainActor in
                            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { lensToast = nil }
                        }
                    }
                } label: {
                    Text(lens.title).font(LF.chip).monospacedDigit().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        .foregroundStyle(model.currentLensID == lens.id ? LF.amber : LF.ink)
                        .background {
                            if model.currentLensID == lens.id {
                                Circle().fill(.white.opacity(0.13)).frame(width: 28, height: 28)
                                    .matchedGeometryEffect(id: "selectedLens", in: lensNamespace)
                            }
                        }
                }.buttonStyle(.plain).disabled(model.isBusy)
                    .accessibilityLabel("\(lens.title)，\(lens.detail)")
                    .accessibilityAddTraits(model.currentLensID == lens.id ? .isSelected : [])
                    .accessibilityIdentifier("lens_\(lens.id)")
            }
        }.padding(.horizontal, 3)
            .background { Color.clear.frame(height: LF.chipHeight).meterGlassSurface(radius: 18).allowsHitTesting(false) }
            .animation(reduceMotion ? nil : .spring(duration: 0.22), value: model.currentLensID)
            .overlay(alignment: .top) {
                if let lensToast {
                    Text(lensToast).font(.caption).padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.8), in: Capsule()).fixedSize()
                        .offset(y: -35).allowsHitTesting(false).accessibilityIdentifier("lensDetail")
                }
            }
    }
}
