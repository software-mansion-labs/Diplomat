// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Diplomat",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(path: "../../diplomat-core"),
        .package(path: "../../diplomat-ui"),
    ],
    targets: [
        // The macOS SwiftUI app — a thin UI renderer over the core.
        .executableTarget(
            name: "Diplomat",
            dependencies: [
                .product(name: "DiplomatCore", package: "diplomat-core"),
                .product(name: "DiplomatUI", package: "diplomat-ui"),
            ],
            path: "Sources/Diplomat"
        ),
    ]
)
