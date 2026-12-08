import Foundation
import Testing
import CekatRichNotifications
#if os(iOS)
import UserNotifications
#endif

struct CekatRichNotificationPayloadTests {
    @Test func parsesDirectAPNsAndFirebaseImagePayloads() {
        let image = "https://cdn.example.com/order.jpg"
        let direct: [AnyHashable: Any] = [
            "cekat": "1", "layout": "image", "image_url": image,
            "deep_link": "cekat-sample://orders/42", "aps": ["mutable-content": 1]
        ]
        let firebase: [AnyHashable: Any] = [
            "cekat": "1", "layout": "image", "image_url": image,
            "deep_link": "cekat-sample://orders/42", "fcm_options": ["image": image]
        ]
        #expect(CekatRichNotificationPayload(userInfo: direct).imageURL?.absoluteString == image)
        #expect(CekatRichNotificationPayload(userInfo: firebase).imageURL?.absoluteString == image)
    }

    @Test func acceptsFirebaseImageOptionForImageLayout() {
        let payload: [AnyHashable: Any] = [
            "layout": "image", "fcm_options": ["image": "https://cdn.example.com/order.png"]
        ]
        #expect(CekatRichNotificationPayload(userInfo: payload).imageURL?.absoluteString == "https://cdn.example.com/order.png")
    }

    @Test(arguments: ["carousel", "timer", "basic", "unknown", ""])
    func ignoresUnsupportedLayoutsEvenWithImages(_ layout: String) {
        let payload: [AnyHashable: Any] = [
            "layout": layout, "image_url": "https://cdn.example.com/order.jpg",
            "carousel_images": "[\"https://cdn.example.com/other.jpg\"]",
            "fcm_options": ["image": "https://cdn.example.com/order.jpg"]
        ]
        #expect(CekatRichNotificationPayload(userInfo: payload).imageURL == nil)
    }

    @Test func ignoresMissingLayoutOrImage() {
        #expect(CekatRichNotificationPayload(userInfo: ["image_url": "https://cdn.example.com/a.jpg"]).imageURL == nil)
        #expect(CekatRichNotificationPayload(userInfo: ["layout": "image"]).imageURL == nil)
        #expect(CekatRichNotificationPayload(userInfo: ["layout": "image", "image_url": 42]).imageURL == nil)
    }

    @Test(arguments: [
        "http://cdn.example.com/a.jpg", "file:///tmp/a.jpg", "https:///a.jpg",
        "https://user@cdn.example.com/a.jpg", "https://user:password@cdn.example.com/a.jpg",
        "not a URL", "", "https://cdn.example.com/" + String(repeating: "a", count: 1024)
    ])
    func rejectsUnsafeImageURLs(_ image: String) {
        let payload: [AnyHashable: Any] = ["layout": "image", "image_url": image]
        #expect(CekatRichNotificationPayload(userInfo: payload).imageURL == nil)
    }

    @Test func topLevelImageTakesPrecedenceOverFirebaseOption() {
        let payload: [AnyHashable: Any] = [
            "layout": "image", "image_url": "http://cdn.example.com/insecure.jpg",
            "fcm_options": ["image": "https://cdn.example.com/other.jpg"]
        ]
        #expect(CekatRichNotificationPayload(userInfo: payload).imageURL == nil)
    }
}

#if os(iOS)
struct CekatRichNotificationServiceTests {
    @Test(arguments: ["carousel", "timer", "basic"])
    func unsupportedLayoutsPreserveOriginalNotification(_ layout: String) {
        let content = UNMutableNotificationContent()
        content.title = "Sale"
        content.body = "Original body"
        content.categoryIdentifier = "existing-category"
        content.threadIdentifier = "orders"
        content.userInfo = [
            "cekat": "1", "layout": layout, "image_url": "https://cdn.example.com/a.jpg",
            "deep_link": "cekat-sample://orders/42", "timer_end": "2000-01-01T00:00:00Z",
            "timer_on_end": "replace", "timer_replacement_body": "Replacement"
        ]
        let request = UNNotificationRequest(identifier: "id", content: content, trigger: nil)
        let service = CekatRichNotificationService()
        var received: UNNotificationContent?
        var calls = 0
        service.didReceive(request) { result in
            calls += 1
            received = result
        }
        service.serviceExtensionTimeWillExpire()
        #expect(calls == 1)
        #expect(received?.title == "Sale")
        #expect(received?.body == "Original body")
        #expect(received?.categoryIdentifier == "existing-category")
        #expect(received?.threadIdentifier == "orders")
        #expect(received?.userInfo["deep_link"] as? String == "cekat-sample://orders/42")
        #expect(received?.userInfo["layout"] as? String == layout)
        #expect(received?.attachments.isEmpty == true)
    }

    @Test func leavesUnmarkedNotificationsUnchanged() {
        let content = UNMutableNotificationContent()
        content.body = "Original body"
        content.userInfo = ["layout": "image", "image_url": "https://cdn.example.com/a.jpg"]
        let request = UNNotificationRequest(identifier: "id", content: content, trigger: nil)
        var received: UNNotificationContent?
        CekatRichNotificationService().didReceive(request) { received = $0 }
        #expect(received?.body == "Original body")
        #expect(received?.userInfo["image_url"] as? String == "https://cdn.example.com/a.jpg")
        #expect(received?.attachments.isEmpty == true)
    }
}
#endif
