import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PushAuthorizationSnapshot: Sendable {
    var status: PushAuthorizationStatus
    var display: PushDisplayCapability
}

struct PushDeviceInfo: Sendable {
    var id: String?
    var manufacturer: String?
    var model: String?
    var type: String?
}
enum PushDeliveryProvider: String, Codable, Sendable { case fcm, apns }
enum PushAPNsEnvironment: String, Codable, Sendable { case sandbox, production }

enum AppleAdsCapture: Sendable {
    case token(String)
    case unavailable
    case error
    case transient
}

struct AppInstallAttribution: Codable, Sendable {
    let id: UUID
    var attempted: Bool
    var recaptures: Int? = nil
    var ownerInstallationID: UUID? = nil
    var ownerIdentityKey: String? = nil
    var dispatched: Bool? = nil
    var capturedAt: Date? = nil
}


protocol PushPlatform: Sendable {
    var applicationIdentifier: String { get }
    var applicationVersion: String { get }
    var osVersion: String { get }
    var debugBuild: Bool { get }
    func deviceInfo() async -> PushDeviceInfo
    func validateProvider(_ provider: PushDeliveryProvider) async throws
    func apnsEnvironment() async throws -> PushAPNsEnvironment
    func authorization() async -> PushAuthorizationSnapshot
    func requestPermission() async throws -> Bool
    func registerForRemoteNotifications() async
    func setAPNSToken(_ token: Data) async throws
    func fetchFCMToken() async throws -> String
    func appleAdsToken() async -> AppleAdsCapture
    func resetAutomaticPageTracking() async
    func startAutomaticPageTracking(_ client: CekatPushClient) async
}

extension PushPlatform {
    func appleAdsToken() async -> AppleAdsCapture { .unavailable }
    func resetAutomaticPageTracking() async {}
    func startAutomaticPageTracking(_ client: CekatPushClient) async {}
}

struct PushHTTPResponse: Sendable {
    let status: Int
    let data: Data
    let retryAfter: TimeInterval?
}

protocol PushHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> PushHTTPResponse
}

/// No redirects: even same-origin redirects must not reroute bearer credentials or token bodies.
final class URLSessionPushTransport: NSObject, PushHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    func send(_ request: URLRequest) async throws -> PushHTTPResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 75
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        #if canImport(FoundationNetworking)
        let (data, response) = try await session.data(for: request)
        guard data.count <= 65_536 else { throw PushFailure.invalidResponse }
        #else
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw PushFailure.invalidResponse }
            data.append(byte)
        }
        #endif
        guard let response = response as? HTTPURLResponse else { throw PushFailure.invalidResponse }
        return PushHTTPResponse(status: response.statusCode, data: data,
                                retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct PushDedupeEntry: Codable, Sendable {
    let key: String
    let expiresAt: Date
    let eventID: UUID
    let occurredAt: Date
    let type: String
    let metadata: [String: String]
    var delivered: Bool
}

/// The whole installation record is stored atomically in Keychain on iOS.
struct PushStoredInstallation: Codable, Sendable {
    var id: UUID
    var secret: String?
    var identityKey: String?
    var preferenceVersion: Int
    /// Set while a logout is replacing this installation, so an interrupted logout never resumes the
    /// old installation's push on its own. Optional for installations stored without it.
    var unregistered: Bool? = nil
}

struct PushStoredConfiguration: Codable, Equatable, Sendable {
    let baseURL: URL
    let appKey: String
    let applicationIdentifier: String
    let disableTrackDeviceInfo: Bool
    var analyticsEnabled: Bool
    var attributionEnabled: Bool
    var consentDirty: Bool

    private enum CodingKeys: String, CodingKey {
        case baseURL, appKey, applicationIdentifier, disableTrackDeviceInfo, analyticsEnabled, attributionEnabled, consentDirty
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try values.decode(URL.self, forKey: .baseURL)
        appKey = try values.decode(String.self, forKey: .appKey)
        applicationIdentifier = try values.decode(String.self, forKey: .applicationIdentifier)
        disableTrackDeviceInfo = try values.decodeIfPresent(Bool.self, forKey: .disableTrackDeviceInfo) ?? false
        analyticsEnabled = try values.decodeIfPresent(Bool.self, forKey: .analyticsEnabled) ?? true
        attributionEnabled = try values.decodeIfPresent(Bool.self, forKey: .attributionEnabled) ?? true
        consentDirty = try values.decodeIfPresent(Bool.self, forKey: .consentDirty) ?? false
    }
    init(_ configuration: PushClientConfiguration) {
        baseURL = configuration.baseURL
        appKey = configuration.appKey
        applicationIdentifier = configuration.applicationIdentifier
        disableTrackDeviceInfo = configuration.disableTrackDeviceInfo
        analyticsEnabled = configuration.analyticsEnabled
        attributionEnabled = configuration.attributionEnabled
        consentDirty = false
    }

    func matchesInstallation(_ other: PushStoredConfiguration) -> Bool {
        baseURL == other.baseURL && appKey == other.appKey && applicationIdentifier == other.applicationIdentifier
    }
}

protocol PushSafeStorage: Sendable {
    func loadInstallation() throws -> PushStoredInstallation
    func saveInstallation(_ installation: PushStoredInstallation) throws
    func loadConfiguration() throws -> PushStoredConfiguration?
    func saveConfiguration(_ configuration: PushStoredConfiguration) throws
    func loadDedupe() throws -> [PushDedupeEntry]
    func saveDedupe(_ entries: [PushDedupeEntry]) throws
    func loadAttribution() throws -> AppInstallAttribution?
    func saveAttribution(_ value: AppInstallAttribution) throws
}


struct PushRuntimeEnvironment: Sendable {
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void
    static let live = PushRuntimeEnvironment(now: { Date() }, sleep: { seconds in
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    })
}

struct PushEnvelope<T: Decodable>: Decodable {
    let success: Bool
    let data: T
}

struct PushAppConfiguration: Decodable {
    let app_id: UUID
    let ios_bundle_id: String?
    let sdk_key_version: Int
    let ios_delivery: PushDeliveryProvider

    private enum CodingKeys: String, CodingKey { case app_id, ios_bundle_id, sdk_key_version, ios_delivery }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        app_id = try values.decode(UUID.self, forKey: .app_id)
        ios_bundle_id = try values.decodeIfPresent(String.self, forKey: .ios_bundle_id)
        sdk_key_version = try values.decode(Int.self, forKey: .sdk_key_version)
        // Only an absent field gets the legacy FCM default; malformed or unknown values fail closed.
        ios_delivery = values.contains(.ios_delivery) ? try values.decode(PushDeliveryProvider.self, forKey: .ios_delivery) : .fcm
    }
}

struct PushSessionResponse: Decodable {
    let state: String
    let installation_id: UUID
    let installation_secret: String?
    let installation_session: String
    let expires_in_seconds: Int
}

struct PushPreferenceResponse: Decodable { let version: Int }
struct PushEventResponse: Decodable { let state: String }
struct PushRefreshResponse: Decodable { let client_installation_id: UUID }
struct PushServerErrorEnvelope: Decodable {
    let success: Bool
    let error: String
    let data: ErrorData
    struct ErrorData: Decodable { let code: String }
}

struct PushDevice: Encodable, Equatable {
    let platform = "ios"
    let provider: PushDeliveryProvider
    let apns_environment: PushAPNsEnvironment?
    let token: String
    let application_version: String
    let sdk_version = CekatSDKVersion.current
    let os_version: String
    let locale: String
    let timezone: String
    let os_authorization: String
    let display_capability: String
    let device_id: String?
    let device_manufacturer: String?
    let device_model: String?
    let device_type: String?
}

/// Body for POST /installations and /installations/{id}/identity. `push` is omitted (nil) when the
/// device has no token yet; the server then creates or renews the installation without touching push.
struct InstallationRequest: Encodable {
    let installation_id: UUID
    let push: PushDevice?
    let analytics_enabled: Bool
    let identity: PushIdentity?
    let identity_token: String?
}

struct AnalyticsConsentRequest: Encodable { let analytics_enabled: Bool }

struct AnalyticsActivity: Encodable, Sendable {
    let event_id: UUID
    let event_name: String
    let occurred_at: String
    let client_installation_id: UUID
    let device_id: String?
    let page_name: String?
    let properties: [String: String]

    private enum CodingKeys: String, CodingKey {
        case event_id, event_name, occurred_at, client_installation_id, device_id, page_name, properties
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(event_id, forKey: .event_id)
        try values.encode(event_name, forKey: .event_name)
        try values.encode(occurred_at, forKey: .occurred_at)
        try values.encode(client_installation_id, forKey: .client_installation_id)
        if let device_id { try values.encode(device_id, forKey: .device_id) }
        else { try values.encodeNil(forKey: .device_id) }
        try values.encodeIfPresent(page_name, forKey: .page_name)
        try values.encode(properties, forKey: .properties)
    }
}

struct AnalyticsAttribution: Encodable, Sendable {
    let event_id: UUID
    let app_install_id: UUID
    let source_type = "apple_ads"
    let captured_at: String
    let payload: [String: String]
    /// Set when the capture is sent, from the same device ID activity sends, so Track derives the same
    /// visitor for attribution as for every other event. Omitted when device info collection is disabled.
    var device_id: String? = nil
}

struct PushPreferencesRequest: Encodable { let version: Int; let categories: [String: Bool] }
struct PushLifecycleEvent: Encodable {
    let event_id: UUID
    let type: String
    let occurred_at: String
    let metadata: [String: String]
}

extension Date {
    var pushTimestamp: String { ISO8601DateFormatter().string(from: self) }
    static func pushTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}
