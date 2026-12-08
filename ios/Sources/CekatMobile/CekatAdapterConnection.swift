import Foundation

/// Main-actor confinement makes attaching a sink and flushing its FIFO one atomic operation.
@MainActor final class CekatAdapterConnection {
    typealias Listener = ([String: Any]) -> Void
    private enum RequestKind { case token, invalidation }
    private struct Request {
        let generation: String
        let kind: RequestKind
        let continuation: CheckedContinuation<String?, any Error>
        let timeout: Task<Void, Never>
    }
    private struct PendingOpen {
        let generation: String
        let open: NotificationOpen
    }
    private var ownerID: String?
    private var listener: Listener?
    private var opens: [PendingOpen?] = Array(repeating: nil, count: 32)
    private var openHead = 0
    private var openCount = 0
    private var requests: [String: Request] = [:]
    private var flushing = false
    private(set) var identityGeneration = UUID().uuidString
    private(set) var generation = UUID().uuidString
    private(set) var requestGeneration = UUID().uuidString

    @discardableResult func attach(ownerID: String, listener: @escaping Listener, initialState: [String: Any]) throws -> String {
        let attachedGeneration = generation
        guard !ownerID.isEmpty else { throw CekatPushAdapterError(code: "invalid_owner") }
        guard self.ownerID == nil || self.ownerID == ownerID else { throw CekatPushAdapterError(code: "consumer_already_attached") }
        cancelRequests()
        self.ownerID = ownerID
        self.listener = listener
        flushing = true
        defer { flushing = false }
        listener(["type": "state", "data": initialState, "generation": generation])
        // Remove before delivering: a reentrant detach/replacement cannot deliver one open twice.
        while self.ownerID == ownerID, self.listener != nil, openCount > 0 {
            let pending = opens[openHead]!
            opens[openHead] = nil
            openHead = (openHead + 1) % opens.count
            openCount -= 1
            if pending.generation == generation { emit(type: "notificationOpen", data: CekatAdapterWire.open(pending.open)) }
        }
        return attachedGeneration
    }

    func detach(ownerID: String) {
        guard self.ownerID == ownerID else { return }
        listener = nil
        self.ownerID = nil
        cancelRequests()
    }

    func emit(type: String, data: [String: Any]) { listener?(["type": type, "data": data, "generation": generation]) }

    func accept(_ open: NotificationOpen, generation: String) {
        guard generation == self.generation else { return }
        if listener != nil, !flushing { emit(type: "notificationOpen", data: CekatAdapterWire.open(open)) }
        else {
            if openCount == opens.count {
                opens[openHead] = nil
                openHead = (openHead + 1) % opens.count
                openCount -= 1
            }
            opens[(openHead + openCount) % opens.count] = PendingOpen(generation: generation, open: open)
            openCount += 1
        }
    }

    func transition(accountChange: Bool = true) {
        generation = UUID().uuidString
        if accountChange { identityGeneration = UUID().uuidString }
        while openCount > 0 {
            opens[openHead] = nil
            openHead = (openHead + 1) % opens.count
            openCount -= 1
        }
        cancelRequests()
    }

    func cancelRequests() {
        requestGeneration = UUID().uuidString
        let pending = requests
        requests.removeAll(keepingCapacity: true)
        for request in pending.values {
            request.timeout.cancel()
            request.continuation.resume(throwing: PushFailure.cancelled)
        }
    }

    func requestToken(identityIdentifier: String, generation: String) async throws -> String {
        guard let token = try await request(identityIdentifier: identityIdentifier, generation: generation, kind: .token) else {
            throw PushFailure.provider
        }
        return token
    }

    func invalidateToken(identityIdentifier: String, generation: String) async throws {
        _ = try await request(identityIdentifier: identityIdentifier, generation: generation, kind: .invalidation)
    }

    private func request(identityIdentifier: String, generation: String, kind: RequestKind) async throws -> String? {
        guard listener != nil else { throw PushFailure.provider }
        guard generation == identityGeneration, !Task.isCancelled else { throw PushFailure.cancelled }
        let requestID = UUID().uuidString
        let replyGeneration = requestGeneration
        let result: String? = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) }
                    catch { return }
                    self?.cancel(requestID: requestID, failure: .provider)
                }
                requests[requestID] = Request(generation: replyGeneration, kind: kind, continuation: continuation, timeout: timeout)
                emit(type: kind == .token ? "identityTokenRequested" : "identityTokenInvalidated",
                     data: ["requestId": requestID, "generation": replyGeneration, "identityIdentifier": identityIdentifier])
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(requestID: requestID, failure: .cancelled) }
        })
        guard generation == identityGeneration, replyGeneration == requestGeneration, !Task.isCancelled else {
            throw PushFailure.cancelled
        }
        return result
    }

    private func cancel(requestID: String, failure: PushFailure) {
        guard let request = requests.removeValue(forKey: requestID) else { return }
        request.timeout.cancel()
        request.continuation.resume(throwing: failure)
    }

    func resolve(requestID: String, generation: String, token: String?, error: Bool) throws {
        guard let request = requests[requestID], request.generation == generation,
              generation == requestGeneration else { throw CekatPushAdapterError(code: "stale_identity_request") }
        if error {
            cancel(requestID: requestID, failure: .provider)
            return
        }
        switch request.kind {
        case .invalidation:
            guard token == nil else {
                cancel(requestID: requestID, failure: .provider)
                throw CekatPushAdapterError(code: "invalid_identity_reply")
            }
        case .token:
            guard let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  token.utf8.count <= 8192,
                  !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                cancel(requestID: requestID, failure: .provider)
                throw CekatPushAdapterError(code: "invalid_identity_reply")
            }
        }
        requests.removeValue(forKey: requestID)
        request.timeout.cancel()
        request.continuation.resume(returning: token)
    }
}

@MainActor private final class CekatAdapterIdentityProvider: IdentityTokenProvider {
    nonisolated let identityIdentifier: String
    private let generation: String
    private let connection: CekatAdapterConnection
    private var invalidationFailed = false
    init(identityIdentifier: String, generation: String, connection: CekatAdapterConnection) {
        self.identityIdentifier = identityIdentifier
        self.generation = generation
        self.connection = connection
    }
    func identityToken() async throws -> String {
        if invalidationFailed {
            invalidationFailed = false
            throw PushFailure.provider
        }
        return try await connection.requestToken(identityIdentifier: identityIdentifier, generation: generation)
    }
    func invalidateIdentityToken() async {
        do { try await connection.invalidateToken(identityIdentifier: identityIdentifier, generation: generation) }
        catch {
            // The native protocol cannot throw from invalidation. This provider alone fails
            // its next token request; an old account cannot cancel a replacement provider.
            invalidationFailed = true
        }
    }
}

extension CekatAdapterConnection {
    func provider(identityIdentifier: String) -> any IdentityTokenProvider {
        CekatAdapterIdentityProvider(identityIdentifier: identityIdentifier, generation: identityGeneration, connection: self)
    }
}
