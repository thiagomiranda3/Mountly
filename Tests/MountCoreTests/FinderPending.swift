import Foundation
import Testing

@testable import MountCore

@Test func finderPreviewCapsFoldersAndVerifiesEvenTheFinalEntry() throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? fm.removeItem(at: root) }
  let id = UUID()
  let parent = root.appendingPathComponent(id.uuidString, isDirectory: true)
  try Journal.previewForFinder(id, base: root) { _ in Issue.record("Unexpected folder") }
  try Journal.prepareDirectory(for: id, base: root)
  try Data().write(to: parent.appendingPathComponent(".DS_Store"))
  let count = Journal.finderLimit + 41
  for i in 0..<count {
    try fm.createDirectory(
      at: parent.appendingPathComponent(".item-\(i)"), withIntermediateDirectories: false)
  }
  var paths = Set<URL>()
  try Journal.previewForFinder(id, base: root) { folder in
    #expect(folder.lastPathComponent.hasPrefix(".item-"))
    paths.insert(folder)
  }
  #expect(paths.count == Journal.finderLimit)
  #expect(try Journal.displayCount(id, base: root) == count)
  var visits = 0
  #expect(throws: Failure.self) {
    try Journal.previewForFinder(id, base: root) { _ in
      visits += 1
      if visits == Journal.finderLimit {
        try fm.moveItem(at: parent, to: root.appendingPathComponent("preserved"))
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
      }
    }
  }
  #expect(visits == Journal.finderLimit)
  #expect(
    try fm.contentsOfDirectory(atPath: root.appendingPathComponent("preserved").path).count == count
      + 1)
}

@Test func finderPreviewReportsOnlyMatchingJournalsAndDropsObsoleteReads() async throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? fm.removeItem(at: root) }
  var profile = Profile()
  profile.name = "Finder"
  profile.kind = .ftp
  profile.host = "127.0.0.1"
  profile.user = "fixture"
  profile.allowPlain = true
  profile.readOnly = false
  if profile.kind.usesFTP { profile.exclusiveFTPWriter = true }
  let storage = try Storage(Account(profile, secret: "test-only"))
  let generation = storage.sessionGeneration
  let before = await storage.statistics()

  func make(_ name: String, _ state: String) throws {
    let job = try Journal(profile: profile, path: name, size: 5, version: "", base: root)
    try Data("local".utf8).write(to: job.file)
    if state == "receiving" { return }
    try job.beginUpload(fileDigest(job.file))
    try job.record(state)
  }
  try make("first.txt", "unconfirmed")
  try make("second.txt", "conflict")
  try make("partial.txt", "receiving")
  profile.user = "another"
  try make("elsewhere.txt", "conflict")

  var result = [String: Bool]()
  try Journal.finderMarks(storage, generation: generation, base: root) { result[$0] = $1 }
  #expect(result == ["first.txt": false, "second.txt": true])
  let cancelled = Task {
    var visits = 0
    do {
      try Journal.finderMarks(storage, generation: generation, base: root) { _, _ in
        visits += 1
        withUnsafeCurrentTask { $0?.cancel() }
      }
      Issue.record("Returned an incomplete preview")
    } catch is CancellationError {}
    return visits
  }
  #expect(try await cancelled.value == 1)
  var visits = 0
  #expect(throws: Failure.self) {
    try Journal.finderMarks(storage, generation: generation, base: root) { _, _ in
      visits += 1
      storage.resetSession()
    }
  }
  #expect(visits == 1)
  #expect(try Journal.displayCount(profile.id, base: root) == 4)
  #expect(await storage.statistics().requests == before.requests)
}

#if DEBUG || MOUNTLY_BENCH
  /// Measure only traversal. A separate test checks the same record reader
  /// with actual SQLite journals, conflict states and a generation change.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FINDER_PENDING_COST"] != nil))
  func finderPreviewCost() throws {
    let env = ProcessInfo.processInfo.environment
    let count = try #require(env["MOUNTLY_FINDER_PENDING_COST"].flatMap(Int.init))
    let reference = env["MOUNTLY_FINDER_PENDING_REFERENCE"] == "1"
    try #require((Journal.finderLimit...50_000).contains(count))
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try Journal.prepareDirectory(for: id, base: root)
    let parent = root.appendingPathComponent(id.uuidString, isDirectory: true)
    for _ in 0..<count {
      let path = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
      guard mkdir(path.path, 0o700) == 0 else { throw Failure("Test directory unavailable") }
    }
    var samples = [Double]()
    let before = try ProcessSample()
    for _ in 0..<11 {
      let start = DispatchTime.now()
      let visited = try autoreleasepool {
        if reference {
          return try Journal.pending(id, base: root).prefix(Journal.finderLimit).reduce(0) {
            n, url in
            n + url.lastPathComponent.utf8.count
          }
        }
        var bytes = 0
        try Journal.previewForFinder(id, base: root) { url in
          bytes += url.lastPathComponent.utf8.count
        }
        return bytes
      }
      samples.append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
      try #require(visited == Journal.finderLimit * 36)
    }
    let after = try ProcessSample()
    print(
      "FINDER_PENDING entries=\(count) reference=\(reference) median_ms=\(samples.sorted()[5]) peak_delta=\(after.peak - before.peak) footprint_delta=\(Int64(after.memory) - Int64(before.memory)) cpu_us=\(after.cpu - before.cpu)"
    )
  }
#endif
