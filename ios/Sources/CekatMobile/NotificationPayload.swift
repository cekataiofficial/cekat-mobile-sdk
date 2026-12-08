import Foundation

/// Flat rendered template data. Presentation and APNs/Firebase transport fields are separate.
public struct NotificationPayload: Equatable, Sendable {
    public let category: String
    /// Raw template value; the host decides whether and how it is safe to navigate.
    public let deepLink: String?
    public let data: [String: String]
    /// Provider identity is only for local dedupe. It is never a Pushapp event/message ID.
    public let transportMessageID: String?

    public static func parse(_ raw: [AnyHashable: Any], transportMessageID: String? = nil) throws -> Self {
        let data = try raw.reduce(into: [String: String]()) { result, entry in
            guard let key = entry.key as? String, let value = entry.value as? String else { throw PayloadError.invalidField }
            result[key] = value
        }
        guard let category = data["category"] else { throw PayloadError.missingCategory }
        return Self(category: category, deepLink: data["deep_link"], data: data, transportMessageID: transportMessageID)
    }
}

public enum PayloadError: Error, Equatable, Sendable { case missingCategory, invalidField }
