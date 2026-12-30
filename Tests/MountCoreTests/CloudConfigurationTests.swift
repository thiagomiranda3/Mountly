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

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudConfigurationRetiresAChangedFileFromAnotherSession() async throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let config = try fixture.saved(binary)
  // rclone can atomically rewrite the private file while the account
  // in the Keychain still identifies the previous file.
  let contents = try Data(contentsOf: config.file)
  try fixture.replace(config.file, with: contents)
  #expect(throws: Failure.self) { try config.validate() }

  let retirement = try #require(config.retire(remote: "First", type: "local") { binary })
  await retirement.value
  #expect(!fixture.fm.fileExists(atPath: config.file.path))
  #expect(!fixture.fm.fileExists(atPath: config.file.deletingLastPathComponent().path))
  #expect(try Data(contentsOf: fixture.other) == fixture.sentinel)
}

@Test func cloudRemotesRetireOnlyASingleExactSection() {
  let exact = #"{"name":"A","type":"drive"}"#
  let other = #"{"name":"B","type":"local"}"#
  for json in [
    "[]", "[\(exact),\(other)]", "[\(exact),\(exact)]", "[\(other)]",
    #"[{"name":"a","type":"drive"}]"#, #"[{"name":"A","type":"onedrive"}]"#, "{}", "broken",
  ] {
    #expect(!CloudRemotes.containsOnly("A", type: "drive", in: Data(json.utf8)))
  }
  #expect(CloudRemotes.containsOnly("A", type: "drive", in: Data("[\(exact)]".utf8)))
}

extension PrivateCloudFixture {
  fileprivate func saved(_ binary: URL) throws -> CloudConfiguration {
    let config = try CloudConfiguration(base: root)
    try config.initialize(with: binary)
    _ = try config.run(binary, ["config", "create", "First", "local", "--no-output"], limit: 1024)
    config.didSave()
    return config
  }
  fileprivate func replace(_ file: URL, with bytes: Data) throws {
    try bytes.write(to: file, options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudConfigurationRetirementPreservesAReplacedOrUnverifiedFile() async throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let a = try fixture.saved(binary)
  let b = try fixture.saved(binary)
  let original = try Data(contentsOf: a.file)
  let foreign = try Data(contentsOf: b.file)
  try fixture.replace(a.file, with: foreign)
  let wrong = try #require(a.retire(remote: "First", type: "local") { binary })
  await wrong.value
  #expect(try Data(contentsOf: a.file) == foreign)
  #expect(try Data(contentsOf: b.file) == foreign)
  try fixture.replace(a.file, with: original)
  let missing = try #require(
    a.retire(remote: "First", type: "local") { throw CloudConfiguration.invalid })
  await missing.value
  #expect(try Data(contentsOf: a.file) == original)

  // The helper obtains a valid result for the expected section, then a
  // third party replaces even the matching bytes just before it returns.
  let script = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    test "$1" = --config
    test "$2" = "$HOME/account.conf"
    test "$6" = listremotes
    test "$7" = --json
    ./real "$@" >listed
    /bin/cp "$2" "$2.next"
    /bin/chmod 600 "$2.next"
    /bin/mv "$2.next" "$2"
    /bin/cat listed
    """#
  let tool = fixture.parent.appending(path: "race")
  try fixture.fm.createSymbolicLink(
    at: fixture.parent.appending(path: "real"), withDestinationURL: binary)
  try Data(script.utf8).write(to: tool)
  try fixture.fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
  let before = try CopyStamp(at: a.file.path)
  let race = try #require(a.retire(remote: "First", type: "local") { tool })
  await race.value
  let data = try Data(contentsOf: fixture.parent.appending(path: "listed"))
  #expect(CloudRemotes.containsOnly("First", type: "local", in: data))
  #expect(try CopyStamp(at: a.file.path).node != before.node)
  #expect(try Data(contentsOf: a.file) == original)
  #expect(throws: Failure.self) { try a.validate() }
  #expect(try Data(contentsOf: fixture.other) == fixture.sentinel)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudConfigurationRetirementNeverFollowsLinksOrStartsAnUnneededHelper() throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let fixture = try PrivateCloudFixture()
  defer { fixture.finish() }
  let trusted = try fixture.saved(binary)
  let other = try fixture.saved(binary)
  let linked = try fixture.saved(binary)
  let bytes = try Data(contentsOf: other.file)
  let fresh = try CloudConfiguration(base: fixture.root)
  @Sendable func unexpected() throws -> URL {
    Issue.record("Retirement should not request an external helper")
    throw CloudConfiguration.invalid
  }
  #expect(trusted.retire(remote: "First", type: "local", locating: unexpected) == nil)
  #expect(!fixture.fm.fileExists(atPath: trusted.file.path))
  #expect(fresh.retire(remote: "First", type: "local", locating: unexpected) == nil)
  #expect(fixture.fm.fileExists(atPath: fresh.file.path))
  try fixture.fm.removeItem(at: linked.file)
  try fixture.fm.createSymbolicLink(at: linked.file, withDestinationURL: other.file)
  #expect(linked.retire(remote: "First", type: "local", locating: unexpected) == nil)
  #expect(try Data(contentsOf: linked.file) == bytes)
  try fixture.fm.removeItem(at: linked.file)
  try fixture.fm.linkItem(at: other.file, to: linked.file)
  #expect(linked.retire(remote: "First", type: "local", locating: unexpected) == nil)
  #expect(try Data(contentsOf: other.file) == bytes)
  #expect(try Data(contentsOf: linked.file) == bytes)
}
