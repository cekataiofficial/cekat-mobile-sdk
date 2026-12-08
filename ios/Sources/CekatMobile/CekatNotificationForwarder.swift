#if os(iOS)
import Foundation
import UserNotifications
import FirebaseMessaging

/// SDK delegate callbacks may arrive off-main. This box transfers their ownership once to
/// the main actor; heterogeneous notification content never crosses into the core actor.
private final class CekatDelegateCallback<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class CekatOnceCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (() -> Void)?
    init(_ completion: @escaping () -> Void) { self.completion = completion }
    func finish() {
        lock.lock()
        let callback = completion
        completion = nil
        lock.unlock()
        callback?()
    }
}

private final class CekatPresentationCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 2
    private var options: UNNotificationPresentationOptions = []
    private var completion: ((UNNotificationPresentationOptions) -> Void)?
    private var received: Set<Int> = []
    init(_ completion: @escaping (UNNotificationPresentationOptions) -> Void) { self.completion = completion }
    func finish(source: Int, options: UNNotificationPresentationOptions) {
        lock.lock()
        guard received.insert(source).inserted else { lock.unlock(); return }
        self.options.formUnion(options)
        remaining -= 1
        let callback = remaining == 0 ? completion : nil
        let result = self.options
        if remaining == 0 { completion = nil }
        lock.unlock()
        callback?(result)
    }
}

@MainActor final class CekatNotificationForwarder: NSObject, UNUserNotificationCenterDelegate {
    private weak var adapter: CekatPushAdapter?
    var notificationOwner: (any UNUserNotificationCenterDelegate)?
    var messagingOwner: (any MessagingDelegate)?
    var messagingInstalled = false
    init(adapter: CekatPushAdapter, notificationOwner: (any UNUserNotificationCenterDelegate)?) {
        self.adapter = adapter
        self.notificationOwner = notificationOwner
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let callback = CekatDelegateCallback((center, notification, completionHandler))
        Task { @MainActor [weak self] in
            let (center, notification, completion) = callback.value
            guard let self else { completion([]); return }
            let merged = CekatPresentationCompletion(completion)
            if let adapter = self.adapter { adapter.willPresent(notification) { merged.finish(source: 0, options: $0) } }
            else { merged.finish(source: 0, options: []) }
            if let owner = self.notificationOwner,
               owner.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                owner.userNotificationCenter?(center, willPresent: notification) { merged.finish(source: 1, options: $0) }
            } else { merged.finish(source: 1, options: []) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let callback = CekatDelegateCallback((center, response, completionHandler))
        Task { @MainActor [weak self] in
            let (center, response, completion) = callback.value
            guard let self else { completion(); return }
            // The adapter immediately releases its completion; routing/reporting are scheduled.
            self.adapter?.didReceive(response, completion: {})
            let once = CekatOnceCompletion(completion)
            if let owner = self.notificationOwner,
               owner.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                owner.userNotificationCenter?(center, didReceive: response) { once.finish() }
            } else { once.finish() }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
        let callback = CekatDelegateCallback((center, notification))
        Task { @MainActor [weak self] in
            self?.notificationOwner?.userNotificationCenter?(callback.value.0, openSettingsFor: callback.value.1)
        }
    }

}

extension CekatNotificationForwarder: MessagingDelegate {
    nonisolated func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        let callback = CekatDelegateCallback((messaging, fcmToken))
        Task { @MainActor [weak self] in
            self?.adapter?.messagingDidReceiveRegistrationToken(callback.value.1)
            self?.messagingOwner?.messaging?(callback.value.0, didReceiveRegistrationToken: callback.value.1)
        }
    }
}
#endif
