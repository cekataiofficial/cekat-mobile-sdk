import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CekatMobile
#if os(iOS)
import UIKit
#endif

private let appID = UUID(uuidString: "c2525141-0000-4000-8000-000000000001")!
private let jane = PushIdentity(displayName: "Jane", email: "jane@example.com")
private let john = PushIdentity(displayName: "John", phone: "+628123456789")
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}
private actor TestIdentityToken: IdentityTokenProvider {
    nonisolated let identityIdentifier: String
    private var invalidations = 0
    init(_ identifier: String) { identityIdentifier = identifier }
    func identityToken() -> String { invalidations == 0 ? "expired-business-jwt" : "fresh-business-jwt" }
    func invalidateIdentityToken() { invalidations += 1 }
    func count() -> Int { invalidations }
}
private final class MutableIdentityToken: IdentityTokenProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var identifier = "jane"
    var identityIdentifier: String { lock.lock(); defer { lock.unlock() }; return identifier }
    func changeIdentity(to identifier: String) { lock.lock(); defer { lock.unlock() }; self.identifier = identifier }
    func identityToken() async throws -> String { "business-jwt" }
    func invalidateIdentityToken() async {}
}
private actor TestPushPlatform: PushPlatform {
    nonisolated let applicationIdentifier = "dev.test"
    nonisolated let applicationVersion = "1.2.3"
    nonisolated let osVersion = "test"
    nonisolated let debugBuild = true
    var snapshot = PushAuthorizationSnapshot(status: .notDetermined, display: .unknown)
    var token = "fcm-test-token"
    var fetches = 0
    var registrations = 0
    var prompts = 0
    var validationFailure: PushFailure?
    var fcmUnavailable = false
    var signedEnvironment: PushAPNsEnvironment? = .sandbox
    var mappedTokens: [Data] = []
    var validatedProviders: [PushDeliveryProvider] = []
    var info = PushDeviceInfo(id: "vendor-id", manufacturer: "Apple", model: "iPhone17,1", type: "phone")
    #if os(iOS)
    private var observeUIKit = false
    func enableUIKitTracking() { observeUIKit = true }
    func startAutomaticPageTracking(_ client: CekatPushClient) async {
        if observeUIKit { await CekatAutomaticPageTracking.install(client) }
    }
    func resetAutomaticPageTracking() async {
        if observeUIKit { await CekatAutomaticPageTracking.resetVisibility() }
    }
    #endif
    var infoReads = 0
    private var validations = 0
    private var validationWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?
    private var holdAttribution = false
    private var attributionWaiter: CheckedContinuation<AppleAdsCapture, Never>?
    private var attributionStarted: CheckedContinuation<Void, Never>?
    func holdAppleCapture() { holdAttribution = true }
    func appleAdsToken() async -> AppleAdsCapture {
        guard holdAttribution else { return .unavailable }
        return await withCheckedContinuation { continuation in
            attributionWaiter = continuation
            attributionStarted?.resume()
            attributionStarted = nil
        }
    }
    func waitForAppleCapture() async {
        if attributionWaiter != nil { return }
        await withCheckedContinuation { attributionStarted = $0 }
    }
    func releaseAppleCapture() {
        attributionWaiter?.resume(returning: .token("dG9rZW4="))
        attributionWaiter = nil
    }
    func validateProvider(_ provider: PushDeliveryProvider) throws {
        validations += 1
        validatedProviders.append(provider)
        if let waiter = validationWaiter, validations >= waiter.count { waiter.continuation.resume(); validationWaiter = nil }
        if let validationFailure { throw validationFailure }
        if provider == .fcm && fcmUnavailable { throw PushFailure.providerNotConfigured }
    }
    func apnsEnvironment() throws -> PushAPNsEnvironment {
        guard let signedEnvironment else { throw PushFailure.providerNotConfigured }
        return signedEnvironment
    }
    func setEnvironment(_ environment: PushAPNsEnvironment?) { signedEnvironment = environment }
    func setFCMUnavailable(_ unavailable: Bool) { fcmUnavailable = unavailable }
    func mappings() -> [Data] { mappedTokens }
    func providers() -> [PushDeliveryProvider] { validatedProviders }
    func setFCMToken(_ value: String) { token = value }
    func deviceInfo() -> PushDeviceInfo { infoReads += 1; return info }
    func setDeviceInfo(_ value: PushDeviceInfo) { info = value }
    func deviceInfoReads() -> Int { infoReads }
    func authorization() -> PushAuthorizationSnapshot { snapshot }
    func requestPermission() -> Bool { prompts += 1; snapshot = .init(status: .authorized, display: .enabled); return true }
    func registerForRemoteNotifications() { registrations += 1 }
    func setAPNSToken(_ token: Data) { mappedTokens.append(token) }
    func fetchFCMToken() -> String { fetches += 1; return token }
    func counts() -> (Int, Int, Int) { (fetches, registrations, prompts) }
    func validationCount() -> Int { validations }
    func waitForValidation(_ count: Int) async {
        if validations >= count { return }
        await withCheckedContinuation { validationWaiter = (count, $0) }
    }
    func failValidation(_ failure: PushFailure?) { validationFailure = failure }
}
private final class TestPushStorage: PushSafeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var config: PushStoredConfiguration?
    private var entries: [PushDedupeEntry] = []
    private var installation = PushStoredInstallation(id: UUID(), secret: nil, identityKey: nil, preferenceVersion: 0)
    private var attribution: AppInstallAttribution?
    private var installationSaveFails = false
    func failInstallationSaves(_ fail: Bool) { lock.lock(); defer { lock.unlock() }; installationSaveFails = fail }
    func loadInstallation() -> PushStoredInstallation { lock.lock(); defer { lock.unlock() }; return installation }
    func saveInstallation(_ installation: PushStoredInstallation) throws {
        lock.lock(); defer { lock.unlock() }
        if installationSaveFails { throw PushFailure.storage }
        self.installation = installation
    }
    func loadConfiguration() -> PushStoredConfiguration? { lock.lock(); defer { lock.unlock() }; return config }
    func saveConfiguration(_ configuration: PushStoredConfiguration) { lock.lock(); defer { lock.unlock() }; config = configuration }
    func loadDedupe() -> [PushDedupeEntry] { lock.lock(); defer { lock.unlock() }; return entries }
    func saveDedupe(_ entries: [PushDedupeEntry]) { lock.lock(); defer { lock.unlock() }; self.entries = entries }
    func loadAttribution() -> AppInstallAttribution? { lock.lock(); defer { lock.unlock() }; return attribution }
    func saveAttribution(_ value: AppInstallAttribution) { lock.lock(); defer { lock.unlock() }; attribution = value }
}
private actor TestPushTransport: PushHTTPTransport {
    private var requests: [URLRequest] = []
    private var failures: [String: [Int]] = [:]
    private var delivery: String?
    private var nullDelivery = false
    private var failureCodes: [String: String] = [:]
    private var blockSuffix: String?
    private var pending: (request: URLRequest, continuation: CheckedContinuation<PushHTTPResponse, any Error>)?
    private var started: CheckedContinuation<Void, Never>?
    private var sessionNumber = 0
    private var registeredTokens: [String: String] = [:]
    private var preferenceSnapshots: [Int] = []
    private var snapshotPreference: (@Sendable () -> Int)?
    func send(_ request: URLRequest) async throws -> PushHTTPResponse {
        requests.append(request)
        if request.url!.path.hasSuffix("preferences"), let snapshotPreference {
            preferenceSnapshots.append(snapshotPreference())
        }
        if let blockSuffix, request.url!.path.hasSuffix(blockSuffix) {
            self.blockSuffix = nil
            return try await withCheckedThrowingContinuation {
                pending = (request, $0)
                started?.resume(); started = nil
            }
        }
        return response(request)
    }
    private func response(_ request: URLRequest) -> PushHTTPResponse {
        let path = request.url!.path
        for suffix in failures.keys.sorted() where path.hasSuffix(suffix) {
            if var statuses = failures[suffix], !statuses.isEmpty {
                let status = statuses.removeFirst(); failures[suffix] = statuses
                if status >= 400 { return Self.json(status, ["code": failureCodes[suffix] ?? "invalid_request"], success: false) }
            }
        }
        if request.httpMethod == "GET" {
            var data: [String: Any] = ["app_id": appID.uuidString, "ios_bundle_id": "dev.test", "sdk_key_version": 1]
            if nullDelivery { data["ios_delivery"] = NSNull() }
            else if let delivery { data["ios_delivery"] = delivery }
            return Self.json(200, data)
        }
        if request.httpMethod == "DELETE" {
            registeredTokens.removeValue(forKey: path.split(separator: "/").last!.description.lowercased())
            return .init(status: 204, data: Data(), retryAfter: nil)
        }
        if path.hasSuffix("/consent") { return .init(status: 204, data: Data(), retryAfter: nil) }
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        if request.httpMethod == "POST", path.hasSuffix("installations") || path.hasSuffix("identity") {
            if let push = body["push"] as? [String: Any] {
                registeredTokens[(body["installation_id"] as! String).lowercased()] = push["token"] as? String
            }
            sessionNumber += 1
            var data: [String: Any] = ["state": "registered", "installation_id": body["installation_id"]!,
                                      "installation_session": "installation-session-\(sessionNumber)", "expires_in_seconds": 900]
            let fresh = request.value(forHTTPHeaderField: "X-Cekat-Installation-Secret") == nil
            if fresh { data["installation_secret"] = String(repeating: "a", count: 64) }
            return Self.json(fresh || path.hasSuffix("identity") ? 201 : 200, data)
        }
        if path.hasSuffix("attributions") { return Self.json(202, ["state": "recorded", "status": "unavailable"]) }
        if path.hasSuffix("preferences") { return Self.json(200, ["version": body["version"]!]) }
        if path.hasSuffix("events") { return Self.json(202, ["state": "recorded"]) }
        registeredTokens[path.split(separator: "/").last!.description.lowercased()] = body["token"] as? String
        return Self.json(200, ["client_installation_id": path.split(separator: "/").last!.description])
    }
    private static func json(_ status: Int, _ data: [String: Any], success: Bool = true) -> PushHTTPResponse {
        var envelope: [String: Any] = ["success": success, "data": data]
        if !success { envelope["error"] = "Untrusted server message" }
        return .init(status: status, data: try! JSONSerialization.data(withJSONObject: envelope), retryAfter: nil)
    }
    func recorded() -> [URLRequest] { requests }
    func observePreferenceVersions(_ snapshot: @escaping @Sendable () -> Int) { snapshotPreference = snapshot }
    func recordedPreferenceSnapshots() -> [Int] { preferenceSnapshots }
    func registeredToken(for installation: UUID) -> String? { registeredTokens[installation.uuidString.lowercased()] }
    func setDelivery(_ value: String?) { delivery = value; nullDelivery = false }
    func setNullDelivery() { delivery = nil; nullDelivery = true }
    func fail(_ suffix: String, statuses: [Int], code: String = "invalid_request") { failures[suffix] = statuses; failureCodes[suffix] = code }
    func block(_ suffix: String) { blockSuffix = suffix }
    func waitForRequest() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func release() {
        if let pending { pending.continuation.resume(returning: response(pending.request)) }
        pending = nil
    }
}
private struct RuntimeFixture {
    let platform: TestPushPlatform
    let transport: TestPushTransport
    let storage: TestPushStorage
    let clock: TestClock
    let client: CekatPushClient
    init(storage: TestPushStorage = TestPushStorage(), transport: TestPushTransport = TestPushTransport(), clock: TestClock = TestClock(),
         platform: TestPushPlatform = TestPushPlatform(),
         metadata: @escaping @Sendable (NotificationPayload) -> [String: String] = { payload in payload.data["order_number"].map { ["order_number": $0] } ?? [:] }) {
        self.storage = storage; self.transport = transport; self.clock = clock
        self.platform = platform
        client = CekatPushClient(platform: platform, transport: transport, storage: storage,
                                environment: .init(now: { clock.now() }, sleep: { _ in try Task.checkCancellation() }), eventMetadata: metadata)
    }
    func initialize(_ base: String = "https://api.example.com") async throws {
        _ = try await client.initialize(.init(baseURL: URL(string: base)!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", analyticsEnabled: false, attributionEnabled: false))
    }
    func enroll() async throws {
        try await initialize()
        await client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
    }
}
private func notificationData(id: String? = "provider-message-1") -> [String: String] {
    var data = ["category": "custom.orders", "order_number": "ORD-42", "body": "business-data", "deep_link": "mailto:support@example.com"]
    if let id { data["gcm.message_id"] = id }
    return data
}
private func waitForRequest(_ suffix: String, transport: TestPushTransport) async throws -> [String: Any] {
    for _ in 0..<100 {
        if let request = await transport.recorded().first(where: { $0.url?.path.hasSuffix(suffix) == true }) { return try body(request) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    return try body(try #require(await transport.recorded().first { $0.url?.path.hasSuffix(suffix) == true }))
}
private func body(_ request: URLRequest) throws -> [String: Any] {
    let data = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

#if os(iOS)
@MainActor private final class NavigationTestPage: UIViewController {
    let route: String
    init(_ route: String) { self.route = route; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }
}

@MainActor private func waitForActivity(_ count: Int, transport: TestPushTransport) async throws -> [[String: Any]] {
    for _ in 0..<100 {
        let requests = await transport.recorded().filter { $0.url?.path.hasSuffix("/activity-events") == true }
        if requests.count >= count { return try requests.map(body) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    return try await transport.recorded().filter { $0.url?.path.hasSuffix("/activity-events") == true }.map(body)
}
#endif

struct CekatPushClientTests {
    #if os(iOS)
    @MainActor @Test(.enabled("Requires a foreground UIWindowScene in an iOS app host") {
        await MainActor.run {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .contains { $0.activationState == .foregroundActive }
        }
    }) func automaticUIKitNavigationRespectsSuppressionAndConsent() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })

        let fixture = RuntimeFixture()
        await fixture.platform.enableUIKitTracking()
        let previousFilter = CekatAutomaticPageTracking.pageName
        CekatAutomaticPageTracking.pageName = { ($0 as? NavigationTestPage)?.route }
        let root = NavigationTestPage("home")
        let navigation = UINavigationController(rootViewController: root)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            CekatAutomaticPageTracking.pageName = previousFilter
            CekatAutomaticPageTracking.resetVisibility()
        }

        _ = try await fixture.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false))
        let initial = try await waitForActivity(1, transport: fixture.transport)
        #expect(initial.count == 1)
        #expect(initial.first?["event_name"] as? String == "mobile_page_view")
        #expect(initial.first?["page_name"] as? String == "home")

        navigation.pushViewController(NavigationTestPage("details"), animated: false)
        let afterPush = try await waitForActivity(2, transport: fixture.transport)
        #expect(afterPush.map { $0["page_name"] as? String } == ["home", "details"])

        await fixture.client.setFrameworkNavigationActive(active: true)
        let framework = NavigationTestPage("framework")
        navigation.pushViewController(framework, animated: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(try await waitForActivity(2, transport: fixture.transport).count == 2)
        await fixture.client.setFrameworkNavigationActive(active: false)
        let overlay = NavigationTestPage("overlay")
        CekatAutomaticPageTracking.pageName = { controller in
            guard let page = controller as? NavigationTestPage, page !== overlay else { return nil }
            return page.route
        }
        navigation.pushViewController(overlay, animated: false)
        _ = navigation.popViewController(animated: false)
        let afterSuppression = try await waitForActivity(3, transport: fixture.transport)
        #expect(afterSuppression.last?["page_name"] as? String == "framework")

        try await fixture.client.setAnalyticsEnabled(false)
        let disabled = NavigationTestPage("disabled")
        navigation.pushViewController(disabled, animated: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(try await waitForActivity(3, transport: fixture.transport).count == 3)
        try await fixture.client.setAnalyticsEnabled(true)
        let secondOverlay = NavigationTestPage("second_overlay")
        CekatAutomaticPageTracking.pageName = { controller in
            guard let page = controller as? NavigationTestPage, page !== secondOverlay else { return nil }
            return page.route
        }
        navigation.pushViewController(secondOverlay, animated: false)
        _ = navigation.popViewController(animated: false)
        let afterConsent = try await waitForActivity(4, transport: fixture.transport)
        #expect(afterConsent.map { $0["page_name"] as? String } == ["home", "details", "framework", "disabled"])
    }
    #endif

    @Test func firstIdentityPreservesPendingAttributionButLaterAccountAbandonsIt() async throws {
        let f = RuntimeFixture()
        await f.platform.holdAppleCapture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test"))
        await f.platform.waitForAppleCapture()
        _ = await f.client.identify(jane)
        let promoted = try #require(f.storage.loadAttribution())
        #expect(!promoted.attempted)
        #expect(promoted.ownerIdentityKey == f.storage.loadInstallation().identityKey)
        _ = await f.client.identify(john)
        #expect(f.storage.loadAttribution()?.attempted == true)
        await f.platform.releaseAppleCapture()
        _ = await f.client.refresh()
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("attributions") })
    }

    @Test func attributionSendsTheSameDeviceIdAsActivity() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test"))
        try await f.client.trackEvent("purchase", properties: [:])
        let attribution = try await waitForRequest("attributions", transport: f.transport)
        #expect(attribution["device_id"] as? String == "vendor-id")
        var activity: [[String: Any]] = []
        for _ in 0..<100 {
            activity = try await f.transport.recorded().filter { $0.url!.path.hasSuffix("activity-events") }.map(body)
            if !activity.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(activity.first?["device_id"] as? String == "vendor-id")
    }

    @Test func attributionOmitsDeviceIdWhenDeviceInfoIsDisabled() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", disableTrackDeviceInfo: true))
        let attribution = try await waitForRequest("attributions", transport: f.transport)
        #expect(attribution["device_id"] == nil)
        #expect(await f.platform.deviceInfoReads() == 0)
    }

    @Test func attributionDisableAbandonsPendingCaptureAcrossRestart() async throws {
        let f = RuntimeFixture()
        await f.platform.holdAppleCapture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test"))
        await f.platform.waitForAppleCapture()
        try await f.client.setAttributionEnabled(false)
        #expect(f.storage.loadAttribution()?.attempted == true)
        await f.platform.releaseAppleCapture()
        try await f.client.setAttributionEnabled(true)
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("attributions") })
    }

    @Test func dispatchedAttributionCannotMoveAccountsAfterRestart() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false))
        let id = f.storage.loadInstallation().id
        var installation = f.storage.loadInstallation()
        installation.identityKey = "asserted/jane@example.com/"
        try f.storage.saveInstallation(installation)
        f.storage.saveAttribution(AppInstallAttribution(id: UUID(), attempted: false, ownerInstallationID: id,
            ownerIdentityKey: "asserted/jane@example.com/", dispatched: true, capturedAt: f.clock.now()))
        let restarted = RuntimeFixture(storage: f.storage, clock: f.clock)
        _ = try await restarted.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false))
        _ = await restarted.client.identify(john)
        #expect(f.storage.loadAttribution()?.attempted == true)
    }

    @Test func analyticsEnrollsWithoutPushAndValidatesEvents() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test",
            disableTrackDeviceInfo: true, attributionEnabled: false))
        try await f.client.trackEvent("checkout_started", properties: ["step": "shipping"])
        try await f.client.trackPage("Checkout")
        try await f.client.setAnalyticsEnabled(false)
        #expect(await f.platform.deviceInfoReads() == 0)
        do { try await f.client.trackEvent("mobile_page_view"); Issue.record("reserved event accepted") }
        catch { #expect(error as? PushFailure == .invalidMetadata) }
        do { try await f.client.trackEvent("bad name"); Issue.record("invalid event accepted") }
        catch { #expect(error as? PushFailure == .invalidMetadata) }
        do { try await f.client.trackPage(" "); Issue.record("blank page accepted") }
        catch { #expect(error as? PushFailure == .invalidMetadata) }
    }
    @Test func disabledControlsSurviveBootstrapRestart() async throws {
        let storage = TestPushStorage()
        let first = RuntimeFixture(storage: storage)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
            sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        _ = try await first.client.initialize(config)
        try await first.client.setAnalyticsEnabled(false)
        try await first.client.setAttributionEnabled(false)
        let resumed = RuntimeFixture(storage: storage)
        _ = try await resumed.client.initializeFromBootstrap(config)
        try await resumed.client.trackEvent("test.event", properties: ["order number": ""])
        #expect(await resumed.platform.deviceInfoReads() == 0)
        #expect(storage.loadConfiguration()?.analyticsEnabled == false)
        #expect(storage.loadConfiguration()?.attributionEnabled == false)
    }
    @Test func failedConsentRevocationRemainsPendingAcrossRestart() async throws {
        let storage = TestPushStorage(), transport = TestPushTransport()
        let first = RuntimeFixture(storage: storage, transport: transport)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
            sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false)
        _ = try await first.client.initialize(config)
        // Both the background flush's write and the toggle's own write (queued after it) must fail.
        await transport.fail("consent", statuses: Array(repeating: 503, count: 6))
        do { try await first.client.setAnalyticsEnabled(false); Issue.record("revocation should fail") } catch {}
        #expect(storage.loadConfiguration()?.analyticsEnabled == false)
        #expect(storage.loadConfiguration()?.consentDirty == true)
        let resumed = RuntimeFixture(storage: storage, transport: transport)
        _ = try await resumed.client.initializeFromBootstrap(config)
        _ = await resumed.client.refresh()
        try await resumed.client.trackPage("home")
        #expect(await resumed.platform.deviceInfoReads() == 0)
    }

    @Test func trackingOnlyNeedsNoProviderAndIgnoresTokens() async throws {
        let f = RuntimeFixture()
        // The server still reports a delivery provider, but neither Firebase nor an APNs environment exists.
        await f.transport.setDelivery("fcm")
        await f.platform.setFCMUnavailable(true)
        await f.platform.setEnvironment(nil)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
            sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false,
            automaticPageTrackingEnabled: false, pushEnabled: false)
        let state = try await f.client.initialize(config)
        #expect(state.initialization == .ready)
        #expect(state.association == .anonymous)
        #expect(state.synchronization == .synced)
        #expect(state.provider == .unavailable)
        #expect(state.error == nil)
        try await f.client.trackEvent("checkout_started")
        _ = try await waitForRequest("activity-events", transport: f.transport)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        let identified = await f.client.identify(jane)
        #expect(identified.association == .identified)
        #expect(identified.provider == .unavailable)
        #expect(identified.error == nil)
        #expect(await f.platform.counts().1 == 0)
        #expect(await f.client.handleRemoteNotification(notificationData()) != nil)
        let requests = await f.transport.recorded()
        #expect(requests.contains { $0.url!.path.hasSuffix("/identity") })
        #expect(!requests.contains { $0.httpMethod == "PUT" && !$0.url!.path.hasSuffix("consent") })
        #expect(!requests.contains { $0.url!.path.contains("/events") })
        #expect(try requests.filter { $0.httpBody != nil }.allSatisfy { try body($0)["push"] == nil })
    }
    @Test func enablingPushLaterEnrollsTheSameTrackingInstallation() async throws {
        let tracking = RuntimeFixture()
        let base = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
            sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false, pushEnabled: false)
        _ = try await tracking.client.initialize(base)
        try await tracking.client.trackEvent("checkout_started")
        _ = try await waitForRequest("activity-events", transport: tracking.transport)
        let id = tracking.storage.loadInstallation().id
        // The next app version turns push on; the same installation and secret are promoted in place.
        let upgraded = RuntimeFixture(storage: tracking.storage, transport: tracking.transport)
        _ = try await upgraded.client.initialize(.init(baseURL: base.baseURL, appKey: base.appKey, sdkKey: base.sdkKey,
            applicationIdentifier: base.applicationIdentifier, attributionEnabled: false))
        await upgraded.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(upgraded.storage.loadInstallation().id == id)
        #expect(await upgraded.client.state().synchronization == .synced)
        #expect(await upgraded.client.state().provider == .ready)
        #expect(await upgraded.transport.registeredToken(for: id) == "fcm-test-token")
        #expect(!(await upgraded.transport.recorded()).contains { $0.httpMethod == "DELETE" })
    }

    @Test func unregisteredBootstrapIsReadyWhileServerIsUnreachable() async throws {
        let f = RuntimeFixture()
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
            sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false)
        _ = try await f.client.initialize(config)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        _ = await f.client.unregister()
        let resumed = RuntimeFixture(storage: f.storage)
        await resumed.transport.fail("config", statuses: Array(repeating: 503, count: 9))
        let state = try await resumed.client.initializeFromBootstrap(config)
        #expect(state.initialization == .ready)
        #expect(state.association == .unregistered)
        #expect(state.error == nil)
    }

    @Test func identifiedRelaunchWaitsForIdentifyInsteadOfFailing() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.identify(jane)
        let restarted = RuntimeFixture(storage: f.storage)
        try await restarted.enroll()
        let waiting = await restarted.client.state()
        #expect(waiting.association == .pending)
        #expect(waiting.synchronization == .idle)
        #expect(waiting.error == nil)
        // The server refuses anonymous renewal of an identified installation, so none is attempted.
        #expect(await restarted.transport.recorded().allSatisfy { !($0.httpMethod == "POST" && $0.url!.path.hasSuffix("installations")) })
        let resumed = await restarted.client.identify(jane)
        #expect(resumed.association == .identified)
        #expect(resumed.synchronization == .synced)
    }

    @Test func consentWritesNeverOverlapSoTheNewestWins() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false))
        await f.transport.block("consent")
        let enabling = Task { try? await f.client.setAnalyticsEnabled(true) }
        await f.transport.waitForRequest()
        let disabling = Task { try? await f.client.setAnalyticsEnabled(false) }
        for _ in 0..<50 { await Task.yield() }
        let consents = { await f.transport.recorded().filter { $0.url!.path.hasSuffix("consent") } }
        #expect(await consents().count == 1)
        await f.transport.release()
        _ = await enabling.value; _ = await disabling.value
        let sent = try await consents().map { try body($0)["analytics_enabled"] as? Bool }
        #expect(sent.last == false)
        #expect(f.storage.loadConfiguration()?.consentDirty == false)
    }

    @Test func analyticsInstallationPromotesToPushAfterTokenArrives() async throws {
        let f = RuntimeFixture()
        _ = try await f.client.initialize(.init(baseURL: URL(string: "https://api.example.com")!,
            appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", attributionEnabled: false))
        try await f.client.setAnalyticsEnabled(true)
        let id = f.storage.loadInstallation().id
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        let requests = await f.transport.recorded()
        #expect(requests.contains { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/installations") })
        #expect(!requests.contains { $0.url!.path.contains("/analytics/") })
        #expect(requests.contains { $0.httpMethod == "PUT" && $0.url!.path.hasSuffix("installations/\(id.uuidString.lowercased())") })
        #expect(await f.transport.registeredToken(for: id) == "fcm-test-token")
    }

    @Test func logoutRotatesEvenIfInstallationRevocationFails() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let old = f.storage.loadInstallation().id
        await f.transport.fail(old.uuidString.lowercased(), statuses: [503, 503, 503])
        _ = await f.client.logout()
        let requests = await f.transport.recorded()
        #expect(requests.contains { $0.httpMethod == "DELETE" && $0.url!.query == "scope=installation" })
        #expect(f.storage.loadInstallation().id != old)
    }

    @Test func logoutBeforeIdentifyOnIdentifiedRelaunchRotatesAndHandsTheTokenToTheNewInstallation() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.identify(jane)
        let restarted = RuntimeFixture(storage: f.storage)
        try await restarted.enroll()
        let old = f.storage.loadInstallation().id
        let state = await restarted.client.logout()
        let fresh = f.storage.loadInstallation().id
        // Revocation needs a bearer, which an identified installation only gets from identify().
        #expect(await restarted.transport.recorded().allSatisfy { $0.httpMethod != "DELETE" })
        #expect(fresh != old)
        #expect(state.error == .http(statusCode: 409, code: "installation_identified"))
        #expect(await restarted.transport.registeredToken(for: fresh) == "fcm-test-token")
    }

    @Test func logoutRevokesOnceAndReRegistersWithKnownTokenInOneRequest() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let old = f.storage.loadInstallation().id
        _ = await f.client.logout()
        let fresh = f.storage.loadInstallation().id
        let requests = await f.transport.recorded()
        let deletes = requests.filter { $0.httpMethod == "DELETE" }
        #expect(deletes.count == 1)
        #expect(deletes.first?.url?.path.hasSuffix("installations/\(old.uuidString.lowercased())") == true)
        #expect(deletes.first?.url?.query == "scope=installation")
        #expect(fresh != old)
        #expect(await f.transport.registeredToken(for: fresh) == "fcm-test-token")
        #expect(!requests.contains { $0.httpMethod == "PUT" && $0.url!.path.hasSuffix("installations/\(fresh.uuidString.lowercased())") })
    }



    @Test(arguments: ["https://api.example.com", "https://api.example.com/v1", "https://api.example.com/api"])
    func anonymousInitializationUsesConfigurationAndSecretRegistration(_ base: String) async throws {
        let f = RuntimeFixture(); try await f.initialize(base)
        #expect(await f.client.state().provider == .waitingForAPNs)
        #expect(await f.platform.counts().2 == 0)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        let state = await f.client.state()
        #expect(state.association == .anonymous); #expect(state.appID == appID)
        let requests = await f.transport.recorded()
        let prefix = base.hasSuffix("/api") ? "/api" : ""
        #expect(requests[0].url?.path == "\(prefix)/v1/sdk/apps/app_test/config")
        let request = try #require(requests.last)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "\(prefix)/v1/sdk/apps/app_test/installations")
        #expect(request.value(forHTTPHeaderField: "X-Cekat-SDK-Key") == "sdk_v1_test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Cekat-Installation-Secret") == nil)
        let json = try body(request)
        #expect(Set(json.keys) == ["installation_id", "push", "analytics_enabled"])
        let push = try #require(json["push"] as? [String: Any])
        #expect(push["device_id"] as? String == "vendor-id")
        #expect(push["device_manufacturer"] as? String == "Apple")
        #expect(push["device_model"] as? String == "iPhone17,1")
        #expect(push["device_type"] as? String == "phone")
        #expect(push["token"] as? String == "fcm-test-token")
        #expect(push["provider"] as? String == "fcm")
        #expect(push["apns_environment"] == nil)
        #expect(f.storage.loadInstallation().secret == String(repeating: "a", count: 64))
    }
    @Test(arguments: [PushAPNsEnvironment.sandbox, .production])
    func backendSelectsAPNsForRegistrationIdentityAndRefresh(_ environment: PushAPNsEnvironment) async throws {
        let f = RuntimeFixture()
        await f.transport.setDelivery("apns")
        await f.platform.setFCMUnavailable(true)
        await f.platform.setEnvironment(environment)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0x00, 0x01, 0xab, 0xff]))
        try await f.initialize()
        #expect(await f.client.state().synchronization == .synced)
        #expect(await f.client.state().association == .anonymous)
        _ = await f.client.identify(jane)
        _ = await f.client.refresh()
        let requests = await f.transport.recorded().filter { $0.httpMethod == "POST" || $0.httpMethod == "PUT" }
        #expect(requests.count == 3)
        for request in requests {
            let json = try body(request)
            let push: [String: Any]
            if request.httpMethod == "PUT" { push = json }
            else { push = try #require(json["push"] as? [String: Any]) }
            #expect(push["provider"] as? String == "apns")
            #expect(push["apns_environment"] as? String == environment.rawValue)
            #expect(push["token"] as? String == "0001abff")
        }
        #expect(await f.platform.counts().0 == 0)
        #expect(await f.platform.mappings().isEmpty)
        #expect(await f.platform.providers().allSatisfy { $0 == .apns })
    }

    @Test func apnsTokenChangeUpdatesRegisteredDeviceAndIgnoresFirebaseCallbacks() async throws {
        let f = RuntimeFixture()
        await f.transport.setDelivery("apns")
        try await f.initialize()
        #expect(await f.client.state().provider == .waitingForAPNs)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0xa0, 0x0f]))
        await f.client.messagingDidReceiveRegistrationToken("unrelated-fcm")
        await f.client.messagingDidReceiveRegistrationToken(nil)
        #expect(await f.client.state().synchronization == .synced)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0x00, 0xbb]))
        let request = try #require(await f.transport.recorded().last)
        #expect(request.httpMethod == "PUT")
        let push = try body(request)
        #expect(push["provider"] as? String == "apns")
        #expect(push["apns_environment"] as? String == "sandbox")
        #expect(push["token"] as? String == "00bb")
        #expect(await f.transport.registeredToken(for: f.storage.loadInstallation().id) == "00bb")
        #expect(await f.platform.counts().0 == 0)
    }

    @Test func apnsRotationDuringInFlightRefreshPreservesLatestToken() async throws {
        let f = RuntimeFixture()
        await f.transport.setDelivery("apns")
        try await f.enroll()
        await f.transport.block(f.storage.loadInstallation().id.uuidString.lowercased())
        let old = Task { await f.client.refresh() }
        await f.transport.waitForRequest()
        let rotated = Task { await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0xa1, 0xff])) }
        await f.transport.release()
        _ = await old.value
        await rotated.value
        #expect(await f.transport.registeredToken(for: f.storage.loadInstallation().id) == "a1ff")
        #expect(await f.client.state().synchronization == .synced)
    }

    @Test func fcmSelectedExplicitlyAndPreConfigAPNsTokenIsMapped() async throws {
        let f = RuntimeFixture()
        await f.transport.setDelivery("fcm")
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0x12, 0x34]))
        try await f.initialize()
        #expect(await f.client.state().synchronization == .synced)
        #expect(await f.platform.mappings() == [Data([0x12, 0x34])])
        let registration = try #require(await f.transport.recorded().last)
        let push = try #require(try body(registration)["push"] as? [String: Any])
        #expect(push["provider"] as? String == "fcm")
        #expect(push["apns_environment"] == nil)
        #expect(push["token"] as? String == "fcm-test-token")
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([0x56]))
        #expect(await f.platform.mappings() == [Data([0x12, 0x34]), Data([0x56])])
        #expect(await f.client.state().synchronization == .synced)
    }

    @Test func delayedFirebaseCallbacksRefetchCurrentMappedToken() async throws {
        let f = RuntimeFixture()
        try await f.enroll()
        await f.platform.setFCMToken("current-token")
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([2]))
        await f.client.messagingDidReceiveRegistrationToken("stale-token")
        #expect(await f.transport.registeredToken(for: f.storage.loadInstallation().id) == "current-token")
        await f.client.messagingDidReceiveRegistrationToken(nil)
        #expect(await f.transport.registeredToken(for: f.storage.loadInstallation().id) == "current-token")
        #expect(await f.client.state().synchronization == .synced)
    }

    @Test(arguments: ["unknown", "", "APNS"])
    func invalidDeliveryFailsBeforeProviderValidation(_ delivery: String) async throws {
        let f = RuntimeFixture()
        await f.transport.setDelivery(delivery)
        do { try await f.initialize(); Issue.record("Expected invalid delivery to fail") }
        catch { #expect(error as? PushFailure == .invalidResponse || error is DecodingError) }
        #expect(await f.client.state().initialization == .failed)
        #expect(await f.client.state().error == .invalidResponse)
        #expect(await f.platform.providers().isEmpty)
        #expect(await f.transport.recorded().allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func nullDeliveryFailsClosed() async throws {
        let f = RuntimeFixture()
        await f.transport.setNullDelivery()
        do { try await f.initialize(); Issue.record("Expected null delivery to fail") }
        catch { #expect(error is DecodingError || error as? PushFailure == .invalidResponse) }
        #expect(await f.client.state().error == .invalidResponse)
        #expect(await f.platform.providers().isEmpty)
    }

    @Test func unavailableProviderOrAPNsEnvironmentCannotRegister() async throws {
        let missingFirebase = RuntimeFixture()
        await missingFirebase.transport.setDelivery("fcm")
        await missingFirebase.platform.setFCMUnavailable(true)
        do { try await missingFirebase.initialize(); Issue.record("Expected unavailable FCM to fail") }
        catch { #expect(error as? PushFailure == .providerNotConfigured) }
        #expect(await missingFirebase.client.state().provider == .failed)
        #expect(await missingFirebase.transport.recorded().allSatisfy { $0.httpMethod == "GET" })

        let missingEnvironment = RuntimeFixture()
        await missingEnvironment.transport.setDelivery("apns")
        await missingEnvironment.platform.setEnvironment(nil)
        await missingEnvironment.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        do { try await missingEnvironment.initialize(); Issue.record("Expected missing APNs environment to fail") }
        catch { #expect(error as? PushFailure == .providerNotConfigured) }
        #expect(await missingEnvironment.client.state().provider == .failed)
        #expect(await missingEnvironment.transport.recorded().allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func deviceInfoIsSentForIdentityAndRefresh() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.identify(jane)
        _ = await f.client.refresh()
        let requests = await f.transport.recorded().filter { $0.url!.path.hasSuffix("identity") || $0.httpMethod == "PUT" }
        #expect(requests.count == 2)
        for request in requests {
            let json = try body(request)
            let push: [String: Any]
            if request.httpMethod == "PUT" { push = json }
            else { push = try #require(json["push"] as? [String: Any]) }
            #expect(push["device_id"] as? String == "vendor-id")
            #expect(push["device_manufacturer"] as? String == "Apple")
            #expect(push["device_model"] as? String == "iPhone17,1")
            #expect(push["device_type"] as? String == "phone")
        }
    }

    @Test func optOutIsPersistedAndAppliedToBootstrapIdentityAndRefresh() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let id = f.storage.loadInstallation().id
        let optedOut = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
                                                sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", disableTrackDeviceInfo: true)
        do {
            _ = try await f.client.initialize(optedOut)
            Issue.record("Expected same-process configuration change to fail")
        } catch { #expect(error as? PushFailure == .configurationChanged) }

        let resumed = RuntimeFixture(storage: f.storage)
        _ = try await resumed.client.initializeFromBootstrap(optedOut)
        #expect(f.storage.loadConfiguration()?.disableTrackDeviceInfo == true)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        _ = await resumed.client.identify(jane)
        _ = await resumed.client.refresh()
        await resumed.client.messagingDidReceiveRegistrationToken("updated-fcm-token")
        await resumed.client.notificationSettingsDidChange()
        #expect(f.storage.loadInstallation().id == id)
        #expect(await resumed.platform.deviceInfoReads() == 0)
        let requests = await resumed.transport.recorded().filter { $0.httpMethod == "POST" || $0.httpMethod == "PUT" }
        #expect(requests.count == 5)
        for request in requests {
            let json = try body(request)
            let push: [String: Any]
            if request.httpMethod == "PUT" { push = json }
            else { push = try #require(json["push"] as? [String: Any]) }
            for key in ["device_id", "device_manufacturer", "device_model", "device_type"] { #expect(push[key] == nil) }
        }
        let restarted = RuntimeFixture(storage: f.storage)
        _ = try await restarted.client.initializeFromBootstrap(optedOut)
        await restarted.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await restarted.client.state().association == .pending)
        #expect(await restarted.transport.recorded().allSatisfy { $0.httpMethod == "GET" })
        _ = await restarted.client.identify(jane)
        let request = try #require(await restarted.transport.recorded().last)
        let json = try body(request)
        let push = try #require(json["push"] as? [String: Any])
        for key in ["device_id", "device_manufacturer", "device_model", "device_type"] { #expect(push[key] == nil) }
    }

    @Test func unavailableOrInvalidDeviceDetailsAreOmittedWithoutFailingRegistration() async throws {
        let f = RuntimeFixture()
        await f.platform.setDeviceInfo(.init(id: nil, manufacturer: "   ", model: String(repeating: "é", count: 51), type: "desktop"))
        try await f.enroll()
        #expect(await f.client.state().synchronization == .synced)
        let request = try #require(await f.transport.recorded().last)
        let json = try body(request)
        let push = try #require(json["push"] as? [String: Any])
        for key in ["device_id", "device_manufacturer", "device_model", "device_type"] { #expect(push[key] == nil) }
    }
    @Test func storedDeviceInfoOptionRoundTripsAndLegacyDefaultsToEnabled() throws {
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
                                             sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", disableTrackDeviceInfo: true)
        let encoded = try JSONEncoder().encode(PushStoredConfiguration(config))
        #expect(try JSONDecoder().decode(PushStoredConfiguration.self, from: encoded).disableTrackDeviceInfo)
        let legacy = Data(#"{"baseURL":"https://api.example.com","appKey":"app_test","applicationIdentifier":"dev.test"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(PushStoredConfiguration.self, from: legacy)
        #expect(!decodedLegacy.disableTrackDeviceInfo)
    }
    @Test func persistedSecretRenewsWithoutPersistingSession() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let id = f.storage.loadInstallation().id
        let second = RuntimeFixture(storage: f.storage); try await second.enroll()
        let request = try #require(await second.transport.recorded().last)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Cekat-Installation-Secret") == String(repeating: "a", count: 64))
        #expect(f.storage.loadInstallation().id == id)
    }
    @Test func identifyBeforeAPNsRegistersThenIdentifiesWithBothHeaders() async throws {
        let f = RuntimeFixture(); try await f.initialize()
        _ = await f.client.identify(jane)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await f.client.state().association == .identified)
        let posts = await f.transport.recorded().filter { $0.httpMethod == "POST" }
        #expect(posts.count == 2)
        #expect(posts[0].url!.path.hasSuffix("installations"))
        let identity = posts[1]
        #expect(identity.url!.path.hasSuffix("/\(f.storage.loadInstallation().id.uuidString.lowercased())/identity"))
        #expect(identity.value(forHTTPHeaderField: "X-Cekat-SDK-Key") == "sdk_v1_test")
        #expect(identity.value(forHTTPHeaderField: "X-Cekat-Installation-Secret") != nil)
        let json = try body(identity)
        #expect(Set(json.keys) == ["installation_id", "identity", "push", "analytics_enabled"])
        #expect((json["identity"] as? [String: String])?["display_name"] == "Jane")
    }
    @Test func signedIdentifyRetriesInvalidTokenOnceAndRenewsThroughIdentity() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let provider = TestIdentityToken("jane")
        await f.transport.fail("identity", statuses: [401], code: "identity_token_invalid")
        _ = await f.client.identify(tokenProvider: provider)
        #expect(await provider.count() == 1)
        #expect(await f.client.state().association == .identified)
        let signed = await f.transport.recorded().filter { $0.url!.path.hasSuffix("identity") }
        #expect(signed.count == 2)
        #expect(try body(signed[0])["identity_token"] as? String == "expired-business-jwt")
        #expect(try body(signed[1])["identity_token"] as? String == "fresh-business-jwt")
        #expect(try body(signed[1])["identity"] == nil)
        f.clock.advance(900)
        _ = await f.client.refresh()
        #expect(await f.transport.recorded().last?.url!.path.hasSuffix("identity") == true)
    }
    @Test func signedRenewalRejectsIdentityIdentifierDrift() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let provider = MutableIdentityToken()
        _ = await f.client.identify(tokenProvider: provider)
        let before = await f.transport.recorded().filter { $0.url!.path.hasSuffix("identity") }.count
        provider.changeIdentity(to: "john")
        f.clock.advance(900)
        let state = await f.client.refresh()
        #expect(state.error == .provider)
        #expect(state.synchronization == .failed)
        #expect(f.storage.loadInstallation().identityKey == "signed/jane")
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("identity") }.count == before)
        provider.changeIdentity(to: "jane")
        let count = await f.transport.recorded().count
        await f.client.reportAction(metadata: ["order": "old"])
        #expect(await f.client.handleNotificationResponse(notificationData(id: "drifted-open")) == nil)
        _ = await f.client.refresh()
        #expect(await f.transport.recorded().count == count)
        #expect(f.storage.loadDedupe().isEmpty)
        _ = await f.client.identify(tokenProvider: provider)
        #expect(await f.client.state().association == .identified)
        #expect(await f.client.state().error == nil)
    }
    @Test func liveRefreshIsFlatSessionPutAndUnauthorizedRenewsAndRetries() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.fail(f.storage.loadInstallation().id.uuidString.lowercased(), statuses: [401], code: "unauthorized")
        _ = await f.client.refresh()
        let requests = await f.transport.recorded()
        let last = Array(requests.suffix(3))
        #expect(last.map(\.httpMethod) == ["PUT", "POST", "PUT"])
        #expect(last[0].value(forHTTPHeaderField: "Authorization") == "Bearer installation-session-1")
        #expect(last[2].value(forHTTPHeaderField: "Authorization") == "Bearer installation-session-2")
        #expect(last[2].value(forHTTPHeaderField: "X-Cekat-SDK-Key") == nil)
        #expect(try body(last[2])["push"] == nil)
        #expect(try body(last[2])["token"] as? String == "fcm-test-token")
    }
    @Test func preferencesPersistAcrossIdentityChanges() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.identify(jane)
        _ = await f.client.setPreferences(["custom.orders": false])
        _ = await f.client.setPreferences(["promotions": true])
        #expect(f.storage.loadInstallation().preferenceVersion == 2)
        _ = await f.client.identify(jane)
        #expect(await f.client.state().preferenceVersion == 2)
        _ = await f.client.identify(john)
        #expect(await f.client.state().preferenceVersion == 2)
        _ = await f.client.setPreferences(["orders": false])
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(try preferences.map { try body($0)["version"] as! Int } == [1, 2, 3])
        #expect(try body(preferences.last!)["categories"] as? [String: Bool] == ["orders": false])
    }
    @Test func correctedIdentityRecoversPreviouslyDesynchronizedPreferences() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.setPreferences(["orders": true])
        await f.transport.fail("identity", statuses: [400], code: "invalid_request")
        let failed = await f.client.identify(jane)
        #expect(failed.error == .http(statusCode: 400, code: "invalid_request"))
        #expect(failed.preferenceVersion == 1)
        let corrected = await f.client.identify(john)
        #expect(corrected.association == .identified)
        #expect(corrected.preferenceVersion == 1)
        await f.transport.observePreferenceVersions { [storage = f.storage] in storage.loadInstallation().preferenceVersion }
        await f.transport.fail("preferences", statuses: [409, 409, 409], code: "stale_preference_version")
        let state = await f.client.setPreferences(["orders": false, "promotions": true])
        #expect(state.error == nil)
        #expect(state.preferenceVersion == 16)
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        let attempts = Array(preferences.dropFirst())
        #expect(try attempts.map { try body($0)["version"] as! Int } == [2, 4, 8, 16])
        #expect(try attempts.allSatisfy { try body($0)["categories"] as? [String: Bool] == ["orders": false, "promotions": true] })
        #expect(await f.transport.recordedPreferenceSnapshots() == [2, 4, 8, 16])
        #expect(f.storage.loadInstallation().preferenceVersion == 16)
    }
    @Test func otherPreferenceConflictDoesNotRetry() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.fail("preferences", statuses: [409], code: "another_conflict")
        let state = await f.client.setPreferences(["orders": false])
        #expect(state.error == .http(statusCode: 409, code: "another_conflict"))
        #expect(state.preferenceVersion == 1)
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }.count == 1)
    }
    @Test func stalePreferenceRecoveryStopsAtSafeIntegerCap() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.observePreferenceVersions { [storage = f.storage] in storage.loadInstallation().preferenceVersion }
        await f.transport.fail("preferences", statuses: Array(repeating: 409, count: 54), code: "stale_preference_version")
        let state = await f.client.setPreferences(["orders": false])
        #expect(state.error == .http(statusCode: 409, code: "stale_preference_version"))
        #expect(state.preferenceVersion == 9_007_199_254_740_991)
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        let versions = try preferences.map { try body($0)["version"] as! Int }
        #expect(versions.count == 54)
        #expect(versions.last == 9_007_199_254_740_991)
        #expect(await f.transport.recordedPreferenceSnapshots() == versions)
        _ = await f.client.setPreferences(["orders": true])
        #expect(await f.client.state().error == .invalidPreferences)
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }.count == 54)
    }
    @Test func newerPreferencesPreventOlderConflictRecovery() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.block("preferences")
        let old = Task { await f.client.setPreferences(["orders": false]) }
        await f.transport.waitForRequest()
        let newer = await f.client.setPreferences(["orders": true])
        #expect(newer.error == nil)
        await f.transport.fail("preferences", statuses: [409], code: "stale_preference_version")
        await f.transport.release()
        _ = await old.value
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(try preferences.map { try body($0)["version"] as! Int } == [1, 2])
        #expect(try body(preferences.last!)["categories"] as? [String: Bool] == ["orders": true])
        #expect(await f.client.state().error == nil)
        #expect(await f.client.state().preferenceVersion == 2)
    }
    @Test func newerPreferencesPreventOlderTransientRetry() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.block("preferences")
        let old = Task { await f.client.setPreferences(["orders": false]) }
        await f.transport.waitForRequest()
        _ = await f.client.setPreferences(["orders": true])
        await f.transport.fail("preferences", statuses: [503, 503, 503], code: "internal_error")
        await f.transport.release()
        _ = await old.value
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(try preferences.map { try body($0)["version"] as! Int } == [1, 2])
        #expect(await f.client.state().error == nil)
    }
    @Test func identityChangePreventsOlderConflictRecovery() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.identify(jane)
        await f.transport.block("preferences")
        let old = Task { await f.client.setPreferences(["orders": false]) }
        await f.transport.waitForRequest()
        _ = await f.client.identify(john)
        await f.transport.fail("preferences", statuses: [409], code: "stale_preference_version")
        await f.transport.release()
        _ = await old.value
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(preferences.count == 1)
        #expect(await f.client.state().association == .identified)
        #expect(await f.client.state().preferenceVersion == 1)
        #expect(await f.client.state().error == nil)
    }
    @Test func templateDataSurvivesTapAndEventsContainOnlyExplicitMetadata() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let raw = notificationData()
        #expect(await f.client.handleRemoteNotification(raw) != nil)
        let opened = try #require(await f.client.handleNotificationResponse(raw))
        #expect(opened.payload.category == "custom.orders")
        #expect(opened.payload.deepLink == "mailto:support@example.com")
        #expect(opened.payload.data["body"] == "business-data")
        #expect(opened.payload.data["gcm.message_id"] == nil)
        #expect(await f.client.handleNotificationResponse(raw) == nil)
        await f.client.reportAction(metadata: ["button": "accept"])
        let events = await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }
        #expect(try events.map { try body($0)["type"] as! String } == ["notification_received", "notification_opened", "notification_actioned"])
        for request in events {
            #expect(Set(try body(request).keys) == ["event_id", "type", "occurred_at", "metadata"])
            #expect(try body(request)["notification_id"] == nil)
        }
        #expect(try body(events[0])["metadata"] as? [String: String] == ["order_number": "ORD-42"])
    }
    @Test func noTransportIDDoesNotInventAnIdentityAndReceiptDoesNotOpen() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.handleRemoteNotification(notificationData(id: nil))
        #expect(await f.client.handleNotificationResponse(notificationData(id: nil)) != nil)
        #expect(await f.client.handleNotificationResponse(notificationData(id: nil)) != nil)
        let events = await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }
        #expect(events.count == 3)
    }
    @Test func offlineEventFlushRetainsExactBodyAndCannotCrossIdentity() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.identify(jane)
        await f.transport.fail("events", statuses: [503, 503, 503])
        #expect(await f.client.handleNotificationResponse(notificationData()) != nil)
        f.clock.advance(60)
        _ = await f.client.refresh()
        let events = await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }
        #expect(events.count == 4)
        #expect(events.allSatisfy { $0.httpBody == events[0].httpBody })
        await f.transport.fail("events", statuses: [503, 503, 503])
        _ = await f.client.handleNotificationResponse(notificationData(id: "old-account-open"))
        let before = await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }.count
        _ = await f.client.identify(john)
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }.count == before)
        #expect(f.storage.loadDedupe().isEmpty)
    }
    @Test func logoutDeletesRotatesAndRegistersAnonymousEvenWhenDeleteFails() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.identify(jane)
        let old = f.storage.loadInstallation().id
        _ = await f.client.setPreferences(["orders": false])
        await f.transport.fail(old.uuidString.lowercased(), statuses: [503, 503, 503], code: "internal_error")
        let state = await f.client.logout()
        #expect(state.association == .anonymous)
        #expect(state.installationID != old); #expect(state.preferenceVersion == 0)
        #expect(state.error == .http(statusCode: 503, code: "internal_error"))
        let requests = await f.transport.recorded()
        // One installation revoke (which also unregisters push), retried by the transport.
        let deletes = requests.filter { $0.httpMethod == "DELETE" }
        #expect(deletes.count == 3)
        #expect(deletes.allSatisfy { $0.url?.query == "scope=installation" })
        #expect(requests.last?.httpMethod == "POST")
        #expect(requests.last?.value(forHTTPHeaderField: "X-Cekat-Installation-Secret") == nil)
    }
    @Test func unregisterStopsAutomaticRefreshUntilExplicitResume() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.unregister()
        let count = await f.transport.recorded().count
        _ = await f.client.refresh(); await f.client.messagingDidReceiveRegistrationToken("new-token")
        #expect(await f.transport.recorded().count == count)
        try await f.initialize()
        #expect(await f.client.state().association == .anonymous)
    }
    @Test func unregisterSurvivesAutomaticBootstrapAndExplicitInitializeResumes() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.unregister()
        let resumed = RuntimeFixture(storage: f.storage)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        let state = try await resumed.client.initializeFromBootstrap(config)
        #expect(state.association == .unregistered)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        _ = await resumed.client.refresh()
        #expect(await resumed.transport.recorded().allSatisfy { $0.httpMethod == "GET" })
        _ = try await resumed.client.initialize(config)
        #expect(await resumed.client.state().association == .anonymous)
        #expect(f.storage.loadInstallation().unregistered == false)
    }
    @Test func unregisterSurvivesAutomaticBootstrapAndExplicitIdentifyResumes() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.unregister()
        let resumed = RuntimeFixture(storage: f.storage)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        _ = try await resumed.client.initializeFromBootstrap(config)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        let state = await resumed.client.identify(jane)
        #expect(state.association == .identified)
        #expect(f.storage.loadInstallation().unregistered == false)
    }
    @Test func failedOptOutClearDoesNotResumeRegistration() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.unregister()
        let resumed = RuntimeFixture(storage: f.storage)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        _ = try await resumed.client.initializeFromBootstrap(config)
        f.storage.failInstallationSaves(true)
        let failed = await resumed.client.identify(jane)
        #expect(failed.error == .storage)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await resumed.transport.recorded().allSatisfy { $0.httpMethod == "GET" })
        f.storage.failInstallationSaves(false)
        let recovered = await resumed.client.identify(jane)
        #expect(recovered.association == .identified)
    }
    @Test func failedUnregisterKeepsPushEnrolledUntilTheServerConfirms() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let id = f.storage.loadInstallation().id
        await f.transport.fail(id.uuidString.lowercased(), statuses: [503, 503, 503], code: "internal_error")
        let failed = await f.client.unregister()
        #expect(failed.association == .anonymous)
        #expect(failed.synchronization == .failed)
        #expect(failed.error == .http(statusCode: 503, code: "internal_error"))
        #expect(f.storage.loadInstallation().unregistered != true)
        let restarted = RuntimeFixture(storage: f.storage)
        try await restarted.enroll()
        #expect(await restarted.client.state().association == .anonymous)
        let count = await f.transport.recorded().count
        _ = await f.client.refresh()
        #expect(await f.transport.recorded().count == count + 1)
        let state = await f.client.unregister()
        #expect(state.association == .unregistered)
        #expect(state.error == nil)
        #expect(f.storage.loadInstallation().unregistered == true)
    }
    @Test func unregisterRenewsSessionTheServerNoLongerAccepts() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let id = f.storage.loadInstallation().id
        await f.transport.fail(id.uuidString.lowercased(), statuses: [401], code: "unauthorized")
        let state = await f.client.unregister()
        #expect(state.association == .unregistered)
        #expect(state.error == nil)
        let deletes = await f.transport.recorded().filter { $0.httpMethod == "DELETE" }
        #expect(deletes.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer installation-session-1", "Bearer installation-session-2"])
        #expect(await f.transport.registeredToken(for: id) == nil)
    }
    @Test func unregisterAfterOfflineLaunchReportsFailureThenReachesServer() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let id = f.storage.loadInstallation().id
        let offline = RuntimeFixture(storage: f.storage)
        await offline.transport.fail("config", statuses: Array(repeating: 503, count: 6))
        do { try await offline.initialize(); Issue.record("Offline initialize must fail") } catch {}
        let failed = await offline.client.unregister()
        #expect(failed.association != .unregistered)
        #expect(failed.error == .http(statusCode: 503, code: "invalid_request"))
        #expect(f.storage.loadInstallation().unregistered != true)
        let state = await offline.client.unregister()
        #expect(state.association == .unregistered)
        #expect(state.error == nil)
        #expect(f.storage.loadInstallation().unregistered == true)
        let deletes = await offline.transport.recorded().filter { $0.httpMethod == "DELETE" }
        #expect(deletes.count == 1)
        #expect(deletes.first?.url?.path.hasSuffix("installations/\(id.uuidString.lowercased())") == true)
    }
    @Test func logoutAfterUnregisterRotatesWithoutResumingPush() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.identify(jane)
        _ = await f.client.unregister()
        let old = f.storage.loadInstallation().id
        let state = await f.client.logout()
        let fresh = f.storage.loadInstallation()
        #expect(state.association == .unregistered)
        #expect(state.error == nil)
        #expect(fresh.id != old)
        #expect(fresh.unregistered == true)
        let count = await f.transport.recorded().count
        _ = await f.client.refresh(); await f.client.messagingDidReceiveRegistrationToken("new-token")
        #expect(await f.transport.recorded().count == count)
        #expect(await f.transport.registeredToken(for: fresh.id) == nil)
        #expect(await f.client.identify(jane).association == .identified)
        #expect(f.storage.loadInstallation().unregistered == false)
    }

    @Test func earlyReceiptFlushesAfterSessionAndDoesNotCrossAccount() async throws {
        let f = RuntimeFixture(); try await f.initialize()
        let payload = try CekatPushClient.parseRemoteNotification(notificationData(id: "before-session"))
        await f.client.receiveForwarded(payload)
        #expect(f.storage.loadDedupe().count == 1)
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }.count == 1)

        let other = RuntimeFixture(); try await other.initialize()
        await other.client.receiveForwarded(payload)
        _ = await other.client.identify(jane)
        await other.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(other.storage.loadDedupe().isEmpty)
        #expect(await other.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
    }
    @Test func unregisterClearsReceiptsAndDisabledBootstrapDoesNotQueue() async throws {
        let f = RuntimeFixture(); try await f.initialize()
        let payload = try CekatPushClient.parseRemoteNotification(notificationData(id: "disabled"))
        await f.client.receiveForwarded(payload)
        #expect(f.storage.loadDedupe().count == 1)
        _ = await f.client.unregister()
        #expect(f.storage.loadDedupe().isEmpty)
        let resumed = RuntimeFixture(storage: f.storage)
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        _ = try await resumed.client.initializeFromBootstrap(config)
        await resumed.client.receiveForwarded(payload)
        #expect(f.storage.loadDedupe().isEmpty)
    }

    @Test func restoredAccountReceiptWaitsForSameIdentity() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.identify(jane)
        let resumed = RuntimeFixture(storage: f.storage); try await resumed.initialize()
        let payload = try CekatPushClient.parseRemoteNotification(notificationData(id: "restored-account"))
        await resumed.client.receiveForwarded(payload)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await resumed.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
        _ = await resumed.client.identify(jane)
        #expect(await resumed.transport.recorded().filter { $0.url!.path.hasSuffix("events") }.count == 1)
    }
    @Test func restoredAccountReceiptDoesNotReachDifferentIdentity() async throws {
        let f = RuntimeFixture(); try await f.enroll(); _ = await f.client.identify(jane)
        let resumed = RuntimeFixture(storage: f.storage); try await resumed.initialize()
        let payload = try CekatPushClient.parseRemoteNotification(notificationData(id: "old-account"))
        await resumed.client.receiveForwarded(payload)
        _ = await resumed.client.identify(john)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(f.storage.loadDedupe().isEmpty)
        #expect(await resumed.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
    }

    @Test func offlineBootstrapRetriesConfigurationAndRetainsReceipt() async throws {
        let f = RuntimeFixture()
        await f.transport.fail("config", statuses: [503, 503, 503])
        let config = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
        do { _ = try await f.client.initializeFromBootstrap(config); Issue.record("Expected offline bootstrap failure") }
        catch {}
        let payload = try CekatPushClient.parseRemoteNotification(notificationData(id: "offline"))
        await f.client.receiveForwarded(payload)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        await f.client.notificationSettingsDidChange()
        #expect(await f.client.state().initialization == .ready)
        #expect(await f.transport.recorded().filter { $0.url!.path.hasSuffix("events") }.count == 1)
    }
    @Test func preferencesFollowInstallationRotationDuringRenewal() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.setPreferences(["old": true])
        let old = f.storage.loadInstallation().id
        f.clock.advance(900)
        await f.transport.fail("installations", statuses: [401], code: "installation_secret_invalid")
        let state = await f.client.setPreferences(["orders": false])
        #expect(state.error == nil)
        #expect(state.installationID != old)
        #expect(state.preferenceVersion == 2)
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(try body(preferences.last!)["version"] as? Int == 2)
        #expect(try body(preferences.last!)["categories"] as? [String: Bool] == ["orders": false])
        #expect(f.storage.loadInstallation().preferenceVersion == 2)
    }
    @Test func preferenceRetriesAfterUnauthorizedRenewalRotatesInstallation() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.fail("preferences", statuses: [401], code: "unauthorized")
        await f.transport.fail("installations", statuses: [404], code: "installation_not_found")
        let old = f.storage.loadInstallation().id
        let state = await f.client.setPreferences(["orders": false])
        #expect(state.error == nil)
        #expect(state.installationID != old)
        #expect(state.preferenceVersion == 1)
        let attempts = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(attempts.count == 2)
        #expect(try attempts.allSatisfy { try body($0)["categories"] as? [String: Bool] == ["orders": false] })
    }

    @Test func newerPreferenceWinsWhenRenewalRotatesInstallation() async throws {
        let f = RuntimeFixture(); try await f.enroll(); f.clock.advance(900)
        await f.transport.fail("installations", statuses: [401], code: "installation_secret_invalid")
        await f.transport.block("installations")
        let older = Task { await f.client.setPreferences(["orders": false]) }
        await f.transport.waitForRequest()
        let validationCount = await f.platform.validationCount()
        let newer = Task { await f.client.setPreferences(["orders": true]) }
        await f.platform.waitForValidation(validationCount + 1)
        await f.transport.release()
        _ = await older.value
        let state = await newer.value
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(preferences.count == 1)
        #expect(try body(preferences[0])["categories"] as? [String: Bool] == ["orders": true])
        #expect(state.error == nil)
        #expect(state.preferenceVersion == 2)
    }

    @Test func oldStoredInstallationDecodesWithoutOptOutMarker() throws {
        let data = Data("{\"id\":\"c2525141-0000-4000-8000-000000000001\",\"preferenceVersion\":3}".utf8)
        let stored = try JSONDecoder().decode(PushStoredInstallation.self, from: data)
        #expect(stored.unregistered == nil)
        #expect(stored.preferenceVersion == 3)
    }
    @Test func logoutAndIdentityReplacementCloseOldOpenStreams() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let old = await f.client.notificationOpens()
        _ = await f.client.identify(jane)
        var iterator = old.makeAsyncIterator(); #expect(await iterator.next() == nil)
        let loggedIn = await f.client.notificationOpens()
        _ = await f.client.logout()
        var second = loggedIn.makeAsyncIterator(); #expect(await second.next() == nil)
    }
    @Test func staleIdentityResponseCannotApplyAfterAccountReplacement() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.block("identity")
        let old = Task { await f.client.identify(jane) }
        await f.transport.waitForRequest()
        _ = await f.client.identify(john)
        await f.transport.release(); _ = await old.value
        #expect(await f.client.state().association == .identified)
        #expect(f.storage.loadInstallation().identityKey?.contains("+628123456789") == true)
    }
    @Test func cancellationNeverLeavesSyncingAndPermissionSendsNoLifecycleEvents() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        await f.transport.block(f.storage.loadInstallation().id.uuidString.lowercased())
        let refresh = Task { await f.client.refresh() }; await f.transport.waitForRequest()
        refresh.cancel(); await f.transport.release(); _ = await refresh.value
        #expect(await f.client.state().synchronization == .failed)
        #expect(await f.client.state().error == .cancelled)
        #expect(await f.client.requestNotificationPermission() == .granted)
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
    }
    @Test func providerFailureCanRecoverAndPreInitializeCallbacksAreObservable() async throws {
        let f = RuntimeFixture()
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await f.client.state().error == .notInitialized)
        await f.platform.failValidation(.providerNotConfigured)
        do { try await f.initialize(); Issue.record("Expected provider failure") }
        catch { #expect(error as? PushFailure == .providerNotConfigured) }
        await f.platform.failValidation(nil); try await f.enroll()
        #expect(await f.client.state().association == .anonymous)
    }
    @Test func invalidMetadataDoesNotDiscardHostOpenOrInventFields() async throws {
        let f = RuntimeFixture(metadata: { _ in Dictionary(uniqueKeysWithValues: (0..<17).map { ("field\($0)", "value") }) })
        try await f.enroll()
        #expect(await f.client.handleNotificationResponse(notificationData()) != nil)
        #expect(await f.client.state().error == .invalidMetadata)
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
    }
    @Test func invalidSecretRotatesAndIdentifiedStartupSkipsAnonymousRenewal() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        _ = await f.client.setPreferences(["orders": true])
        #expect(f.storage.loadInstallation().preferenceVersion == 1)
        let old = f.storage.loadInstallation().id
        f.clock.advance(900)
        await f.transport.fail("installations", statuses: [401], code: "installation_secret_invalid")
        _ = await f.client.refresh()
        #expect(await f.client.state().association == .anonymous)
        #expect(f.storage.loadInstallation().id != old)
        #expect(f.storage.loadInstallation().preferenceVersion == 0)
        let resumed = RuntimeFixture(storage: f.storage)
        try await resumed.initialize()
        _ = await resumed.client.identify(jane)
        await resumed.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        let posts = await resumed.transport.recorded().filter { $0.httpMethod == "POST" }
        #expect(posts.count == 1)
        #expect(posts[0].url!.path.hasSuffix("identity"))
    }
    @Test func concurrentExpiredSessionRenewalIsSingleFlight() async throws {
        let f = RuntimeFixture(); try await f.enroll(); f.clock.advance(900)
        await f.transport.block("installations")
        let first = Task { await f.client.refresh() }
        await f.transport.waitForRequest()
        let second = Task { await f.client.refresh() }
        await f.transport.release()
        _ = await first.value; _ = await second.value
        let registrations = await f.transport.recorded().filter { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("installations") }
        #expect(registrations.count == 2)
        #expect(await f.client.state().synchronization == .synced)
    }
    @Test func delegateForwardingDoesNotAwaitHTTPAndColdOpenIsNotReplayed() async throws {
        let f = RuntimeFixture(); try await f.initialize()
        #expect(await f.client.handleNotificationResponse(notificationData()) != nil)
        await f.client.applicationDidRegisterForRemoteNotifications(deviceToken: Data([1]))
        #expect(await f.transport.recorded().allSatisfy { !$0.url!.path.hasSuffix("events") })
        await f.transport.block("events")
        let payload = try CekatPushClient.parseRemoteNotification(notificationData())
        let opened = await f.client.openForwarded(payload, actionIdentifier: nil)
        #expect(opened?.payload == payload)
        await f.transport.waitForRequest()
        #expect(await f.client.openForwarded(payload, actionIdentifier: nil) == nil)
        await f.transport.release()
    }
    @Test func tokenRotationDuringRenewalRefreshesLatestToken() async throws {
        let f = RuntimeFixture(); try await f.enroll(); f.clock.advance(900)
        await f.transport.block("installations")
        let old = Task { await f.client.refresh() }
        await f.transport.waitForRequest()
        await f.platform.setFCMToken(String(repeating: "t", count: 8192))
        let rotated = Task { await f.client.messagingDidReceiveRegistrationToken(String(repeating: "t", count: 8192)) }
        await f.transport.release()
        _ = await old.value; await rotated.value
        let installation = f.storage.loadInstallation().id
        #expect(await f.transport.registeredToken(for: installation) == String(repeating: "t", count: 8192))
        #expect(await f.client.state().synchronization == .synced)
    }
    @MainActor @Test(arguments: [true, false])
    func expiredVerifiedRevocationPreservesProviderOnlyForPushUnregister(_ logout: Bool) async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let connection = CekatAdapterConnection()
        var tokenRequests = 0
        try connection.attach(ownerID: "runtime", listener: { event in
            if event["type"] as? String == "identityTokenRequested", let data = event["data"] as? [String: String] {
                tokenRequests += 1
                try! connection.resolve(requestID: data["requestId"]!, generation: data["generation"]!, token: "business-jwt", error: false)
            }
        }, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        _ = await f.client.identify(tokenProvider: provider)
        let oldInstallation = f.storage.loadInstallation().id
        f.clock.advance(900)
        connection.transition(accountChange: false)
        let state = logout ? await f.client.logout() : await f.client.unregister()
        if logout { connection.transition() }
        #expect(state.error == nil)
        #expect(state.association == (logout ? .anonymous : .unregistered))
        #expect((state.installationID != oldInstallation) == logout)
        #expect(tokenRequests == 2)
        let requests = await f.transport.recorded()
        let deletionIndex = try #require(requests.firstIndex { $0.httpMethod == "DELETE" })
        #expect(requests[deletionIndex - 1].url!.path.hasSuffix("identity"))
        #expect(requests[deletionIndex].value(forHTTPHeaderField: "Authorization") == "Bearer installation-session-3")
        if logout {
            do { _ = try await provider.identityToken(); Issue.record("Logged-out provider must not remain usable") }
            catch { #expect(error as? PushFailure == .cancelled) }
        } else {
            f.clock.advance(900)
            try await f.client.setAnalyticsEnabled(true)
            #expect(tokenRequests == 3)
            let renewals = await f.transport.recorded().filter { $0.url!.path.hasSuffix("/identity") }
            #expect(renewals.count == 3)
            #expect(renewals.last?.url?.path.contains("/analytics/") == false)
            #expect(try await provider.identityToken() == "business-jwt")
        }
    }
    @Test func concurrentPreferencesStopAtExactBridgeIntegerBoundary() async throws {
        let storage = TestPushStorage()
        let initial = storage.loadInstallation()
        try storage.saveInstallation(.init(id: initial.id, secret: nil, identityKey: nil, preferenceVersion: 9_007_199_254_740_990))
        let f = RuntimeFixture(storage: storage); try await f.enroll()
        await f.transport.block("preferences")
        let first = Task { await f.client.setPreferences(["orders": true]) }
        await f.transport.waitForRequest()
        let second = await f.client.setPreferences(["orders": false])
        #expect(second.error == .invalidPreferences)
        await f.transport.release()
        _ = await first.value
        #expect(storage.loadInstallation().preferenceVersion == 9_007_199_254_740_991)
        let preferences = await f.transport.recorded().filter { $0.url!.path.hasSuffix("preferences") }
        #expect(preferences.count == 1)
    }

    @Test func driftWithValidSessionCannotReportAndLogoutStillRotatesLocally() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let provider = MutableIdentityToken()
        _ = await f.client.identify(tokenProvider: provider)
        let installation = f.storage.loadInstallation().id
        let requests = await f.transport.recorded().count
        provider.changeIdentity(to: "john")
        await f.client.reportAction(metadata: ["order": "old"])
        #expect(await f.client.handleNotificationResponse(notificationData(id: "drifted")) == nil)
        #expect(await f.transport.recorded().count == requests)
        #expect(await f.client.state().error == .provider)
        let state = await f.client.logout()
        #expect(state.installationID != installation)
        #expect(state.association == .anonymous)
        #expect(state.error == .provider)
    }
    @Test func driftDuringExpiredRevocationStillRotatesAndCannotAcceptSignedReply() async throws {
        let f = RuntimeFixture(); try await f.enroll()
        let provider = MutableIdentityToken()
        _ = await f.client.identify(tokenProvider: provider)
        let old = f.storage.loadInstallation().id
        f.clock.advance(900)
        await f.transport.block("identity")
        let revocation = Task { await f.client.logout() }
        await f.transport.waitForRequest()
        provider.changeIdentity(to: "john")
        await f.transport.release()
        let state = await revocation.value
        #expect(state.installationID != old)
        #expect(state.association == .anonymous)
        #expect(state.error == .provider)
        #expect(await f.transport.recorded().allSatisfy { $0.httpMethod != "DELETE" })
    }
}
