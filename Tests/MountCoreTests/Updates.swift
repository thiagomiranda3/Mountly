import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func releaseNumbersAndSource() throws {
  for value in [
    "", "1", "1.2", "1.2.3-rc.1", "0.1.2+4", "v1.2.3", "1.02.0", "0.0.01",
    "-1.3.4", "000.0.0", "1.2.3 ", "1.2.3.4", "1.0.0\n", "1.2.4294967296", "+1.0.0",
  ] {
    #expect(ReleaseVersion(value) == nil)
  }
  let version = try #require(ReleaseVersion("1.10.0"))
  #expect(version.newer(than: "1.9.9", channel: ""))
  #expect(version.newer(than: "1.10.0", channel: "rc.3"))
  #expect(!version.newer(than: "1.10.0", channel: ""))
  #expect(!version.newer(than: "1.10.1", channel: ""))
  #expect(!version.newer(than: "", channel: ""))
  let publisher: [String: Any] = ["id": ReleaseCatalog.publisherID, "login": "thiagomiranda3"]
  let repo: [String: Any] = [
    "id": ReleaseCatalog.repositoryID, "full_name": ReleaseCatalog.repository,
    "archived": false, "disabled": false, "owner": publisher, "visibility": "public",
  ]
  let asset: [String: Any] = [
    "name": "Mountly-1.10.0-" + ReleaseCatalog.architecture + ".dmg",
    "uploader": publisher, "state": "uploaded", "size": 512, "id": 12345,
    "browser_download_url": "https://example.invalid/never-open",
    "digest": "sha256:" + String(repeating: "b4", count: 32),
  ]
  let release: [String: Any] = [
    "tag_name": "v1.10.0", "author": publisher, "immutable": true,
    "draft": false, "prerelease": false, "assets": [asset],
  ]
  func inspect(_ repository: [String: Any], _ releases: [[String: Any]]) throws -> ReleaseCatalog
    .Offer?
  {
    try ReleaseCatalog.inspect(
      repository: JSONSerialization.data(withJSONObject: repository),
      releases: JSONSerialization.data(withJSONObject: releases))
  }
  let offer = try #require(try inspect(repo, [release]))
  #expect(offer.version == version)
  let package = try #require(offer.package)
  #expect(
    package.url.absoluteString
      == "https://api.github.com/repos/thiagomiranda3/Mountly/releases/assets/12345")
  #expect(package.hash == Data(repeating: 0xb4, count: 32))
  #expect(try inspect(repo, [release, release])?.package == nil)
  var other = release
  other["tag_name"] = "v1.11.0"
  #expect(try inspect(repo, [release, other])?.package == nil)
  other["prerelease"] = true
  #expect(try inspect(repo, [release, other])?.package == package)
  other["prerelease"] = false
  other["draft"] = true
  #expect(try inspect(repo, [other]) == nil)
  for (key, value) in [
    ("archived", true as Any), ("disabled", true as Any), ("id", 42 as Any),
    ("full_name", "someone/Mountly" as Any), ("visibility", "private" as Any),
    ("owner", ["login": "other", "id": ReleaseCatalog.publisherID] as [String: Any] as Any),
  ] {
    var changed = repo
    changed[key] = value
    #expect(throws: Failure.self) { try inspect(changed, [release]) }
  }
  for (key, value) in [
    ("immutable", false as Any), ("assets", [asset, asset] as Any),
    ("author", ["id": 18, "login": "other"] as [String: Any] as Any),
  ] {
    var changed = release
    changed[key] = value
    #expect(try inspect(repo, [changed])?.package == nil)
  }
  for (key, value) in [
    ("name", "Mountly.zip" as Any), ("id", -1 as Any),
    ("size", (300 << 20) as Any), ("size", 0 as Any), ("state", "new" as Any),
    ("digest", "sha256:a2" as Any),
    ("digest", "sha256:" + String(repeating: "zz", count: 32) as Any),
    ("uploader", ["id": 1, "login": "other"] as [String: Any] as Any),
  ] {
    var modified = asset
    modified[key] = value
    var changed = release
    changed["assets"] = [modified]
    #expect(try inspect(repo, [changed])?.package == nil)
  }
}

@Test func neverUpdateWithPendingOrUnknownJournals() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  #expect(UpdateInstaller.journalsClear(root))
  let profile = root.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  #expect(UpdateInstaller.journalsClear(root))
  let record = profile.appendingPathComponent("unreadable")
  try Data().write(to: record)
  #expect(!UpdateInstaller.journalsClear(root))
  try FileManager.default.removeItem(at: record)
  try FileManager.default.createSymbolicLink(
    at: root.appendingPathComponent(UUID().uuidString),
    withDestinationURL: profile)
  #expect(!UpdateInstaller.journalsClear(root))
  #expect(!UpdateInstaller.personalInstallation(root.appendingPathComponent("Mountly.app")))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RELEASE_FEED"] == "1"))
func publicReleaseFeed() async throws {
  let item = try await ReleaseCatalog.check(automatic: false)
  print(
    "PASS public repository metadata and release list",
    item?.version.description ?? "no stable release")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_UPDATE_LAB"] != nil))
func installationWithRollback() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_UPDATE_LAB"]), directoryHint: .isDirectory)
  let target = root.appendingPathComponent("Mountly.app")
  let image = root.appendingPathComponent("New.dmg")
  let fm = FileManager.default
  try #require(root.lastPathComponent.hasPrefix("mountly-update-lab-"))
  try #require(root.lastPathComponent.hasSuffix(".noindex"))
  try #require(!UpdateInstaller.personalInstallation(target))
  let sent = try #require(try image.resourceValues(forKeys: [.fileSizeKey]).fileSize)
  let stable = try #require(ReleaseVersion(env["MOUNTLY_UPDATE_VERSION"] ?? ""))
  let fixture = ReleaseCatalog.Package(
    version: stable, id: 1, size: Int64(sent), hash: try fileDigest(image))
  let original = try UpdateInstaller.Identity(target)
  let plist = target.appendingPathComponent("Contents/Info.plist")
  let proof = try fileDigest(plist)
  func stage(_ package: ReleaseCatalog.Package = fixture) async throws -> (URL, UpdateInstaller) {
    let folder = try UpdateInstaller.workspace(for: target)
    try fm.copyItem(at: image, to: folder.appendingPathComponent("Update.dmg"))
    return (folder, try await UpdateInstaller.stage(package, in: folder, target: target))
  }
  let changed = ReleaseCatalog.Package(
    version: stable, id: 1, size: Int64(sent), hash: Data(repeating: 0, count: 32))
  let wrongLength = ReleaseCatalog.Package(
    version: stable, id: 1, size: fixture.size + 1, hash: fixture.hash)
  await #expect(throws: Failure.self) { try await stage(wrongLength) }
  await #expect(throws: Failure.self) { try await stage(changed) }
  #expect(try fileDigest(plist) == proof)
  let mislabeled = ReleaseCatalog.Package(
    version: try #require(ReleaseVersion("0.0.1")), id: 1, size: fixture.size, hash: fixture.hash)
  await #expect(throws: Failure.self) { try await stage(mislabeled) }
  let (cancelled, unused) = try await stage()
  unused.discard()
  #expect(!fm.fileExists(atPath: cancelled.path))
  #expect(throws: Failure.self) { try unused.commit() }
  #expect(try UpdateInstaller.Identity(target) == original)
  #expect(try fileDigest(plist) == proof)
  let (a, first) = try await stage()
  let touched = a.appendingPathComponent("Candidate/Contents/Resources/changed")
  try Data([90]).write(to: touched, options: .withoutOverwriting)
  #expect(throws: Failure.self) { try first.commit() }
  first.discard()
  #expect(try UpdateInstaller.Identity(target) == original)
  #expect(try fileDigest(plist) == proof)
  let (b, second) = try await stage()
  struct AfterSwap: Error {}
  #expect(throws: AfterSwap.self) {
    try second.exchange {
      #expect(try UpdateInstaller.Identity(target) != original)
      throw AfterSwap()
    }
  }
  #expect(!fm.fileExists(atPath: b.path))
  #expect(try UpdateInstaller.Identity(target) == original)
  #expect(try fileDigest(plist) == proof)
  let (c, third) = try await stage()
  try third.commit()
  #expect(try UpdateInstaller.Identity(target) != original)
  #expect(try fileDigest(plist) != proof)
  #expect(!fm.fileExists(atPath: c.path))
  #expect(throws: Failure.self) { try third.commit() }
  // A new request for the same version and build must not replace itself.
  let current = try UpdateInstaller.Identity(target)
  await #expect(throws: Failure.self) { try await stage() }
  #expect(try UpdateInstaller.Identity(target) == current)
  print("PASS digest and version mismatch, discard, tamper, rollback, update and replay refusal")
}
