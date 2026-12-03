import SwiftUI
import UIKit

@main
struct LumaFrameApp: App {
    @StateObject private var model = MeterModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            MeterView(model: model, camera: model.camera)
                .task { await model.resume() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await model.resume() } }
                    else if phase == .background { model.background() }
                }
        }
    }
}
