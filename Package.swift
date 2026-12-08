// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CekatMobile",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "CekatMobile", targets: ["CekatMobile"]),
        .library(name: "CekatRichNotifications", targets: ["CekatRichNotifications"]),
    ],
    dependencies: [
        // A range, not a pin: an app can hold only one Firebase version, and it is usually chosen by the
        // app's other Firebase libraries. CI builds against both ends; raise the bound after a new major passes.
        .package(url: "https://github.com/firebase/firebase-ios-sdk.git", "11.15.0"..<"14.0.0"),
    ],
    targets: [
        .target(name: "CekatMobile", dependencies: [
            .product(name: "FirebaseCore", package: "firebase-ios-sdk", condition: .when(platforms: [.iOS])),
            .product(name: "FirebaseMessaging", package: "firebase-ios-sdk", condition: .when(platforms: [.iOS])),
        ], path: "ios/Sources/CekatMobile", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "CekatMobileTests", dependencies: ["CekatMobile"], path: "ios/Tests/CekatMobileTests"),
        .target(name: "CekatRichNotifications", path: "ios/Sources/CekatRichNotifications"),
        .testTarget(name: "CekatRichNotificationsTests", dependencies: ["CekatRichNotifications"], path: "ios/Tests/CekatRichNotificationsTests"),
    ]
)
