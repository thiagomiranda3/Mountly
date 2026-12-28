import AppKit
import Darwin
import Foundation

// Only for a locally built, pre-verified Mountly bundle. Refuse an unrelated
// directory, a running installation, or a destination replaced during staging.
struct InstallError: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}
struct Identity: Equatable {
  let device: dev_t
  let inode: ino_t
  init(_ url: URL) throws {
    var s = stat()
    guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid() else {
      throw InstallError("Expected an owned application directory.")
    }
    device = s.st_dev
    inode = s.st_ino
  }
}
func verify(_ url: URL) throws {
  let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
  let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  guard info?["CFBundleIdentifier"] as? String == "io.github.thiagomiranda3.Mountly",
    info?["CFBundleExecutable"] as? String == "Mountly"
  else {
    throw InstallError("Refusing to replace a different application.")
  }
  let check = Process()
  check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
  check.arguments = ["--verify", "--deep", "--strict", url.path]
  try check.run()
  check.waitUntilExit()
  guard check.terminationStatus == 0 else { throw InstallError("Application verification failed.") }
}
func replace() throws {
  guard CommandLine.arguments.count == 3 else {
    throw InstallError("Use scripts/install.sh --replace")
  }
  let fm = FileManager.default
  let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  let target = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
  guard target.lastPathComponent == "Mountly.app" else {
    throw InstallError("Invalid installation path.")
  }
  let old = try Identity(target)
  guard old != (try Identity(source)) else {
    throw InstallError("Source and destination coincide.")
  }
  try verify(target)
  try verify(source)
  let staging = target.deletingLastPathComponent().appendingPathComponent(
    ".mountly-" + UUID().uuidString)
  try fm.createDirectory(
    at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  let staged = staging.appendingPathComponent("Mountly.app")
  var swapped = false
  defer {
    // Never discard the original if the exchange cannot be reversed.
    if !swapped { try? fm.removeItem(at: staging) }
  }
  try fm.copyItem(at: source, to: staged)
  let fresh = try Identity(staged)
  try verify(staged)
  let running = NSRunningApplication.runningApplications(
    withBundleIdentifier: "io.github.thiagomiranda3.Mountly")
  guard
    !running.contains(where: {
      $0.bundleURL?.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path
    })
  else {
    throw InstallError("Quit Mountly before replacing the installed app.")
  }
  guard try Identity(target) == old, renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0
  else {
    throw InstallError("Unable to exchange the two bundles.")
  }
  swapped = true
  do {
    guard try Identity(target) == fresh, try Identity(staged) == old else {
      throw InstallError("Unexpected application change.")
    }
    try verify(target)
  } catch {
    if renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) != 0 {
      throw InstallError("Could not roll back. Preserved both bundles. Inspect " + staging.path)
    }
    swapped = false
    throw error
  }
  try fm.removeItem(at: staged)
  try fm.removeItem(at: staging)
}
do { try replace() } catch {
  fputs("Installation failed: " + String(describing: error) + "\n", stderr)
  exit(1)
}
