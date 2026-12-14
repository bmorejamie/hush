// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Hush",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Hush", targets: ["HushApp"])
    ],
    targets: [
        .target(
            name: "HushCore",
            path: "Sources/HushCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
                .linkedFramework("ScriptingBridge"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "HushApp",
            dependencies: ["HushCore"],
            path: "Sources/HushApp",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
