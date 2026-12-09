import Foundation
import CoreFoundation

/// Stable bridge errors contain no provider tokens or untrusted server messages.
public struct CekatPushAdapterError: Error, LocalizedError, Sendable {
    public let code: String
    public var errorDescription: String? { code }
    public init(code: String) { self.code = code }
}

struct CekatAdapterConfiguration: Equatable, Sendable {
    let native: PushClientConfiguration
    let metadataKeys: [String]

    init(_ map: [String: Any], applicationIdentifier: String, debugBuild: Bool) throws {
        guard let base = map["baseUrl"] as? String, let url = URL(string: base),
              let appKey = map["appKey"] as? String, let sdkKey = map["sdkKey"] as? String else {
            throw CekatPushAdapterError(code: "invalid_configuration")
        }
        let keys: [String]
        if let value = map["eventMetadataKeys"], !(value is NSNull) {
            guard let supplied = value as? [String] else { throw CekatPushAdapterError(code: "invalid_metadata_keys") }
            keys = supplied
        } else { keys = [] }
        guard keys.count <= 16, Set(keys).count == keys.count,
              keys.allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw CekatPushAdapterError(code: "invalid_metadata_keys")
        }
        func option(_ key: String, default fallback: Bool) throws -> Bool {
            guard let value = map[key], !(value is NSNull) else { return fallback }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw CekatPushAdapterError(code: "invalid_configuration")
            }
            return number.boolValue
        }
        native = try PushClientConfiguration(baseURL: url, appKey: appKey, sdkKey: sdkKey,
            applicationIdentifier: applicationIdentifier,
            disableTrackDeviceInfo: option("disableTrackDeviceInfo", default: false),
            analyticsEnabled: option("analyticsEnabled", default: true),
            attributionEnabled: option("attributionEnabled", default: true),
            automaticPageTrackingEnabled: option("automaticPageTrackingEnabled", default: true),
            pushEnabled: option("pushEnabled", default: true))
        do { try native.validate(runtimeApplicationIdentifier: applicationIdentifier, debugBuild: debugBuild) }
        catch { throw CekatPushAdapterError(code: "invalid_configuration") }
        metadataKeys = keys.sorted()
    }
}

@MainActor enum CekatAdapterWire {
    static let maximumPreferenceVersion = 9_007_199_254_740_991

    static func identity(_ map: [String: Any]) throws -> PushIdentity {
        guard let name = map["displayName"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CekatPushAdapterError(code: "invalid_identity")
        }
        func optionalString(_ key: String) throws -> String? {
            guard let value = map[key], !(value is NSNull) else { return nil }
            guard let string = value as? String else { throw CekatPushAdapterError(code: "invalid_identity") }
            return string
        }
        let email = try optionalString("email")
        let phone = try optionalString("phone")
        guard email.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) == true ||
              phone.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) == true else {
            throw CekatPushAdapterError(code: "invalid_identity")
        }
        return PushIdentity(displayName: name, email: email, phone: phone)
    }

    static func preferences(_ map: [String: Any]) throws -> [String: Bool] {
        guard map.count <= 32 else { throw CekatPushAdapterError(code: "invalid_preferences") }
        var result: [String: Bool] = [:]
        for (key, value) in map {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw CekatPushAdapterError(code: "invalid_preferences")
            }
            result[key] = number.boolValue
        }
        return result
    }

    static func metadata(_ map: [String: Any]) throws -> [String: String] {
        guard map.count <= 16, let result = map as? [String: String] else {
            throw CekatPushAdapterError(code: "invalid_metadata")
        }
        return result
    }

    static func state(_ state: PushState, operation: String, observedAt: String?) throws -> [String: Any] {
        guard (0...maximumPreferenceVersion).contains(state.preferenceVersion) else {
            throw CekatPushAdapterError(code: "preference_version_overflow")
        }
        let provider: String
        switch state.provider {
        case .unavailable: provider = "unavailable"
        case .waitingForAPNs: provider = "waiting_for_apns"
        case .fetching: provider = "fetching"
        case .ready: provider = "ready"
        case .failed: provider = "failed"
        }
        return ["installationId": state.installationID?.uuidString.lowercased() as Any? ?? NSNull(),
                "appId": state.appID?.uuidString.lowercased() as Any? ?? NSNull(),
                "preferenceVersion": state.preferenceVersion,
                "initialization": state.initialization.rawValue,
                "provider": provider,
                "association": state.association.rawValue,
                "sync": state.synchronization.rawValue,
                "authorization": state.authorization.rawValue,
                "displayCapability": state.displayCapability.rawValue,
                "channelStates": [String: String](),
                "observedAt": observedAt as Any? ?? NSNull(),
                "error": state.error.map { failure($0, operation: operation) } as Any? ?? NSNull()]
    }

    static func failure(_ failure: PushFailure, operation: String) -> [String: Any] {
        let code: String
        var status: Int?
        var nativeCode: String?
        switch failure {
        case .notInitialized: code = "not_initialized"
        case .configurationChanged: code = "configuration_changed"
        case .storage: code = "storage"
        case .providerNotConfigured: code = "provider_not_configured"
        case .waitingForAPNs: code = "waiting_for_apns"
        case .provider: code = "provider"
        case .permission: code = "permission"
        case .network: code = "network"
        case .invalidResponse: code = "invalid_response"
        case .invalidMetadata: code = "invalid_metadata"
        case .invalidPreferences: code = "invalid_preferences"
        case .cancelled: code = "cancelled"
        case .applicationIDNotRegistered: code = "application_id_not_registered"
        case .applicationIDMismatch: code = "application_id_mismatch"
        case .http(let httpStatus, let serverCode):
            code = "http_error"
            status = httpStatus
            if let serverCode, serverCode.utf8.count <= 64,
               serverCode.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) {
                nativeCode = serverCode
            }
        }
        return ["code": code, "operation": operation,
                "httpStatus": status as Any? ?? NSNull(), "nativeCode": nativeCode as Any? ?? NSNull()]
    }

    static func open(_ open: NotificationOpen) -> [String: Any] {
        ["payload": ["data": open.payload.data,
                     "category": open.payload.category as Any? ?? NSNull(),
                     "deepLink": open.payload.deepLink as Any? ?? NSNull()],
         "actionIdentifier": open.actionIdentifier as Any? ?? NSNull()]
    }
}
