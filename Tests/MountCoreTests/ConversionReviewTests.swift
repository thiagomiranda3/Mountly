import Foundation
import Testing

@testable import MountCore

@Test func conversionReviewPreservesOlderEventsAndSignalsOverflow() throws {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let queue = try DraftQueue(root)
  try queue.register(["preserved"])
  let event = try #require(queue.paths["preserved"])
  try queue.registerForReview(["preserved", "tick"])
  let initial = queue.review
  #expect(initial.needsReview && !initial.massChanges)
  #expect(initial.paths["preserved"] == event)
  let tick = try #require(initial.paths["tick"])

  let date: time_t = 1_710_550_356
  var s = stat()
  s.st_mtimespec = timespec(tv_sec: date, tv_nsec: 0)
  s.st_size = 4
  let entries = (0..<2048).map {
    Entry(name: "file-\($0)", size: 4, modified: Date(timeIntervalSince1970: Double(date)))
  }
  let originals = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
  var review = EditSession.ConversionReview(
    originals: originals, revisions: [:], container: "Arquivos")
  for entry in entries {
    try review.observe(
      root.appending(path: "Arquivos/" + entry.name), at: root, item: s,
      digest: Data([1]), matchesBase: false, hasSidecar: false)
  }
  #expect(review.paths.count == DraftQueue.pathLimit + 1)
  try queue.registerForReview(review.paths)
  #expect(try !queue.clearReviewed(initial))
  let restored = try DraftQueue(root).review
  #expect(restored.paths.count == 512)
  #expect(restored.needsReview && restored.massChanges)
  #expect(restored.paths["preserved"] == event)
  #expect(restored.paths["tick"] == tick)
  #expect(restored.paths.keys.allSatisfy { $0.hasPrefix("Arquivos/") || initial.paths[$0] != nil })
}

@Test func conversionUsesLastPublicationBeforeOriginalAndIgnoresServiceFiles() throws {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let path = "edit.txt"
  let entry = Entry(name: path, size: 4, modified: Date(timeIntervalSince1970: 1_710_550_357))
  var s = stat()
  s.st_mtimespec = timespec(tv_sec: 1_710_550_356, tv_nsec: 0)
  s.st_size = 4
  let published = Data(repeating: 4, count: 32)
  let revision = EditSession.Revision(local: .init(s), remote: entry, content: published)
  let paths = [path, ".DS_Store", "._edit.txt", ".Trashes/x", "other.txt"]
  let revisions = Dictionary(uniqueKeysWithValues: paths.map { ($0, revision) })
  var review = EditSession.ConversionReview(
    originals: [path: entry], revisions: revisions, container: "Arquivos")
  try review.observe(
    root.appending(path: "Arquivos/" + path), at: root, item: s, digest: published,
    matchesBase: false, hasSidecar: false)
  try review.observe(
    root.appending(path: path), at: root, item: s, digest: Data(), matchesBase: false,
    hasSidecar: false)
  #expect(review.paths.isEmpty)
  for name in paths {
    if name == "other.txt" { s.st_mtimespec.tv_sec += 2 }
    try review.observe(
      root.appending(path: "Arquivos/" + name), at: root, item: s,
      digest: Data(repeating: 7, count: 32), matchesBase: true, hasSidecar: false)
  }
  #expect(review.paths == ["Arquivos/edit.txt"])
}
