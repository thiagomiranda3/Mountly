import Foundation
import Testing

@testable import MountCore

/// Keep transport time and process startup out of the comparison. Exercise
/// both simple names and a directory with aliases at its very end.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BATCH_NAMES_COUNT"] != nil))
func batchNameSelectionCost() throws {
  let count = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_BATCH_NAMES_COUNT"].flatMap(Int.init))
  try #require((512...150_000).contains(count))
  var p = Profile()
  p.name = "Batch names lab"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = 55999
  p.bucket = "mountly-test"
  p.user = "fixture"
  p.allowPlain = true
  p.readOnly = false
  let storage = try Storage(Account(p, secret: "test-only"))
  let session = storage.currentSession
  let order = (0..<count).map { $0.isMultiple(of: 2) ? $0 / 2 : count - 1 - $0 / 2 }
  for mixed in [false, true] {
    var entries = order.map { i in
      let prefix = mixed && i.isMultiple(of: 5) ? "Café Álbum" : "IMG"
      return Entry(name: "\(prefix)-\(i+100_000).jpg", size: 16, etag: "\"version\"")
    }
    if mixed {
      entries.append(Entry(name: "ｃａｆｅ\u{301} A\u{301}LBUM-100000.JPG", directory: true))
    }
    for round in 1...3 {
      try autoreleasepool {
        let before = try ProcessSample()
        let start = ContinuousClock.now
        let folder = try BatchNameFolder(storage, path: "Album", session: session, entries: entries)
        let built = try ProcessSample()
        let afterBuild = ContinuousClock.now
        try #require(folder.files.count == count - (mixed ? 1 : 0))
        try #require(folder.excluded == (mixed ? 2 : 0))
        var rule = BatchNameFolder.Rule()
        rule.prefix = "Copy-"
        let preview = try folder.preview(Set(0..<BatchNameFolder.limit), rule: rule)
        try BatchNameFolder.validate(preview.pairs, against: entries, in: "Album", profile: p)
        let end = try ProcessSample()
        let checked = ContinuousClock.now
        try #require(preview.bytes == Int64(BatchNameFolder.limit * 16))
        print(
          "NAMES_COST", count, mixed ? "mixed" : "ascii", round,
          "index_us", built.cpu - before.cpu, "check_us", end.cpu - built.cpu,
          "peak_bytes", end.peak, "physical_bytes", end.memory,
          "time", start.duration(to: afterBuild), afterBuild.duration(to: checked))
      }
    }
  }
}

private func baselineBatchKey(_ value: String) -> String {
  value.folding(options: .widthInsensitive, locale: nil)
    .folding(options: .caseInsensitive, locale: nil)
    .precomposedStringWithCanonicalMapping
}

private func baselineBatchAllowed(_ value: String) -> Bool {
  guard validComponent(value), value.utf8.first != 46, value.utf8.last != 46,
    !value.utf8.contains(58), !value.utf8.contains(92),
    !value.utf8.starts(with: [126, 36]), !EditSession.excluded(value),
    value.utf8.elementsEqual(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
  else { return false }
  let key = baselineBatchKey(value)
  return !["mountly-upload-", "mountly-backup-", "mountly-lock-", "mountly-trash-"]
    .contains { key.hasPrefix($0) }
}

@Test func batchNameRulesKeepFinderAliasesAndExactBytes() {
  var names = [
    "", ".", "..", ".x", "x.", "~$office", "my~$doc", ".DS_Store", ".~lock.a#", "a/b",
    "Café", "Cafe\u{301}", "ｃａｆｅ\u{301}", "ß", "Straße", "MOUNTLY-Backup-1", "İ", "i\u{307}",
    "Mountly-Lock-", "Ｍountly-trash-File", "mountly-upload-x", "mountly-locker-",
    " hello", "ok ok", "ok ", "\u{a0}nonbreaking", "写真.jpg", "☀️", "👩🏽‍💻",
    String(repeating: "A", count: 255), String(repeating: "X", count: 256),
    String(repeating: "á", count: 128), "2026-31-12 01.20.33.mov",
  ]
  for byte in UInt8(0)...127 {
    let t = String(UnicodeScalar(byte))
    names += [t, t + "x", "X" + t, "file" + t + "file", "mOuntly-" + t + "ock-1"]
  }
  for name in names {
    #expect(BatchNameFolder.key(name).utf8.elementsEqual(baselineBatchKey(name).utf8))
    #expect(BatchNameFolder.allowed(name) == baselineBatchAllowed(name))
  }
}

@Test func batchNameChecksStopWhenCancelledAndKeepLateAliases() async throws {
  var profile = Profile()
  profile.kind = .s3
  profile.name = "Offline batch names"
  profile.bucket = "mountly-test"
  profile.host = "127.0.0.1"
  profile.allowPlain = true
  profile.user = "fixture"
  profile.readOnly = false
  let storage = try Storage(Account(profile, secret: "test-only"))
  let session = storage.currentSession
  let rows = (0..<8192).map { index in
    Entry(name: "IMG\(index).jpg", size: 1234, etag: "\"v1\"")
  }
  let work = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try BatchNameFolder(storage, path: "", session: session, entries: rows)
  }
  await #expect(throws: CancellationError.self) { try await work.value }
  let alias = Entry(name: "ｉＭＧ0.JPG", directory: true)
  let folder = try BatchNameFolder(
    storage, path: "", session: session, entries: rows + [alias])
  #expect(folder.files.count == rows.count - 1 && folder.excluded == 2)
  #expect(folder.files.allSatisfy { $0.name != "IMG0.jpg" })
  let move = BatchNameFolder.Pair(from: rows[0], to: "Copy.jpg")
  var checks = 0
  #expect(throws: CancellationError.self) {
    try BatchNameFolder.validate([move], against: rows, in: "", profile: profile) {
      checks += 1
      if checks == 3 { throw CancellationError() }
    }
  }
  #expect(checks == 3)
  #expect(throws: Failure.self) {
    try BatchNameFolder.validate([move], against: rows + [alias], in: "", profile: profile)
  }
  #expect(throws: Failure.self) {
    try BatchNameFolder.validate(
      [move], against: rows + [Entry(name: "ＣＯＰＹ.JPG")], in: "", profile: profile)
  }
}
