import Foundation
import Testing

@testable import MountCore

private struct PrivateCloudFixture {
  let parent = URL.temporaryDirectory.appending(path: UUID().uuidString)
  var root: URL { parent.appending(path: "Private.noindex") }
  var other: URL { parent.appending(path: "existing.conf") }
  let fm = FileManager.default
  let sentinel = Data("existing remote\n".utf8)
  init() throws {
    try fm.createDirectory(
      at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try sentinel.write(to: other)
  }
  func finish() { try? fm.removeItem(at: parent) }
}

@Test func cloudConfigurationPreservesForeignFilesOnAbandonment() throws {
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let fm = fixture.fm
  let fake = Data("# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nforeign\n".utf8)
  for attack in ["symlink", "hardlink", "replacement", "empty", "changed", "sibling"] {
    let config = try CloudConfiguration(base: fixture.root)
    let target = config.file
    let expected = target.deletingLastPathComponent().appending(path: "unrelated")
    try fake.write(to: expected)
    if attack != "changed" && attack != "sibling" { try fm.removeItem(at: target) }
    switch attack {
    case "symlink": try fm.createSymbolicLink(at: target, withDestinationURL: fixture.other)
    case "hardlink": try fm.linkItem(at: fixture.other, to: target)
    case "replacement", "empty", "changed":
      let data = attack == "empty" ? Data() : fake
      try data.write(to: target)
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    default: break
    }
    config.discard()
    #expect(try Data(contentsOf: fixture.other) == fixture.sentinel)
    #expect(try Data(contentsOf: expected) == fake)
    #expect(fm.fileExists(atPath: target.path) == (attack != "sibling"), "\(attack)")
  }
}

@Test func cloudConfigurationRefusesRedirectedFolders() throws {
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let fm = fixture.fm
  let config = try CloudConfiguration(base: fixture.root)
  let directory = config.file.deletingLastPathComponent()
  let moved = fixture.parent.appending(path: "moved")
  try fm.moveItem(at: directory, to: moved)
  try fm.createSymbolicLink(at: directory, withDestinationURL: moved)
  #expect(throws: Failure.self) { try config.validate() }
  config.discard()
  #expect(fm.fileExists(atPath: config.file.path))
  try fm.removeItem(at: directory)
  try fm.removeItem(at: fixture.root)
  try fm.createSymbolicLink(at: fixture.root, withDestinationURL: moved)
  #expect(throws: Failure.self) { _ = try CloudConfiguration(base: fixture.root) }
  #expect(try fm.contentsOfDirectory(atPath: moved.path) == ["account.conf"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudConfigurationUsesASeparateEncryptedFileUntilKeychainCommit() throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let fm = fixture.fm
  func simulate(_ keep: Bool) throws -> URL {
    let config = try CloudConfiguration(base: fixture.root)
    #expect(throws: Failure.self) { try config.validate() }
    try config.initialize(with: binary)
    #expect(throws: Failure.self) { try config.initialize(with: binary) }
    _ = try config.run(
      binary, ["config", "create", "MountlyPrivate", "local", "--no-output"], limit: 2048)
    let data = try Data(contentsOf: config.file)
    #expect(data.range(of: Data("MountlyPrivate".utf8)) == nil)
    let names = try config.run(binary, ["listremotes", "--json"], limit: 4096)
    #expect(names.range(of: Data("MountlyPrivate".utf8)) != nil)
    #expect(try Data(contentsOf: fixture.other) == fixture.sentinel)
    let encoded = try JSONEncoder().encode(config)
    #expect(encoded.range(of: Data(fixture.parent.path.utf8)) == nil)
    #expect(
      try JSONDecoder().decode(CloudConfiguration.self, from: encoded).file.lastPathComponent
        == config.file.lastPathComponent)
    if keep { config.didSave() }
    return config.file
  }
  let existing = try simulate(true)
  let original = try Data(contentsOf: existing)
  let cancelled = try simulate(false)
  #expect(existing != cancelled)
  #expect(!fm.fileExists(atPath: cancelled.deletingLastPathComponent().path))
  #expect(try Data(contentsOf: existing) == original)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudConfigurationRefusesAnEncryptedSubstitutionButAcceptsARefresh() throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let a = try CloudConfiguration(base: fixture.root)
  let b = try CloudConfiguration(base: fixture.root)
  try a.initialize(with: binary)
  try b.initialize(with: binary)
  _ = try a.run(binary, ["config", "create", "First", "local", "--no-output"], limit: 1024)
  _ = try b.run(binary, ["config", "create", "Second", "local", "--no-output"], limit: 1024)
  let list = ["listremotes", "--json"]
  let first = try Data(contentsOf: a.file)
  let second = try Data(contentsOf: b.file)
  func replace(with data: Data) throws {
    try data.write(to: a.file, options: .atomic)
    try fixture.fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: a.file.path)
  }
  try replace(with: first)
  #expect(throws: Failure.self) { try a.validate() }
  #expect(try a.run(binary, list, limit: 4096).range(of: Data("First".utf8)) != nil)
  try a.validate()
  try replace(with: second)
  #expect(throws: Failure.self) { _ = try a.run(binary, list, limit: 4096) }
  a.discard()
  #expect(try Data(contentsOf: a.file) == second)
  #expect(try Data(contentsOf: b.file) == second)
}
