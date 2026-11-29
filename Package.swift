// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "ClaudeSwitcher",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SwitcherCore", targets: ["SwitcherCore"]),
    ],
    targets: [
        // The app itself is built by ClaudeSwitcher.xcodeproj (project.yml),
        // which App Intents need; this package holds its core and the tests.
        .target(name: "SwitcherCore", dependencies: ["CResponsibility"], swiftSettings: strict),
        // macOS functions the SDK has no header for.
        .target(name: "CResponsibility", cSettings: [.enableWarning("all"), .enableWarning("extra"), .treatAllWarnings(as: .error)]),
        .testTarget(
            name: "SwitcherCoreTests",
            dependencies: ["SwitcherCore", "CResponsibility"],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
