import SwiftUI
import UIKit
import UserNotifications

@main
struct BandMapsApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var locationManager = LocationManager()
    @StateObject private var navService = MapNavigationService()
    @StateObject private var speedService = SpeedLimitService()
    @StateObject private var bandManager = MiBandManager()
    @StateObject private var voiceService = VoiceGuidanceService()
    @StateObject private var savedPlaces = SavedPlacesStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(locationManager)
                .environmentObject(navService)
                .environmentObject(speedService)
                .environmentObject(bandManager)
                .environmentObject(voiceService)
                .environmentObject(savedPlaces)
                .preferredColorScheme(.dark)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
