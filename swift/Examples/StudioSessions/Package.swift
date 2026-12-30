// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioSessions",
    platforms: [.macOS(.v13)],
    products: [.library(name: "StudioSessions", targets: ["StudioSessions"])],
    dependencies: [.package(path: "../../IntegrationKit")],
    targets: [
        .target(name: "StudioSessions", dependencies: [.product(name: "BeckonActions", package: "IntegrationKit")])
    ]
)
