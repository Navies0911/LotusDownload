import SwiftUI
import UIKit
import UserNotifications

private final class SendableVoidCallback: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}

final class LotusAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let box = SendableVoidCallback(completionHandler)
        Task { @MainActor in
            AppState.shared.handleBackgroundURLSessionEvents(identifier: identifier) {
                box.call()
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

@main
struct LotusDownloadApp: App {
    @UIApplicationDelegateAdaptor(LotusAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(appState)
                .preferredColorScheme(appState.theme.preferredColorScheme)
                .task {
                    await appState.bootstrapIfNeeded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    appState.handleScenePhaseChange(newPhase)
                }
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
                .alert(
                    appState.strings.t("Notice", "提示"),
                    isPresented: Binding(
                        get: { appState.alertMessage != nil },
                        set: { if !$0 { appState.alertMessage = nil } }
                    )
                ) {
                    Button(appState.strings.t("OK", "确定"), role: .cancel) {
                        appState.alertMessage = nil
                    }
                } message: {
                    Text(appState.alertMessage ?? "")
                }
        }
    }
}
