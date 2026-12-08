#if os(iOS)
import Foundation
import UIKit
import UserNotifications
import FirebaseCore
import FirebaseMessaging
import Security
import Darwin
import AdServices

extension CekatPushClient {
    /// For FCM, configure Firebase in the host and disable Firebase delegate swizzling.
    /// No UIApplicationDelegate, UNUserNotificationCenterDelegate or MessagingDelegate is replaced.
    public init(eventMetadata: @escaping @Sendable (NotificationPayload) -> [String: String] = { _ in [:] }) {
        self.init(platform: IOSPushPlatform(), transport: URLSessionPushTransport(), storage: IOSPushSafeStorage(), eventMetadata: eventMetadata)
    }

    /// Forward from UNUserNotificationCenterDelegate.willPresent; returns recommendations only.
    @MainActor public func handleWillPresent(_ notification: UNNotification) async -> UNNotificationPresentationOptions {
        let scope = await lifecycleScope()
        return await handleWillPresent(notification, generation: scope.generation)
    }

    @MainActor func handleWillPresent(_ notification: UNNotification, generation: UInt64) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        guard let payload = try? Self.parseRemoteNotification(userInfo, transportMessageID: notification.request.identifier) else { return [] }
        await receiveForwarded(payload, expectedGeneration: generation)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.foregroundPresentation(authorization: settings.authorizationStatus,
                                           alertsEnabled: settings.alertSetting == .enabled,
                                           soundsEnabled: settings.soundSetting == .enabled)
    }

    /// Forward responses separately. Dismissal is not an open; no automatic URL navigation occurs.
    @MainActor public func handleNotificationResponse(_ response: UNNotificationResponse) async -> NotificationOpen? {
        let generation = await lifecycleGeneration()
        return await handleNotificationResponse(response, generation: generation)
    }

    @MainActor func handleNotificationResponse(_ response: UNNotificationResponse, generation: UInt64, installationID: UUID? = nil) async -> NotificationOpen? {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier,
              let payload = try? Self.parseRemoteNotification(response.notification.request.content.userInfo, transportMessageID: response.notification.request.identifier) else { return nil }
        let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier ? nil : response.actionIdentifier
        return await openForwarded(payload, actionIdentifier: action, expectedGeneration: generation, expectedInstallationID: installationID)
    }

    /// Forward didReceiveRemoteNotification and invoke the host completion with this result.
    @MainActor public func handleBackgroundRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let payload = try? Self.parseRemoteNotification(userInfo) else { return .noData }
        await receiveForwarded(payload)
        return .noData // Receipt handling does not fetch application content.
    }

    @MainActor public static func foregroundPresentation(authorization: UNAuthorizationStatus,
                                                        alertsEnabled: Bool, soundsEnabled: Bool) -> UNNotificationPresentationOptions {
        guard authorization == .authorized || authorization == .provisional || authorization == .ephemeral else { return [] }
        var options: UNNotificationPresentationOptions = []
        if alertsEnabled { options.formUnion([.banner, .list]) }
        if soundsEnabled { options.insert(.sound) }
        return options
    }
}

@MainActor final class IOSPushPlatform: PushPlatform {
    nonisolated let applicationIdentifier = Bundle.main.bundleIdentifier ?? ""
    nonisolated let applicationVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    nonisolated let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    nonisolated let debugBuild: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    private weak var adapter: CekatPushAdapter?
    nonisolated init() {}
    init(adapter: CekatPushAdapter) { self.adapter = adapter }

    func startAutomaticPageTracking(_ client: CekatPushClient) async {
        CekatAutomaticPageTracking.install(client)
    }

    func resetAutomaticPageTracking() async {
        CekatAutomaticPageTracking.resetVisibility()
    }

    func appleAdsToken() async -> AppleAdsCapture {
        do {
            let token = try AAAttribution.attributionToken()
            return token.isEmpty ? .error : .token(token)
        } catch let error as NSError {
            if error.domain == AAAttributionErrorDomain {
                if error.code == 1 { return .transient }
                if error.code == 3 { return .unavailable }
            }
            return .error
        }
    }

    func deviceInfo() async -> PushDeviceInfo {
        let device = UIDevice.current
        let type: String?
        switch device.userInterfaceIdiom {
        case .phone: type = "phone"
        case .pad: type = "tablet"
        default: type = nil
        }
        let model: String?
        #if targetEnvironment(simulator)
        model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
        #else
        var system = utsname()
        if uname(&system) == 0 {
            let machineSize = MemoryLayout.size(ofValue: system.machine)
            model = withUnsafePointer(to: &system.machine) {
                $0.withMemoryRebound(to: CChar.self, capacity: machineSize) {
                    String(validatingUTF8: $0)
                }
            }
        } else {
            model = nil
        }
        #endif
        return PushDeviceInfo(id: device.identifierForVendor?.uuidString.lowercased(),
                              manufacturer: "Apple", model: model, type: type)
    }

    func validateProvider(_ provider: PushDeliveryProvider) async throws {
        switch provider {
        case .apns:
            _ = try await apnsEnvironment()
        case .fcm:
            if let adapter {
                do { try adapter.prepareFCM() }
                catch { throw PushFailure.providerNotConfigured }
            }
            guard FirebaseApp.app() != nil,
                  (Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? NSNumber)?.boolValue == false else {
                throw PushFailure.providerNotConfigured
            }
        }
    }

    func apnsEnvironment() async throws -> PushAPNsEnvironment {
        try Self.apnsEnvironment(infoValue: Bundle.main.object(forInfoDictionaryKey: "CekatAPNsEnvironment"))
    }

    static func apnsEnvironment(infoValue: Any?) throws -> PushAPNsEnvironment {
        switch infoValue as? String {
        case "sandbox": return .sandbox
        case "production": return .production
        default: throw PushFailure.providerNotConfigured
        }
    }

    func authorization() async -> PushAuthorizationSnapshot {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let status: PushAuthorizationStatus
        switch settings.authorizationStatus {
        case .notDetermined: status = .notDetermined
        case .denied: status = .denied
        case .authorized, .ephemeral: status = .authorized
        case .provisional: status = .provisional
        @unknown default: status = .notDetermined
        }
        let display: PushDisplayCapability
        switch status {
        case .authorized, .provisional: display = settings.alertSetting == .enabled ? .enabled : .appDisabled
        case .denied, .restricted: display = .permissionDenied
        case .notDetermined: display = .unknown
        }
        return PushAuthorizationSnapshot(status: status, display: display)
    }

    func requestPermission() async throws -> Bool {
        do { return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) }
        catch { throw PushFailure.permission }
    }

    func registerForRemoteNotifications() async { UIApplication.shared.registerForRemoteNotifications() }

    func setAPNSToken(_ token: Data) async throws {
        if let adapter {
            do { try adapter.prepareFCM() }
            catch { throw PushFailure.providerNotConfigured }
        }
        guard FirebaseApp.app() != nil,
              (Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? NSNumber)?.boolValue == false else {
            throw PushFailure.providerNotConfigured
        }
        guard !token.isEmpty else { throw PushFailure.provider }
        Messaging.messaging().apnsToken = token
    }

    func fetchFCMToken() async throws -> String {
        try await validateProvider(.fcm)
        guard Messaging.messaging().apnsToken != nil else { throw PushFailure.waitingForAPNs }
        return try await withCheckedThrowingContinuation { continuation in
            Messaging.messaging().token { token, error in
                guard error == nil, let token, !token.isEmpty else {
                    continuation.resume(throwing: PushFailure.provider)
                    return
                }
                continuation.resume(returning: token)
            }
        }
    }
}

/// Installation UUID, secret and local account counter are stored atomically in Keychain.
final class IOSPushSafeStorage: PushSafeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let service: String

    init() {
        let appID = Bundle.main.bundleIdentifier ?? "CekatMobile"
        service = appID + ".cekat.push.installation"
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CekatPush", isDirectory: true)
    }

    func loadInstallation() throws -> PushStoredInstallation {
        lock.lock(); defer { lock.unlock() }
        do {
            try prepareDirectory()
            let markerURL = directory.appendingPathComponent("install-marker")
            let marker = try? String(contentsOf: markerURL, encoding: .utf8)
            var query = keychainQuery()
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data,
               let stored = try? JSONDecoder().decode(PushStoredInstallation.self, from: data), marker == stored.id.uuidString.lowercased() {
                return stored
            }
            guard status == errSecSuccess || status == errSecItemNotFound else { throw PushFailure.storage }
            let fresh = PushStoredInstallation(id: UUID(), secret: nil, identityKey: nil, preferenceVersion: 0)
            try storeInstallation(fresh)
            // A reinstall or legacy contract has no reusable notification/account queue.
            try save([PushDedupeEntry](), name: "dedupe.json")
            return fresh
        } catch { throw PushFailure.storage }
    }

    func saveInstallation(_ installation: PushStoredInstallation) throws {
        lock.lock(); defer { lock.unlock() }
        do { try storeInstallation(installation) }
        catch { throw PushFailure.storage }
    }

    private func storeInstallation(_ installation: PushStoredInstallation) throws {
        try prepareDirectory()
        let encoded = try JSONEncoder().encode(installation)
        let attributes: [String: Any] = [kSecValueData as String: encoded,
                                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let update = SecItemUpdate(keychainQuery() as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            var insert = keychainQuery()
            for (key, value) in attributes { insert[key] = value }
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw PushFailure.storage }
        } else if update != errSecSuccess { throw PushFailure.storage }
        try Data(installation.id.uuidString.lowercased().utf8).write(to: directory.appendingPathComponent("install-marker"),
                                                                   options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func loadConfiguration() throws -> PushStoredConfiguration? {
        lock.lock(); defer { lock.unlock() }
        return try load(PushStoredConfiguration.self, name: "sdk-configuration.json")
    }

    func saveConfiguration(_ configuration: PushStoredConfiguration) throws {
        lock.lock(); defer { lock.unlock() }
        try save(configuration, name: "sdk-configuration.json")
    }

    func loadDedupe() throws -> [PushDedupeEntry] {
        lock.lock(); defer { lock.unlock() }
        return try load([PushDedupeEntry].self, name: "dedupe.json", maximumBytes: nil) ?? []
    }

    func saveDedupe(_ entries: [PushDedupeEntry]) throws {
        lock.lock(); defer { lock.unlock() }
        try save(Array(entries.suffix(256)), name: "dedupe.json")
    }

    func loadAttribution() throws -> AppInstallAttribution? {
        lock.lock(); defer { lock.unlock() }
        return try load(AppInstallAttribution.self, name: "attribution.json")
    }

    func saveAttribution(_ value: AppInstallAttribution) throws {
        lock.lock(); defer { lock.unlock() }
        try save(value, name: "attribution.json")
    }

    private func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "installation", kSecAttrSynchronizable as String: false]
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func load<T: Decodable>(_ type: T.Type, name: String, maximumBytes: Int? = 131_072) throws -> T? {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            if let maximumBytes, data.count > maximumBytes { throw PushFailure.storage }
            return try JSONDecoder().decode(type, from: data)
        } catch { throw PushFailure.storage }
    }

    private func save<T: Encodable>(_ value: T, name: String) throws {
        do {
            try prepareDirectory()
            try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(name),
                                                  options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { throw PushFailure.storage }
    }
}
#endif
