// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MiniCare",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MiniCare", targets: ["MiniCare"]),
        .executable(name: "MiniCareMonitor", targets: ["MiniCareMonitor"]),
        .executable(name: "CherryAgent", targets: ["CherryAgent"]),
        .executable(name: "MiniCarePanel", targets: ["MiniCarePanel"]),
        .executable(name: "MiniCarePrivilegedHelper", targets: ["MiniCarePrivilegedHelper"])
    ],
    targets: [
        .testTarget(name: "MiniCareCoreTests", dependencies: ["MiniCareCore"]),
        .target(name: "CNativeSensors", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Security"), .linkedFramework("ServiceManagement")]),
        .target(name: "MiniCareCore", dependencies: ["CNativeSensors"], linkerSettings: [.linkedFramework("ServiceManagement"), .linkedFramework("Security")]),
        .target(name: "MiniCareUI", dependencies: ["MiniCareCore"]),
        .executableTarget(name: "MiniCarePrivilegedHelper", dependencies: ["CNativeSensors"], exclude: ["Info.plist", "launchd.plist"], linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("Security"),
            .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/MiniCarePrivilegedHelper/Info.plist", "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__launchd_plist", "-Xlinker", "Sources/MiniCarePrivilegedHelper/launchd.plist"])
        ]),
        .systemLibrary(name: "CSQLite"),
        .systemLibrary(name: "CArchive"),
        .target(name: "CherryToolsCore", dependencies: ["CArchive", "CNativeSensors"]),
        .target(name: "CherryToolsRuntime", dependencies: ["CherryToolsCore", "MiniCareUI"]),
        .executableTarget(name: "CherryAgent", dependencies: ["CherryToolsCore", "CherryToolsRuntime"], linkerSettings: [.linkedFramework("ApplicationServices")]),
        .executableTarget(name: "MiniCare", dependencies: ["MiniCareCore", "MiniCareUI", "CSQLite", "CherryToolsCore", "CherryToolsRuntime"], linkerSettings: [.linkedFramework("ServiceManagement")]),
        .executableTarget(name: "MiniCareMonitor", dependencies: ["MiniCareCore"]),
        .executableTarget(name: "MiniCarePanel", dependencies: ["MiniCareCore", "MiniCareUI"])
    ],
    swiftLanguageModes: [.v6]
)
