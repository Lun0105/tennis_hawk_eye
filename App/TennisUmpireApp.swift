import SwiftUI

@main
struct TennisUmpireApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Theme.ball)
                #if DEBUG
                .task { await Demo.run(model) }
                #endif
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.screen {
        case .setup: SetupView()
        case .match(let live): LiveView(live: live)
        }
    }
}

enum Theme {
    /// 網球黃綠
    static let ball = Color(red: 0.84, green: 0.95, blue: 0.24)
    static let out = Color(red: 1.0, green: 0.36, blue: 0.30)
    static let inside = Color(red: 0.30, green: 0.86, blue: 0.55)
    static let unsure = Color(red: 1.0, green: 0.76, blue: 0.22)
}
