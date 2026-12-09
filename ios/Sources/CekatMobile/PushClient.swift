import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Supplies the business-issued identity JWT, not an installation session or login access token.
/// The host owns secure caching until exp and fetches a fresh token after invalidateIdentityToken().
public protocol IdentityTokenProvider: Sendable {
    /// Stable host account key, used only locally to isolate account-scoped queues.
    var identityIdentifier: String { get }
    func identityToken() async throws -> String
    func invalidateIdentityToken() async
}

public struct PushIdentity: Codable, Equatable, Sendable {
    public let displayName: String
    public let email: String?
    public let phone: String?
    public init(displayName: String, email: String? = nil, phone: String? = nil) {
        self.displayName = displayName
        self.email = email
        self.phone = phone
    }
    enum CodingKeys: String, CodingKey { case displayName = "display_name", email, phone }
}

public struct PushClientConfiguration: Codable, Equatable, Sendable {
    public let baseURL: URL
    public let appKey: String
    public let sdkKey: String
    public let applicationIdentifier: String
    /// When true, push updates omit device identifiers and hardware details.
    public let disableTrackDeviceInfo: Bool
    public let analyticsEnabled: Bool
    public let attributionEnabled: Bool
    public let automaticPageTrackingEnabled: Bool
    /// False runs the SDK for event tracking only: no APNs or Firebase setup, remote-notification
    /// registration or notification handling. Turning it on later enrolls the same installation for push.
    public let pushEnabled: Bool

    public init(baseURL: URL, appKey: String, sdkKey: String, applicationIdentifier: String,
                disableTrackDeviceInfo: Bool = false, analyticsEnabled: Bool = true,
                attributionEnabled: Bool = true, automaticPageTrackingEnabled: Bool = true,
                pushEnabled: Bool = true) {
        self.baseURL = baseURL
        self.appKey = appKey
        self.sdkKey = sdkKey
        self.applicationIdentifier = applicationIdentifier
        self.disableTrackDeviceInfo = disableTrackDeviceInfo
        self.analyticsEnabled = analyticsEnabled
        self.attributionEnabled = attributionEnabled
        self.automaticPageTrackingEnabled = automaticPageTrackingEnabled
        self.pushEnabled = pushEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case baseURL, appKey, sdkKey, applicationIdentifier, disableTrackDeviceInfo
        case analyticsEnabled, attributionEnabled, automaticPageTrackingEnabled, pushEnabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try values.decode(URL.self, forKey: .baseURL)
        appKey = try values.decode(String.self, forKey: .appKey)
        sdkKey = try values.decode(String.self, forKey: .sdkKey)
        applicationIdentifier = try values.decode(String.self, forKey: .applicationIdentifier)
        disableTrackDeviceInfo = try values.decodeIfPresent(Bool.self, forKey: .disableTrackDeviceInfo) ?? false
        analyticsEnabled = try values.decodeIfPresent(Bool.self, forKey: .analyticsEnabled) ?? true
        attributionEnabled = try values.decodeIfPresent(Bool.self, forKey: .attributionEnabled) ?? true
        automaticPageTrackingEnabled = try values.decodeIfPresent(Bool.self, forKey: .automaticPageTrackingEnabled) ?? true
        pushEnabled = try values.decodeIfPresent(Bool.self, forKey: .pushEnabled) ?? true
    }

    public func validate(runtimeApplicationIdentifier: String, debugBuild: Bool) throws {
        guard applicationIdentifier == runtimeApplicationIdentifier else { throw PushConfigurationError.applicationIdentifierMismatch }
        guard !appKey.isEmpty, appKey.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }),
              !sdkKey.isEmpty, !sdkKey.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw PushConfigurationError.invalidSDKCredentials }
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let host = components.host, Self.validAPIHost(host.lowercased()),
              components.port.map({ (1...65535).contains($0) }) ?? true,
              components.user == nil, components.password == nil, components.fragment == nil, components.query == nil,
              let authority = Self.authority(baseURL.absoluteString), authority.last != ":" else { throw PushConfigurationError.invalidAPIURL }
        let scheme = components.scheme?.lowercased()
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(normalizedHost)
        guard scheme == "https" || (debugBuild && scheme == "http" && loopback) else { throw PushConfigurationError.insecureAPIURL }
    }

    private static func authority(_ url: String) -> Substring? {
        guard let separator = url.range(of: "://") else { return nil }
        return url[separator.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
    }
    private static func validAPIHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            var address = in6_addr()
            return String(host.dropFirst().dropLast()).withCString { inet_pton(AF_INET6, $0, &address) } == 1
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4 && labels.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) {
            return labels.allSatisfy { $0.count <= 3 && (Int($0).map { $0 <= 255 } ?? false) }
        }
        if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
}

public enum PushConfigurationError: Error, Equatable, Sendable {
    case applicationIdentifierMismatch, insecureAPIURL, invalidAPIURL, invalidSDKCredentials
}
public enum PushInitializationStatus: String, Codable, Sendable { case uninitialized, ready, failed }
public enum PushAssociationStatus: String, Codable, Sendable { case anonymous, pending, identified }
/// `unavailable` means push is off for this configuration (`pushEnabled` is false).
public enum PushProviderStatus: String, Codable, Sendable { case unavailable, waitingForAPNs, fetching, ready, failed }
public enum PushSyncStatus: String, Codable, Sendable { case idle, syncing, synced, failed }
public enum PushAuthorizationStatus: String, Codable, Sendable {
    case notDetermined = "not_determined", authorized, denied, provisional, restricted
}
public enum PushDisplayCapability: String, Codable, Sendable {
    case enabled, appDisabled = "app_disabled", permissionDenied = "permission_denied", unknown
}

/// Error values never include provider/auth tokens or untrusted server messages.
public enum PushFailure: Error, Equatable, Sendable {
    case notInitialized, configurationChanged, storage, providerNotConfigured, waitingForAPNs
    case provider, permission, network, invalidResponse, invalidMetadata, invalidPreferences, cancelled
    /// The app in Cekat has no iOS bundle ID (`applicationIDNotRegistered`), or a different one than
    /// `applicationIdentifier` (`applicationIDMismatch`). Either way the SDK does nothing, event tracking included, until
    /// the bundle ID is fixed in Cekat; the next `initialize`, usually the next launch, then succeeds without an app update.
    case applicationIDNotRegistered, applicationIDMismatch
    case http(statusCode: Int, code: String?)
}

public struct PushState: Equatable, Sendable {
    public let appID: UUID?
    public let installationID: UUID?
    public let preferenceVersion: Int
    public let initialization: PushInitializationStatus
    public let association: PushAssociationStatus
    public let provider: PushProviderStatus
    public let synchronization: PushSyncStatus
    public let authorization: PushAuthorizationStatus
    public let displayCapability: PushDisplayCapability
    public let error: PushFailure?

    public init(appID: UUID? = nil, installationID: UUID? = nil, preferenceVersion: Int = 0,
                initialization: PushInitializationStatus = .uninitialized,
                association: PushAssociationStatus = .pending, provider: PushProviderStatus = .waitingForAPNs,
                synchronization: PushSyncStatus = .idle, authorization: PushAuthorizationStatus = .notDetermined,
                displayCapability: PushDisplayCapability = .unknown, error: PushFailure? = nil) {
        self.appID = appID
        self.installationID = installationID
        self.preferenceVersion = preferenceVersion
        self.initialization = initialization
        self.association = association
        self.provider = provider
        self.synchronization = synchronization
        self.authorization = authorization
        self.displayCapability = displayCapability
        self.error = error
    }
}

public struct NotificationOpen: Equatable, Sendable {
    public let payload: NotificationPayload
    /// Nil for the default tap. Custom actions never trigger automatic navigation.
    public let actionIdentifier: String?
    public init(payload: NotificationPayload, actionIdentifier: String? = nil) {
        self.payload = payload
        self.actionIdentifier = actionIdentifier
    }
}
public enum PermissionResult: Equatable, Sendable {
    case granted, denied, notRequired, failed(PushFailure)
}

/// The host owns all delegates, business login state, metadata selection and navigation.
public protocol PushClient: Sendable {
    func initialize(_ configuration: PushClientConfiguration) async throws -> PushState
    func identify(_ identity: PushIdentity) async -> PushState
    func identify(tokenProvider: any IdentityTokenProvider) async -> PushState
    func logout() async -> PushState
    func setPreferences(_ categories: [String: Bool]) async -> PushState
    func trackEvent(_ name: String, properties: [String: String]) async throws
    func trackPage(_ pageName: String) async throws
    func setAnalyticsEnabled(_ enabled: Bool) async throws
    func setAttributionEnabled(_ enabled: Bool) async throws
    func reportAction(metadata: [String: String]) async
    func state() async -> PushState
    func states() async -> AsyncStream<PushState>
    func notificationOpens() async -> AsyncStream<NotificationOpen>
    func requestNotificationPermission() async -> PermissionResult
    func refresh() async -> PushState
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> NotificationPayload?
    func handleNotificationResponse(_ userInfo: [AnyHashable: Any], actionIdentifier: String?) async -> NotificationOpen?
    func applicationDidRegisterForRemoteNotifications(deviceToken: Data) async
    func applicationDidFailToRegisterForRemoteNotifications(error: Error) async
    func messagingDidReceiveRegistrationToken(_ token: String?) async
    func notificationSettingsDidChange() async
}
