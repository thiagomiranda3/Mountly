import CryptoKit
import Foundation
import Testing

@testable import MountCore

private func fingerprint(_ index: Int) -> SHA256.Digest {
  SHA256.hash(data: Data("From camera/Item-\(index).heic".utf8))
}

@Test func finderHistoryKeepsEveryEvictionWhenTheBackingStoreGrows() {
  var history = FinderPathHistory()
  #expect(history.bytes == 0)
  #expect(!history.contains(fingerprint(0)))
  let count = 50_000
  let start = ContinuousClock.now
  for i in 0..<count {
    history.add(fingerprint(i))
    if i == 0 { #expect(history.bytes == 8192) }
    if i == 2048 { #expect(history.bytes == 8192 + 131072) }
  }
  let elapsed = start.duration(to: .now)
  #expect(history.bytes == 8192 + 131072 + (1 << 20))
  var missed = 0
  var refused = 0
  for i in 0..<count {
    if !history.contains(fingerprint(i)) { missed += 1 }
    if history.contains(fingerprint(i + count)) { refused += 1 }
  }
  print(
    "FINDER HISTORY", count, "add", elapsed, "bytes", history.bytes, "missed", missed, "refused",
    refused)
  #expect(missed == 0)
  // A false positive asks for a fresh review. Check an independent
  // deterministic population as well as the zero-miss invariant.
  #expect(refused < 10)
}

@Test func finderHistoryRetainsEveryInFlightReceiptWhenAllSlotsAreBusy() throws {
  var table = FinderReadProofs()
  let entry = Entry(name: "Example", size: 5, etag: "\"one\"")
  let body = Data([1, 2, 3, 4, 5])
  let digest = Data(SHA256.hash(data: body))
  let start = ContinuousClock.now
  var readers = [FinderReadProofs.Reader]()
  let limit = FinderReadProofs.capacity
  for n in 0..<limit {
    let open = table.begin(
      fingerprint(n), entry: entry, range: 0..<5, session: 4, at: start, editing: true)
    readers.append(try #require(open))
  }
  let extra = fingerprint(limit)
  let omitted = table.begin(extra, entry: entry, range: 0..<5, session: 4, at: start, editing: true)
  #expect(omitted == nil)
  #expect(throws: Failure.self) { try table.forSave(extra, entry: nil, session: 4) }
  #expect(throws: Failure.self) {
    try table.expected(extra, tag: entry.etag, session: 4, at: start)
  }
  let replay = table.begin(
    fingerprint(0), entry: entry, range: 1..<3, session: 4, at: start, editing: true)
  var check = try #require(replay)
  for var reader in readers {
    reader.received(body)
    table.end(reader, success: true, at: start)
  }
  let reopened = table.begin(
    extra, entry: entry, range: 0..<5, session: 4, at: start, editing: true)
  var next = try #require(reopened)
  next.received(body)
  table.end(next, success: true, at: start)
  #expect(try table.forSave(extra, entry: entry, session: 4)?.digest == digest)
  #expect(throws: Failure.self) { try table.forSave(fingerprint(0), entry: entry, session: 4) }
  check.received(body[1..<3])
  table.end(check, success: true, at: start)
  let first = try table.forSave(fingerprint(0), entry: entry, session: 4)
  #expect(first?.digest == digest && first?.ranges.first?.range == 1..<3)
  #expect(throws: Failure.self) { try table.forSave(fingerprint(1), entry: entry, session: 4) }
  for n in 2..<limit {
    let delivery = try table.forSave(fingerprint(n), entry: entry, session: 4)
    #expect(delivery?.digest == digest)
  }
}

@Test func finderHistoryNeverForgetsANameBeforeItsDeadlineDuringRotation() {
  var history = FinderLockHistory()
  let start = ContinuousClock.now
  var active = [Int: ContinuousClock.Instant]()
  var sequence = 0
  for seconds in [0, 11, 333, 590, 600, 610, 961, 1199, 1340, 2480, 2590] {
    let now = start + .seconds(seconds)
    active = active.filter { $0.value > now }
    var batch = [Int: ContinuousClock.Instant]()
    for n in 0..<401 {
      let key = "Document-\(sequence)".hashValue
      sequence += 1
      let expire = now + .seconds(n == 0 ? 600 : 591 - n)
      batch[key] = expire
      active[key] = expire
    }
    history.retain(batch, now: now)
    var missed = 0
    for key in active.keys where !history.contains(key, at: now) { missed += 1 }
    #expect(missed == 0)
  }
  let later = start + .seconds(3190)
  for key in active.keys {
    let held = history.contains(key, at: later)
    #expect(!held)
  }
}
