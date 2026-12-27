// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LotroLauncher",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "LotroKit"),
        .executableTarget(name: "LotroLauncher", dependencies: ["LotroKit"]),
        .executableTarget(name: "lotro-probe", dependencies: ["LotroKit"]),
        .testTarget(name: "LotroKitTests", dependencies: ["LotroKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "LotroLauncherTests", dependencies: ["LotroLauncher", "LotroKit"]),
    ]
)
