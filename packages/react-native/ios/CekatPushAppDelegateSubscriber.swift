import CekatMobile
import ExpoModulesCore
import UIKit

public final class CekatPushAppDelegateSubscriber: ExpoAppDelegateSubscriber {
  public func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    MainActor.assumeIsolated {
      do { try CekatPushAdapter.shared.installLifecycleForwarding() }
      catch { NSLog("CekatPush: native lifecycle setup failed (invalid_configuration)") }
    }
    Task { @MainActor in
      do { _ = try await CekatPushAdapter.shared.initializeFromBundle() }
      catch { NSLog("CekatPush: native bootstrap failed (invalid_configuration)") }
    }
    return true
  }

  public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    MainActor.assumeIsolated { CekatPushAdapter.shared.didRegisterForRemoteNotifications(deviceToken) }
  }

  public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    MainActor.assumeIsolated { CekatPushAdapter.shared.didFailToRegisterForRemoteNotifications(error) }
  }

  public func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    MainActor.assumeIsolated { CekatPushAdapter.shared.didReceiveRemoteNotification(userInfo, completion: completionHandler) }
  }
}
