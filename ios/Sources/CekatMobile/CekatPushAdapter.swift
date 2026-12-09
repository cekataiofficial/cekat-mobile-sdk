#if os(iOS)
import Foundation
import UIKit
import UserNotifications
import FirebaseCore
import FirebaseMessaging

/// One native client per process, independent of Flutter engines and JavaScript runtimes.
/// Explicitly install forwarding before registering for APNs; the host still owns navigation.
@MainActor public final class CekatPushAdapter {
    public static let shared = CekatPushAdapter()
    private enum ProviderCallback {
        case apns(Data), apnsFailure, messaging(String?)
    }
    private let connection = CekatAdapterConnection()
    private var configuration: CekatAdapterConfiguration?
    private var client: CekatPushClient?
    private var frameworkNavigationActive = false
    private var attachedOwnerID: String?
    private var latestState = PushState()
    private var observedAt: String?
    private var operation = "initialize"
    private var bootstrapError: CekatPushAdapterError?
    private var stateTask: Task<Void, Never>?
    private var initializationTask: (id: UUID, automatic: Bool, task: Task<PushState, any Error>)?
    private var callbackTask: Task<Void, Never>?
    private var responseTask: Task<Void, Never>?
    private var callbackTaskID = UUID()
    private var responseTaskID = UUID()
    private var callbacks: [ProviderCallback] = []
    private var callbackReady = false
    private var pendingResponses: ArraySlice<(String, UNNotificationResponse)> = []
    private var pendingReceipts: ArraySlice<(generation: String, installationID: UUID?, payload: NotificationPayload)> = []
    private var forwardingProxy: CekatNotificationForwarder?
    private var foregroundObserver: NSObjectProtocol?
    private var sceneObserver: NSObjectProtocol?
    private static let pushEnabledKey = "ai.cekat.mobile.adapter.pushEnabled"
    private init() {}

    /// Whether push is on. Before the first `initialize` of this launch, the bundled configuration
    /// or the previous launch's value decides, so a tracking-only app's notifications are never claimed.
    var pushEnabled: Bool {
        if let configuration { return configuration.native.pushEnabled }
        if let bundled = Bundle.main.object(forInfoDictionaryKey: "CekatPushConfiguration") as? [String: Any],
           let enabled = bundled["pushEnabled"] as? NSNumber { return enabled.boolValue }
        if let stored = UserDefaults.standard.object(forKey: Self.pushEnabledKey) as? NSNumber { return stored.boolValue }
        return true
    }

    @discardableResult public func attach(ownerId: String, listener: @escaping ([String: Any]) -> Void) throws -> String {
        let generation = try connection.attach(ownerID: ownerId, listener: listener,
                                               initialState: try currentWireState())
        attachedOwnerID = ownerId
        return generation
    }
    public func detach(ownerId: String) {
        guard attachedOwnerID == ownerId else { return }
        attachedOwnerID = nil
        connection.detach(ownerID: ownerId)
        frameworkNavigationActive = false
        if let client { Task { await client.setFrameworkNavigationActive(active: false) } }
    }

    public func initialize(_ configuration: [String: Any]) async throws -> [String: Any] {
        try await initialize(configuration, automatic: false)
    }

    private func initialize(_ configuration: [String: Any], automatic: Bool) async throws -> [String: Any] {
        let parsed = try parse(configuration)
        if let bootstrap = Bundle.main.object(forInfoDictionaryKey: "CekatPushConfiguration") {
            guard let map = bootstrap as? [String: Any], try parse(map) == parsed else {
                throw CekatPushAdapterError(code: "configuration_changed")
            }
        }
        if let existing = self.configuration, existing != parsed { throw CekatPushAdapterError(code: "configuration_changed") }
        UserDefaults.standard.set(parsed.native.pushEnabled, forKey: Self.pushEnabledKey)
        if parsed.native.pushEnabled { try installLifecycleForwarding() } else { removeLifecycleForwarding() }
        if client == nil {
            self.configuration = parsed
            let keys = parsed.metadataKeys
            let created = CekatPushClient(platform: IOSPushPlatform(adapter: self),
                                          transport: URLSessionPushTransport(), storage: IOSPushSafeStorage(),
                                          eventMetadata: { payload in
                var metadata: [String: String] = [:]
                for key in keys { if let value = payload.data[key] { metadata[key] = value } }
                return metadata
            })
            client = created
            await created.setFrameworkNavigationActive(active: frameworkNavigationActive)
            stateTask = Task { [weak self] in
                let stream = await created.states()
                for await _ in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.observe(await created.state())
                }
            }
        }
        operation = "initialize"
        bootstrapError = nil
        let client = try requireClient()
        var state: PushState
        let initializationID: UUID
        let initialization: Task<PushState, any Error>
        let taskIsAutomatic: Bool
        if let existing = initializationTask {
            initializationID = existing.id
            initialization = existing.task
            taskIsAutomatic = existing.automatic
        } else {
            initializationID = UUID()
            taskIsAutomatic = automatic
            initialization = Task {
                if automatic { return try await client.initializeFromBootstrap(parsed.native) }
                return try await client.initialize(parsed.native)
            }
            initializationTask = (initializationID, automatic, initialization)
        }
        defer { if initializationTask?.id == initializationID { initializationTask = nil } }
        do {
            state = try await initialization.value
            if !automatic, taskIsAutomatic {
                state = try await client.initialize(parsed.native)
            }
        }
        catch let error as PushConfigurationError { throw CekatPushAdapterError(code: Self.configurationCode(error)) }
        catch PushFailure.configurationChanged { throw CekatPushAdapterError(code: "configuration_changed") }
        catch {
            if !automatic && taskIsAutomatic {
                do { state = try await client.initialize(parsed.native) }
                catch { state = await client.state() }
            } else { state = await client.state() }
        }
        observe(state)
        callbackReady = true
        flushProviderCallbacks()
        flushReceipts()
        flushResponses()
        return try map(state)
    }

    /// Native bootstrap does not require a Dart/JavaScript runtime; nil means no host configuration.
    public func initializeFromBundle() async throws -> [String: Any]? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "CekatPushConfiguration") else { return nil }
        do {
            guard let map = value as? [String: Any] else { throw CekatPushAdapterError(code: "invalid_configuration") }
            return try await initialize(map, automatic: true)
        } catch {
            let sanitized = error as? CekatPushAdapterError ?? CekatPushAdapterError(code: "bootstrap_failed")
            bootstrapError = sanitized
            operation = "initialize"
            observedAt = Date().pushTimestamp
            if let state = try? currentWireState() { connection.emit(type: "state", data: state) }
            throw sanitized
        }
    }

    public func identify(_ identity: [String: Any]) async throws -> [String: Any] {
        let parsed = try CekatAdapterWire.identity(identity)
        let client = try requireClient()
        connection.transition()
        pendingResponses.removeAll()
        pendingReceipts.removeAll()
        operation = "identify"
        return try map(await client.identify(parsed))
    }
    public func identifyVerified(identityIdentifier: String) async throws -> [String: Any] {
        guard !identityIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !identityIdentifier.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw CekatPushAdapterError(code: "invalid_identity")
        }
        let client = try requireClient()
        connection.transition()
        pendingResponses.removeAll()
        pendingReceipts.removeAll()
        operation = "identify_verified"
        let provider = connection.provider(identityIdentifier: identityIdentifier)
        return try map(await client.identify(tokenProvider: provider))
    }
    public func resolveIdentityRequest(requestId: String, generation: String, token: String?, error: Bool) async throws {
        try connection.resolve(requestID: requestId, generation: generation, token: token, error: error)
    }
    public func logout() async throws -> [String: Any] {
        let client = try requireClient()
        connection.transition(accountChange: false)
        let identityGeneration = connection.identityGeneration
        pendingResponses.removeAll()
        pendingReceipts.removeAll()
        operation = "logout"
        let state = await client.logout()
        if connection.identityGeneration == identityGeneration { connection.transition() }
        return try map(state)
    }
    public func unregister() async throws -> [String: Any] {
        let client = try requireClient()
        connection.transition(accountChange: false)
        pendingResponses.removeAll()
        pendingReceipts.removeAll()
        operation = "unregister"
        let state = await client.unregister()
        return try map(state)
    }
    public func refresh() async throws -> [String: Any] {
        operation = "refresh"
        return try map(await requireClient().refresh())
    }
    public func setPreferences(_ categories: [String: Any]) async throws -> [String: Any] {
        let parsed = try CekatAdapterWire.preferences(categories)
        let client = try requireClient()
        guard await client.state().preferenceVersion < CekatAdapterWire.maximumPreferenceVersion else {
            throw CekatPushAdapterError(code: "preference_version_overflow")
        }
        operation = "set_preferences"
        return try map(await client.setPreferences(parsed))
    }
    public func reportAction(metadata: [String: Any]) async throws {
        let parsed = try CekatAdapterWire.metadata(metadata)
        let client = try requireClient()
        operation = "report_action"
        await client.reportAction(metadata: parsed)
        observe(await client.state())
    }

    public func trackEvent(name: String, properties: [String: Any]) async throws {
        if client == nil { _ = try await initializeFromBundle() }
        if let initializationTask { _ = try await initializationTask.task.value }
        guard let strings = properties as? [String: String] else { throw CekatPushAdapterError(code: "invalid_metadata") }
        do { try await requireClient().trackEvent(name, properties: strings) }
        catch let error as CekatPushAdapterError { throw error }
        catch { throw CekatPushAdapterError(code: "invalid_metadata") }
    }

    public func trackPage(pageName: String) async throws {
        if client == nil { _ = try await initializeFromBundle() }
        if let initializationTask { _ = try await initializationTask.task.value }
        do { try await requireClient().trackPage(pageName) }
        catch let error as CekatPushAdapterError { throw error }
        catch { throw CekatPushAdapterError(code: "invalid_metadata") }
    }

    public func setAnalyticsEnabled(_ enabled: Bool) async throws {
        try await (try requireClient()).setAnalyticsEnabled(enabled)
    }

    public func setAttributionEnabled(_ enabled: Bool) async throws {
        try await (try requireClient()).setAttributionEnabled(enabled)
    }

    public func setFrameworkNavigationActive(active: Bool) async throws {
        frameworkNavigationActive = active
        if let client { await client.setFrameworkNavigationActive(active: active) }
    }
    public func requestNotificationPermission() async throws -> String {
        let client = try requireClient()
        operation = "request_notification_permission"
        let result = await client.requestNotificationPermission()
        observe(await client.state())
        switch result {
        case .granted: return "granted"
        case .denied: return "denied"
        case .notRequired: return "not_required"
        case .failed(let failure):
            throw CekatPushAdapterError(code: CekatAdapterWire.failure(failure, operation: operation)["code"] as? String ?? "permission")
        }
    }
    public func getState() async throws -> [String: Any] {
        if let client { observe(await client.state()) }
        return try currentWireState()
    }

    /// Strongly retains both forwarding proxies and the previously installed delegate owners.
    /// Install once after existing delegates. Delegate replacement afterward is rejected,
    /// avoiding cycles when a host wraps this proxy in another delegate chain.
    public func installLifecycleForwarding() throws {
        // A tracking-only app leaves the host's notification delegates untouched.
        guard pushEnabled else { return }
        let center = UNUserNotificationCenter.current()
        if let proxy = forwardingProxy {
            guard center.delegate === proxy else {
                throw CekatPushAdapterError(code: "lifecycle_delegate_replaced")
            }
            if proxy.messagingInstalled, Messaging.messaging().delegate !== proxy {
                throw CekatPushAdapterError(code: "lifecycle_delegate_replaced")
            }
        } else {
            let proxy = CekatNotificationForwarder(adapter: self, notificationOwner: center.delegate)
            forwardingProxy = proxy
            center.delegate = proxy
            foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.didBecomeActive() }
            }
            sceneObserver = NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.didBecomeActive() }
            }
        }
    }

    /// Hands the notification delegate back when push turns out to be off. A delegate that
    /// wrapped the proxy keeps it, and the proxy then only passes callbacks through.
    private func removeLifecycleForwarding() {
        guard let proxy = forwardingProxy, !proxy.messagingInstalled else { return }
        let center = UNUserNotificationCenter.current()
        guard center.delegate === proxy else { return }
        center.delegate = proxy.notificationOwner
        forwardingProxy = nil
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let sceneObserver { NotificationCenter.default.removeObserver(sceneObserver) }
        foregroundObserver = nil
        sceneObserver = nil
    }

    /// Called only after the backend selects FCM, never for an APNs installation.
    func prepareFCM() throws {
        guard (Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? NSNumber)?.boolValue == false else {
            throw CekatPushAdapterError(code: "firebase_swizzling_enabled")
        }
        if FirebaseApp.app() == nil {
            guard Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else {
                throw CekatPushAdapterError(code: "provider_not_configured")
            }
            FirebaseApp.configure()
        }
        guard FirebaseApp.app() != nil else { throw CekatPushAdapterError(code: "provider_not_configured") }
        try installLifecycleForwarding()
        guard let proxy = forwardingProxy else { throw CekatPushAdapterError(code: "provider_not_configured") }
        if !proxy.messagingInstalled {
            let messaging = Messaging.messaging()
            proxy.messagingOwner = messaging.delegate
            proxy.messagingInstalled = true
            messaging.delegate = proxy
        }
    }

    public func didRegisterForRemoteNotifications(_ deviceToken: Data) {
        callbacks.append(.apns(deviceToken)); flushProviderCallbacks()
    }
    public func didFailToRegisterForRemoteNotifications(_ error: any Error) {
        callbacks.append(.apnsFailure); flushProviderCallbacks()
    }
    public func messagingDidReceiveRegistrationToken(_ token: String?) {
        callbacks.append(.messaging(token)); flushProviderCallbacks()
    }
    /// Checks the supported payload shape; the wire format has no provenance marker.
    public static func matchesRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        (try? CekatPushClient.parseRemoteNotification(userInfo)) != nil
    }

    /// Whether a background notification belongs to Cekat. Always false while push is off,
    /// so other plugins (for example `firebase_messaging`) still receive it.
    public func claimsRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        pushEnabled && Self.matchesRemoteNotification(userInfo)
    }

    public func didReceiveRemoteNotification(_ userInfo: [AnyHashable: Any], completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard pushEnabled else { completion(.noData); return }
        if let payload = try? CekatPushClient.parseRemoteNotification(userInfo) {
            if pendingReceipts.count == 256 { pendingReceipts = pendingReceipts.dropFirst() }
            pendingReceipts.append((connection.generation, latestState.installationID, payload))
            flushReceipts()
        }
        completion(.noData)
    }
    public func willPresent(_ notification: UNNotification, completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        // With push off, the host's own delegate alone decides how a notification is shown.
        guard pushEnabled else { completion([]); return }
        let generation = connection.generation
        Task { [weak self] in
            guard let self, let client = self.client else { completion([]); return }
            let scope = await client.lifecycleScope()
            guard generation == self.connection.generation else { completion([]); return }
            completion(await client.handleWillPresent(notification, generation: scope.generation))
        }
    }
    public func didReceive(_ response: UNNotificationResponse, completion: @escaping () -> Void) {
        guard pushEnabled else { completion(); return }
        let generation = connection.generation
        if callbackReady {
            enqueueResponse(response, generation: generation)
        } else {
            if pendingResponses.count == 32 { pendingResponses = pendingResponses.dropFirst() }
            pendingResponses.append((generation, response))
        }
        completion()
    }
    public func didBecomeActive() {
        guard let client, callbackReady else { return }
        Task { [weak self] in
            guard let self else { return }
            let generation = self.connection.generation
            if let initialization = self.initializationTask {
                _ = try? await initialization.task.value
            } else {
                await client.notificationSettingsDidChange()
            }
            guard generation == self.connection.generation else { return }
            self.observe(await client.state())
            self.flushReceipts()
        }
    }

    private func flushReceipts() {
        guard callbackReady, let client, !pendingReceipts.isEmpty else { return }
        guard let installationID = latestState.installationID else { return }
        let batch = pendingReceipts
        pendingReceipts.removeAll(keepingCapacity: true)
        Task { [weak self] in
            for receipt in batch {
                guard let self, receipt.generation == self.connection.generation,
                      receipt.installationID == nil || receipt.installationID == installationID else { continue }
                let scope = await client.lifecycleScope()
                guard receipt.generation == self.connection.generation, scope.installationID == installationID else { continue }
                await client.receiveForwarded(receipt.payload, expectedGeneration: scope.generation, expectedInstallationID: installationID)
            }
        }
    }

    private func flushProviderCallbacks() {
        guard callbackReady, let client, !callbacks.isEmpty else { return }
        let batch = callbacks
        callbacks.removeAll(keepingCapacity: true)
        let previous = callbackTask
        let taskID = UUID()
        callbackTaskID = taskID
        callbackTask = Task {
            defer { if self.callbackTaskID == taskID { self.callbackTask = nil } }
            await previous?.value
            for callback in batch {
                self.operation = "provider"
                switch callback {
                case .apns(let token): await client.applicationDidRegisterForRemoteNotifications(deviceToken: token)
                case .apnsFailure: await client.applicationDidFailToRegisterForRemoteNotifications(error: PushFailure.provider)
                case .messaging(let token): await client.messagingDidReceiveRegistrationToken(token)
                }
            }
        }
    }
    private func flushResponses() {
        guard callbackReady else { return }
        for (generation, response) in pendingResponses { enqueueResponse(response, generation: generation) }
        pendingResponses.removeAll(keepingCapacity: true)
    }
    private func enqueueResponse(_ response: UNNotificationResponse, generation: String) {
        guard let client else { return }
        let previous = responseTask
        let taskID = UUID()
        responseTaskID = taskID
        responseTask = Task { [weak self] in
            defer { if self?.responseTaskID == taskID { self?.responseTask = nil } }
            await previous?.value
            guard let self, generation == self.connection.generation else { return }
            let scope = await client.lifecycleScope()
            self.observe(await client.state())
            guard generation == self.connection.generation else { return }
            let open = await client.handleNotificationResponse(response, generation: scope.generation, installationID: scope.installationID)
            self.observe(await client.state())
            guard generation == self.connection.generation else { return }
            if let open { self.connection.accept(open, generation: generation) }
        }
    }
    private func parse(_ map: [String: Any]) throws -> CekatAdapterConfiguration {
        #if DEBUG
        let debugBuild = true
        #else
        let debugBuild = false
        #endif
        return try CekatAdapterConfiguration(map, applicationIdentifier: Bundle.main.bundleIdentifier ?? "", debugBuild: debugBuild)
    }
    private func requireClient() throws -> CekatPushClient {
        guard let client else { throw CekatPushAdapterError(code: "not_initialized") }
        return client
    }
    private func observe(_ state: PushState) {
        if latestState.installationID != state.installationID {
            // nil -> first installation belongs to the same startup generation. Rotations do not.
            if latestState.installationID != nil {
                connection.transition(accountChange: false)
                pendingResponses.removeAll()
                pendingReceipts.removeAll()
            }
        }
        guard state != latestState || observedAt == nil else { return }
        latestState = state
        observedAt = Date().pushTimestamp
        if let map = try? currentWireState() { connection.emit(type: "state", data: map) }
    }
    private func map(_ state: PushState) throws -> [String: Any] {
        observe(state)
        return try currentWireState()
    }
    private func currentWireState() throws -> [String: Any] {
        var state = try CekatAdapterWire.state(latestState, operation: operation, observedAt: observedAt)
        if let bootstrapError {
            state["initialization"] = "failed"
            state["provider"] = "failed"
            state["error"] = ["code": bootstrapError.code, "operation": "initialize",
                              "httpStatus": NSNull(), "nativeCode": NSNull()]
        }
        return state
    }
    private static func configurationCode(_ error: PushConfigurationError) -> String {
        switch error {
        case .applicationIdentifierMismatch: return "application_identifier_mismatch"
        case .insecureAPIURL: return "insecure_api_url"
        case .invalidAPIURL: return "invalid_api_url"
        case .invalidSDKCredentials: return "invalid_sdk_credentials"
        }
    }
}
#endif
