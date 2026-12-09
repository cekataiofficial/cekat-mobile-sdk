import Flutter
import UIKit
// The CocoaPods fallback compiles the bundled core into this module, so there is nothing to import.
#if canImport(CekatMobile)
import CekatMobile
#endif

@MainActor
public final class CekatMobilePlugin: NSObject, FlutterPlugin, CekatHostApi {
    private let owner = "flutter-\(UUID().uuidString)"
    private let adapter = CekatPushAdapter.shared
    private let events: CekatFlutterApi

    init(messenger: FlutterBinaryMessenger) {
        events = CekatFlutterApi(binaryMessenger: messenger)
        super.init()
    }
    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CekatMobilePlugin(messenger: registrar.messenger())
        CekatHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
        registrar.addApplicationDelegate(instance)
        Task { @MainActor in
            do {
                try instance.adapter.installLifecycleForwarding()
                _ = try await instance.adapter.initializeFromBundle()
            }
            catch { /* Configuration failures remain available through native state/initialize. */ }
        }
    }
    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        adapter.detach(ownerId: owner)
        CekatHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: nil)
    }
    func invoke(command: String, arguments: [String: Any?], completion: @escaping (Result<[String: Any?], Error>) -> Void) {
        Task { @MainActor in
            do {
                let args = arguments.compactMapValues { $0 }
                let result: [String: Any]
                switch command {
                case "attach":
                    try adapter.attach(ownerId: owner) { [weak self] event in self?.events.onEvent(event: event) { _ in } }
                    result = [:]
                case "detach": adapter.detach(ownerId: owner); result = [:]
                case "initialize":
                    // The adapter installs lifecycle forwarding itself, and only when push is on.
                    result = try await adapter.initialize(args)
                case "getState": result = try await adapter.getState()
                case "identify": result = try await adapter.identify(args)
                case "identifyVerified": result = try await adapter.identifyVerified(identityIdentifier: try string(args, "identityIdentifier"))
                case "logout": result = try await adapter.logout()
                case "unregister": result = try await adapter.unregister()
                case "refresh": result = try await adapter.refresh()
                case "setPreferences": result = try await adapter.setPreferences(args)
                case "reportAction": try await adapter.reportAction(metadata: args); result = [:]
                case "trackEvent":
                    guard let properties = args["properties"] as? [String: Any] else { throw PigeonError(code: "invalid_argument", message: "Missing properties", details: nil) }
                    try await adapter.trackEvent(name: try string(args, "eventName"), properties: properties); result = [:]
                case "trackPage": try await adapter.trackPage(pageName: try string(args, "pageName")); result = [:]
                case "setAnalyticsEnabled": try await adapter.setAnalyticsEnabled(try bool(args, "enabled")); result = [:]
                case "setAttributionEnabled": try await adapter.setAttributionEnabled(try bool(args, "enabled")); result = [:]
                case "setFrameworkNavigationActive": try await adapter.setFrameworkNavigationActive(active: try bool(args, "active")); result = [:]
                case "requestNotificationPermission": result = ["permission": try await adapter.requestNotificationPermission()]
                case "resolveIdentityRequest":
                    guard let failed = args["error"] as? Bool else { throw PigeonError(code: "invalid_argument", message: "Missing error flag", details: nil) }
                    try await adapter.resolveIdentityRequest(requestId: try string(args, "requestId"), generation: try string(args, "generation"), token: args["token"] as? String, error: failed)
                    result = [:]
                default: throw PigeonError(code: "unknown_command", message: "Unknown Cekat command", details: nil)
                }
                completion(.success(result))
            } catch let error as CekatPushAdapterError {
                completion(.failure(PigeonError(code: error.code, message: "Native push operation failed", details: nil)))
            } catch let error as PigeonError { completion(.failure(error)) }
            catch { completion(.failure(PigeonError(code: "bridge_unavailable", message: "Native push operation unavailable", details: nil))) }
        }
    }
    public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        adapter.didRegisterForRemoteNotifications(deviceToken)
    }
    public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        adapter.didFailToRegisterForRemoteNotifications(error)
    }
    public func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
        // The shared payload shape is a compatibility heuristic, not proof of origin.
        // Flutter stops delegate fanout when a plugin returns true.
        guard adapter.claimsRemoteNotification(userInfo) else { return false }
        adapter.didReceiveRemoteNotification(userInfo, completion: completionHandler)
        return true
    }
    private func string(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = args[key] as? String else { throw PigeonError(code: "invalid_argument", message: "Missing \(key)", details: nil) }
        return value
    }
    private func bool(_ args: [String: Any], _ key: String) throws -> Bool {
        guard let value = args[key] as? Bool else { throw PigeonError(code: "invalid_argument", message: "Missing \(key)", details: nil) }
        return value
    }
}
