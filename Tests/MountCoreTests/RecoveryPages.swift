import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  extension LocalRecoveryFixture {
    func populateRecovery(_ count: Int) throws {
      let bytes = Data("test".utf8)
      let digest = Data(SHA256.hash(data: bytes)).base64EncodedString()
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      for i in 0..<count {
        try autoreleasepool {
          let dir = session.recoveryFolder.appending(path: UUID().uuidString)
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
          try bytes.write(to: dir.appending(path: i.isMultiple(of: 2) ? "local" : "server"))
          let path = i.isMultiple(of: 3) ? "Pastas/Seleção \(i).txt" : "Other/\(i).dat"
          // Simulate old folders with second-resolution receipts and no xattrs.
          let fields = ["digest": digest, "path": path, "date": "2026-01-01T00:00:00Z"]
          try encoder.encode(fields).write(to: dir.appending(path: "info.plist"))
        }
      }
    }
  }

  private func recoveryPeak() -> Int {
    var value = rusage()
    _ = getrusage(RUSAGE_SELF, &value)
    return Int(value.ru_maxrss)
  }

  @Test func recoveryInitialPageWork() async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    let count = Int(ProcessInfo.processInfo.environment["MOUNTLY_RECOVERY_COUNT"] ?? "") ?? 37
    try #require((1...100_000).contains(count))
    try f.populateRecovery(count)
    let initial = recoveryPeak()
    let started = ContinuousClock.now
    let opens = Mutex(0)
    let page = try await EditSession.RecoveryPage.$opening.withValue({ _ in
      opens.withLock { $0 += 1 }
    }) { try await f.session.recoveryPage() }
    let elapsed = started.duration(to: .now)
    let growth = recoveryPeak() - initial
    let opened = opens.withLock { $0 }
    print(
      "Recovery menu", count + 1, "rows opened", opened, "elapsed", elapsed, "peak growth", growth)
    #expect(page.total == count + 1 && page.index == 0 && !page.incomplete)
    #expect(opened == min(EditSession.RecoveryPage.limit, count + 1))
    #expect(page.rows.count == opened)
    #expect(page.rows.allSatisfy { $0.copy != nil })
    #expect((page.bytes == nil) == (count + 1 > page.rows.count))
    if count > 100 {
      let before = ContinuousClock.now
      let filtered = try await f.session.recoveryPage(matching: "Seleção")
      let filteredTime = before.duration(to: .now)
      let end = ContinuousClock.now
      let last = try await f.session.recoveryPage(
        index: .max, matching: "Seleção", previous: filtered)
      let endTime = end.duration(to: .now)
      let hits = (count + 2) / 3
      #expect(filtered.total == hits && filtered.bytes == Int64(4 * hits))
      #expect(last.last == hits && last.bytes == filtered.bytes)
      print(
        "Recovery search", hits, "matches", filteredTime, "last", endTime,
        "peak growth", recoveryPeak() - initial)
    }
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test func recoveryPagesCoverEveryNameAndMeasureOnlyOnDemand() async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    try f.populateRecovery(60)
    let root = f.session.recoveryFolder
    try Data().write(to: root.appending(path: ".DS_Store"))
    let first = try await f.session.recoveryPage(index: -1)
    let last = try await f.session.recoveryPage(index: .max)
    #expect(first.total == 61 && first.index == 0 && first.first == 1 && first.last == 12)
    #expect(last.total == 61 && last.index == 5 && last.first == 61 && last.last == 61)
    #expect(first.bytes == nil && last.bytes == nil)
    var list = [URL]()
    for index in 0...last.index {
      let page = try await f.session.recoveryPage(index: index)
      #expect(!page.incomplete && page.index == index)
      list.append(contentsOf: page.rows.map(\.id))
    }
    let all = try await f.session.recoveryCopies()
    #expect(list.count == 61 && Set(list) == Set(all.map(\.id)))
    let measured = try await f.session.recoveryPage(measure: true)
    #expect(measured.bytes == 39 + 4 * 60 && !measured.incomplete)
    #expect(measured.rows.map(\.id) == first.rows.map(\.id))
    let opened = Mutex(0)
    let measuredLast = try await EditSession.RecoveryPage.$opening.withValue({ _ in
      opened.withLock { $0 += 1 }
    }) {
      try await f.session.recoveryPage(index: .max, measure: true, previous: measured)
    }
    #expect(measuredLast.rows.map(\.id) == last.rows.map(\.id))
    #expect(opened.withLock { $0 } == last.rows.count)
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test func recoverySearchIncludesOlderCopiesAndRefreshesAfterChanges() async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    try f.populateRecovery(60)
    let query = "sELEÇÃO"
    let first = try await f.session.recoveryPage(matching: query)
    #expect(first.total == 20 && first.bytes == 80 && first.rows.count == 12)
    let opened = Mutex(0)
    let second = try await EditSession.RecoveryPage.$opening.withValue({ _ in
      opened.withLock { $0 += 1 }
    }) {
      try await f.session.recoveryPage(index: 1, matching: query, previous: first)
    }
    #expect(opened.withLock { $0 } == 8 && second.bytes == first.bytes && second.rows.count == 8)
    let titles = (first.rows + second.rows).compactMap { $0.copy?.path }
    #expect(Set(titles) == Set((0..<20).map { "Pastas/Seleção \($0 * 3).txt" }))
    let cleared = try await f.session.recoveryPage(matching: "not a match", previous: first)
    #expect(cleared.total == 0 && cleared.rows.isEmpty && !cleared.incomplete)
    try await f.session.preserve("Seleção nova", source: f.source, expected: fileDigest(f.source))
    let updated = try await f.session.recoveryPage(matching: query, previous: first)
    #expect(updated.total == 21 && updated.bytes == 119)
    let noFilter = try await f.session.recoveryPage(previous: updated)
    #expect(noFilter.total == 62 && noFilter.bytes == nil)
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test(arguments: ["both", "receipt", "folder", "duplicate", "oversized"])
  func recoveryPagesFlagUnreadableOrAmbiguousRecords(_ problem: String) async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    let fm = FileManager.default
    let folder = f.item.id
    let other = f.root.appending(path: "elsewhere")
    let receipt = folder.appending(path: "info.plist")
    switch problem {
    case "both": try f.payload.write(to: folder.appending(path: "server"))
    case "receipt": try Data("broken".utf8).write(to: receipt)
    case "folder":
      try fm.moveItem(at: folder, to: other)
      try fm.createSymbolicLink(at: folder, withDestinationURL: other)
    case "duplicate": try fm.linkItem(at: receipt, to: other)
    default: try Data(repeating: 0, count: (64 << 10) + 1).write(to: receipt)
    }
    let page = try await f.session.recoveryPage()
    #expect(page.incomplete && page.total == 1 && page.bytes == nil)
    #expect(page.rows.count == 1 && page.rows.first?.copy == nil)
    let search = try await f.session.recoveryPage(matching: "old")
    #expect(search.total == 0 && search.incomplete && search.bytes == nil)
    let measured = try await f.session.recoveryPage(measure: true)
    #expect(measured.incomplete && measured.total == 1 && measured.bytes == nil)
    #expect(try Data(contentsOf: f.item.url) == f.payload)
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test func recoveryPageDoesNotBlockExportsOrTheSessionAndCancels() async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    try f.populateRecovery(14)
    let gate = StalledIO()
    defer { gate.release() }
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let calls = Mutex(0)
    let listing = Task {
      defer { signal.finish() }
      return try await EditSession.RecoveryPage.$opening.withValue({ _ in
        let first = calls.withLock { n in
          n += 1
          return n == 1
        }
        if first {
          signal.yield()
          signal.finish()
          guard gate.hold() else { throw Failure("Page blocked a separate file operation") }
        }
      }) { try await f.session.recoveryPage(matching: "old") }
    }
    var events = entered.makeAsyncIterator()
    try #require(await events.next() != nil)
    let driver = DispatchQueue(label: "Test.recovery.page.export", qos: .userInitiated)
    try await Task(executorPreference: driver) {
      gate.request()
      defer {
        listing.cancel()
        gate.release()
      }
      #expect(try await f.session.originalNames(matching: "file").isEmpty)
      try await f.session.exportCopy(f.item, to: f.copy)
    }.value
    await #expect(throws: CancellationError.self) { try await listing.value }
    #expect(calls.withLock { $0 } == 1)
    #expect(try Data(contentsOf: f.copy) == f.payload)
    #expect(try await f.session.recoveryPage().total == 15)
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test(arguments: [true, false])
  func recoveryPageRejectsExchangedHistoryWhileOpening(search: Bool) async throws {
    let f = try await LocalRecoveryFixture(bytes: 39)
    defer { f.remove() }
    let root = f.session.recoveryFolder
    let saved = f.root.appending(path: "retired-history")
    let didSwap = Mutex(false)
    await EditSession.RecoveryPage.$opening.withValue({ _ in
      guard
        didSwap.withLock({ old in
          defer { old = true }
          return !old
        })
      else { return }
      try FileManager.default.moveItem(at: root, to: saved)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }) {
      await #expect(throws: Failure.self) {
        try await f.session.recoveryPage(matching: search ? "old" : "")
      }
    }
    #expect(didSwap.withLock { $0 })
    #expect(try await f.session.recoveryPage().rows.isEmpty)
    let copy = saved.appending(path: f.item.id.lastPathComponent).appending(path: "local")
    #expect(try Data(contentsOf: copy) == f.payload)
  }
#endif
