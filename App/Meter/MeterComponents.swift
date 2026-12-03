import SwiftUI
import UIKit

struct ExposureOffsetScale: View {
    let delta: Double
    var body: some View {
        HStack(spacing: 5) {
            Text("−3")
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(0...18, id: \.self) { index in
                            Rectangle().fill(index == 9 ? LF.inkSecondary : LF.inkTertiary)
                                .frame(width: 1, height: index == 9 ? 13 : (index.isMultiple(of: 3) ? 9 : 5))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                    Image(systemName: "arrowtriangle.down.fill").font(.system(size: 7))
                        .foregroundStyle(LF.amber)
                        .position(x: (min(3, max(-3, delta)) + 3) / 6 * (geometry.size.width - geometry.size.width / 19) + geometry.size.width / 38, y: 3)
                }
            }.frame(height: 21)
            Text("+3")
        }.font(.system(size: 9, design: .monospaced)).foregroundStyle(LF.inkSecondary)
    }
}

struct ShutterControl: View {
    let measuring: Bool
    let locked: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || LF.testReduceMotion }
    @State private var spinning = false
    var body: some View {
        ZStack {
            Circle().strokeBorder(measuring ? LF.amber.opacity(0.3) : LF.ink, lineWidth: 3)
            if measuring {
                Circle().trim(from: 0, to: 0.7).stroke(LF.amber, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .padding(2).rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(reduceMotion ? nil : .linear(duration: 0.8).repeatForever(autoreverses: false), value: spinning)
                    .onAppear { spinning = !reduceMotion }.onDisappear { spinning = false }
            }
            Circle().fill(LF.ink).padding(8)
            Image(systemName: locked ? "arrow.clockwise" : "viewfinder").font(.system(size: 20, weight: .medium)).foregroundStyle(.black)
        }.frame(width: size, height: size).contentShape(Circle()).accessibilityHidden(true)
    }
}

struct GridOverlay: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in [1.0/3, 2.0/3] {
            path.move(to: CGPoint(x: rect.width * fraction, y: 0))
            path.addLine(to: CGPoint(x: rect.width * fraction, y: rect.height))
            path.move(to: CGPoint(x: 0, y: rect.height * fraction))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height * fraction))
        }
        return path
    }
}
