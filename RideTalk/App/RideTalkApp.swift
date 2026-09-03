import SwiftUI

@main
struct RideTalkApp: App {
    @StateObject private var model = RideAppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
        }
    }
}
