import SwiftUI

struct RootTabView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        let s = appState.strings
        TabView(selection: $appState.selectedTab) {
            DownloadsView()
                .tabItem {
                    Label(s.tabDownloads, systemImage: "arrow.down.circle.fill")
                }
                .badge(appState.activeDownloadCount)
                .tag(0)

            BrowserView()
                .tabItem {
                    Label(s.tabBrowser, systemImage: "safari.fill")
                }
                .tag(1)

            FilesView()
                .tabItem {
                    Label(s.tabFiles, systemImage: "folder.fill")
                }
                .tag(2)

            SettingsView()
                .tabItem {
                    Label(s.tabSettings, systemImage: "gearshape.fill")
                }
                .tag(3)
        }
    }
}
