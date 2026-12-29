import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func contentBatchChecksTheWholeFilterAndOnlyTheFilter() async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    let nested = "photos/Álbum"
    for folder in [a, b] {
      let sub = folder.appendingPathComponent(nested)
      try fm.createDirectory(at: sub, withIntermediateDirectories: true)
      try Data([1, 2]).write(to: folder.appendingPathComponent("skipped"))
      for i in 0..<205 {
        let payload = Data([i.isMultiple(of: 2) && folder == b ? 1 : 0])
        try payload.write(to: sub.appendingPathComponent(String(format: "%04d", i)))
      }
      try Data().write(to: sub.appendingPathComponent("zero"))
      try Data(repeating: 1, count: folder == a ? 2 : 3).write(
        to: sub.appendingPathComponent("different-size"))
      try fm.createSymbolicLink(at: sub.appendingPathComponent("link"), withDestinationURL: folder)
    }
    try Data().write(to: a.appendingPathComponent("\(nested)/new"))
    let preview = try await TransferPreview.load(from: .local(a), to: .local(b))
    #expect(preview.unchecked == 207 && preview.conflicts == 2)
    let selected = try await preview.filtered(action: nil, query: " album ")
    #expect(selected.includesNewItems && selected.includesUnchecked)
    let ignored = try await preview.filtered(action: .conflict, query: "")
    #expect(!ignored.includesNewItems && !ignored.includesUnchecked)
    let all = try await preview.selectContents()
    #expect(all.bytes == 414 && all.remoteBytes == 0 && all.count == 207)
    let batch = try await preview.selectContents(selected.indices)
    #expect(batch.bytes == 410 && batch.remoteBytes == 0 && batch.count == 206)
    let pages = batch.paths(0..<100) + batch.paths(100..<200) + batch.paths(200..<300)
    #expect(pages.count == 206 && Set(pages).count == 206)
    #expect(pages.allSatisfy { $0.hasPrefix(nested + "/") })
    #expect(batch.paths(300..<400).isEmpty)
    let first = try #require(selected.indices.first)
    for indices in [
      [], ignored.indices, [first, first], [first + 1, first], [-1], [preview.items.count],
    ] {
      await #expect(throws: Failure.self) { try await preview.selectContents(indices) }
    }
    let updates = Mutex([ContentBatch.Progress]())
    let result = try await batch.check { progress in updates.withLock { $0.append(progress) } }
    #expect(result.count(.different) == 103 && result.count(.identical) == 103)
    #expect(result.count(.uncertain) == 0 && result.paths(.uncertain, 0..<20).isEmpty)
    let same = result.paths(.identical, 0..<100) + result.paths(.identical, 100..<200)
    let changed = result.paths(.different, 0..<100) + result.paths(.different, 100..<200)
    #expect(same.contains(nested + "/zero") && changed.contains(nested + "/0000"))
    #expect(Set(same).isDisjoint(with: changed) && Set(same + changed) == Set(pages))
    let events = updates.withLock { $0 }
    #expect(events.first == .starting && events.last == .validating)
    var previous: Int64 = 0
    var last = 0
    for progress in events.dropFirst().dropLast() {
      guard case .reading(let number, let path, let bytes) = progress else {
        Issue.record("Unexpected phase")
        continue
      }
      try #require(bytes >= previous && bytes <= batch.bytes)
      try #require(number == last || number == last + 1)
      try #require(pages[number - 1] == path)
      last = number
      previous = bytes
    }
    #expect(previous == batch.bytes && last == batch.count)
    #expect(!fm.fileExists(atPath: b.appendingPathComponent("\(nested)/new").path))
    try await preview.revalidate()
  }
}

@Test func contentBatchNeverPublishesAnInterruptedOrStaleReport() async throws {
  try await withPreviewPair { a, b in
    for folder in [a, b] {
      for file in ["one", "two"] {
        try Data("first".utf8).write(to: folder.appendingPathComponent(file))
      }
    }
    let preview = try await TransferPreview.load(from: .local(a), to: .local(b))
    let batch = try await preview.selectContents()
    for stop in [
      ContentBatch.Progress.starting, .reading(number: 2, path: "two", bytes: 10), .validating,
    ] {
      let work = Task {
        try await batch.check { if $0 == stop { withUnsafeCurrentTask { $0?.cancel() } } }
      }
      await #expect(throws: CancellationError.self) { try await work.value }
    }
    let changed = a.appendingPathComponent("one")
    await #expect(throws: Failure.self) {
      try await batch.check { progress in
        if progress == .validating { try? Data("other".utf8).write(to: changed, options: .atomic) }
      }
    }
    #expect(try Data(contentsOf: changed) == Data("other".utf8))
    #expect(try Data(contentsOf: b.appendingPathComponent("one")) == Data("first".utf8))
    await #expect(throws: Failure.self) { try await batch.check() }
    let large = ComparisonPair.File(
      folder: .local(a), node: nil, generation: 0,
      entry: Entry(name: "large", size: Int64.max))
    #expect(throws: Failure.self) { try ComparisonPair(source: large, target: large).cost() }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func contentBatchReadsBothWeakVersionsAndBoundsDirectoryRequests() async throws {
  let port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  func connection(_ test: String, _ side: String) throws -> Storage {
    var p = Profile()
    p.name = side
    p.kind = .dav
    p.host = "127.0.0.1"
    p.allowPlain = true
    p.port = port
    p.root = "compare-" + test + "/" + side
    return try Storage(Account(p))
  }
  for test in ["second-failure", "final-failure"] {
    let source = try connection(test, "left")
    let target = try connection(test, "right")
    let plan = try await TransferPreview.load(from: .remote(source, ""), to: .remote(target, ""))
    let batch = try await plan.selectContents()
    await #expect(throws: Failure.self) { try await batch.check() }
    for client in [source, target] {
      #expect(client.transportHealth.operations["GET"] == 1)
      #expect(client.transportHealth.operations["LIST"] == (test == "second-failure" ? 2 : 3))
    }
  }
  for test in ["batch-weak", "page"] {
    let left = try connection(test, "left")
    let right = try connection(test, "right")
    let preview = try await TransferPreview.load(from: .remote(left, ""), to: .remote(right, ""))
    let batch = try await preview.selectContents()
    let weak = test == "batch-weak"
    #expect(batch.count == (weak ? 1 : 101))
    #expect(batch.remoteBytes == (weak ? 20 : 1010) && batch.bytes == batch.remoteBytes)
    for client in [left, right] {
      #expect(client.transportHealth.operations == ["LIST": 1])
    }
    let result = try await batch.check()
    #expect(result.count(.identical) == (weak ? 0 : 100))
    #expect(result.firstOutcome == (weak ? .uncertain : .different))
    #expect(result.paths(.uncertain, 0..<100) == (weak ? ["same"] : []))
    #expect(result.paths(.different, 0..<100) == (weak ? [] : ["f-0100"]))
    for client in [left, right] {
      #expect(client.transportHealth.operations == ["LIST": 3, "GET": weak ? 2 : 101])
    }
    right.resetSession()
    await #expect(throws: Failure.self) { try await batch.check() }
    #expect(left.transportHealth.operations == ["LIST": 3, "GET": weak ? 2 : 101])
  }
}
