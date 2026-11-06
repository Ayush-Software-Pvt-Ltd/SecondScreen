// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SecondScreen",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SecondScreen", targets: ["SecondScreen"]),
    ],
    targets: [
        // Thin Objective-C wrapper around the private CoreGraphics virtual display API.
        // All private classes are resolved at runtime so a missing symbol can never stop the app from launching.
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("Foundation")]
        ),
        // IOKit (IOUSBLib) based Android Open Accessory host implementation.
        .target(
            name: "CUSBAccessory",
            path: "Sources/CUSBAccessory",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation"), .linkedFramework("Foundation")]
        ),
        // Everything that is not UI: protocol, crypto, transports, video pipeline, host and display engines.
        .target(
            name: "SecondScreenKit",
            dependencies: ["CVirtualDisplay", "CUSBAccessory"],
            path: "Sources/SecondScreenKit",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Network"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "SecondScreen",
            dependencies: ["SecondScreenKit"],
            path: "Sources/SecondScreen",
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .testTarget(
            name: "SecondScreenKitTests",
            dependencies: ["SecondScreenKit"],
            path: "Tests/SecondScreenKitTests"
        ),
    ]
)
