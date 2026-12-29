import SwiftData
import SwiftUI

@main
struct MeowApp: App {
    @State private var history = RequestHistory()
    @State private var appModel = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(history)
                .onChange(of: appModel.vpnManager.stage) { _, stage in
                    if stage != .connected { history.disconnect() }
                }
                .environment(appModel)
                .environment(appModel.vpnManager)
                .environment(appModel.meowAPI)
                .environment(appModel.subscriptionService)
                .environment(appModel.ipcBridge)
                .environment(appModel.utilityLogs)
                .environment(appModel.iCloudRelayStore)
                .environment(appModel.appIconStore)
                .task { await appModel.bootstrap() }
        }
        .modelContainer(AppModelContainer.shared.container)
        .onChange(of: scenePhase) { _, phase in
            // Only `.background` stops the auto-update timer. `.inactive`
            // fires for transient interruptions (notification centre, app
            // switcher preview) where tearing the timer down and rebuilding
            // it would run a due-check on every glance at the app.
            switch phase {
            case .active:
                WidgetReloader.appDidBecomeActive()
                appModel.profileAutoUpdater.start()
            case .background:
                appModel.profileAutoUpdater.stop()
            default:
                break
            }
        }
    }
}
