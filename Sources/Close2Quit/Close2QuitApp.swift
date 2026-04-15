import SwiftUI

@main
struct Close2QuitApp: App {
    @NSApplicationDelegateAdaptor(AppController.self) private var appController

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
