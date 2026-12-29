import Foundation
import Testing

@testable import MountCore

private func fixtureSelection(
  _ a: URL, _ b: URL, count: Int
) async throws -> (S3AdditionSelection, [Int: Data]) {
  let plan = try await TransferPreview.load(from: .local(a), to: .local(b))
  var p = Profile()
  p.name = "Local S3 record"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = 1
  p.user = "fixture"
  p.allowPlain = true
  p.bucket = "unconnected"
  p.readOnly = false
  let storage = try Storage(Account(p, secret: "test-only"))
  let prefix = "Cafe\u{301}"
  var paths = [S3AdditionSelection.Item]()
  var digests = [Int: Data]()
  for i in 0..<count {
    let key = prefix.appendingRemote("item-\(i)")
    paths.append(.init(index: i, key: key, directory: false, size: 5))
    digests[i] = Data(repeating: UInt8(truncatingIfNeeded: i), count: 32)
  }
  let marker = prefix.appendingRemote("empty")
  paths.append(.init(index: count, key: marker, directory: true, size: 0))
  return (
    S3AdditionSelection(
      plan: plan, local: a, storage: storage, prefix: prefix,
      items: paths, files: count, bytes: Int64(count * 5), dotFiles: 0, empty: [marker]), digests
  )
}

@Test(arguments: [0, 1, 514])
func batchRecordConfirmsOnlyAnIntactPrefix(_ acknowledged: Int) async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 513)
    let profile = selection.storage.profile
    let store = a.deletingLastPathComponent().appendingPathComponent("receipts")
    let folder: URL
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: store)
      defer { writer.finish(complete: false) }
      let all = try await S3BatchRecord.list(profile.id, base: store)
      folder = try #require(all.first?.id)
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(folder, profile: profile, base: store)
      }
      #expect(throws: Failure.self) { try writer.acknowledge(2) }
      for i in 0..<acknowledged { try writer.acknowledge(i + 1) }
    }
    let opened = try await S3BatchRecord.load(folder, profile: profile, base: store)
    #expect(opened.confirmed == acknowledged && opened.bytes == 2565 && opened.count == 514)
    #expect(opened.paths(512..<600) == ["Café/item-512", "Café/empty/"])
    #expect(opened.prefix.utf8.elementsEqual("Cafe\u{301}".utf8))
    #expect(opened.items.last?.marker == true)
    var wrong = profile
    wrong.bucket = "different"
    let other = wrong
    await #expect(throws: Failure.self) {
      try await S3BatchRecord.load(folder, profile: other, base: store)
    }
    let offline = try Storage(Account(other, secret: "test-only"))
    await #expect(throws: Failure.self) {
      try await opened.check(using: offline, session: offline.sessionGeneration)
    }
    #expect(
      offline.transportHealth.requests == 0 && selection.storage.transportHealth.requests == 0)

    if acknowledged < opened.count {
      let ledger = folder.appendingPathComponent(S3BatchRecord.confirmations)
      let handle = try FileHandle(forWritingTo: ledger)
      try handle.seekToEnd()
      try handle.write(contentsOf: Data(repeating: 1, count: 17))
      #expect(
        try await S3BatchRecord.load(folder, profile: profile, base: store).confirmed
          == acknowledged)
      try handle.write(contentsOf: Data(repeating: 1, count: 15))
      try handle.close()
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(folder, profile: profile, base: store)
      }
    } else {
      let page = folder.appendingPathComponent(S3BatchRecord.pageFile(0))
      let handle = try FileHandle(forWritingTo: page)
      try handle.write(contentsOf: Data([255]))
      try handle.close()
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(folder, profile: profile, base: store)
      }
    }
  }
}

@Test func batchRecordMovesOnlyTheReviewedInventory() async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    let (selection, digests) = try await fixtureSelection(a, b, count: 1)
    let profile = selection.storage.profile
    let store = a.deletingLastPathComponent().appendingPathComponent("receipts")
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: store)
      try writer.acknowledge(1)
      writer.finish(complete: false)
    }
    let listed = try await S3BatchRecord.list(profile.id, base: store)
    let folder = try #require(listed.first?.id)
    let opened = try await S3BatchRecord.load(folder, profile: profile, base: store)
    let extra = folder.appendingPathComponent("Notes")
    let text = Data("keep this".utf8)
    try text.write(to: extra, options: .withoutOverwriting)
    #expect(throws: Failure.self) {
      try opened.moveRecord { _ in Issue.record("Moved an unreviewed document") }
    }
    #expect(try Data(contentsOf: extra) == text)
    try fm.removeItem(at: extra)
    let duplicate = b.appendingPathComponent(folder.lastPathComponent)
    try fm.copyItem(at: folder, to: duplicate)
    await #expect(throws: Failure.self) {
      try await S3BatchRecord.load(duplicate, profile: profile, base: store)
    }
    try fm.removeItem(at: duplicate)
    try fm.moveItem(at: folder, to: duplicate)
    try fm.createSymbolicLink(at: folder, withDestinationURL: duplicate)
    #expect(throws: Failure.self) { try opened.moveRecord { _ in Issue.record("Moved a link") } }
    await #expect(throws: Failure.self) {
      try await S3BatchRecord.load(folder, profile: profile, base: store)
    }
    try fm.removeItem(at: folder)
    try fm.moveItem(at: duplicate, to: folder)
    let held = try ClaimWitness(folder: folder, create: false)
    #expect(throws: Failure.self) {
      try opened.moveRecord { _ in Issue.record("Moved an active batch") }
    }
    held.finishReview()
    try opened.moveRecord { url in try fm.moveItem(at: url, to: duplicate) }
    #expect(try await S3BatchRecord.list(profile.id, base: store).isEmpty)
    #expect(fm.fileExists(atPath: duplicate.appendingPathComponent(S3BatchRecord.headerFile).path))
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

@Test func batchWriterPreservesSubstitutedFiles() async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    let (selection, digests) = try await fixtureSelection(a, b, count: 2)
    let profile = selection.storage.profile
    let store = a.deletingLastPathComponent().appendingPathComponent("receipts")
    let current: URL
    let retained = b.appendingPathComponent("original")
    let bytes = Data(repeating: 88, count: 32)
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: store)
      let listed = try await S3BatchRecord.list(profile.id, base: store)
      let folder = try #require(listed.first?.id)
      current = folder.appendingPathComponent(S3BatchRecord.confirmations)
      try writer.acknowledge(1)
      try fm.moveItem(at: current, to: retained)
      try bytes.write(to: current, options: .withoutOverwriting)
      #expect(throws: Failure.self) { try writer.acknowledge(2) }
      writer.finish(complete: false)
    }
    let all = try await S3BatchRecord.list(profile.id, base: store)
    try #require(all.count == 1)
    await #expect(throws: Failure.self) {
      try await S3BatchRecord.load(all[0].id, profile: profile, base: store)
    }
    #expect(try Data(contentsOf: current) == bytes)
    #expect(try Data(contentsOf: retained).count == 32)
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

@Test func batchWriterNeverRemovesAnEditedReceipt() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 1)
    let profile = selection.storage.profile
    let base = a.deletingLastPathComponent().appendingPathComponent("records")
    let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
    try writer.acknowledge(1)
    try writer.acknowledge(2)
    let list = try await S3BatchRecord.list(profile.id, base: base)
    let folder = try #require(list.first?.id)
    let page = folder.appendingPathComponent(S3BatchRecord.pageFile(0))
    let changed = Data("local change".utf8)
    try changed.write(to: page, options: .atomic)
    writer.finish(complete: true)
    #expect(try Data(contentsOf: page) == changed)
    #expect(try await S3BatchRecord.list(profile.id, base: base).count == 1)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BATCH_SCALE"] != nil))
func batchRecordScale() async throws {
  let count = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_BATCH_SCALE"].flatMap(Int.init))
  try #require((2...200_000).contains(count))
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: count - 1)
    let profile = selection.storage.profile
    let base = a.deletingLastPathComponent().appendingPathComponent("scale")
    let initial = try ProcessSample()
    let start = ContinuousClock.now
    let created: ContinuousClock.Instant
    let prepared: ProcessSample
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
      created = .now
      prepared = try ProcessSample()
      for number in 1..<count { try writer.acknowledge(number) }
      writer.finish(complete: false)
    }
    let marked = ContinuousClock.now
    let written = try ProcessSample()
    let list = try await S3BatchRecord.list(profile.id, base: base)
    let folder = try #require(list.first?.id)
    let opened = try await S3BatchRecord.load(folder, profile: profile, base: base)
    let done = ContinuousClock.now
    let final = try ProcessSample()
    #expect(opened.confirmed == count - 1 && opened.count == count)
    #expect(opened.paths((count - 1)..<count) == ["Café/empty/"])
    #expect(selection.storage.transportHealth.requests == 0)
    let names = try CheckedDirectory(folder).verified()
    let size = try names.reduce(Int64(0)) { previous, name in
      let info = try #require(try FolderCopy.info(folder.appendingPathComponent(name)))
      return previous + info.st_size
    }
    print(
      "BATCH_SCALE count=\(count) files=\(names.count) bytes=\(size) setup=\(start.duration(to: created)) ack=\(created.duration(to: marked)) open=\(marked.duration(to: done)) cpu_us=\(final.cpu-initial.cpu) before=\(initial.memory) created=\(prepared.memory) written=\(written.memory) after=\(final.memory) peak=\(final.peak)"
    )
  }
}

private enum BatchChange: CaseIterable, Sendable {
  case base, profile, redirectedProfile, replacedWitness, linkedWitness, changedWitness
  case baseAfter, profileAfter
}

@Test(arguments: BatchChange.allCases)
private func batchWriterStopsWhenAnAncestorOrTheLockChanges(_ change: BatchChange) async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    let (selection, digests) = try await fixtureSelection(a, b, count: 1)
    let id = selection.storage.profile.id
    let store = a.deletingLastPathComponent().appendingPathComponent("receipts")
    let writer = try S3BatchWriter(selection: selection, digests: digests, base: store)
    let all = try await S3BatchRecord.list(id, base: store)
    let folder = try #require(all.first?.id)
    let profile = folder.deletingLastPathComponent()
    let witness = folder.appendingPathComponent("writer.lock")
    let moved = b.appendingPathComponent("kept")
    let ledger = folder.appendingPathComponent(S3BatchRecord.confirmations)
    try writer.acknowledge(1)
    let after = change == .baseAfter || change == .profileAfter
    if after { try writer.acknowledge(2) }
    let bytes = try Data(contentsOf: ledger)
    switch change {
    case .base, .profile, .baseAfter, .profileAfter:
      // Move the original child *back*. Checking only its inode would
      // wrongly accept a different parent owned by the same user.
      let baseChanged = change == .base || change == .baseAfter
      let parent = baseChanged ? store : profile
      let child = baseChanged ? profile : folder
      try fm.moveItem(at: parent, to: moved)
      try fm.createDirectory(at: parent, withIntermediateDirectories: false)
      try fm.moveItem(at: moved.appendingPathComponent(child.lastPathComponent), to: child)
    case .redirectedProfile:
      try fm.moveItem(at: profile, to: moved)
      try fm.createSymbolicLink(at: profile, withDestinationURL: moved)
    case .replacedWitness:
      try fm.moveItem(at: witness, to: moved)
      try Data().write(to: witness, options: .withoutOverwriting)
    case .linkedWitness:
      try fm.linkItem(at: witness, to: moved)
    case .changedWitness:
      guard chmod(witness.path, 0o400) == 0 else { throw Failure("Could not change witness") }
    }
    if !after { #expect(throws: Failure.self) { try writer.acknowledge(2) } }
    writer.finish(complete: true)
    #expect(try Data(contentsOf: ledger) == bytes)
    #expect(fm.fileExists(atPath: witness.path))
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

@Test func simultaneousReceiptsHaveOneOwnerAndClosingIsFinal() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 2)
    let base = a.deletingLastPathComponent().appendingPathComponent("records")
    let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
    let list = try await S3BatchRecord.list(selection.storage.profile.id, base: base)
    let folder = try #require(list.first?.id)
    let ledger = folder.appendingPathComponent(S3BatchRecord.confirmations)
    for number in 1...2 {
      let accepted = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<24 {
          group.addTask {
            do {
              try writer.acknowledge(number)
              return true
            } catch { return false }
          }
        }
        var successes = 0
        for await ok in group where ok { successes += 1 }
        return successes
      }
      #expect(accepted == 1)
      #expect(try Data(contentsOf: ledger).count == 32 * number)
    }
    writer.finish(complete: false)
    #expect(throws: Failure.self) { try writer.acknowledge(3) }
    writer.finish(complete: true)
    #expect(try Data(contentsOf: ledger).count == 64)
  }
}

@Test func prematureCompletionCannotRemoveTheRecord() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 1)
    let base = a.deletingLastPathComponent().appendingPathComponent("records")
    let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
    try writer.acknowledge(1)
    writer.finish(complete: true)
    #expect(try await S3BatchRecord.list(selection.storage.profile.id, base: base).count == 1)
  }
}
