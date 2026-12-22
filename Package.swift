// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ConnorGraphAgentMac",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ConnorGraphCore", targets: ["ConnorGraphCore"]),
        .library(name: "ConnorGraphMemory", targets: ["ConnorGraphMemory"]),
        .library(name: "ConnorGraphStore", targets: ["ConnorGraphStore"]),
        .library(name: "ConnorGraphSearch", targets: ["ConnorGraphSearch"]),
        .library(name: "ConnorGraphAgent", targets: ["ConnorGraphAgent"]),
        .library(name: "ConnorGraphAppSupport", targets: ["ConnorGraphAppSupport"]),
        .library(name: "ConnorGraphBase", targets: ["ConnorGraphBase"]),
        .executable(name: "connor-graph-agent-mac", targets: ["ConnorGraphAgentMac"]),
        .executable(name: "connor", targets: ["ConnorCLI"])
    ],
    dependencies: [
        .package(path: "Vendor/MailCoreSPM"),
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.7.5")
    ],
    targets: [
        .target(name: "FinanceCore"),
        .testTarget(name: "FinanceCoreTests", dependencies: ["FinanceCore"], resources: [.copy("ledger-v1.json"), .copy("envelope-v1.json"), .copy("scenarios-v1.json"), .copy("operation-digests-v1.json"), .copy("posting-pages-v1.json"), .copy("blob-v1.json"), .copy("original-retirement-v1.json"), .copy("claims-v1.json"), .copy("schedule-v1.json"), .copy("valuation-v1.json"), .copy("receipt-fields-v1.json"), .copy("package-v1.json"), .copy("original-interop-v1.json"), .copy("original-backup-v1.json"), .copy("backup-v1.json"), .copy("workbook-v1.json"), .copy("receipt-pair-v1.json"), .copy("portfolio-fx-v1.json"), .copy("bank-v1.csv"), .copy("wechat-v1.csv"), .copy("alipay-v1.csv"), .copy("interop")]),
        .target(name: "ConnorGraphCore"),
        .target(name: "ConnorGraphMemory", dependencies: ["ConnorGraphCore"]),
        .target(
            name: "ConnorGraphStore",
            dependencies: ["ConnorGraphCore", "ConnorGraphMemory", "ConnorGraphSearch"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "ConnorGraphSearch", dependencies: ["ConnorGraphCore", "ConnorGraphMemory"]),
        .target(name: "ConnorGraphAgent", dependencies: ["ConnorGraphCore", "ConnorGraphMemory", "ConnorGraphSearch", .product(name: "SwiftSoup", package: "SwiftSoup")]),
        .target(
            name: "ConnorGraphAppSupport",
            dependencies: [
                "ConnorGraphCore",
                "ConnorGraphMemory",
                "ConnorGraphStore",
                "ConnorGraphSearch",
                "ConnorGraphAgent",
                "ConnorGraphBase",
                "FinanceCore",
                .product(name: "MailCore", package: "MailCoreSPM")
            ],
            resources: [
                .copy("Resources/Skills"),
                .copy("Resources/ModelCatalog"),
                .copy("Resources/Calendar")
            ],
            linkerSettings: [
                .linkedFramework("EventKit"),
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("Contacts"),
                .linkedFramework("CoreSpotlight"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "ConnorGraphAgentMac",
            dependencies: ["ConnorGraphAgent", "ConnorGraphStore", "ConnorGraphAppSupport", "FinanceCore"],
            exclude: ["Info.plist"],
            resources: [
                .process("Assets.xcassets"),
                .process("zh-Hans.lproj"),
                .copy("Resources/Readability.js")
            ],
            linkerSettings: [
                .linkedFramework("WebKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("EventKit"),
                .linkedFramework("Contacts"),
                .linkedLibrary("z"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/ConnorGraphAgentMac/Info.plist"
                ])
            ]
        ),
        .executableTarget(
            name: "ConnorCLI",
            dependencies: ["ConnorGraphAppSupport", "ConnorGraphCore"]
        ),
        .target(
            name: "ConnorGraphBase",
            resources: [
                .copy("Resources/Contracts")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(name: "ConnorGraphCoreTests", dependencies: ["ConnorGraphCore"]),
        .testTarget(name: "ConnorGraphMemoryTests", dependencies: ["ConnorGraphMemory", "ConnorGraphStore"]),
        .testTarget(name: "ConnorGraphStoreTests", dependencies: ["ConnorGraphStore", "ConnorGraphCore"]),
        .testTarget(name: "ConnorGraphSearchTests", dependencies: ["ConnorGraphSearch"]),
        .testTarget(name: "ConnorGraphAgentTests", dependencies: ["ConnorGraphAgent"]),
        .testTarget(name: "ConnorGraphAgentMacTests", dependencies: ["ConnorGraphAgentMac"]),
        .testTarget(name: "ConnorGraphAppSupportTests", dependencies: ["ConnorGraphAppSupport"], resources: [.copy("Fixtures/LegacyOffice"), .copy("Fixtures/SessionSync")]),
        .testTarget(name: "ConnorGraphBaseTests",
                    dependencies: ["ConnorGraphBase"],
                    resources: [.copy("Golden"), .copy("GoldenSync")])
    ]
)
