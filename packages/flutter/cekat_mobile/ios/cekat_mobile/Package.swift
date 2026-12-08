// swift-tools-version: 6.0
import PackageDescription
import Foundation

// The published plugin bundles the CekatMobile core in Sources/CekatMobile
// (scripts/release/bundle-ios-core.sh copies it at release). Without that copy, as in this repository,
// the core comes from the SDK checkout: CEKAT_CORE_PATH, or the repository root.
let pluginDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let corePathOverride = ProcessInfo.processInfo.environment["CEKAT_CORE_PATH"]
let bundledCore = corePathOverride == nil
    && FileManager.default.fileExists(atPath: pluginDirectory.appendingPathComponent("Sources/CekatMobile").path)

var dependencies: [Package.Dependency] = [.package(name: "FlutterFramework", path: "../FlutterFramework")]
var targets: [Target] = []
let core: Target.Dependency
if bundledCore {
    // Same Firebase range as the SDK's root Package.swift.
    dependencies.append(.package(url: "https://github.com/firebase/firebase-ios-sdk.git", "11.15.0"..<"14.0.0"))
    targets.append(.target(name: "CekatMobile", dependencies: [
        .product(name: "FirebaseCore", package: "firebase-ios-sdk"),
        .product(name: "FirebaseMessaging", package: "firebase-ios-sdk"),
    ], path: "Sources/CekatMobile", resources: [.process("PrivacyInfo.xcprivacy")]))
    core = "CekatMobile"
} else {
    dependencies.append(.package(name: "CekatMobile", path: corePathOverride ?? "../../../../.."))
    core = .product(name: "CekatMobile", package: "CekatMobile")
}
targets.append(.target(
    name: "cekat_mobile",
    dependencies: [core, .product(name: "FlutterFramework", package: "FlutterFramework")],
    path: "Sources/cekat_mobile",
    swiftSettings: [.swiftLanguageMode(.v5)]
))

let package = Package(
    name: "cekat_mobile",
    platforms: [.iOS(.v15)],
    products: [.library(name: "cekat-mobile", targets: ["cekat_mobile"])],
    dependencies: dependencies,
    targets: targets
)
