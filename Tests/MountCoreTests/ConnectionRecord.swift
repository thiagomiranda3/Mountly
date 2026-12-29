import Foundation
import Testing

@testable import MountCore

@Test func connectionRecordOwnershipAndIntegrity() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: base) }
  let folder = base.appendingPathComponent("Connections.noindex")
  let file = folder.appendingPathComponent("Index.plist")
  let first = ConnectionRecord(current: Data("original".utf8))
  let pending = ConnectionRecord(current: first.current, preparing: Data("new".utf8))
  #expect(try ConnectionRecord.read(in: folder) == nil)
  try ConnectionRecord.locked(in: folder) {
    try first.save(in: folder)
    #expect(try ConnectionRecord.read(in: folder) == first)
    #expect(throws: Failure.self) { try ConnectionRecord.locked(in: folder) {} }
  }
  try ConnectionRecord.locked(in: folder) {
    try pending.save(in: folder)
    #expect(try ConnectionRecord.read(in: folder) == pending)
  }
  let tooLarge = ConnectionRecord(current: Data(repeating: 42, count: (7 << 20) + 1))
  #expect(throws: Failure.self) { try tooLarge.save(in: folder) }
  #expect(try ConnectionRecord.read(in: folder) == pending)
  let alias = base.appendingPathComponent("Alias")
  try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
  #expect(throws: Failure.self) { try ConnectionRecord.read(in: alias) }
  #expect(throws: (any Error).self) { try ConnectionRecord.locked(in: alias) {} }
  let link = base.appendingPathComponent("link")
  try fm.linkItem(at: file, to: link)
  #expect(throws: Failure.self) { try ConnectionRecord.read(in: folder) }
  try fm.removeItem(at: link)
  try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
  #expect(throws: Failure.self) { try ConnectionRecord.read(in: folder) }
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  let data = try Data(contentsOf: file)
  let offset = try #require(data.range(of: Data("original".utf8))?.lowerBound)
  let handle = try FileHandle(forWritingTo: file)
  try handle.seek(toOffset: UInt64(offset))
  try handle.write(contentsOf: Data("O".utf8))
  try handle.close()
  #expect(throws: Failure.self) { try ConnectionRecord.read(in: folder) }
  try fm.removeItem(at: file)
  try data.write(to: file, options: .withoutOverwriting)
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  #expect(throws: Failure.self) { try ConnectionRecord.read(in: folder) }
}

@Test func connectionRecoveryReservationRequiresTheHeldFolder() async throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let folder = root.appending(path: "Connections.noindex")
  let moved = root.appending(path: "held")
  let record = ConnectionRecord(current: Data("unchanged".utf8))
  let held = try await ConnectionRecord.reserve(in: folder)
  defer { held.finish() }
  try held.validate(in: folder)
  try record.save(in: folder)
  await #expect(throws: Failure.self) { try await ConnectionRecord.reserve(in: folder) }
  try fm.moveItem(at: folder, to: moved)
  try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
  #expect(throws: Failure.self) { try held.validate(in: folder) }
  try fm.removeItem(at: folder)
  try ConnectionRecord.locked(in: folder) { try record.save(in: folder) }
  #expect(try ConnectionRecord.read(in: folder) == record)
  #expect(throws: Failure.self) { try held.validate(in: folder) }
  try held.validate(in: moved)
  held.finish()
  #expect(throws: Failure.self) { try held.validate(in: moved) }
  try ConnectionRecord.locked(in: moved) {}
}

@Test func connectionRevisionIsNotARemoteIdentity() throws {
  var profile = Profile()
  profile.kind = .s3
  profile.name = "Original"
  profile.bucket = "bucket"
  profile.user = "user"
  let target = profile.recoveryTarget("path")
  let favorites = profile.favoritesKey
  let legacy = try JSONEncoder().encode(profile)
  #expect(try JSONDecoder().decode(Profile.self, from: legacy).catalogRevision == nil)
  profile.catalogRevision = UUID()
  #expect(profile.recoveryTarget("path") == target)
  #expect(profile.favoritesKey == favorites)
  #expect(try Account(profile).scoped(to: "folder").profile.catalogRevision == nil)
  let row = SettingsArchive.Connection(profile, favorites: [], includeNetworks: false)
  let payload = try JSONEncoder().encode(row)
  #expect(!String(decoding: payload, as: UTF8.self).contains("catalogRevision"))
}
