import Foundation
import Testing
@testable import CekatMobile

private struct AdapterRecordedEvent: Sendable {
    let type: String
    let data: [String: String]
}

@MainActor private final class AdapterEventRecorder {
    private var values: [AdapterRecordedEvent] = []
    private var waiter: (String, CheckedContinuation<AdapterRecordedEvent, Never>)?
    func receive(_ event: [String: Any]) {
        let recorded = AdapterRecordedEvent(type: event["type"] as? String ?? "", data: event["data"] as? [String: String] ?? [:])
        if let waiter, recorded.type == waiter.0 {
            self.waiter = nil
            waiter.1.resume(returning: recorded)
        } else { values.append(recorded) }
    }
    func next(_ type: String) async -> AdapterRecordedEvent {
        if let index = values.firstIndex(where: { $0.type == type }) { return values.remove(at: index) }
        return await withCheckedContinuation { waiter = (type, $0) }
    }
    func count(_ type: String) -> Int { values.filter { $0.type == type }.count }
}

@MainActor struct CekatAdapterConnectionTests {
    private func open(_ value: String) throws -> NotificationOpen {
        NotificationOpen(payload: try NotificationPayload.parse(["category": "orders", "order": value, "deep_link": "mailto:support@example.com"]))
    }
    private func reply(_ event: AdapterRecordedEvent, connection: CekatAdapterConnection, token: String? = nil, error: Bool = false) throws {
        let data = event.data
        try connection.resolve(requestID: #require(data["requestId"]), generation: #require(data["generation"]), token: token, error: error)
    }
    private func failure(_ task: Task<String, any Error>) async -> PushFailure? {
        do { _ = try await task.value; Issue.record("Expected failure"); return nil }
        catch { return error as? PushFailure }
    }

    @Test func pendingOpensFlushAtomicallyInBoundedFIFOAndDropOldGeneration() throws {
        let connection = CekatAdapterConnection()
        let old = connection.generation
        for index in 0..<34 { connection.accept(try open("\(index)"), generation: old) }
        var delivered: [String] = []
        try connection.attach(ownerID: "runtime", listener: { event in
            if event["type"] as? String == "state" {
                // This arrival must be behind every previously queued open, not before it.
                connection.accept(try! self.open("reentrant"), generation: old)
            }
            if event["type"] as? String == "notificationOpen",
               let data = event["data"] as? [String: Any], let payload = data["payload"] as? [String: Any],
               let fields = payload["data"] as? [String: String], let value = fields["order"] { delivered.append(value) }
        }, initialState: [:])
        #expect(delivered == (3..<34).map(String.init) + ["reentrant"])
        connection.detach(ownerID: "runtime")
        connection.accept(try open("old"), generation: old)
        connection.transition()
        connection.accept(try open("late-old"), generation: old)
        connection.accept(try open("new"), generation: connection.generation)
        var next: [String] = []
        try connection.attach(ownerID: "replacement", listener: { event in
            if event["type"] as? String == "notificationOpen",
               let data = event["data"] as? [String: Any], let payload = data["payload"] as? [String: Any],
               let fields = payload["data"] as? [String: String], let value = fields["order"] { next.append(value) }
        }, initialState: [:])
        #expect(next == ["new"])
    }

    @Test func attachAcknowledgesInitialStateGenerationDespiteReentrantTransition() throws {
        let connection = CekatAdapterConnection()
        var eventGeneration: String?
        let attached = try connection.attach(ownerID: "runtime", listener: { event in
            if event["type"] as? String == "state" {
                eventGeneration = event["generation"] as? String
                connection.transition()
            }
        }, initialState: [:])
        #expect(attached == eventGeneration)
        #expect(attached != connection.generation)
    }

    @Test func oneConsumerRejectsConflictWithoutDroppingCurrentProviderRequest() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "one", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let request = Task { try await provider.identityToken() }
        let event = await recorder.next("identityTokenRequested")
        #expect(throws: CekatPushAdapterError.self) {
            try connection.attach(ownerID: "two", listener: { _ in }, initialState: [:])
        }
        connection.detach(ownerID: "two")
        try reply(event, connection: connection, token: "business-jwt")
        #expect(try await request.value == "business-jwt")
        #expect(throws: CekatPushAdapterError.self) { try reply(event, connection: connection, token: "duplicate") }
    }

    @Test func accountTransitionDetachAndListenerReplacementCancelStaleRequests() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let oldProvider = connection.provider(identityIdentifier: "jane")
        let old = Task { try await oldProvider.identityToken() }
        let oldEvent = await recorder.next("identityTokenRequested")
        connection.transition()
        #expect(await failure(old) == .cancelled)
        #expect(throws: CekatPushAdapterError.self) { try reply(oldEvent, connection: connection, token: "old-account-token") }
        let newProvider = connection.provider(identityIdentifier: "john")
        let current = Task { try await newProvider.identityToken() }
        let currentEvent = await recorder.next("identityTokenRequested")
        let fields = currentEvent.data
        #expect(fields["identityIdentifier"] == "john")
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        #expect(await failure(current) == .cancelled)
        #expect(throws: CekatPushAdapterError.self) { try reply(currentEvent, connection: connection, token: "stale-runtime-token") }
        let reattachedProvider = connection.provider(identityIdentifier: "john")
        let detached = Task { try await reattachedProvider.identityToken() }
        let detachedEvent = await recorder.next("identityTokenRequested")
        connection.detach(ownerID: "runtime")
        #expect(await failure(detached) == .cancelled)
        #expect(throws: CekatPushAdapterError.self) { try reply(detachedEvent, connection: connection, token: "detached-token") }
        let absent = Task { try await reattachedProvider.identityToken() }
        #expect(await failure(absent) == .provider)
    }

    @Test func invalidationAcknowledgmentPrecedesOneReplacementAndFailureStaysProviderLocal() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let renewed = Task {
            await provider.invalidateIdentityToken()
            return try await provider.identityToken()
        }
        let invalidation = await recorder.next("identityTokenInvalidated")
        #expect(recorder.count("identityTokenRequested") == 0)
        try reply(invalidation, connection: connection)
        let replacement = await recorder.next("identityTokenRequested")
        let invalidationData = invalidation.data
        let replacementData = replacement.data
        #expect(invalidationData["requestId"] != replacementData["requestId"])
        try reply(replacement, connection: connection, token: "replacement-jwt")
        #expect(try await renewed.value == "replacement-jwt")
        let failed = Task {
            await provider.invalidateIdentityToken()
            return try await provider.identityToken()
        }
        let rejected = await recorder.next("identityTokenInvalidated")
        try reply(rejected, connection: connection, error: true)
        #expect(await failure(failed) == .provider)
        let retry = Task { try await provider.identityToken() }
        try reply(await recorder.next("identityTokenRequested"), connection: connection, token: "recovered-jwt")
        #expect(try await retry.value == "recovered-jwt")
        connection.transition()
        let nextProvider = connection.provider(identityIdentifier: "john")
        let next = Task { try await nextProvider.identityToken() }
        try reply(await recorder.next("identityTokenRequested"), connection: connection, token: "john-jwt")
        #expect(try await next.value == "john-jwt")
    }

    @Test func malformedTokenCancelsRequestAndDuplicateReplyFailsClosed() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let request = Task { try await provider.identityToken() }
        let event = await recorder.next("identityTokenRequested")
        #expect(throws: CekatPushAdapterError.self) { try reply(event, connection: connection, token: "\nunsafe") }
        #expect(await failure(request) == .provider)
        #expect(throws: CekatPushAdapterError.self) { try reply(event, connection: connection, token: "valid-late") }
    }

    @Test func stateAndArgumentMappingPreserveErrorsWithoutLeakingServerText() throws {
        let state = PushState(preferenceVersion: 42, synchronization: .failed,
                              error: .http(statusCode: 401, code: "installation_secret_invalid"))
        let mapped = try CekatAdapterWire.state(state, operation: "refresh", observedAt: nil)
        #expect(mapped["provider"] as? String == "waiting_for_apns")
        #expect(mapped["sync"] as? String == "failed")
        let trackingOnly = try CekatAdapterWire.state(PushState(provider: .unavailable), operation: "refresh", observedAt: nil)
        #expect(trackingOnly["provider"] as? String == "unavailable")
        let error = try #require(mapped["error"] as? [String: Any])
        #expect(error["httpStatus"] as? Int == 401)
        #expect(error["nativeCode"] as? String == "installation_secret_invalid")
        let unsafe = CekatAdapterWire.failure(.http(statusCode: 500, code: "untrusted token=secret"), operation: "refresh")
        #expect(unsafe["nativeCode"] is NSNull)
        #expect(throws: CekatPushAdapterError.self) {
            try CekatAdapterWire.state(PushState(preferenceVersion: 9_007_199_254_740_992), operation: "get_state", observedAt: nil)
        }
        #expect(throws: CekatPushAdapterError.self) { try CekatAdapterWire.preferences(["orders": 1]) }
        #expect(try CekatAdapterWire.preferences(["orders": true]) == ["orders": true])
        #expect(throws: CekatPushAdapterError.self) {
            try CekatAdapterConfiguration(["baseUrl": "https://api.example.com", "appKey": "app", "sdkKey": "sdk",
                                           "eventMetadataKeys": ["order", "order"]], applicationIdentifier: "dev.test", debugBuild: true)
        }
        #expect(throws: CekatPushAdapterError.self) { try CekatAdapterWire.identity(["displayName": " ", "email": "jane@example.com"]) }
        #expect(throws: CekatPushAdapterError.self) { try CekatAdapterWire.identity(["displayName": "Jane", "phone": " "]) }
        #expect(try CekatAdapterWire.identity(["displayName": "Jane", "email": "jane@example.com"]).email == "jane@example.com")
    }
    @Test func bridgeDeviceInfoOptionDefaultsAndValidatesBoolean() throws {
        let config: [String: Any] = ["baseUrl": "https://api.example.com", "appKey": "app", "sdkKey": "sdk"]
        let defaultConfig = try CekatAdapterConfiguration(config, applicationIdentifier: "dev.test", debugBuild: true)
        #expect(!defaultConfig.native.disableTrackDeviceInfo)
        var optedOut = config
        optedOut["disableTrackDeviceInfo"] = true
        #expect(try CekatAdapterConfiguration(optedOut, applicationIdentifier: "dev.test", debugBuild: true).native.disableTrackDeviceInfo)
        optedOut["disableTrackDeviceInfo"] = 1
        #expect(throws: CekatPushAdapterError.self) {
            try CekatAdapterConfiguration(optedOut, applicationIdentifier: "dev.test", debugBuild: true)
        }
    }
    @Test func bridgePushOptionDefaultsOnAndValidatesBoolean() throws {
        let config: [String: Any] = ["baseUrl": "https://api.example.com", "appKey": "app", "sdkKey": "sdk"]
        #expect(try CekatAdapterConfiguration(config, applicationIdentifier: "dev.test", debugBuild: true).native.pushEnabled)
        var trackingOnly = config
        trackingOnly["pushEnabled"] = false
        #expect(try !CekatAdapterConfiguration(trackingOnly, applicationIdentifier: "dev.test", debugBuild: true).native.pushEnabled)
        trackingOnly["pushEnabled"] = "false"
        #expect(throws: CekatPushAdapterError.self) {
            try CekatAdapterConfiguration(trackingOnly, applicationIdentifier: "dev.test", debugBuild: true)
        }
    }
    @Test func resolvedTokenCannotEscapeAfterSynchronousAccountTransition() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let request = Task { try await provider.identityToken() }
        let event = await recorder.next("identityTokenRequested")
        try reply(event, connection: connection, token: "jane-jwt")
        connection.transition()
        #expect(await failure(request) == .cancelled)
    }

    @Test func installationRotationCancelsOldReplyButRetainsSameAccountProvider() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let old = Task { try await provider.identityToken() }
        let oldEvent = await recorder.next("identityTokenRequested")
        connection.transition(accountChange: false)
        #expect(await failure(old) == .cancelled)
        #expect(throws: CekatPushAdapterError.self) { try reply(oldEvent, connection: connection, token: "old-install-jwt") }
        let renewed = Task { try await provider.identityToken() }
        try reply(await recorder.next("identityTokenRequested"), connection: connection, token: "same-account-jwt")
        #expect(try await renewed.value == "same-account-jwt")
    }
    @Test func taskCancellationAndMalformedInvalidationFailClosed() async throws {
        let connection = CekatAdapterConnection(), recorder = AdapterEventRecorder()
        try connection.attach(ownerID: "runtime", listener: recorder.receive, initialState: [:])
        let provider = connection.provider(identityIdentifier: "jane")
        let cancelled = Task { try await provider.identityToken() }
        let tokenEvent = await recorder.next("identityTokenRequested")
        cancelled.cancel()
        #expect(await failure(cancelled) == .cancelled)
        #expect(throws: CekatPushAdapterError.self) { try reply(tokenEvent, connection: connection, token: "late-jwt") }
        let invalidation = Task {
            await provider.invalidateIdentityToken()
            return try await provider.identityToken()
        }
        let event = await recorder.next("identityTokenInvalidated")
        #expect(throws: CekatPushAdapterError.self) { try reply(event, connection: connection, token: "not-an-ack") }
        #expect(await failure(invalidation) == .provider)
        #expect(recorder.count("identityTokenRequested") == 0)
    }
}
