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
                .onChange(of: scenePhase) {
                    #if os(iOS)
                    if scenePhase == .background { refreshExternalFolders = true }
                    if scenePhase == .active, refreshExternalFolders {
                        refreshExternalFolders = false
                        model.refreshExternalFolders()
                    }
                    #endif
                    if scenePhase == .active { Task { await model.refreshCloudAccount() } }
                }
                #if os(iOS)
                .onAppear { model.playback.observeAudioSession() }
                #endif
        }
        #if os(macOS)
        MenuBarExtra("Overtone", systemImage: "music.note") {
            PlayerBar(model: model)
                .frame(width: 340)
        }
        .menuBarExtraStyle(.window)
        #endif
    }
}
