import Foundation
import Testing

@testable import MountCore

private func remoteProfile(_ name: String, _ kind: Provider = .drive) -> Profile {
  var profile = Profile()
  profile.name = "Cloud"
  profile.kind = kind
  profile.host = name
  return profile
}

@Test func remoteNamesAcceptConfiguredSpacesAndAccents() throws {
  for name in [
    "Google Drive", "Romã 2026", "família.2", "Minha-Conta", "A", "2_x", "工作 1",
    String(repeating: "x", count: 128),
  ] {
    try remoteProfile(name).validate()
  }
  for name in [
    "", " a", "x ", "--config", "x:", "x/y", "x\\y", "x\u{0}", "a\nb", "../config", ":local:", ".",
    "👋", "ac\u{327}a\u{303}o", "x\u{202e}y", String(repeating: "x", count: 129),
  ] {
    #expect(throws: Failure.self) { try remoteProfile(name).validate() }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func remoteNamesRequireExactTypeAndNameWithRealHelper() throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  let original = Data(
    """
    [disco]
    type = drive
    [Disco]
    type = dropbox
    [Romã 2026]
    type = onedrive
    [Nuvem de teste]
    type = drive
    [cofre]
    type = crypt
    [local]
    type = alias
    remote = /dev/null
    """.utf8)
  try original.write(to: file, options: .withoutOverwriting)
  func verify(_ name: String, _ kind: Provider) throws {
    try Rclone(profile: remoteProfile(name, kind), binary: binary, config: file).verify()
  }
  try verify("disco", .drive)
  try verify("Disco", .dropbox)
  try verify("Romã 2026", .onedrive)
  try verify("Nuvem de teste", .drive)
  try verify("cofre", .crypt)
  #expect(throws: Failure.self) { try verify("DISCO", .drive) }
  #expect(throws: Failure.self) { try verify("disco", .dropbox) }
  #expect(throws: Failure.self) { try verify("local", .crypt) }
  var first = remoteProfile("disco")
  let saved = first
  first.host = "Disco"
  #expect(first.favoritesKey != saved.favoritesKey)
  #expect(first.recoveryTarget("a") != saved.recoveryTarget("a"))
  #expect(try Data(contentsOf: file) == original)
}
