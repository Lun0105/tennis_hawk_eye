// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TennisCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "TennisCore", targets: ["TennisCore"])],
    targets: [
        // 影像掃描迴圈在 Debug 下會慢數十倍，因此這個套件永遠開最佳化。
        .target(name: "TennisCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .testTarget(name: "TennisCoreTests", dependencies: ["TennisCore"],
                    swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
    ]
)
