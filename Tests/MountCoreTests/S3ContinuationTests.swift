import Foundation
import Testing

@testable import MountCore

/// Reproduce the #213 receipt format, including a marker with no successor field.
private struct S3ReceiptFixture: Sendable {
  typealias Record = BatchNameRecord
  struct OldFinish: Codable {
    let id: UUID
    let count: Int
  }
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let profile: Profile

  init() {
    var p = Profile()
    p.kind = .s3
    p.host = "127.0.0.1"
    p.bucket = "mountly-test"
    p.user = "fixture"
    p.allowPlain = true
    p.readOnly = false
    profile = p
  }

  func create(
    _ count: Int, id: UUID = UUID(), sealed: Bool = true, first: Int = 0,
    decomposed: Bool = false, copyTo: String? = nil
  ) throws -> Record {
    try Journal.prepareDirectory(for: profile.id, base: base)
    let dir = base.appendingPathComponent(profile.id.uuidString).appendingPathComponent(
      id.uuidString)
    guard mkdir(dir.path, 0o700) == 0 else { throw Journal.unavailable }
    let lock = try ClaimWitness(folder: dir, create: true)
    defer { withExtendedLifetime(lock) {} }
    let files = try JournalFiles(dir)
    try files.remember("writer.lock")
    let ledger = try files.appendOnly(Record.steps, witness: lock)
    let pairs = (first..<3).map { i in
      let name = "File-\(i).dat"
      return BatchNameFolder.Pair(
        from: Entry(name: name, size: 3, modified: Date(timeIntervalSince1970: 1), etag: "\"v1\""),
        to: (decomposed ? "Cafe\u{301}-" : "Café-") + name)
    }
    let header = Record.Header(
      format: .duplicateS3, id: id, profile: profile.id,
      target: try BatchDirectories("Album", copyTo: copyTo).target(profile),
      started: Date(timeIntervalSince1970: 2), folder: "Album", pairs: pairs,
      digests: (first..<3).map { Data(repeating: UInt8($0), count: 32) },
      witness: lock.identity,
      ledger: try JournalFiles.File(at: dir.appendingPathComponent(Record.steps).path).node,
      copyTo: copyTo
    )
    try DiskState.write(header, to: dir.appendingPathComponent(Record.manifest), exclusive: true)
    for i in 0..<count {
      try files.append(BatchReceipts.stamp(header.prefix, i + 1), to: ledger, at: Int64(i * 32))
    }
    if sealed {
      try DiskState.write(
        OldFinish(id: id, count: count), to: dir.appendingPathComponent(Record.completion),
        exclusive: true)
    }
    return Record(
      url: dir, header: header, receipts: count, node: try JournalFiles.Directory(dir).node,
      finish: sealed ? .init(id: id, count: count) : nil)
  }

  func load(_ record: Record) throws -> Record {
    try Record.inspect(record.url, matching: record.node, profile: profile) { $0 }
  }
}

@Test func s3ContinuationRequiresASealedCountAndSkipsTheUncertainRow() throws {
  let lab = S3ReceiptFixture()
  defer { try? FileManager.default.removeItem(at: lab.base) }
  for count in 0...6 {
    let row = try lab.load(lab.create(count))
    let left = [3, 2, 2, 1, 1, 0, 0][count]
    #expect(row.unattempted == left)
    #expect(row.canContinue == (left > 0))
    #expect(row.pairs.indices.filter { row.outcome($0) == .unattempted }.count == left)
    let broken = try lab.load(lab.create(count, sealed: false))
    #expect(!broken.canContinue)
    #expect(broken.pairs.indices.filter { broken.outcome($0) == .missing }.count == left)
    #expect(throws: Failure.self) {
      try broken.withRemaining(profile: lab.profile) { _ in }
    }
  }
}

@Test func s3ContinuationIsExclusiveAcrossIndependentReviews() async throws {
  let lab = S3ReceiptFixture()
  defer { try? FileManager.default.removeItem(at: lab.base) }
  let source = try lab.create(3)
  let readers = try [lab.load(source), lab.load(source)]
  let winners = await withTaskGroup(of: UUID?.self) { group in
    for reader in readers {
      group.addTask {
        let id = UUID()
        return try? reader.follow(with: id, profile: lab.profile, base: lab.base) {
          _ = try lab.create(2, id: id, first: 2)
          return id
        }
      }
    }
    var ids = [UUID]()
    for await value in group {
      if let value { ids.append(value) }
    }
    return ids
  }
  try #require(winners.count == 1)
  let retired = try lab.load(source)
  #expect(retired.continued && !retired.canContinue)
  #expect(retired.uncertain == 1)
  let child = try await retired.continuation(profile: lab.profile)
  #expect(child.header.id == winners.first && child.complete)
  #expect(child.pairs == [source.pairs[2]])
  #expect(throws: Failure.self) {
    try source.follow(with: UUID(), profile: lab.profile, base: lab.base) {
      Issue.record("Old approval should not start another journal")
    }
  }
}

@Test func s3ContinuationRejectsAChangedChildAndBusyOrDamagedSource() async throws {
  let lab = S3ReceiptFixture()
  defer { try? FileManager.default.removeItem(at: lab.base) }
  let row = try lab.create(2)
  let busy = try ClaimWitness(folder: row.url, create: false)
  #expect(throws: Failure.self) { try row.withRemaining(profile: lab.profile) { _ in } }
  busy.finishReview()
  let childID = UUID()
  try row.follow(with: childID, profile: lab.profile, base: lab.base) {
    _ = try lab.create(4, id: childID, first: 1, decomposed: true)
  }
  let linked = try lab.load(row)
  await #expect(throws: Failure.self) { try await linked.continuation(profile: lab.profile) }

  let damaged = try lab.create(3)
  let steps = damaged.url.appendingPathComponent(BatchNameRecord.steps)
  let handle = try FileHandle(forWritingTo: steps)
  defer { try? handle.close() }
  for count: UInt64 in [95, 64, 0] {
    try handle.truncate(atOffset: count)
    #expect(throws: Failure.self) { try damaged.withRemaining(profile: lab.profile) { _ in } }
  }
}

@Test func batchDirectoriesBindBothFoldersWhenResuming() async throws {
  let lab = S3ReceiptFixture()
  defer { try? FileManager.default.removeItem(at: lab.base) }
  // The previous reader decodes these two fields, ignores unknown
  // keys and compares the target against the source folder alone.
  struct LegacyPaths: Decodable {
    let folder, target: String
  }
  func oldReaderAccepts(_ record: BatchNameRecord) throws -> Bool {
    let saved = try BatchReceipts.read(
      LegacyPaths.self, BatchNameRecord.manifest, in: record.url, maximum: 1 << 20)
    return saved.target == lab.profile.recoveryTarget(saved.folder)
  }
  let same = try lab.create(2)
  #expect(try oldReaderAccepts(same))
  #expect(try lab.load(same).copyTo == nil)
  #expect(same.header.target == lab.profile.recoveryTarget("Album"))
  let original = try lab.create(2, copyTo: "A/Cafe\u{301}")
  #expect(try !oldReaderAccepts(original))
  let reopened = try lab.load(original)
  #expect(reopened.copyTo?.utf8.elementsEqual("A/Cafe\u{301}".utf8) == true)
  #expect(reopened.header.target != same.header.target)
  try reopened.withRemaining(profile: lab.profile) { _ in }
  let childID = UUID()
  try reopened.follow(with: childID, profile: lab.profile, base: lab.base) {
    _ = try lab.create(4, id: childID, first: 1, copyTo: "A/Café")
  }
  let linked = try lab.load(original)
  await #expect(throws: Failure.self) { try await linked.continuation(profile: lab.profile) }
  for path in [nil, "Archive", "", "A/Café", "A/../B", "Album"] as [String?] {
    let row = try lab.create(3, copyTo: "A/Cafe\u{301}")
    var edited = row.header
    edited.copyTo = path
    try DiskState.write(
      edited, to: row.url.appendingPathComponent(BatchNameRecord.manifest),
      durable: true)
    #expect(throws: Failure.self) { try lab.load(row) }
  }
  let toRoot = try lab.create(2, copyTo: "")
  #expect(try lab.load(toRoot).copyTo == "")
  #expect(toRoot.header.target != same.header.target)
}
