// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BeckonIntegrationKit",
    platforms: [.macOS(.v13)],
    products: [.library(name: "BeckonActions", targets: ["BeckonActions"])],
    targets: [.target(name: "BeckonActions")]
)
