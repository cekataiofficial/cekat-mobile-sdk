#if os(iOS)
import Foundation
import Testing
import UserNotifications
@testable import CekatMobile

struct IOSPushAdapterTests {
    @Test @MainActor func foregroundRecommendationRespectsSystemSettings() {
        #expect(CekatPushClient.foregroundPresentation(authorization: .denied, alertsEnabled: true, soundsEnabled: true).isEmpty)
        #expect(CekatPushClient.foregroundPresentation(authorization: .notDetermined, alertsEnabled: true, soundsEnabled: true).isEmpty)
        #expect(CekatPushClient.foregroundPresentation(authorization: .authorized, alertsEnabled: true, soundsEnabled: true) == [.banner, .list, .sound])
        #expect(CekatPushClient.foregroundPresentation(authorization: .provisional, alertsEnabled: true, soundsEnabled: false) == [.banner, .list])
        #expect(CekatPushClient.foregroundPresentation(authorization: .authorized, alertsEnabled: false, soundsEnabled: true) == [.sound])
    }

    @Test @MainActor func apnsEnvironmentRequiresExplicitHostSetting() throws {
        #expect(try IOSPushPlatform.apnsEnvironment(infoValue: "sandbox") == .sandbox)
        #expect(try IOSPushPlatform.apnsEnvironment(infoValue: "production") == .production)
        let values: [Any?] = [nil, "", "development", "Production", "$(CEKAT_APNS_DELIVERY_ENVIRONMENT)", 1]
        for value in values {
            #expect(throws: PushFailure.providerNotConfigured) {
                try IOSPushPlatform.apnsEnvironment(infoValue: value)
            }
        }
    }

}
#endif
