import Foundation
// swift-tools-version: 6.2
import PackageDescription

let brew =
  ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"]
  ?? (FileManager.default.fileExists(atPath: "/opt/homebrew/bin/brew")
    ? "/opt/homebrew" : "/usr/local")
let curl = brew + "/opt/curl"
let package = Package(
  name: "Mountly", platforms: [.macOS("27.0")],
  targets: [
    .target(
      name: "CMount", cSettings: [.unsafeFlags(["-I" + curl + "/include"])],
      linkerSettings: [
        .unsafeFlags(["-L" + curl + "/lib"]), .linkedLibrary("curl"), .linkedLibrary("sqlite3"),
      ]),
    .target(name: "MountCore", dependencies: ["CMount"]),
    .executableTarget(name: "Mountly", dependencies: ["MountCore"]),
    .executableTarget(name: "VolumeExtension", dependencies: ["MountCore"]),
    .testTarget(name: "MountCoreTests", dependencies: ["MountCore"]),
  ])
