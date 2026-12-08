import Foundation
import Testing
import CekatMobile

struct NotificationPayloadTests {
    @Test func acceptsMinimalCustomCategoryWithoutPointerOrLink() throws {
        let payload = try NotificationPayload.parse(["category": "orders.custom"])
        #expect(payload.category == "orders.custom")
        #expect(payload.deepLink == nil)
        #expect(payload.data == ["category": "orders.custom"])
        #expect(payload.transportMessageID == nil)
    }
    @Test(arguments: ["mailto:support@example.com", "tel:+628123456789", "custom://host/path", "not a valid URL", ""])
    func preservesHostOwnedRawLink(_ link: String) throws {
        let payload = try NotificationPayload.parse(["category": "", "deep_link": link])
        #expect(payload.deepLink == link)
    }
    @Test func preservesAllBusinessFieldsWithoutWhitelistOrRenderedLengthAssumptions() throws {
        var raw: [String: String] = ["category": "arbitrary", "title": "custom data", "body": "not provider presentation",
                                    "notification_id": "business-defined", "expires_at": "business-defined", "email": "host-data@example.com"]
        for number in 0..<32 { raw["key\(number)"] = String(repeating: "😀", count: 1100) }
        let payload = try NotificationPayload.parse(raw)
        #expect(payload.data == raw)
    }
    @Test func rejectsNonStringBusinessFieldsAndMissingCategory() {
        #expect(throws: PayloadError.missingCategory) { try NotificationPayload.parse(["order": "42"]) }
        #expect(throws: PayloadError.invalidField) { try NotificationPayload.parse(["category": 1]) }
        #expect(throws: PayloadError.invalidField) { try NotificationPayload.parse(["category": "orders", "nested": ["id": "42"]]) }
    }
    @Test func APNsPresentationAndFirebaseMetadataStayOutsideBusinessData() throws {
        let raw: [AnyHashable: Any] = ["category": "orders", "deep_link": "mailto:help@example.com", "order_number": "ORD-42",
                                       "aps": ["alert": ["title": "Title", "body": "Body"], "category": "APNS_ACTION_CATEGORY", "thread-id": "thread"],
                                       "gcm.message_id": "fcm-message", "google.c.a.e": "1", "google.c.a.c_id": "campaign"]
        let payload = try CekatPushClient.parseRemoteNotification(raw, transportMessageID: "request-id")
        #expect(payload.category == "orders")
        #expect(payload.transportMessageID == "fcm-message")
        #expect(payload.data == ["category": "orders", "deep_link": "mailto:help@example.com", "order_number": "ORD-42"])
    }
    @Test func firebaseImageOptionsDoNotHideDeepLink() throws {
        let raw: [AnyHashable: Any] = [
            "category": "orders", "deep_link": "cekat-sample://orders/ORD-42",
            "image_url": "https://example.com/order.jpg", "aps": ["mutable-content": 1],
            "fcm_options": ["image": "https://example.com/order.jpg"],
            "gcm.message_id": "image-notification"
        ]
        let payload = try CekatPushClient.parseRemoteNotification(raw)
        #expect(payload.deepLink == "cekat-sample://orders/ORD-42")
        #expect(payload.data == ["category": "orders", "deep_link": "cekat-sample://orders/ORD-42", "image_url": "https://example.com/order.jpg"])
        #expect(payload.transportMessageID == "image-notification")
    }
    #if os(iOS)
    @MainActor @Test func adapterMatchesSupportedPayloadShape() {
        let valid = CekatPushAdapter.matchesRemoteNotification(["category": "orders", "aps": ["content-available": 1]])
        let unrelated = CekatPushAdapter.matchesRemoteNotification(["aps": ["alert": "other"]])
        #expect(valid == true)
        #expect(unrelated == false)
        let nested: [String: String] = ["id": "42"]
        let payload: [AnyHashable: Any] = ["category": "orders", "nested": nested]
        #expect(throws: PayloadError.invalidField) { try CekatPushClient.parseRemoteNotification(payload) }
        let matches = CekatPushAdapter.matchesRemoteNotification(payload)
        #expect(matches == false)
    }
    @MainActor @Test func backgroundForwardingCompletesImmediately() {
        var completed = false
        CekatPushAdapter.shared.didReceiveRemoteNotification(["category": "orders", "gcm.message_id": "cold-start-test"]) { result in
            completed = true
            #expect(result == .noData)
        }
        #expect(completed)
    }
    #endif
}
