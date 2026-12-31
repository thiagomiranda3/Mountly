import Foundation
import Testing

@testable import MountCore

@Test func ftpsModesAndPendingFiles() async throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try #require(Provider(rawValue: "FTPS") == .ftps)
  for kind in [Provider.ftps, .implicitFTPS] {
    var profile = Profile()
    profile.kind = kind
    profile.host = "127.0.0.1"
    profile.user = "fixture"
    profile.name = "Documents"
    profile.readOnly = false
    profile.port = kind.port
    let scheme = kind == .implicitFTPS ? "ftps" : "ftp"
    if profile.kind.usesFTP { profile.exclusiveFTPWriter = true }
    try profile.validate()
    #expect(kind.protectedFTP && kind.usesRename && kind.writable)
    #expect(kind.port == (kind == .implicitFTPS ? 990 : 21))
    #expect(try profile.url("", directory: true) == "\(scheme)://127.0.0.1//")
    profile.root = "Folder A"
    profile.port = 55555
    if profile.kind.usesFTP { profile.exclusiveFTPWriter = true }
    #expect(try profile.url("a#b") == "\(scheme)://127.0.0.1:55555//Folder%20A/a%23b")
    let restored = try ConnectionTemplate.read(ConnectionTemplate(profile).encoded()).profile
    #expect(restored.kind == kind && restored.port == 55555 && restored.readOnly)
    let journal = try Journal(profile: profile, path: "one", size: 4, version: "old", base: root)
    try Data("copy".utf8).write(to: journal.file)
    try journal.beginUpload(fileDigest(journal.file))
    try journal.record("unconfirmed")
    let pending = try PendingUpload(folder: journal.folder)
    try #require(pending.matches(profile))
    var other = profile
    other.kind = kind == .ftps ? .implicitFTPS : .ftps
    #expect(other.favoritesKey != profile.favoritesKey)
    #expect(!pending.matches(other))
    if other.kind.usesFTP { other.exclusiveFTPWriter = true }
    let storage = try Storage(Account(other, secret: "test-only"))
    await #expect(throws: Failure.self) {
      try await pending.recover(using: storage, approved: storage.currentSession)
    }
    #expect(await storage.statistics().requests == 0)
    #expect(try Data(contentsOf: journal.file) == Data("copy".utf8))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_UNTRUSTED_FTPS"] == "1"))
func rejectUntrustedFTPS() async throws {
  let env = ProcessInfo.processInfo.environment
  try #require(env["MOUNTLY_TEST_CA"] == nil)
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) where kind.protectedFTP {
    var profile = Profile()
    profile.host = "127.0.0.1"
    profile.user = "fixture"
    profile.name = "TLS"
    profile.kind = kind
    profile.port = port
    profile.allowPlain = true  // A legacy FTP flag must never weaken an FTPS profile.
    let storage = try Storage(Account(profile, secret: "test-only"))
    let error = await #expect(throws: Failure.self) { try await storage.list("") }
    #expect(error?.message == kind.ftpsFailure(60)?.message && error?.interrupted == false)
    let stats = await storage.statistics()
    #expect(stats.requests == 1 && stats.bytes == 0 && !stats.connected)
  }
}

@Test func ftpsFailuresNeverFallbackToPlaintext() throws {
  for kind in [Provider.ftps, .implicitFTPS] {
    var messages = Set<String>()
    for code: Int32 in [35, 60, 64, 67] {
      let error = try #require(kind.ftpsFailure(code))
      #expect(error.status == 502 && !error.interrupted)
      #expect(!error.message.isEmpty)
      #expect(messages.insert(error.message).inserted)
      for other in [Provider.ftp, .sftp, .s3, .dav] {
        #expect(other.ftpsFailure(code) == nil)
      }
    }
    for code: Int32 in [0, 6, 7, 18, 28, 42, 55, 56, 78] {
      #expect(kind.ftpsFailure(code) == nil)
    }
  }
}
