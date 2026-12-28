import Foundation
import Testing

@testable import MountCore

@Test func historyOptInAndVersionPrivacy() async throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  var p = Profile()
  p.user = "sensitive-account"
  p.host = "sensitive-server.local"
  let off = FileHistory(p, root: base)
  off.record(.upload, .confirmed, path: "a")
  #expect(!fm.fileExists(atPath: base.path))
  p.recordActivity = true
  let log = FileHistory(p, root: base)
  log.record(.upload, .confirmed, path: "reports/One.txt", version: "sensitive-token")
  #expect(!log.missedEvents)
  let items = try await log.items()
  let event = try #require(items.first)
  #expect(event.version?.count == 16)
  #expect(
    event.matches(search: "one", action: .upload, result: .confirmed, since: Date.distantPast))
  #expect(!event.matches(search: "one", action: .download, result: .confirmed, since: nil))
  #expect(!event.matches(search: "", action: nil, result: nil, since: .distantFuture))
  let db = base.appendingPathComponent(p.id.uuidString + ".sqlite")
  #expect(try Data(contentsOf: db).range(of: Data("sensitive".utf8)) == nil)
  p.host = "changed.local"
  let next = FileHistory(p, root: base)
  #expect(try await next.items().isEmpty)
  next.record(.copy, .acknowledged, path: "a", to: "copies/Example.txt")
  let event2 = try #require(try await next.items().first)
  #expect(event2.matches(search: "exam", action: .copy, result: .acknowledged, since: nil))
  #expect(try await log.items().count == 1)
  try next.clear()
  #expect(try await log.items().isEmpty)
  #expect(try await next.items().isEmpty)
}

@Test func activityBoundedAcrossWritersAndOfflineExpiry() async throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  var p = Profile()
  p.recordActivity = true
  let now = Date()
  let writers = (0..<8).map { _ in FileHistory(p, root: base) }
  await withTaskGroup(of: Void.self) { tasks in
    for (index, log) in writers.enumerated() {
      tasks.addTask {
        for count in 0..<10 {
          log.record(.download, .local, path: "folder/\(index)/\(count)", now: now)
        }
      }
    }
  }
  let log = writers[0]
  #expect(!writers.contains { $0.missedEvents })
  #expect(try await log.items(now: now).count == 80)
  for i in 0...FileHistory.limit {
    log.record(.upload, .needsReview, path: "new-\(i)", version: "do-not-retain", now: now)
  }
  let bounded = try await log.items(now: now)
  #expect(bounded.count == FileHistory.limit)
  #expect(bounded.first?.path == "new-512" && bounded.last?.path == "new-1")
  #expect(bounded.allSatisfy { $0.version == nil })
  let after = now.addingTimeInterval(FileHistory.lifetime + 1)
  #expect(try await log.items(now: after).isEmpty)
  #expect(try await log.items(now: now).isEmpty)
}

@Test func activityLogIgnoresReplacedFile() async throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  var p = Profile()
  p.recordActivity = true
  let log = FileHistory(p, root: base)
  try fm.createDirectory(
    at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  let source = base.appendingPathComponent("unrelated")
  try Data("keep".utf8).write(to: source)
  try fm.createSymbolicLink(
    at: base.appendingPathComponent(p.id.uuidString + ".sqlite"), withDestinationURL: source)
  log.record(.delete, .acknowledged, path: "a")
  #expect(log.missedEvents)
  #expect(throws: Failure.self) { try log.clear() }
  #expect(try Data(contentsOf: source) == Data("keep".utf8))
}
