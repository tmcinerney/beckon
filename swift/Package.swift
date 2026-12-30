// swift-tools-version: 6.0
import PackageDescription

let kit = Target.Dependency.product(name: "BeckonActions", package: "IntegrationKit")

// Optional integration modules enter through this one composition target.
let coreOnly = Context.environment["BECKON_CORE_ONLY"] == "1"
let bundled: [Target.Dependency] = coreOnly ? [] : ["RexFocus", "OrcaFocus", "ClaudeFocus"]

let package = Package(
    name: "Beckon",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "beckon-preview", targets: ["BeckonPreview"]),
        .executable(name: "beckonctl", targets: ["BeckonCLI"]),
    ],
    dependencies: [.package(path: "IntegrationKit")],
    targets: [
        .target(name: "AppActivation", dependencies: [kit]),
        .testTarget(name: "AppActivationTests", dependencies: ["AppActivation", kit]),
        .target(name: "PadFileCompatibility", dependencies: [kit]),
        .target(name: "ClaudeFocus", dependencies: [kit]),
        .testTarget(name: "ClaudeFocusTests", dependencies: ["ClaudeFocus", kit]),
        .target(name: "IntegrationProcess"),
        .target(name: "OrcaFocus", dependencies: ["AppActivation", "IntegrationProcess", kit]),
        .testTarget(name: "OrcaFocusTests", dependencies: ["OrcaFocus", kit]),
        .target(name: "RexFocus", dependencies: ["PadFileCompatibility", "AppActivation", "IntegrationProcess", kit]),
        .target(name: "CreatorMicroMonitor", dependencies: ["PadFileCompatibility", kit, "AppActivation"]),
        .target(name: "BundledIntegrations", dependencies: [kit, "AppActivation", "PadFileCompatibility"] + bundled,
                swiftSettings: coreOnly ? [.define("CORE_ONLY")] : []),
        .target(name: "BeckonCommands"),
        .testTarget(name: "BeckonCommandsTests", dependencies: ["BeckonCommands"]),
        .executableTarget(name: "BeckonCLI", dependencies: ["BeckonCommands"]),
        .executableTarget(name: "BeckonPreview", dependencies: ["AppActivation", "CreatorMicroMonitor", kit, "BundledIntegrations", "BeckonCommands"]),
        .testTarget(name: "RexFocusTests", dependencies: ["RexFocus", "AppActivation", kit]),
        .testTarget(name: "CreatorMicroMonitorTests", dependencies: ["CreatorMicroMonitor", kit, "RexFocus", "AppActivation", "PadFileCompatibility"]),
        .testTarget(name: "BeckonPreviewTests", dependencies: ["BeckonPreview", "AppActivation", "CreatorMicroMonitor", kit, "RexFocus", "BeckonCommands"]),
    ]
)
