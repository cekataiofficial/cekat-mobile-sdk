import Foundation

/// The single-image payload understood by the notification service extension.
public struct CekatRichNotificationPayload {
    public let imageURL: URL?

    public init(userInfo: [AnyHashable: Any]) {
        guard userInfo["layout"] as? String == "image" else {
            imageURL = nil
            return
        }
        let fcmOptions = userInfo["fcm_options"] as? [String: Any]
        let image = (userInfo["image_url"] as? String) ?? (fcmOptions?["image"] as? String)
        imageURL = image.flatMap(Self.safeImageURL)
    }

    static func safeImageURL(_ value: String) -> URL? {
        guard value.utf8.count <= 1024, let url = URL(string: value),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}
