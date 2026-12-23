// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "diplomat-ui",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "DiplomatUI", targets: ["DiplomatUI"]),
    ],
    targets: [
        .target(name: "DiplomatUI", path: "Sources/DiplomatUI"),
    ]
)
