// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Wakamurasaki",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "WakamurasakiCore", targets: ["WakamurasakiCore"]),
        .executable(name: "wakamurasaki-cli", targets: ["WakamurasakiCLI"]),
        .executable(name: "Wakamurasaki", targets: ["WakamurasakiIME"])
    ],
    targets: [
        .target(
            name: "CWakamurasakiBLAS",
            path: "Sources/CWakamurasakiBLAS",
            cSettings: [
                .define("ACCELERATE_NEW_LAPACK")
            ],
            linkerSettings: [
                .linkedFramework("Accelerate")
            ]
        ),
        .target(
            name: "WakamurasakiCore",
            dependencies: ["CWakamurasakiBLAS"],
            path: "Sources/WakamurasakiCore",
            linkerSettings: [
                .linkedFramework("Accelerate")
            ]
        ),
        .executableTarget(
            name: "WakamurasakiCLI",
            dependencies: ["WakamurasakiCore"],
            path: "Sources/WakamurasakiCLI"
        ),
        .executableTarget(
            name: "WakamurasakiIME",
            dependencies: ["WakamurasakiCore"],
            path: "Sources/WakamurasakiIME",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("InputMethodKit")
            ]
        ),
        .testTarget(
            name: "WakamurasakiTests",
            dependencies: ["WakamurasakiCore"],
            path: "Tests/WakamurasakiTests"
        )
    ]
)
