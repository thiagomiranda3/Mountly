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
      let all = try await S3BatchRecord.history(profile.id, base: store).records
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
    let listed = try await S3BatchRecord.history(profile.id, base: store).records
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
    #expect(try await S3BatchRecord.history(profile.id, base: store).records.isEmpty)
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
      let listed = try await S3BatchRecord.history(profile.id, base: store).records
      let folder = try #require(listed.first?.id)
      current = folder.appendingPathComponent(S3BatchRecord.confirmations)
      try writer.acknowledge(1)
      try fm.moveItem(at: current, to: retained)
      try bytes.write(to: current, options: .withoutOverwriting)
      #expect(throws: Failure.self) { try writer.acknowledge(2) }
      writer.finish(complete: false)
    }
    let all = try await S3BatchRecord.history(profile.id, base: store).records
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
    let list = try await S3BatchRecord.history(profile.id, base: base).records
    let folder = try #require(list.first?.id)
    let page = folder.appendingPathComponent(S3BatchRecord.pageFile(0))
    let changed = Data("local change".utf8)
    try changed.write(to: page, options: .atomic)
    writer.finish(complete: true)
    #expect(try Data(contentsOf: page) == changed)
    #expect(try await S3BatchRecord.history(profile.id, base: base).total == 1)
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
    let list = try await S3BatchRecord.history(profile.id, base: base).records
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
    let all = try await S3BatchRecord.history(id, base: store).records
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
    let list = try await S3BatchRecord.history(selection.storage.profile.id, base: base).records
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
    #expect(try await S3BatchRecord.history(selection.storage.profile.id, base: base).total == 1)
  }
}

@Test func batchHistoryOnlyOpensTheSelectedReceiptAndKeepsUnknownNames() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 3)
    let profile = selection.storage.profile
    let base = a.deletingLastPathComponent().appendingPathComponent("receipts")
    let folder = base.appendingPathComponent(profile.id.uuidString)
    let fm = FileManager.default
    typealias History = S3BatchRecord.HistoryPage
    let empty = try await S3BatchRecord.history(profile.id, index: .max, base: base)
    #expect(empty.total == 0 && empty.records.isEmpty && empty.first == 0 && empty.last == 0)
    for _ in 0..<17 {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
      try writer.acknowledge(1)
      writer.finish(complete: false)
    }
    let payload = Data("preserve locally".utf8)
    let hidden = folder.appendingPathComponent(".oculto")
    let unusual = folder.appendingPathComponent("lote incompleto")
    let link = folder.appendingPathComponent(".alias")
    try payload.write(to: hidden)
    try payload.write(to: folder.appendingPathComponent(".DS_Store"))
    try fm.createDirectory(at: unusual, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: link, withDestinationURL: b)
    let known = try Journal.pending(profile.id, base: base)
    var reference = [(String, Date)]()
    for url in known {
      let info = try #require(try FolderCopy.info(url))
      let time = info.st_birthtimespec
      let seconds = Double(time.tv_sec) + Double(time.tv_nsec) / 1.0e9
      reference.append((url.lastPathComponent, Date(timeIntervalSince1970: seconds)))
    }
    reference.sort { a, b in
      if a.1 != b.1 { return a.1 > b.1 }
      return a.0 < b.0
    }
    #expect(reference.count == 20)
    var summaries = [S3BatchRecord.Summary]()
    let last = (known.count - 1) / History.limit
    for index in 0...last {
      let page = try await S3BatchRecord.history(profile.id, index: index, base: base)
      #expect(page.index == index && page.total == known.count && page.records.count <= History.limit)
      #expect(page.first == summaries.count + 1)
      summaries += page.records
      #expect(page.last == summaries.count)
    }
    #expect(summaries.map { $0.id.lastPathComponent } == reference.map(\.0))
    #expect(summaries.map(\.date) == reference.map(\.1))
    #expect(summaries.filter(\.recognized).count == 17)
    for unknown in summaries where !unknown.recognized {
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(unknown, profile: profile, base: base)
      }
    }
    let oldest = try await S3BatchRecord.history(profile.id, index: .max, base: base)
    #expect(oldest.index == last)
    let newest = try await S3BatchRecord.history(profile.id, index: .min, base: base)
    #expect(newest.index == 0)
    let found = summaries.last(where: \.recognized)
    let receipt = try #require(found)
    let opened = try await S3BatchRecord.load(receipt, profile: profile, base: base)
    #expect(opened.confirmed == 1 && opened.count == 4)
    #expect(try Data(contentsOf: hidden) == payload)
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

@Test func batchHistoryRejectsAReusedNameEvenIfTheNewReceiptIsValid() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 1)
    let profile = selection.storage.profile
    let base = a.deletingLastPathComponent().appendingPathComponent("receipts")
    let kept = a.appendingPathComponent("saved")
    let fm = FileManager.default
    let original: S3BatchRecord.Summary
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: base)
      defer { writer.finish(complete: false) }
      let page = try await S3BatchRecord.history(profile.id, base: base)
      original = try #require(page.records.first)
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(original, profile: profile, base: base)
      }
    }
    try fm.moveItem(at: original.id, to: kept)
    try fm.createDirectory(at: original.id, withIntermediateDirectories: false)
    let during = try await S3BatchRecord.history(profile.id, base: base)
    let stale = try #require(during.records.first)
    #expect(stale.id == original.id && stale.recognized)
    try fm.removeItem(at: original.id)
    try fm.moveItem(at: kept, to: original.id)
    let record = try await S3BatchRecord.load(original, profile: profile, base: base)
    #expect(record.count == 2 && record.confirmed == 0)
    await #expect(throws: Failure.self) {
      try await S3BatchRecord.load(stale, profile: profile, base: base)
    }
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

#if DEBUG || MOUNTLY_BENCH
  @Test func batchHistoryCancelsBeforeOpeningAnObsoletePage() async throws {
    let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let task = Task {
      try await S3BatchRecord.HistoryPage.$starting.withValue({
        withUnsafeCurrentTask { $0?.cancel() }
      }) {
        try await S3BatchRecord.history(UUID(), base: base)
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: base.path))
  }
#endif

@Test func batchArchiveIsLocalAndBoundToTheOriginalDestination() async throws {
  try await withPreviewPair { a, b in
    let (selection, digests) = try await fixtureSelection(a, b, count: 2)
    let original = selection.storage.profile
    let store = a.deletingLastPathComponent().appending(path: "batches")
    let empty = try await S3BatchRecord.archive(base: store)
    #expect(empty.folders.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.path))
    do {
      let writer = try S3BatchWriter(selection: selection, digests: digests, base: store)
      try writer.acknowledge(1)
      writer.finish(complete: false)
    }
    let archive = try await S3BatchRecord.archive(base: store)
    let entry = try #require(archive.folders.first)
    #expect(archive.folders.count == 1 && !archive.unidentified)
    #expect(entry.id == original.id)
    let summary = try #require(try await entry.history().records.first)
    let location = try await entry.locate(summary)
    #expect(location.lastPathComponent == summary.id.lastPathComponent)
    let profileKey = try #require(S3BatchRecord.Destination(original))
    var cosmetic = original
    cosmetic.catalogRevision = UUID()
    cosmetic.readOnly = true
    cosmetic.name = "new name"
    #expect(S3BatchRecord.Destination(cosmetic) == profileKey)
    let record = try await S3BatchRecord.load(summary, profile: cosmetic, base: store)
    #expect(record.confirmed == 1)
    let saved = try Data(contentsOf: location.appending(path: S3BatchRecord.confirmations))
    for index in 0..<10 {
      var variant = original
      switch index {
      case 0: variant.bucket += "-changed"
      case 1: variant.root = "other"
      case 2: variant.user = "other"
      case 3: variant.host = "localhost"
      case 4: variant.port += 1
      case 5: variant.region = "other"
      case 6: variant.awsProfile = "second"
      case 7: variant.allowPlain.toggle()
      case 8: variant.id = UUID()
      default: variant.kind = .dav
      }
      let changed = variant
      #expect(S3BatchRecord.Destination(changed) != profileKey)
      await #expect(throws: Failure.self) {
        try await S3BatchRecord.load(summary, profile: changed, base: store)
      }
    }
    var left = original
    var right = original
    left.root = "Cafe\u{301}"
    right.root = "Café"
    #expect(S3BatchRecord.Destination(left) != S3BatchRecord.Destination(right))
    #expect(try Data(contentsOf: location.appending(path: S3BatchRecord.confirmations)) == saved)
    #expect(try await entry.history().total == 1)
    #expect(selection.storage.transportHealth.requests == 0)
  }
}

@Test func batchArchiveDoesNotFollowReplacedFoldersOrRecords() async throws {
  try await withPreviewPair { a, outside in
    let fm = FileManager.default
    let base = a.appending(path: "batches")
    let id = UUID()
    let group = base.appending(path: id.uuidString)
    try fm.createDirectory(at: group, withIntermediateDirectories: true)
    try Data().write(to: group.appending(path: ".DS_Store"))
    #expect(try await S3BatchRecord.archive(base: base).folders.isEmpty)
    for _ in 0..<11 {
      try fm.createDirectory(
        at: group.appending(path: UUID().uuidString), withIntermediateDirectories: false)
    }
    let other = base.appending(path: UUID().uuidString)
    try fm.createSymbolicLink(at: other, withDestinationURL: outside)
    let inventory = try await S3BatchRecord.archive(base: base)
    #expect(inventory.unidentified && inventory.folders.count == 1)
    let folder = try #require(inventory.folders.first)
    #expect(try await folder.locate().lastPathComponent == id.uuidString)
    let first = try await folder.history()
    let last = try await folder.history(index: .max)
    #expect(first.total == 11 && first.records.count == 5 && last.records.count == 1)
    let record = try #require(first.records.first)
    let actual = try await folder.locate(record)
    try fm.moveItem(at: actual, to: a.appending(path: "old"))
    try fm.createDirectory(at: actual, withIntermediateDirectories: false)
    await #expect(throws: Failure.self) { try await folder.locate(record) }
    let retired = a.appending(path: "old-group")
    try fm.moveItem(at: group, to: retired)
    try fm.createSymbolicLink(at: group, withDestinationURL: retired)
    await #expect(throws: Failure.self) { try await folder.history() }
    await #expect(throws: Failure.self) { try await folder.locate() }
    try fm.removeItem(at: group)
    try fm.createDirectory(at: group, withIntermediateDirectories: false)
    await #expect(throws: Failure.self) { try await folder.locate() }
    try fm.moveItem(at: base, to: a.appending(path: "old-root"))
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    await #expect(throws: Failure.self) { try await inventory.locate() }
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
  }
}
