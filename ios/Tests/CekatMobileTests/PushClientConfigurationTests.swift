import Foundation
import Testing
import CekatMobile

struct PushClientConfigurationTests {
    private func configuration(_ url: String = "https://api.example.com") -> PushClientConfiguration {
        PushClientConfiguration(baseURL: URL(string: url)!, appKey: "app_test", sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test")
    }

    @Test(arguments: ["https:relative-path", "https:///v1", "https://user:pass@api.example.com", "https://api.example.com#fragment", "https://api.example.com?route=/other", "https://api.example.com:0", "https://api.example.com:65536", "https://api.example.com:"])
    func rejectsUnusableAPIURL(_ url: String) {
        #expect(throws: PushConfigurationError.invalidAPIURL) { try configuration(url).validate(runtimeApplicationIdentifier: "dev.test", debugBuild: true) }
    }

    @Test(arguments: ["http://localhost:8080", "http://127.0.0.1:8080", "http://[::1]:8080"])
    func loopbackRequiresDebug(_ url: String) throws {
        try configuration(url).validate(runtimeApplicationIdentifier: "dev.test", debugBuild: true)
        #expect(throws: PushConfigurationError.insecureAPIURL) { try configuration(url).validate(runtimeApplicationIdentifier: "dev.test", debugBuild: false) }
    }

    @Test func rejectsRemoteHTTPAndPackageMismatch() {
        #expect(throws: PushConfigurationError.insecureAPIURL) { try configuration("http://api.example.com").validate(runtimeApplicationIdentifier: "dev.test", debugBuild: true) }
        #expect(throws: PushConfigurationError.applicationIdentifierMismatch) { try configuration().validate(runtimeApplicationIdentifier: "dev.other", debugBuild: false) }
    }

    @Test func deviceInfoOptionDefaultsForLegacyConfiguration() throws {
        let legacy = Data(#"{"baseURL":"https://api.example.com","appKey":"app_test","sdkKey":"sdk_v1_test","applicationIdentifier":"dev.test"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(PushClientConfiguration.self, from: legacy)
        #expect(!decodedLegacy.disableTrackDeviceInfo)
        let optedOut = PushClientConfiguration(baseURL: URL(string: "https://api.example.com")!, appKey: "app_test",
                                               sdkKey: "sdk_v1_test", applicationIdentifier: "dev.test", disableTrackDeviceInfo: true)
        #expect(try JSONDecoder().decode(PushClientConfiguration.self, from: JSONEncoder().encode(optedOut)) == optedOut)
    }

}
