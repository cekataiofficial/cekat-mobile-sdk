import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Foundation state machine; the iOS initializer installs the real platform adapters.
public actor CekatPushClient: PushClient {
    private enum Identity: Sendable {
        case asserted(PushIdentity)
        case signed(any IdentityTokenProvider, identifier: String)
        var key: String {
            switch self {
            case .asserted(let value):
                return "asserted/" + (value.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "") + "/" + (value.phone?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            case .signed(_, let identifier): return "signed/" + identifier
            }
        }
    }
    private let platform: any PushPlatform
    private let transport: any PushHTTPTransport
    private let storage: any PushSafeStorage
    private let environment: PushRuntimeEnvironment
    private let eventMetadata: @Sendable (NotificationPayload) -> [String: String]
    private var configuration: PushClientConfiguration?
    private var installation: PushStoredInstallation?
    private var identity: Identity?
    private var identityRejected = false
    private var identityRevision: UInt64 = 0
    private var appID: UUID?
    private var deliveryProvider: PushDeliveryProvider?
    private var session: String?
    private var sessionExpiresAt: Date?
    private var sessionReady = false
    private var apnsToken: Data?
    private var mappedAPNSToken: Data?
    private var apnsMapping: (id: UUID, token: Data, task: Task<Void, any Error>)?
    private var fcmToken: String?
    private var fcmFetch: (id: UUID, revision: UInt64, task: Task<String, any Error>)?
    private var tokenRevision: UInt64 = 0
    private var synchronizedDevice: PushDevice?
    private var registrationEnabled = true
    private var generation: UInt64 = 0
    private var operation: Task<Void, Never>?
    private var renewal: (epoch: UInt64, id: UUID, task: Task<String, any Error>)?
    private var syncRevision: UInt64 = 0
    private var preferenceRevision: UInt64 = 0
    private struct PreferenceOperation {
        let revision: UInt64
        let installationID: UUID
    }
    private enum PreferenceRecovery: Error { case installationRotated }
    private static let maximumPreferenceVersion = 9_007_199_254_740_991
    private static let hexDigits = Array("0123456789abcdef".utf8)
    private var current = PushState()
    private var dedupe: [PushDedupeEntry] = []
    private var reporting: Set<UUID> = []
    private var stateContinuations: [UUID: AsyncStream<PushState>.Continuation] = [:]
    private var openContinuations: [UUID: AsyncStream<NotificationOpen>.Continuation] = [:]
    private var analyticsEnabled = true
    private var attributionEnabled = true
    private var frameworkNavigationActive = false
    private var activityQueue: [AnalyticsActivity] = []
    private var attributionQueue: AnalyticsAttribution?
    private var analyticsTask: Task<Void, Never>?
    private var analyticsTaskID: UUID?
    private var analyticsFlushRequested = false
    private var attributionCaptureTask: Task<Void, Never>?
    private var analyticsRevision: UInt64 = 0
    private var attributionRevision: UInt64 = 0
    private var remoteAnalyticsConsent: Bool?
    private var consentDirty = false
    /// The newest consent write. Each write waits for the previous one, so the server applies them in order.
    private var consentWrite: Task<Void, any Error>?
    /// Provider validation and remote-notification registration ran; an unregistered launch skips them.
    private var providerReady = false
    private var pageTrackingStarted = false
    private var appConfigurationTask: Task<Void, Never>?
    /// The stored installation is bound to an identity that the host has not restored with identify yet.
    /// The server refuses anonymous renewal of it, so work waits for identify instead of failing.
    private struct IdentityPending: Error {}

    init(platform: any PushPlatform, transport: any PushHTTPTransport,
         storage: any PushSafeStorage, environment: PushRuntimeEnvironment = .live,
         eventMetadata: @escaping @Sendable (NotificationPayload) -> [String: String] = { _ in [:] }) {
        self.platform = platform
        self.transport = transport
        self.storage = storage
        self.environment = environment
        self.eventMetadata = eventMetadata
    }
    deinit {
        operation?.cancel()
        renewal?.task.cancel()
        analyticsTask?.cancel()
        attributionCaptureTask?.cancel()
        appConfigurationTask?.cancel()
        for continuation in stateContinuations.values { continuation.finish() }
        for continuation in openContinuations.values { continuation.finish() }
    }
    public func state() -> PushState { current }
    func lifecycleGeneration() -> UInt64 { generation }
    func lifecycleScope() -> (generation: UInt64, installationID: UUID?) { (generation, installation?.id) }
    public func states() -> AsyncStream<PushState> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            stateContinuations[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeStateObserver(id) } }
        }
    }
    /// No old-account opens are buffered. Streams close on identity replacement/logout.
    public func notificationOpens() -> AsyncStream<NotificationOpen> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(0)) { continuation in
            openContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeOpenObserver(id) } }
        }
    }
    private func removeStateObserver(_ id: UUID) { stateContinuations.removeValue(forKey: id) }
    private func removeOpenObserver(_ id: UUID) { openContinuations.removeValue(forKey: id) }
    private func closeOpenObservers() {
        for continuation in openContinuations.values { continuation.finish() }
        openContinuations.removeAll()
    }
    private func invalidateOperations(preserveAttribution: Bool = false) {
        generation &+= 1
        operation?.cancel()
        operation = nil
        renewal?.task.cancel()
        renewal = nil
        session = nil
        sessionExpiresAt = nil
        sessionReady = false
        analyticsTask?.cancel()
        analyticsTask = nil
        analyticsTaskID = nil
        activityQueue.removeAll()
        if !preserveAttribution {
            if var marker = try? storage.loadAttribution(), !marker.attempted,
               marker.ownerInstallationID != nil {
                marker.attempted = true
                try? storage.saveAttribution(marker)
            }
            attributionQueue = nil
            attributionRevision &+= 1
            attributionCaptureTask?.cancel()
            attributionCaptureTask = nil
        }
        remoteAnalyticsConsent = nil
        synchronizedDevice = nil
        closeOpenObservers()
    }

    public func initialize(_ configuration: PushClientConfiguration) async throws -> PushState {
        try await initialize(configuration, automatic: false)
    }

    func initializeFromBootstrap(_ configuration: PushClientConfiguration) async throws -> PushState {
        try await initialize(configuration, automatic: true)
    }

    private func initialize(_ configuration: PushClientConfiguration, automatic: Bool) async throws -> PushState {
        if let existing = self.configuration {
            guard existing == configuration else { throw PushFailure.configurationChanged }
            // An unregistered launch is ready without provider setup; resuming it runs the full path below.
            if current.initialization == .ready, appID != nil, providerReady {
                if !registrationEnabled && !automatic {
                    guard var stored = installation else { throw PushFailure.storage }
                    stored.unregistered = false
                    try storage.saveInstallation(stored)
                    installation = stored
                    registrationEnabled = true
                    return await refresh()
                }
                return current
            }
        }
        let epoch = generation
        do {
            try configuration.validate(runtimeApplicationIdentifier: platform.applicationIdentifier, debugBuild: platform.debugBuild)
            var storedConfiguration = PushStoredConfiguration(configuration)
            let persisted = try storage.loadConfiguration()
            if let persisted, !persisted.matchesInstallation(storedConfiguration) { throw PushFailure.configurationChanged }
            if let persisted {
                storedConfiguration.analyticsEnabled = self.configuration == nil ? configuration.analyticsEnabled && persisted.analyticsEnabled : analyticsEnabled
                storedConfiguration.attributionEnabled = self.configuration == nil ? configuration.attributionEnabled && persisted.attributionEnabled : attributionEnabled
                storedConfiguration.consentDirty = persisted.consentDirty || storedConfiguration.analyticsEnabled != persisted.analyticsEnabled
            }
            if installation == nil {
                installation = try storage.loadInstallation()
                dedupe = try storage.loadDedupe().filter { $0.expiresAt > environment.now() }.suffix(256).map { $0 }
            }
            storedConfiguration.consentDirty = consentDirty || storedConfiguration.consentDirty || (persisted == nil && !storedConfiguration.analyticsEnabled && installation?.secret != nil)
            try storage.saveConfiguration(storedConfiguration)
            let firstConfiguration = self.configuration == nil
            self.configuration = configuration
            if firstConfiguration {
                analyticsEnabled = storedConfiguration.analyticsEnabled
                consentDirty = storedConfiguration.consentDirty
                attributionEnabled = storedConfiguration.attributionEnabled
            }
            if !automatic, var stored = installation, stored.unregistered == true {
                stored.unregistered = false
                try storage.saveInstallation(stored)
                installation = stored
            }
            registrationEnabled = installation?.unregistered != true
            if attributionEnabled { startAttributionCapture(epoch) }
            if configuration.automaticPageTrackingEnabled, !pageTrackingStarted {
                pageTrackingStarted = true
                await platform.startAutomaticPageTracking(self)
            }
            if !registrationEnabled {
                // Push is off, so readiness needs no network. Analytics fetches the app ID on its own.
                update(initialization: .ready, association: .unregistered,
                       provider: configuration.pushEnabled ? nil : .unavailable, synchronization: .idle, error: .some(nil))
                loadAnalyticsAppID()
                return current
            }
            let config = try await appConfiguration(configuration, epoch: epoch)
            appID = config.app_id
            if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
            if !configuration.pushEnabled {
                // Tracking only: the server's iOS delivery is ignored, so neither APNs nor Firebase is needed.
                providerReady = true
                update(initialization: .ready, provider: .unavailable, error: .some(nil))
                return await refresh()
            }
            try await platform.validateProvider(config.ios_delivery)
            try check(epoch)
            if config.ios_delivery == .apns {
                _ = try await platform.apnsEnvironment()
                try check(epoch)
            }
            deliveryProvider = config.ios_delivery
            appID = config.app_id
            update(initialization: .ready, error: .some(nil))
            await platform.registerForRemoteNotifications()
            try check(epoch)
            providerReady = true
            return await refresh()
        } catch {
            if generation == epoch {
                let failure = Self.failure(error)
                update(initialization: .failed, provider: failure == .providerNotConfigured ? .failed : nil, error: .some(failure))
            }
            throw error
        }
    }
    /// Provider selection is server-owned; an APNs app must not require Firebase here.
    private func appConfiguration(_ configuration: PushClientConfiguration, epoch: UInt64) async throws -> PushAppConfiguration {
        let request = try Self.request(configuration, app: configuration.appKey, suffix: "config", method: "GET", sdk: true)
        let response = try await send(request, epoch: epoch, statuses: [200])
        let config: PushAppConfiguration = try Self.decode(response)
        guard config.ios_bundle_id == configuration.applicationIdentifier, config.sdk_key_version > 0 else { throw PushFailure.invalidResponse }
        return config
    }
    /// While unregistered, analytics and consent still need the app ID. It loads in the background so
    /// readiness never waits on the network, and refresh retries it while it is missing.
    private func loadAnalyticsAppID() {
        guard appID == nil, appConfigurationTask == nil, let configuration,
              analyticsEnabled || attributionEnabled || consentDirty else { return }
        let epoch = generation
        appConfigurationTask = Task { [weak self] in await self?.finishAnalyticsAppID(configuration, epoch: epoch) }
    }
    private func finishAnalyticsAppID(_ configuration: PushClientConfiguration, epoch: UInt64) async {
        defer { appConfigurationTask = nil }
        guard let config = try? await appConfiguration(configuration, epoch: epoch), appID == nil,
              self.configuration == configuration else { return }
        appID = config.app_id
        update()
        scheduleAnalytics()
    }

    public func identify(_ identity: PushIdentity) async -> PushState { await replaceIdentity(.asserted(identity)) }
    public func identify(tokenProvider: any IdentityTokenProvider) async -> PushState {
        await replaceIdentity(.signed(tokenProvider, identifier: tokenProvider.identityIdentifier))
    }
    private func replaceIdentity(_ replacement: Identity) async -> PushState {
        guard configuration != nil else { update(error: .some(.notInitialized)); return current }
        let preserveCapture = (identity == nil && (installation?.identityKey == nil || installation?.identityKey == replacement.key)) || identity?.key == replacement.key
        invalidateOperations(preserveAttribution: preserveCapture)
        let epoch = generation
        identity = replacement
        identityRevision &+= 1
        identityRejected = false
        do {
            if !preserveCapture, var marker = try storage.loadAttribution(), !marker.attempted,
               marker.ownerInstallationID != nil {
                marker.attempted = true
                try storage.saveAttribution(marker)
            }
            guard var stored = installation else { throw PushFailure.storage }
            if preserveCapture, var marker = try storage.loadAttribution(), marker.ownerInstallationID == stored.id,
               marker.ownerIdentityKey == nil {
                marker.ownerIdentityKey = replacement.key
                try storage.saveAttribution(marker)
            }
            if stored.unregistered == true {
                stored.unregistered = false
                try storage.saveInstallation(stored)
                installation = stored
            }
            registrationEnabled = true
            if stored.identityKey != replacement.key {
                try storage.saveDedupe([])
                dedupe.removeAll()
                stored.identityKey = replacement.key
                try storage.saveInstallation(stored)
                installation = stored
            }
            if !providerReady, let configuration {
                _ = try await initialize(configuration, automatic: false)
            }
            try check(epoch)
            update(association: .pending, synchronization: .idle, error: .some(nil))
            if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
            return await refresh()
        } catch {
            if generation == epoch {
                registrationEnabled = installation?.unregistered != true
                update(synchronization: .failed, error: .some(Self.failure(error)))
            }
            return current
        }
    }

    /// Deletes the old installation, rotates all local credentials, then enrolls anonymously even offline.
    /// A push opt-out from unregister carries over to the fresh installation.
    public func logout() async -> PushState { await removeInstallation(registerAnonymous: true) }
    /// Stops registration for this client until initialize or identify explicitly resumes it.
    /// Only the server's confirmation commits the opt-out; a failure leaves push enrolled for a retry.
    public func unregister() async -> PushState {
        guard let configuration else { update(error: .some(.notInitialized)); return current }
        let epoch = generation
        // Automatic refreshes hold off while the server is asked.
        registrationEnabled = false
        operation?.cancel()
        syncRevision &+= 1
        do {
            if try storedInstallation().secret != nil {
                // An offline launch has no app ID yet, and the server still has to be told.
                let app: UUID
                if let appID { app = appID }
                else { app = try await appConfiguration(configuration, epoch: epoch).app_id }
                try await deletePushRegistration(configuration, appID: app, epoch: epoch)
            }
            guard generation == epoch else { throw PushFailure.cancelled }
            var stored = try storedInstallation()
            try storage.saveDedupe([])
            dedupe.removeAll()
            stored.unregistered = true
            try storage.saveInstallation(stored)
            installation = stored
            closeOpenObservers()
            synchronizedDevice = nil
            update(association: .unregistered, synchronization: .idle, error: .some(nil))
        } catch {
            // A newer identity command owns the registration state from here.
            guard generation == epoch else { return current }
            registrationEnabled = installation?.unregistered != true
            update(synchronization: .failed, error: .some(Self.failure(error)))
        }
        return current
    }
    /// A session the server no longer accepts is renewed once. Renewal replaces an installation the
    /// server rejected, so each attempt targets whichever installation is current.
    private func deletePushRegistration(_ configuration: PushClientConfiguration, appID: UUID, epoch: UInt64) async throws {
        for attempt in 0...1 {
            let bearer = try await ensureSession(nil, epoch: epoch)
            let id = try storedInstallation().id
            let request = try Self.request(configuration, app: appID.uuidString.lowercased(),
                suffix: "installations/\(id.uuidString.lowercased())", method: "DELETE", bearer: bearer)
            do {
                _ = try await send(request, epoch: epoch, statuses: [204])
                return
            } catch let failure as PushFailure {
                switch failure {
                case .http(statusCode: 401, code: "unauthorized"), .http(statusCode: 404, code: "installation_not_found"):
                    guard attempt == 0 else { throw failure }
                    session = nil
                    sessionExpiresAt = nil
                default: throw failure
                }
            }
        }
    }
    private func removeInstallation(registerAnonymous: Bool) async -> PushState {
        guard let configuration else { update(error: .some(.notInitialized)); return current }
        // Reject a drifted provider before the revocation epoch is captured so logout still
        // rotates local credentials even when the old account cannot be remotely renewed.
        _ = try? ensureSignedIdentity()
        let oldSession = session
        let revocationIdentityRevision = identityRevision
        let oldExpiry = sessionExpiresAt
        // Signing out replaces the account, not the push opt-out: only initialize or identify resumes push.
        let enroll = registerAnonymous && installation?.unregistered != true
        invalidateOperations()
        let epoch = generation
        registrationEnabled = false
        do {
            guard var stored = installation else { throw PushFailure.storage }
            stored.unregistered = true
            try storage.saveInstallation(stored)
            installation = stored
        } catch {
            update(synchronization: .failed, error: .some(Self.failure(error)))
            return current
        }
        // Retain the old identity only while renewing an expired session for DELETE.
        session = oldSession
        sessionExpiresAt = oldExpiry
        var deletionFailure: PushFailure?
        do {
            guard !identityRejected else { throw PushFailure.provider }
            if let stored = installation, stored.secret != nil, let appID {
                for attempt in 0...1 {
                    let bearer: String
                    if let existing = validSession() { bearer = existing }
                    else { bearer = try await ensureSession(nil, epoch: epoch) }
                    guard installation?.id == stored.id else { throw PushFailure.cancelled }
                    // scope=installation revokes the installation and also unregisters its push.
                    var request = try Self.request(configuration, app: appID.uuidString.lowercased(),
                                                   suffix: "installations/\(stored.id.uuidString.lowercased())", method: "DELETE", bearer: bearer,
                                                   query: [URLQueryItem(name: "scope", value: "installation")])
                    request.httpBody = nil
                    do {
                        let response = try await send(request, epoch: epoch, statuses: [204])
                        guard response.data.isEmpty else { throw PushFailure.invalidResponse }
                        break
                    } catch PushFailure.http(statusCode: 401, code: "unauthorized") {
                        guard attempt == 0 else { throw PushFailure.http(statusCode: 401, code: "unauthorized") }
                        session = nil
                        sessionExpiresAt = nil
                    }
                }
            }
        } catch { deletionFailure = identityRejected ? .provider : Self.failure(error) }
        guard generation == epoch || (identityRejected && identityRevision == revocationIdentityRevision) else { return current }
        identity = nil
        identityRevision &+= 1
        identityRejected = false
        session = nil
        sessionExpiresAt = nil
        sessionReady = false
        renewal?.task.cancel()
        renewal = nil
        registrationEnabled = enroll
        do {
            try storage.saveDedupe([])
            dedupe.removeAll()
            let fresh = PushStoredInstallation(id: UUID(), secret: nil, identityKey: nil, preferenceVersion: 0, unregistered: !enroll)
            try storage.saveInstallation(fresh)
            installation = fresh
            update(association: enroll ? .pending : .unregistered, synchronization: .idle, error: .some(nil))
            if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
            if enroll { _ = await refresh() }
            if let deletionFailure { update(error: .some(deletionFailure)) }
        } catch {
            registrationEnabled = false
            update(synchronization: .failed, error: .some(Self.failure(error)))
        }
        return current
    }

    public func refresh() async -> PushState {
        guard configuration != nil else { update(error: .some(.notInitialized)); return current }
        if attributionEnabled { startAttributionCapture(generation) }
        if current.initialization == .ready { loadAnalyticsAppID() }
        if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
        guard registrationEnabled else { return current }
        guard appID != nil else { return current }
        let epoch = generation
        let previous = operation
        syncRevision &+= 1
        let revision = syncRevision
        let task = Task<Void, Never> { [weak self] in
            // A canceled request may still reach the server. Serialize refreshes so the
            // newest token cannot be overwritten by an older in-flight device update.
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            await self.synchronize(epoch, revision: revision)
        }
        operation = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if generation == epoch, syncRevision == revision {
            operation = nil
            if Task.isCancelled { update(synchronization: .failed, error: .some(.cancelled)) }
        }
        return current
    }
    private func synchronize(_ epoch: UInt64, revision: UInt64) async {
        do {
            if configuration?.pushEnabled == false {
                // Tracking only: keep the installation session and identity current without a device token.
                _ = try await ensureSession(nil, epoch: epoch)
                try check(epoch)
                guard syncRevision == revision else { return }
                update(association: identity == nil ? .anonymous : .identified, provider: .unavailable,
                       synchronization: .synced, error: .some(nil))
                if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
                return
            }
            let device = try await device(epoch)
            try check(epoch)
            guard syncRevision == revision else { return }
            update(provider: .ready, synchronization: .syncing, error: .some(nil))
            if validSession() != nil {
                let id = try storedInstallation().id
                let response = try await sessionRequest(suffix: "installations/\(id.uuidString.lowercased())",
                                                        method: "PUT", body: Self.encode(device), statuses: [200], device: device, epoch: epoch)
                let result: PushRefreshResponse = try Self.decode(response)
                guard result.client_installation_id == installation?.id else { throw PushFailure.invalidResponse }
                synchronizedDevice = device
            } else {
                _ = try await ensureSession(device, epoch: epoch)
                let latest = try await self.device(epoch)
                if synchronizedDevice != latest {
                    let id = try storedInstallation().id
                    let response = try await sessionRequest(suffix: "installations/\(id.uuidString.lowercased())",
                                                            method: "PUT", body: Self.encode(latest), statuses: [200], device: latest, epoch: epoch)
                    let result: PushRefreshResponse = try Self.decode(response)
                    guard result.client_installation_id == installation?.id else { throw PushFailure.invalidResponse }
                    synchronizedDevice = latest
                }
            }
            try check(epoch)
            guard syncRevision == revision else { return }
            update(association: identity == nil ? .anonymous : .identified, synchronization: .synced, error: .some(nil))
            if analyticsEnabled || attributionEnabled || consentDirty { scheduleAnalytics() }
            await flushEvents(epoch)
        } catch is IdentityPending {
            // Relaunched as an identified installation: push resumes when the host calls identify again.
            if generation == epoch, syncRevision == revision, !Task.isCancelled {
                update(association: .pending, synchronization: .idle, error: .some(nil))
            }
        } catch {
            if generation == epoch, syncRevision == revision, !Task.isCancelled {
                let failure = Self.failure(error)
                update(provider: failure == .provider || failure == .providerNotConfigured ? .failed : nil,
                       synchronization: failure == .waitingForAPNs ? .idle : .failed, error: .some(failure))
            }
        }
    }
    private func device(_ epoch: UInt64) async throws -> PushDevice {
        try check(epoch)
        guard let provider = deliveryProvider else { throw PushFailure.notInitialized }
        try await platform.validateProvider(provider)
        try check(epoch)
        let authorization = await platform.authorization()
        try check(epoch)
        update(authorization: authorization.status, display: authorization.display)
        guard let apnsToken else {
            update(provider: .waitingForAPNs)
            await platform.registerForRemoteNotifications()
            try check(epoch)
            throw PushFailure.waitingForAPNs
        }
        let revision = tokenRevision
        let token: String
        let apnsEnvironment: PushAPNsEnvironment?
        switch provider {
        case .apns:
            apnsEnvironment = try await platform.apnsEnvironment()
            try checkToken(revision, epoch: epoch)
            var bytes = [UInt8]()
            bytes.reserveCapacity(apnsToken.count * 2)
            for byte in apnsToken { bytes.append(Self.hexDigits[Int(byte >> 4)]); bytes.append(Self.hexDigits[Int(byte & 0x0f)]) }
            token = String(decoding: bytes, as: UTF8.self)
        case .fcm:
            apnsEnvironment = nil
            try await ensureFCMMapping(epoch)
            try checkToken(revision, epoch: epoch)
            if fcmToken == nil { try await ensureFCMToken(revision, epoch: epoch) }
            guard let fetched = fcmToken else { throw PushFailure.provider }
            token = fetched
        }
        let version = platform.applicationVersion
        let osVersion = platform.osVersion
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, version.utf8.count <= 100,
              !osVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, osVersion.utf8.count <= 100 else { throw PushFailure.provider }
        guard let configuration else { throw PushFailure.notInitialized }
        let info: PushDeviceInfo?
        if configuration.disableTrackDeviceInfo { info = nil }
        else { info = await platform.deviceInfo() }
        try checkToken(revision, epoch: epoch)
        func validDeviceField(_ value: String?) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.utf8.count <= 100 else { return nil }
            return value
        }
        let type = validDeviceField(info?.type)
        return PushDevice(provider: provider, apns_environment: apnsEnvironment, token: token, application_version: version, os_version: osVersion,
                          locale: Locale.current.identifier, timezone: TimeZone.current.identifier,
                          os_authorization: authorization.status.rawValue, display_capability: authorization.display.rawValue,
                          device_id: validDeviceField(info?.id), device_manufacturer: validDeviceField(info?.manufacturer),
                          device_model: validDeviceField(info?.model), device_type: type == "phone" || type == "tablet" ? type : nil)
    }
    private func ensureFCMMapping(_ epoch: UInt64) async throws {
        while let token = apnsToken {
            try check(epoch)
            if apnsMapping == nil, mappedAPNSToken == token { return }
            if let mapping = apnsMapping {
                do {
                    try await mapping.task.value
                    if apnsMapping?.id == mapping.id {
                        mappedAPNSToken = apnsToken == mapping.token ? mapping.token : nil
                        apnsMapping = nil
                    }
                } catch {
                    if apnsMapping?.id == mapping.id { apnsMapping = nil }
                    try check(epoch)
                    if apnsToken == mapping.token { throw error }
                }
                continue
            }
            let id = UUID()
            let task = Task { try await platform.setAPNSToken(token) }
            apnsMapping = (id, token, task)
        }
        throw PushFailure.waitingForAPNs
    }
    private func ensureFCMToken(_ revision: UInt64, epoch: UInt64) async throws {
        try checkToken(revision, epoch: epoch)
        if let existing = fcmFetch, existing.revision != revision {
            _ = try? await existing.task.value
            if fcmFetch?.id == existing.id { fcmFetch = nil }
            try checkToken(revision, epoch: epoch)
        }
        let fetch: (id: UUID, revision: UInt64, task: Task<String, any Error>)
        if let existing = fcmFetch { fetch = existing }
        else {
            update(provider: .fetching)
            let task = Task { try await platform.fetchFCMToken() }
            fetch = (UUID(), revision, task)
            fcmFetch = fetch
        }
        do {
            let token = try await fetch.task.value
            if fcmFetch?.id == fetch.id { fcmFetch = nil }
            try checkToken(revision, epoch: epoch)
            guard !token.isEmpty, token.utf8.count <= 8192 else { throw PushFailure.provider }
            fcmToken = token
        } catch {
            if fcmFetch?.id == fetch.id { fcmFetch = nil }
            throw error
        }
    }
    private func validSession() -> String? {
        guard let session, let sessionExpiresAt, sessionExpiresAt > environment.now().addingTimeInterval(30) else { return nil }
        return session
    }
    private func ensureSession(_ device: PushDevice?, epoch: UInt64) async throws -> String {
        try check(epoch)
        if let existing = renewal, existing.epoch == epoch {
            let result = try await existing.task.value
            try check(epoch)
            return result
        }
        if let valid = validSession() { return valid }
        let id = UUID()
        let task = Task { try await self.renewSession(device, epoch: epoch) }
        renewal = (epoch, id, task)
        do {
            let result = try await task.value
            if renewal?.id == id { renewal = nil }
            try check(epoch)
            return result
        } catch {
            if renewal?.id == id { renewal = nil }
            throw error
        }
    }
    private func renewSession(_ device: PushDevice?, epoch: UInt64) async throws -> String {
        guard let configuration else { throw PushFailure.notInitialized }
        for recovery in 0...1 {
            try check(epoch)
            let stored = try storedInstallation()
            if identity == nil, stored.identityKey != nil { throw IdentityPending() }
            do {
                if stored.secret == nil || identity == nil {
                    let consent = analyticsEnabled
                    // A known token rides along with the registration, so push needs no separate request.
                    // An identified launch sends it with identity below instead.
                    let push = identity == nil ? device : nil
                    var registration = try Self.request(configuration, app: configuration.appKey,
                        suffix: "installations", method: "POST", sdk: true, secret: stored.secret)
                    registration.httpBody = try Self.encode(InstallationRequest(installation_id: stored.id, push: push, analytics_enabled: consent, identity: nil, identity_token: nil))
                    let response = try await send(registration, epoch: epoch, statuses: stored.secret == nil ? [201] : [200])
                    let result: PushSessionResponse = try Self.decode(response)
                    try acceptSession(result, device: push, new: stored.secret == nil, activate: identity == nil, epoch: epoch)
                    remoteAnalyticsConsent = consent
                }
                if let identity {
                    let registered = try storedInstallation()
                    guard let secret = registered.secret else { throw PushFailure.storage }
                    for tokenAttempt in 0...1 {
                        let asserted: PushIdentity?
                        let token: String?
                        switch identity {
                        case .asserted(let value): asserted = value; token = nil
                        case .signed(let provider, _):
                            try ensureSignedIdentity()
                            asserted = nil
                            token = try await provider.identityToken()
                            try ensureSignedIdentity()
                        }
                        try check(epoch)
                        let consent = analyticsEnabled
                        var request = try Self.request(configuration, app: configuration.appKey,
                            suffix: "installations/\(registered.id.uuidString.lowercased())/identity", method: "POST", sdk: true, secret: secret)
                        request.httpBody = try Self.encode(InstallationRequest(installation_id: registered.id, push: device, analytics_enabled: consent, identity: asserted, identity_token: token))
                        do {
                            let response = try await send(request, epoch: epoch, statuses: [201])
                            try ensureSignedIdentity()
                            let result: PushSessionResponse = try Self.decode(response)
                            try acceptSession(result, device: device, new: false, epoch: epoch)
                            remoteAnalyticsConsent = consent
                            break
                        } catch PushFailure.http(statusCode: 401, code: "identity_token_invalid") {
                            guard tokenAttempt == 0, case .signed(let provider, _) = identity else { throw PushFailure.http(statusCode: 401, code: "identity_token_invalid") }
                            try ensureSignedIdentity()
                            await provider.invalidateIdentityToken()
                            try check(epoch)
                            try ensureSignedIdentity()
                        }
                    }
                }
                guard let session else { throw PushFailure.invalidResponse }
                return session
            } catch PushFailure.http(statusCode: 401, code: "installation_secret_invalid") {
                guard recovery == 0 else { throw PushFailure.http(statusCode: 401, code: "installation_secret_invalid") }
                try rotateInvalidInstallation(epoch)
            } catch PushFailure.http(statusCode: 404, code: "installation_not_found") {
                guard recovery == 0 else { throw PushFailure.http(statusCode: 404, code: "installation_not_found") }
                try rotateInvalidInstallation(epoch)
            }
        }
        throw PushFailure.invalidResponse
    }
    private func acceptSession(_ result: PushSessionResponse, device: PushDevice?, new: Bool, activate: Bool = true, epoch: UInt64) throws {
        try check(epoch)
        var stored = try storedInstallation()
        guard result.state == "registered", result.installation_id == stored.id, result.expires_in_seconds == 900,
              Self.safeHeader(result.installation_session) else { throw PushFailure.invalidResponse }
        if new {
            guard let secret = result.installation_secret, Self.safeHeader(secret) else { throw PushFailure.invalidResponse }
            stored.secret = secret
            try storage.saveInstallation(stored)
            installation = stored
        } else if result.installation_secret != nil { throw PushFailure.invalidResponse }
        synchronizedDevice = device
        if activate {
            session = result.installation_session
            sessionExpiresAt = environment.now().addingTimeInterval(TimeInterval(result.expires_in_seconds))
            sessionReady = true
        }
    }
    private func rotateInvalidInstallation(_ epoch: UInt64) throws {
        try check(epoch)
        try storage.saveDedupe([])
        dedupe.removeAll()
        activityQueue.removeAll()
        let fresh = PushStoredInstallation(id: UUID(), secret: nil, identityKey: identity?.key, preferenceVersion: 0, unregistered: installation?.unregistered)
        try storage.saveInstallation(fresh)
        installation = fresh
        session = nil
        sessionExpiresAt = nil
        sessionReady = false
        synchronizedDevice = nil
        closeOpenObservers()
        update(association: .pending)
    }
    private func storedInstallation() throws -> PushStoredInstallation {
        guard let installation else { throw PushFailure.storage }
        return installation
    }
    private func sessionRequest(suffix: String, method: String, body: Data?, statuses: Set<Int>,
                                device: PushDevice, epoch: UInt64, preference: PreferenceOperation? = nil) async throws -> PushHTTPResponse {
        guard let configuration, let appID else { throw PushFailure.notInitialized }
        let expectedInstallation = try storedInstallation().id
        for attempt in 0...1 {
            let bearer = try await ensureSession(device, epoch: epoch)
            if preference != nil, installation?.id != expectedInstallation {
                try check(epoch)
                guard preferenceRevision == preference?.revision else { throw PushFailure.cancelled }
                throw PreferenceRecovery.installationRotated
            }
            try checkPreference(preference, epoch: epoch)
            guard installation?.id == expectedInstallation else { throw PushFailure.cancelled }
            try check(epoch)
            var request = try Self.request(configuration, app: appID.uuidString.lowercased(), suffix: suffix, method: method, bearer: bearer)
            request.httpBody = body
            do { return try await send(request, epoch: epoch, statuses: statuses, preference: preference) }
            catch let failure as PushFailure {
                try checkPreference(preference, epoch: epoch)
                let shouldRenew: Bool
                switch failure {
                case .http(statusCode: 401, code: "unauthorized"), .http(statusCode: 404, code: "installation_not_found"): shouldRenew = true
                case .http(statusCode: 400, code: "invalid_request"): shouldRenew = method == "PUT" && suffix.hasPrefix("installations/")
                default: shouldRenew = false
                }
                guard attempt == 0, shouldRenew else { throw failure }
                session = nil
                sessionExpiresAt = nil
            }
        }
        throw PushFailure.invalidResponse
    }

    public func setPreferences(_ categories: [String: Bool]) async -> PushState {
        guard configuration != nil else { update(error: .some(.notInitialized)); return current }
        guard (try? ensureSignedIdentity()) != nil else { return current }
        guard registrationEnabled, categories.count <= 32 else { update(error: .some(.invalidPreferences)); return current }
        let epoch = generation
        preferenceRevision &+= 1
        let revision = preferenceRevision
        do {
            var stored = try storedInstallation()
            var preference = PreferenceOperation(revision: revision, installationID: stored.id)
            guard stored.preferenceVersion < Self.maximumPreferenceVersion else { throw PushFailure.invalidPreferences }
            var version = stored.preferenceVersion + 1
            stored.preferenceVersion = version
            try storage.saveInstallation(stored)
            installation = stored
            update(error: .some(nil))
            let device = try await device(epoch)
            try check(epoch)
            guard preferenceRevision == revision else { throw PushFailure.cancelled }
            _ = try await ensureSession(device, epoch: epoch)
            try check(epoch)
            guard preferenceRevision == revision else { throw PushFailure.cancelled }
            if installation?.id != preference.installationID {
                stored = try storedInstallation()
                guard stored.preferenceVersion < Self.maximumPreferenceVersion else { throw PushFailure.invalidPreferences }
                version = max(version, stored.preferenceVersion + 1)
                stored.preferenceVersion = version
                try storage.saveInstallation(stored)
                installation = stored
                preference = PreferenceOperation(revision: revision, installationID: stored.id)
            }
            while true {
                do {
                    let response = try await sessionRequest(suffix: "preferences", method: "PUT",
                                                            body: Self.encode(PushPreferencesRequest(version: version, categories: categories)),
                                                            statuses: [200], device: device, epoch: epoch, preference: preference)
                    try checkPreference(preference, epoch: epoch)
                    let result: PushPreferenceResponse = try Self.decode(response)
                    guard result.version == version else { throw PushFailure.invalidResponse }
                    update(synchronization: .synced, error: .some(nil))
                    break
                } catch PreferenceRecovery.installationRotated {
                    try check(epoch)
                    guard preferenceRevision == revision else { throw PushFailure.cancelled }
                    stored = try storedInstallation()
                    guard stored.preferenceVersion < Self.maximumPreferenceVersion else { throw PushFailure.invalidPreferences }
                    version = max(version, stored.preferenceVersion + 1)
                    stored.preferenceVersion = version
                    try storage.saveInstallation(stored)
                    installation = stored
                    preference = PreferenceOperation(revision: revision, installationID: stored.id)
                } catch PushFailure.http(statusCode: 409, code: "stale_preference_version") {
                    try checkPreference(preference, epoch: epoch)
                    guard version < Self.maximumPreferenceVersion else {
                        throw PushFailure.http(statusCode: 409, code: "stale_preference_version")
                    }
                    version = version > Self.maximumPreferenceVersion / 2 ? Self.maximumPreferenceVersion : version * 2
                    stored = try storedInstallation()
                    stored.preferenceVersion = version
                    try storage.saveInstallation(stored)
                    installation = stored
                    update(error: .some(nil))
                }
            }
        } catch {
            if generation == epoch, preferenceRevision == revision {
                update(synchronization: .failed, error: .some(Self.failure(error)))
            }
        }
        return current
    }

    /// Records a custom event. Invalid names and properties are rejected before collection.
    public func trackEvent(_ name: String, properties: [String: String] = [:]) async throws {
        guard Self.validActivityName(name), name != "mobile_installation_linked", name != "mobile_page_view",
              properties.count <= 32,
              properties.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 100 && $0.key != "mobile.page_name" && $0.key != "mobile.identity_trust" && !$0.key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) && $0.value.utf8.count <= 1000 }) else {
            throw PushFailure.invalidMetadata
        }
        try await enqueueActivity(name: name, page: nil, properties: properties)
    }

    public func trackPage(_ pageName: String) async throws {
        guard !pageName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              pageName.utf8.count <= 200 else { throw PushFailure.invalidMetadata }
        try await enqueueActivity(name: "mobile_page_view", page: pageName, properties: [:])
    }

    public func setAnalyticsEnabled(_ enabled: Bool) async throws {
        analyticsEnabled = enabled
        analyticsRevision &+= 1
        let revision = analyticsRevision
        consentDirty = true
        if !enabled { activityQueue.removeAll(); analyticsTask?.cancel(); analyticsTask = nil; analyticsTaskID = nil }
        await platform.resetAutomaticPageTracking()
        guard revision == analyticsRevision else { throw PushFailure.cancelled }
        if var stored = try storage.loadConfiguration() {
            stored.analyticsEnabled = enabled
            stored.consentDirty = true
            try storage.saveConfiguration(stored)
        }
        guard configuration != nil, appID != nil, installation != nil else { throw PushFailure.notInitialized }
        do { try await writeConsent(epoch: generation) }
        catch is IdentityPending {
            // Saved as dirty; the flush after identify sends it.
            return
        }
        guard revision == analyticsRevision else { throw PushFailure.cancelled }
        if enabled { scheduleAnalytics() }
    }

    public func setAttributionEnabled(_ enabled: Bool) throws {
        attributionEnabled = enabled
        attributionRevision &+= 1
        if !enabled {
            attributionCaptureTask?.cancel()
            attributionCaptureTask = nil
            attributionQueue = nil
        }
        if var stored = try storage.loadConfiguration() {
            stored.attributionEnabled = enabled
            try storage.saveConfiguration(stored)
        }
        if !enabled, var marker = try storage.loadAttribution(), !marker.attempted, marker.ownerInstallationID != nil {
            marker.attempted = true
            try storage.saveAttribution(marker)
        }
        if enabled, configuration != nil {
            startAttributionCapture(generation)
            scheduleAnalytics()
        }
    }

    public func setFrameworkNavigationActive(active: Bool) async {
        let changed = frameworkNavigationActive != active
        frameworkNavigationActive = active
        if changed { await platform.resetAutomaticPageTracking() }
    }

    func trackAutomaticPage(_ pageName: String) async {
        guard configuration?.automaticPageTrackingEnabled == true, !frameworkNavigationActive else { return }
        try? await trackPage(pageName)
    }

    private static func validActivityName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard !bytes.isEmpty, bytes.count <= 200, let first = bytes.first,
              (65...90).contains(first) || (97...122).contains(first) || (48...57).contains(first) else { return false }
        return bytes.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 46 || $0 == 45 }
    }

    private func enqueueActivity(name: String, page: String?, properties: [String: String]) async throws {
        guard let configuration, let stored = installation else { throw PushFailure.notInitialized }
        guard analyticsEnabled else { return }
        guard stored.identityKey == identity?.key else { return }
        try ensureSignedIdentity()
        let epoch = generation, revision = analyticsRevision
        let info = configuration.disableTrackDeviceInfo ? nil : await platform.deviceInfo().id
        try check(epoch)
        guard analyticsEnabled, revision == analyticsRevision, installation?.id == stored.id else { return }
        let deviceID = info.flatMap { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 100 ? $0 : nil }
        let event = AnalyticsActivity(event_id: UUID(), event_name: name, occurred_at: environment.now().pushTimestamp,
            client_installation_id: stored.id, device_id: deviceID, page_name: page, properties: properties)
        if activityQueue.count == 128 { activityQueue.removeFirst() }
        activityQueue.append(event)
        scheduleAnalytics()
    }

    private func startAttributionCapture(_ epoch: UInt64) {
        guard attributionEnabled, attributionCaptureTask == nil, attributionQueue == nil else { return }
        do {
            var marker = try storage.loadAttribution() ?? AppInstallAttribution(id: UUID(), attempted: false)
            guard !marker.attempted, let installation else { return }
            if let owner = marker.ownerInstallationID {
                let firstIdentity = marker.ownerIdentityKey == nil && identity != nil && installation.identityKey == identity?.key
                guard owner == installation.id, marker.ownerIdentityKey == identity?.key || firstIdentity else {
                    marker.attempted = true
                    try storage.saveAttribution(marker)
                    return
                }
                if firstIdentity {
                    marker.ownerIdentityKey = identity?.key
                    try storage.saveAttribution(marker)
                }
                if marker.dispatched == true {
                    guard let captured = marker.capturedAt, environment.now() > captured.addingTimeInterval(86_400) else { return }
                    guard (marker.recaptures ?? 0) == 0 else {
                        marker.attempted = true
                        try storage.saveAttribution(marker)
                        return
                    }
                }
            } else {
                marker.ownerInstallationID = installation.id
                marker.ownerIdentityKey = identity?.key
            }
            try storage.saveAttribution(marker)
            let revision = attributionRevision
            attributionCaptureTask = Task { [weak self, platform] in
                let capture = await platform.appleAdsToken()
                await self?.finishAttributionCapture(capture, marker: marker, revision: revision)
            }
        } catch { return }
    }

    private func finishAttributionCapture(_ capture: AppleAdsCapture, marker: AppInstallAttribution, revision: UInt64) {
        guard attributionEnabled, revision == attributionRevision else { return }
        attributionCaptureTask = nil
        if case .transient = capture { return }
        let payload: [String: String]
        switch capture {
        case .token(let token): payload = ["token": token]
        case .unavailable: payload = ["status": "unavailable", "error_code": "not_available"]
        case .error: payload = ["status": "error", "error_code": "capture_failed"]
        case .transient: return
        }
        attributionQueue = AnalyticsAttribution(event_id: UUID(), app_install_id: marker.id,
            captured_at: environment.now().pushTimestamp, payload: payload)
        scheduleAnalytics()
    }

    private func markConsentSynchronized(_ enabled: Bool) throws {
        guard analyticsEnabled == enabled else { throw PushFailure.cancelled }
        if var stored = try storage.loadConfiguration() {
            stored.consentDirty = false
            try storage.saveConfiguration(stored)
        }
        consentDirty = false
    }

    /// Sends the current consent if the server may disagree. Writes never overlap: each waits for the one
    /// before it and reads the setting only when it sends, so the newest value is the last one applied.
    /// A caller's cancellation does not cancel a write already queued, since its request may still arrive.
    private func writeConsent(epoch: UInt64) async throws {
        let previous = consentWrite
        let task = Task<Void, any Error> { [weak self] in
            _ = await previous?.result
            try await self?.sendConsent(epoch: epoch)
        }
        consentWrite = task
        defer { if consentWrite == task { consentWrite = nil } }
        try await task.value
    }
    private func sendConsent(epoch: UInt64) async throws {
        guard consentDirty || remoteAnalyticsConsent != analyticsEnabled else { return }
        guard let configuration, let appID else { throw PushFailure.notInitialized }
        let bearer = try await ensureSession(nil, epoch: epoch)
        let consent = analyticsEnabled
        let id = try storedInstallation().id
        var request = try Self.request(configuration, app: appID.uuidString.lowercased(),
            suffix: "installations/\(id.uuidString.lowercased())/consent", method: "PUT", bearer: bearer)
        request.httpBody = try Self.encode(AnalyticsConsentRequest(analytics_enabled: consent))
        _ = try await send(request, epoch: epoch, statuses: [204])
        guard installation?.id == id else { throw PushFailure.cancelled }
        remoteAnalyticsConsent = consent
        // A newer setting is still dirty; the write queued with it sends that value next.
        if analyticsEnabled == consent { try markConsentSynchronized(consent) }
    }

    private func scheduleAnalytics() {
        guard configuration != nil, appID != nil, analyticsEnabled || attributionEnabled || consentDirty else { return }
        if analyticsTask != nil { analyticsFlushRequested = true; return }
        analyticsFlushRequested = false
        let epoch = generation
        let taskID = UUID()
        analyticsTaskID = taskID
        analyticsTask = Task { [weak self] in await self?.flushAnalytics(epoch, taskID: taskID) }
    }

    private func flushAnalytics(_ epoch: UInt64, taskID: UUID) async {
        defer {
            if generation == epoch, analyticsTaskID == taskID {
                analyticsTask = nil
                analyticsTaskID = nil
                if analyticsFlushRequested { scheduleAnalytics() }
            }
        }
        do {
            guard configuration != nil, appID != nil else { return }
            let revision = analyticsRevision
            try await writeConsent(epoch: epoch)
            guard revision == analyticsRevision else { return }
            let bearer = try await ensureSession(nil, epoch: epoch)
            guard let configuration, let appID else { return }
            if attributionEnabled, let attribution = attributionQueue {
                if let captured = Date.pushTimestamp(attribution.captured_at), captured < environment.now().addingTimeInterval(-86_400) {
                    let marker = try storage.loadAttribution() ?? AppInstallAttribution(id: attribution.app_install_id, attempted: false)
                    if (marker.recaptures ?? 0) == 0 {
                        attributionQueue = nil
                        startAttributionCapture(epoch)
                    } else {
                        attributionQueue = AnalyticsAttribution(event_id: UUID(), app_install_id: marker.id,
                            captured_at: environment.now().pushTimestamp, payload: ["status": "error", "error_code": "token_expired"])
                        analyticsFlushRequested = true
                    }
                    return
                }
                let revision = attributionRevision
                var sent = attribution
                if !configuration.disableTrackDeviceInfo {
                    sent.device_id = await platform.deviceInfo().id.flatMap {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 100 ? $0 : nil
                    }
                }
                var request = try Self.request(configuration, app: appID.uuidString.lowercased(), suffix: "attributions", method: "POST", bearer: bearer)
                request.httpBody = try Self.encode(sent)
                guard attributionEnabled, attributionRevision == revision else { return }
                guard var marker = try storage.loadAttribution(), marker.id == attribution.app_install_id else { throw PushFailure.storage }
                if marker.dispatched == true, let previous = marker.capturedAt,
                   let captured = Date.pushTimestamp(attribution.captured_at), captured != previous {
                    guard captured >= previous.addingTimeInterval(86_400), (marker.recaptures ?? 0) == 0 else { throw PushFailure.invalidResponse }
                    marker.recaptures = 1
                }
                marker.dispatched = true
                marker.capturedAt = Date.pushTimestamp(attribution.captured_at)
                try storage.saveAttribution(marker)
                do {
                    _ = try await send(request, epoch: epoch, statuses: [200, 202])
                    if attributionRevision == revision, attributionQueue?.event_id == attribution.event_id {
                        marker.attempted = true
                        try storage.saveAttribution(marker)
                        attributionQueue = nil
                    }
                } catch { try check(epoch); analyticsFlushRequested = false; update(error: .some(Self.failure(error))) }
            }
            while analyticsEnabled, let event = activityQueue.first {
                guard event.client_installation_id == installation?.id,
                      let date = Date.pushTimestamp(event.occurred_at), date > environment.now().addingTimeInterval(-86_400) else {
                    activityQueue.removeFirst(); continue
                }
                let revision = analyticsRevision
                var request = try Self.request(configuration, app: appID.uuidString.lowercased(), suffix: "activity-events", method: "POST", bearer: bearer)
                request.httpBody = try Self.encode(event)
                guard analyticsEnabled, revision == analyticsRevision else { return }
                do { _ = try await send(request, epoch: epoch, statuses: [202]) }
                catch PushFailure.http(statusCode: 400, code: _) {
                    if activityQueue.first?.event_id == event.event_id { activityQueue.removeFirst() }
                    update(error: .some(.invalidMetadata))
                    continue
                }
                if analyticsEnabled, revision == analyticsRevision, activityQueue.first?.event_id == event.event_id { activityQueue.removeFirst() }
            }
        } catch is IdentityPending {
            // Nothing can be sent for an identified installation until identify restores its identity.
        } catch { if generation == epoch, analyticsTaskID == taskID, !Task.isCancelled { update(error: .some(Self.failure(error))) } }
    }

    public func applicationDidRegisterForRemoteNotifications(deviceToken: Data) async {
        guard !deviceToken.isEmpty, deviceToken.count <= 4096 else {
            applicationDidFailToRegisterForRemoteNotifications(error: PushFailure.provider)
            return
        }
        if apnsToken != deviceToken {
            apnsToken = deviceToken
            tokenRevision &+= 1
            fcmToken = nil
        }
        guard configuration != nil else { update(error: .some(.notInitialized)); return }
        guard deliveryProvider != nil else { return }
        update(provider: .fetching, error: .some(nil))
        _ = await refresh()
    }
    public func applicationDidFailToRegisterForRemoteNotifications(error: Error) {
        apnsToken = nil
        mappedAPNSToken = nil
        fcmToken = nil
        tokenRevision &+= 1
        guard configuration != nil else { update(error: .some(.notInitialized)); return }
        operation?.cancel()
        syncRevision &+= 1
        update(provider: .failed, synchronization: .failed, error: .some(.provider))
    }
    public func messagingDidReceiveRegistrationToken(_ token: String?) async {
        // Firebase callbacks cannot alter an APNs registration or its state. Their
        // provenance is unknown after a mapping change, so query Firebase rather
        // than sending a potentially stale callback token to the server.
        guard deliveryProvider == .fcm, registrationEnabled, apnsToken != nil else { return }
        guard fcmFetch == nil, token != fcmToken else { return }
        fcmToken = nil
        tokenRevision &+= 1
        update(provider: .fetching, error: .some(nil))
        _ = await refresh()
    }
    public func notificationSettingsDidChange() async {
        if let configuration, current.initialization != .ready {
            _ = try? await initializeFromBootstrap(configuration)
        } else { _ = await refresh() }
    }
    /// Only this contextual method requests alert, badge and sound authorization. No permission events are uploaded.
    public func requestNotificationPermission() async -> PermissionResult {
        guard configuration != nil else { return .failed(.notInitialized) }
        let epoch = generation
        let before = await platform.authorization()
        guard generation == epoch else { return .failed(.cancelled) }
        guard before.status == .notDetermined else {
            update(authorization: before.status, display: before.display)
            _ = await refresh()
            return before.status == .authorized || before.status == .provisional ? .notRequired : .denied
        }
        do {
            try check(epoch)
            let granted = try await platform.requestPermission()
            try check(epoch)
            let after = await platform.authorization()
            try check(epoch)
            update(authorization: after.status, display: after.display, error: .some(nil))
            if configuration?.pushEnabled != false { await platform.registerForRemoteNotifications() }
            try check(epoch)
            _ = await refresh()
            return granted ? .granted : .denied
        } catch {
            if generation == epoch { update(error: .some(.permission)) }
            return .failed(generation == epoch ? .permission : .cancelled)
        }
    }

    public nonisolated static func parseRemoteNotification(_ userInfo: [AnyHashable: Any], transportMessageID: String? = nil) throws -> NotificationPayload {
        var data: [AnyHashable: Any] = [:]
        for (key, value) in userInfo {
            guard let name = key as? String else { throw PayloadError.invalidField }
            if name == "aps" || name == "fcm_options" || name.hasPrefix("gcm.") || name.hasPrefix("google.") { continue }
            data[key] = value
        }
        let providerID = (userInfo["gcm.message_id"] as? String) ?? (userInfo["google.message_id"] as? String) ?? transportMessageID
        return try NotificationPayload.parse(data, transportMessageID: providerID)
    }
    public nonisolated func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> NotificationPayload? {
        guard let payload = try? Self.parseRemoteNotification(userInfo) else { return nil }
        await receive(payload)
        return payload
    }
    public nonisolated func handleNotificationResponse(_ userInfo: [AnyHashable: Any], actionIdentifier: String? = nil) async -> NotificationOpen? {
        guard let payload = try? Self.parseRemoteNotification(userInfo) else { return nil }
        return await open(payload, actionIdentifier: actionIdentifier)
    }
    private func receive(_ payload: NotificationPayload) async {
        guard configuration?.pushEnabled != false else { return }
        guard configuration != nil, installation != nil else { update(error: .some(.notInitialized)); return }
        guard (try? ensureSignedIdentity()) != nil, registrationEnabled else { return }
        let epoch = generation
        if let event = reserve(type: "notification_received", payload: payload), sessionReady,
           installation?.identityKey == identity?.key { await report(event, epoch: epoch) }
    }
    /// Delegate forwarding completes after local processing, not HTTP reporting.
    func receiveForwarded(_ payload: NotificationPayload, expectedGeneration: UInt64? = nil, expectedInstallationID: UUID? = nil) {
        guard expectedGeneration == nil || expectedGeneration == generation,
              expectedInstallationID == nil || expectedInstallationID == installation?.id else { return }
        guard configuration != nil, configuration?.pushEnabled != false, installation != nil else { return }
        guard (try? ensureSignedIdentity()) != nil, registrationEnabled else { return }
        let epoch = generation
        if let event = reserve(type: "notification_received", payload: payload), sessionReady,
           installation?.identityKey == identity?.key {
            Task { [weak self] in await self?.report(event, epoch: epoch) }
        }
    }
    func openForwarded(_ payload: NotificationPayload, actionIdentifier: String?, expectedGeneration: UInt64? = nil,
                       expectedInstallationID: UUID? = nil) async -> NotificationOpen? {
        guard expectedGeneration == nil || expectedGeneration == generation,
              expectedInstallationID == nil || expectedInstallationID == installation?.id else { return nil }
        return await open(payload, actionIdentifier: actionIdentifier, awaitReporting: false)
    }
    private func open(_ payload: NotificationPayload, actionIdentifier: String?, awaitReporting: Bool = true) async -> NotificationOpen? {
        guard configuration != nil else { update(error: .some(.notInitialized)); return nil }
        guard configuration?.pushEnabled != false else { return nil }
        guard (try? ensureSignedIdentity()) != nil else { return nil }
        // Pre-enrollment taps are returned to the host only, never replayed into a later account.
        guard registrationEnabled, sessionReady else { return NotificationOpen(payload: payload, actionIdentifier: actionIdentifier) }
        let type = actionIdentifier == nil ? "notification_opened" : "notification_actioned"
        let epoch = generation
        let key = notificationKey(type, payload: payload, action: actionIdentifier)
        let duplicate = key.flatMap { key in dedupe.first { $0.key == key && $0.expiresAt > environment.now() } }
        if let duplicate {
            if awaitReporting { await report(duplicate, epoch: epoch) }
            else { Task { [weak self] in await self?.report(duplicate, epoch: epoch) } }
            return nil
        }
        let event = reserve(type: type, payload: payload, action: actionIdentifier)
        let opened = NotificationOpen(payload: payload, actionIdentifier: actionIdentifier)
        for continuation in openContinuations.values { continuation.yield(opened) }
        if let event {
            if awaitReporting { await report(event, epoch: epoch) }
            else { Task { [weak self] in await self?.report(event, epoch: epoch) } }
        }
        guard generation == epoch else { return nil }
        return opened
    }
    public func reportAction(metadata: [String: String]) async {
        guard configuration != nil else { update(error: .some(.notInitialized)); return }
        guard (try? ensureSignedIdentity()) != nil else { return }
        guard registrationEnabled, sessionReady else { return }
        let epoch = generation
        if let event = reserve(type: "notification_actioned", metadata: metadata) { await report(event, epoch: epoch) }
    }
    private func notificationKey(_ type: String, payload: NotificationPayload, action: String?) -> String? {
        guard let providerID = payload.transportMessageID, let installation else { return nil }
        return "\(installation.id.uuidString)/\(providerID)/\(type)/\(action ?? "")"
    }
    private func reserve(type: String, payload: NotificationPayload? = nil, action: String? = nil,
                         metadata: [String: String]? = nil) -> PushDedupeEntry? {
        let key = payload.flatMap { notificationKey(type, payload: $0, action: action) }
        if let key, let existing = dedupe.first(where: { $0.key == key && $0.expiresAt > environment.now() }) { return existing }
        let selected = metadata ?? payload.map(eventMetadata) ?? [:]
        guard selected.count <= 16 else { update(error: .some(.invalidMetadata)); return nil }
        let eventID = UUID()
        let entry = PushDedupeEntry(key: key ?? eventID.uuidString, expiresAt: environment.now().addingTimeInterval(7 * 86_400),
                                    eventID: eventID, occurredAt: environment.now(), type: type, metadata: selected, delivered: false)
        dedupe.removeAll { $0.expiresAt <= environment.now() }
        dedupe.append(entry)
        if dedupe.count > 256 { dedupe.removeFirst(dedupe.count - 256) }
        do { try storage.saveDedupe(dedupe); return entry }
        catch { update(error: .some(.storage)); return nil }
    }
    private func flushEvents(_ epoch: UInt64) async {
        guard sessionReady, installation?.identityKey == identity?.key else { return }
        let pending = dedupe.filter { !$0.delivered && $0.expiresAt > environment.now() }
        for event in pending {
            guard generation == epoch, !Task.isCancelled else { return }
            await report(event, epoch: epoch)
        }
    }
    private func report(_ event: PushDedupeEntry, epoch: UInt64) async {
        guard generation == epoch, registrationEnabled, !event.delivered, !reporting.contains(event.eventID),
              dedupe.contains(where: { $0.eventID == event.eventID && !$0.delivered }) else { return }
        reporting.insert(event.eventID)
        defer { reporting.remove(event.eventID) }
        do {
            let device = try await device(epoch)
            guard dedupe.contains(where: { $0.eventID == event.eventID && !$0.delivered }) else { return }
            let response = try await sessionRequest(suffix: "events", method: "POST",
                                                    body: Self.encode(PushLifecycleEvent(event_id: event.eventID, type: event.type,
                                                                                       occurred_at: event.occurredAt.pushTimestamp, metadata: event.metadata)),
                                                    statuses: [202], device: device, epoch: epoch)
            let result: PushEventResponse = try Self.decode(response)
            guard result.state == "recorded" else { throw PushFailure.invalidResponse }
            try check(epoch)
            if let index = dedupe.firstIndex(where: { $0.eventID == event.eventID }) {
                dedupe[index].delivered = true
                try storage.saveDedupe(dedupe)
            }
        } catch { if generation == epoch { update(error: .some(Self.failure(error))) } }
    }

    private func send(_ request: URLRequest, epoch: UInt64, statuses: Set<Int>,
                      preference: PreferenceOperation? = nil) async throws -> PushHTTPResponse {
        for attempt in 0..<3 {
            try check(epoch)
            try checkPreference(preference, epoch: epoch)
            do {
                let response = try await transport.send(request)
                try check(epoch)
                try checkPreference(preference, epoch: epoch)
                if statuses.contains(response.status) { return response }
                if (response.status == 429 || (500...599).contains(response.status)), attempt < 2 {
                    try await environment.sleep(min(4, max(0.25, response.retryAfter ?? Double(attempt + 1))))
                    continue
                }
                let rawCode = (try? JSONDecoder().decode(PushServerErrorEnvelope.self, from: response.data))?.data.code
                let code = rawCode.flatMap { value in
                    value.utf8.count <= 64 && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 } ? value : nil
                }
                throw PushFailure.http(statusCode: response.status, code: code)
            } catch {
                try check(epoch)
                try checkPreference(preference, epoch: epoch)
                if error is PushFailure { throw error }
                guard attempt < 2 else { throw PushFailure.network }
                try await environment.sleep(Double(attempt + 1))
            }
        }
        throw PushFailure.network
    }
    private func ensureSignedIdentity() throws {
        guard case .signed(let provider, let identifier) = identity else { return }
        guard !identityRejected else { throw PushFailure.provider }
        guard provider.identityIdentifier == identifier else {
            identityRejected = true
            invalidateOperations()
            dedupe.removeAll(keepingCapacity: true)
            do { try storage.saveDedupe([]) }
            catch {
                update(association: .pending, provider: .failed, synchronization: .failed, error: .some(.storage))
                throw PushFailure.storage
            }
            update(association: .pending, provider: .failed, synchronization: .failed, error: .some(.provider))
            throw PushFailure.provider
        }
    }
    private func checkPreference(_ preference: PreferenceOperation?, epoch: UInt64) throws {
        try check(epoch)
        if let preference {
            guard preferenceRevision == preference.revision else { throw PushFailure.cancelled }
            guard installation?.id == preference.installationID else { throw PreferenceRecovery.installationRotated }
        }
    }
    private func check(_ epoch: UInt64) throws {
        guard generation == epoch, !Task.isCancelled else { throw PushFailure.cancelled }
        try ensureSignedIdentity()
    }
    private func checkToken(_ revision: UInt64, epoch: UInt64) throws {
        try check(epoch)
        guard tokenRevision == revision else { throw PushFailure.cancelled }
    }
    private static func safeHeader(_ value: String) -> Bool {
        !value.isEmpty && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    private static func request(_ configuration: PushClientConfiguration, app: String, suffix: String, method: String,
                                sdk: Bool = false, secret: String? = nil, bearer: String? = nil, query: [URLQueryItem] = []) throws -> URLRequest {
        var url = configuration.baseURL
        if url.path.split(separator: "/").last != "v1" { url.appendPathComponent("v1") }
        url.appendPathComponent("sdk/apps/\(app)/\(suffix)")
        if !query.isEmpty {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw PushFailure.invalidResponse }
            components.queryItems = query
            guard let withQuery = components.url else { throw PushFailure.invalidResponse }
            url = withQuery
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if sdk { request.setValue(configuration.sdkKey, forHTTPHeaderField: "X-Cekat-SDK-Key") }
        if let secret {
            guard safeHeader(secret) else { throw PushFailure.storage }
            request.setValue(secret, forHTTPHeaderField: "X-Cekat-Installation-Secret")
        }
        if let bearer {
            guard safeHeader(bearer) else { throw PushFailure.invalidResponse }
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
    private static func encode<T: Encodable>(_ body: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(body)
    }
    private static func decode<T: Decodable>(_ response: PushHTTPResponse) throws -> T {
        let envelope = try JSONDecoder().decode(PushEnvelope<T>.self, from: response.data)
        guard envelope.success else { throw PushFailure.invalidResponse }
        return envelope.data
    }
    private static func failure(_ error: Error) -> PushFailure {
        if let error = error as? PushFailure { return error }
        // The server refuses anonymous renewal of a contact-bound installation with this conflict.
        if error is IdentityPending { return .http(statusCode: 409, code: "installation_identified") }
        if error is CancellationError { return .cancelled }
        if error is DecodingError { return .invalidResponse }
        return .network
    }
    private func update(initialization: PushInitializationStatus? = nil, association: PushAssociationStatus? = nil,
                        provider: PushProviderStatus? = nil, synchronization: PushSyncStatus? = nil,
                        authorization: PushAuthorizationStatus? = nil, display: PushDisplayCapability? = nil,
                        error: PushFailure?? = nil) {
        current = PushState(appID: appID, installationID: installation?.id, preferenceVersion: installation?.preferenceVersion ?? 0,
                            initialization: initialization ?? current.initialization, association: association ?? current.association,
                            provider: provider ?? current.provider, synchronization: synchronization ?? current.synchronization,
                            authorization: authorization ?? current.authorization, displayCapability: display ?? current.displayCapability,
                            error: error ?? current.error)
        for continuation in stateContinuations.values { continuation.yield(current) }
    }
}
