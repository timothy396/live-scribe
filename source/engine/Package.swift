// swift-tools-version: 6.0
import PackageDescription
let package = Package(
  name: "diar",
  platforms: [.macOS(.v15)],
  dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.7")],
  targets: [
    .executableTarget(name: "diartest", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]),
    .executableTarget(
      name: "livescribe",
      dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
      swiftSettings: [.swiftLanguageMode(.v5)],
      linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "../Info.plist"])]
    ),
  ]
)
