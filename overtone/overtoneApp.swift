import SwiftUI

@main
struct OvertoneApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel()
    #if os(iOS)
    @State private var refreshExternalFolders = false
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { await model.start() }
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        #endif
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .background { model.checkpointPlaybackQueue() }
            #if os(iOS)
            if scenePhase == .background {
                refreshExternalFolders = true
                model.setScanningForeground(false)
            }
            if scenePhase == .active {
                if refreshExternalFolders {
                    refreshExternalFolders = false
                    model.refreshExternalFolders()
                }
                model.setScanningForeground(true)
            }
            #endif
            if scenePhase == .active { Task { await model.refreshCloudAccount() } }
        }
        #if os(macOS)
        Window("Now Playing", id: "now-playing") {
            NowPlayingWindowView(model: model)
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 580)
        .windowResizability(.contentMinSize)
        .windowBackgroundDragBehavior(.enabled)

        MenuBarExtra("Overtone", systemImage: "music.note") {
            MenuBarPlayerView(model: model)
        }
        .menuBarExtraStyle(.window)
        #endif
    }
}
