// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FastCut",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "FastCut", targets: ["FastCut"])
    ],
    targets: [
        .executableTarget(
            name: "FastCut",
            path: "FastCut",
            exclude: ["Resources"]
        ),
        .testTarget(
            name: "FastCutTests",
            dependencies: ["FastCut"],
            path: "Tests/FastCutTests"
        )
    ]
)
