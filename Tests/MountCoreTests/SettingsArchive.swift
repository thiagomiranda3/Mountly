import Foundation
import Testing

@testable import MountCore

@Test func portableSettings() throws {
  var records = [SettingsArchive.Connection]()
  for kind in Provider.allCases {
    var p = Profile()
    p.kind = kind
    p.port = kind.port
    p.name = kind.rawValue
    p.host = kind.cloud ? "private-remote" : "example.org"
    p.user = "private-user"
    if kind == .crypt { p.root = "private-root" }
    p.known = "private-known"
    p.key = "private-key"
    p.allowPlain = true
    p.auto = true
    p.wifi = "private-network"
    p.networkRule = .standard
    p.localEdits = true
    p.autoUpload = true
    p.readOnly = false
    p.bucket = "test-bucket"
    let item = SettingsArchive.Connection(p, favorites: ["Fotos/2026"], includeNetworks: false)
    records.append(item)
    let network = SettingsArchive.Connection(p, favorites: [], includeNetworks: true)
    let draft = try network.draft()
    #expect(draft.profile.wifi == p.wifi)
    #expect(draft.profile.networkRule == .standard && !draft.profile.auto)
    #expect(!draft.profile.auto && draft.profile.id != p.id && draft.profile.readOnly)
    #expect(draft.profile.user.isEmpty && draft.secret.isEmpty && draft.token.isEmpty)
    #expect(draft.profile.key.isEmpty && draft.profile.known.isEmpty)
    #expect(!draft.profile.allowPlain && draft.profile.autoUpload == nil)
    #expect(network.matches(draft.profile))
    var other = draft.profile
    other.root = "other"
    #expect(!network.matches(other))
  }
  let archive = try SettingsArchive(connections: records, performance: SettingsArchive.defaults)
  let data = try archive.encoded()
  #expect(!String(decoding: data, as: UTF8.self).contains("private-"))
  let restored = try SettingsArchive.read(data)
  #expect(restored.connections.count == Provider.allCases.count)
  #expect(
    restored.connections.allSatisfy {
      $0.restricted && $0.wifi == nil && $0.favorites == ($0.kind == .crypt ? [] : ["Fotos/2026"])
    })
  #expect(throws: Failure.self) { try SettingsArchive.read(data.dropLast()) }
  let changed = String(decoding: data, as: UTF8.self).replacingOccurrences(
    of: "example.org", with: "example.com")
  #expect(throws: Failure.self) { try SettingsArchive.read(Data(changed.utf8)) }
  var invalid = SettingsArchive.defaults
  invalid["profiles"] = 1
  #expect(throws: Failure.self) { try SettingsArchive(connections: [], performance: invalid) }
  invalid = SettingsArchive.defaults
  invalid["diskMiB"] = Int.max
  #expect(throws: Failure.self) { try SettingsArchive(connections: [], performance: invalid) }

  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let file = folder.appendingPathComponent("config.json")
  try archive.save(file)
  #expect(try SettingsArchive.open(file).encoded() == data)
  #expect(throws: Failure.self) { try archive.save(file) }
  #expect(try Data(contentsOf: file) == data)
  #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["config.json"])
}

@Test func cancelledSettingsExportLeavesNoFile() async throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let archive = try SettingsArchive(connections: [], performance: SettingsArchive.defaults)
  let run = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    try archive.save(root.appendingPathComponent("settings.json", isDirectory: false))
  }
  await #expect(throws: CancellationError.self) { try await run.value }
  #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
}
