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
func remoteNamesRequireExactTypeAndNameWithRealHelper() async throws {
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
  let configured = try await CloudRemotes.names(for: .drive) {
    try CloudRemotes.query(binary, config: file)
  }
  #expect(configured == ["Nuvem de teste", "disco"])
  for (provider, name) in [
    (Provider.dropbox, "Disco"), (.crypt, "cofre"), (.onedrive, "Romã 2026"),
  ] {
    let accounts = try await CloudRemotes.names(for: provider) {
      try CloudRemotes.query(binary, config: file)
    }
    #expect(accounts == [name])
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

@Test func cloudRemotesIgnoreUnsupportedAndAmbiguousNamesAndDescriptions() async throws {
  let records = Data(
    #"""
    [{"name":"Cloud","type":"drive","description":"local only"},
     {"name":"cloud","type":"drive","source":"file"},
     {"name":"Caixa azul","type":"crypt"},
     {"name":"aquela","type":"drive"},
     {"name":"aquela","type":"dropbox"},
     {"name":"conta:","type":"drive"},
     {"name":"-opcao","type":"drive"},
     {"name":"Fotos","type":"drive"},
     {"name":"Fotos","type":"drive"},
     {"name":"não mostrar","type":"alias"}]
    """#.utf8)
  let names = try await CloudRemotes.names(for: .drive) { records }
  #expect(names == ["Cloud", "cloud"])
  #expect(try CloudRemotes.matching(.crypt, in: records) == ["Caixa azul"])
  #expect(try CloudRemotes.matching(.dropbox, in: records).isEmpty)
  await #expect(throws: Failure.self) {
    _ = try await CloudRemotes.names(for: .s3) {
      Issue.record("A native provider must never start the helper")
      return records
    }
  }
}

@Test func cloudRemotesDiscardFailedAndCancelledQueries() async throws {
  for data in [
    Data(#"{"description":"hidden test value"}"#.utf8),
    Data(#"[{"name":"partial","type":"drive"},"#.utf8),
    Data(repeating: 91, count: CloudRemotes.limit + 1),
  ] {
    do {
      _ = try await CloudRemotes.names(for: .drive) { data }
      Issue.record("Accepted an incomplete or oversized list")
    } catch let failure as Failure {
      #expect(!failure.localizedDescription.contains("hidden test value"))
    }
  }
  let task = Task {
    try await CloudRemotes.names(for: .drive) {
      withUnsafeCurrentTask { $0?.cancel() }
      return Data(#"[{"name":"old","type":"drive"}]"#.utf8)
    }
  }
  await #expect(throws: CancellationError.self) { _ = try await task.value }
  #expect(try await CloudRemotes.names(for: .drive) { Data("[]".utf8) }.isEmpty)
}
