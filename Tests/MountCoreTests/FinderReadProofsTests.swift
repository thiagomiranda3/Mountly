import CryptoKit
import Foundation
import Testing

@testable import MountCore

private let key = SHA256.hash(data: Data("file".utf8))
private let entry = Entry(name: "file", size: 5, etag: "\"one\"")
private let bytes = Data([1, 2, 3, 4, 5])
private let digest = Data(SHA256.hash(data: bytes))

@Test func finderReadsRequireEveryDeliveredByteExactlyOnce() throws {
  var table = FinderReadProofs()
  let start = ContinuousClock.now
  func expected(_ now: ContinuousClock.Instant) throws -> Data? {
    try table.expected(key, tag: entry.etag, session: 1, at: now)?.digest
  }
  #expect(try expected(start) == nil)
  let firstRange = table.begin(key, entry: entry, range: 0..<2, session: 1, at: start)
  var first = try #require(firstRange)
  first.received(bytes.prefix(2))
  #expect(throws: Failure.self) { try expected(start) }
  table.end(first, success: true, at: start)
  #expect(throws: Failure.self) { try expected(start) }
  let finalRange = table.begin(key, entry: entry, range: 2..<5, session: 1, at: start)
  var final = try #require(finalRange)
  final.received(bytes[2..<4])
  final.received(bytes.suffix(1))
  table.end(final, success: true, at: start)
  #expect(try expected(start) == digest)
  // A late callback from an older range cannot change the result.
  table.end(first, success: false, at: start)
  #expect(try expected(start) == digest)
  #expect(throws: Failure.self) { try table.expected(key, tag: "\"other\"", session: 1, at: start) }
  #expect(throws: Failure.self) { try table.expected(key, tag: entry.etag, session: 2, at: start) }
  #expect(throws: Failure.self) { try expected(start.advanced(by: .seconds(120))) }
}

@Test func finderReadsDoNotTurnUncertaintyIntoAnApproval() throws {
  for fault in [
    "cancel", "truncated", "long", "gap", "overlap", "nonInitial", "differentSession", "size",
    "replaced", "replacedAfterPreview",
  ] {
    var table = FinderReadProofs()
    let start = ContinuousClock.now
    let length: Int64 = ["gap", "size", "differentSession"].contains(fault) ? 2 : 5
    let firstRange = table.begin(key, entry: entry, range: 0..<length, session: 0, at: start)
    var first = try #require(firstRange)
    first.received(bytes.prefix(fault == "truncated" ? 2 : Int(length)))
    if fault == "long" { first.received(Data([1])) }
    if fault == "overlap" {
      _ = table.begin(key, entry: entry, range: 0..<5, session: 0, at: start)
    }
    table.end(first, success: fault != "cancel", at: start)
    switch fault {
    case "gap", "nonInitial":
      _ = table.begin(key, entry: entry, range: 3..<5, session: 0, at: start)
    case "differentSession": _ = table.begin(key, entry: entry, range: 2..<5, session: 1, at: start)
    case "size":
      var changed = entry
      changed.size += 1
      _ = table.begin(key, entry: changed, range: 2..<6, session: 0, at: start)
    case "replaced", "replacedAfterPreview":
      if fault == "replacedAfterPreview" {
        if var preview = table.begin(key, entry: entry, range: 0..<1, session: 0, at: start) {
          preview.received(bytes.prefix(1))
          table.end(preview, success: true, at: start)
        }
      }
      if var next = table.begin(key, entry: entry, range: 0..<5, session: 0, at: start) {
        next.received(Data(repeating: 0, count: 5))
        table.end(next, success: true, at: start)
      }
    default: break
    }
    #expect(throws: Failure.self, "\(fault)") {
      try table.expected(key, tag: entry.etag, session: 0, at: start)
    }
  }
}

@Test func finderReadsSurviveMetadataRefreshAndCapacityEviction() throws {
  let owner = FinderVersions()
  func read(_ name: String) throws {
    owner.observe(name, entry, session: 1)
    var read = try #require(owner.beginRead(name, entry, range: 0..<5, session: 1))
    read.received(bytes)
    owner.endRead(read, success: true)
  }
  try read("file")
  // Directory lookups and repeated HEADs do not replace the body proof.
  owner.observe("file", entry, session: 1)
  #expect(try owner.take("file", ifMatch: nil, session: 1).delivery?.digest == digest)
  owner.observe("file", entry, session: 1)
  #expect(try owner.take("file", ifMatch: entry.etag, session: 1).delivery?.digest == digest)
  for n in 0..<FinderReadProofs.capacity { try read("other\(n)") }
  owner.observe("file", entry, session: 1)
  #expect(throws: Failure.self) { try owner.take("file", ifMatch: nil, session: 1) }
  #expect(throws: Failure.self) { try owner.take("file", ifMatch: entry.etag, session: 1) }
  try read("file")
  #expect(try owner.take("file", ifMatch: nil, session: 1).delivery?.digest == digest)
}

@Test func finderReadsBindEmptyBodiesAndOpaquePaths() throws {
  let owner = FinderVersions()
  let name = "caf\u{00e9}"
  let other = "cafe\u{0301}"
  let empty = Entry(name: name, size: 0, etag: "\"empty\"")
  owner.observe(name, empty, session: 4)
  let read = try #require(owner.beginRead(name, empty, range: 0..<0, session: 4))
  owner.endRead(read, success: true)
  #expect(throws: Failure.self) { try owner.take(other, ifMatch: nil, session: 4) }
  #expect(
    try owner.take(name, ifMatch: nil, session: 4).delivery?.digest
      == Data(SHA256.hash(data: Data())))
}

@Test func finderReadsVerifyTailReplaysAgainstTheOriginalAndCurrentBytes() throws {
  for mode in ["same", "changed", "duplicate", "conflict", "cancel", "overBudget"] {
    let owner = FinderVersions()
    owner.observe("file", entry, session: 1)
    func send(_ range: Range<Int64>, _ contents: Data, success: Bool = true) throws {
      var read = try #require(owner.beginRead("file", entry, range: range, session: 1))
      read.received(contents)
      owner.endRead(read, success: success)
    }
    try send(0..<5, bytes)
    let preview = mode == "changed" ? Data([90, 91]) : bytes[2..<4]
    try send(2..<4, preview, success: mode != "cancel")
    if mode == "duplicate" || mode == "conflict" {
      try send(2..<4, mode == "duplicate" ? preview : Data([91, 92]))
    }
    if mode == "overBudget" { try send(1..<5, bytes.suffix(4)) }
    func take() throws -> FinderVersions.Selection {
      try owner.take("file", ifMatch: entry.etag, session: 1)
    }
    if ["cancel", "conflict", "overBudget"].contains(mode) {
      #expect(throws: Failure.self, "\(mode)") { try take() }
      continue
    }
    // Even a subsequent full read cannot erase evidence from the range.
    try send(0..<5, bytes)
    let proof = try #require(try take().delivery)
    #expect(proof.digest == digest)
    #expect(proof.ranges.count == 1)
    let check = DigestTransfer(expected: 5, verifying: proof.ranges, check: {})
    for byte in bytes {
      let accepted = withUnsafePointer(to: byte) { check.receive($0, count: 1) }
      try #require(accepted)
    }
    if mode == "changed" {
      #expect(throws: Failure.self) { try check.complete(count: 5) }
      #expect(check.digest == nil)
    } else {
      try check.complete(count: 5)
      #expect(check.digest == digest)
    }
  }
}

@Test func finderReadsBoundRereadsAndRejectIncompleteRanges() throws {
  let owner = FinderVersions()
  let size = FinderReadProofs.maxReplays + 1
  let entry = Entry(name: "file", size: Int64(size), etag: "\"v1\"")
  owner.observe("file", entry, session: 4)
  var whole = try #require(owner.beginRead("file", entry, range: 0..<entry.size, session: 4))
  whole.received(Data(repeating: 3, count: size))
  owner.endRead(whole, success: true)
  for n in 0..<entry.size {
    var read = try #require(owner.beginRead("file", entry, range: n..<(n + 1), session: 4))
    read.received(Data([3]))
    owner.endRead(read, success: true)
  }
  #expect(throws: Failure.self) { try owner.take("file", ifMatch: nil, session: 4) }
}

@Test func finderReadsKeepBothPartsOfAnOverlappingNativeRead() throws {
  for wholeFirst in [true, false] {
    for abortTail in [true, false] {
      let owner = FinderVersions()
      owner.observe("file", entry, session: 0)
      var whole = try #require(owner.beginRead("file", entry, range: 0..<5, session: 0))
      whole.received(bytes.prefix(2))
      var late = try #require(owner.beginRead("file", entry, range: 2..<4, session: 0))
      late.received(bytes[2..<4])
      whole.received(bytes.suffix(3))
      let first = wholeFirst ? whole : late
      let second = wholeFirst ? late : whole
      owner.endRead(first, success: wholeFirst || !abortTail)
      #expect(throws: Failure.self) { try owner.take("file", ifMatch: entry.etag, session: 0) }
      owner.endRead(second, success: !wholeFirst || !abortTail)
      if abortTail {
        #expect(throws: Failure.self) { try owner.take("file", ifMatch: entry.etag, session: 0) }
        continue
      }
      let result = try #require(try owner.take("file", ifMatch: entry.etag, session: 0).delivery)
      #expect(result.digest == digest)
      #expect(result.ranges.count == 1)
      #expect(result.ranges.first?.range == 2..<4)
      #expect(result.ranges.first?.digest == Data(SHA256.hash(data: bytes[2..<4])))
    }
  }
}

@Test func finderReadsRetainTheFirstPartialReadEvenAfterAFreshFullGET() throws {
  let owner = FinderVersions()
  owner.observe("file", entry, session: 0)
  var preview = try #require(owner.beginRead("file", entry, range: 0..<2, session: 0))
  preview.received(Data([9, 8]))
  owner.endRead(preview, success: true)
  var whole = try #require(owner.beginRead("file", entry, range: 0..<5, session: 0))
  whole.received(bytes)
  owner.endRead(whole, success: true)
  let result = try #require(try owner.take("file", ifMatch: entry.etag, session: 0).delivery)
  let check = DigestTransfer(expected: 5, verifying: result.ranges, check: {})
  let accepted = bytes.withUnsafeBytes {
    check.receive($0.bindMemory(to: UInt8.self).baseAddress, count: 5)
  }
  try #require(accepted)
  #expect(throws: Failure.self) { try check.complete(count: 5) }
  #expect(check.digest == nil)
}

@Test func finderReadsCheckEveryAlignedReplayEvenAfterEight() throws {
  let width = Int(NativeReadFlights.width)
  let count = 16
  let sample = Entry(name: "large", size: Int64(count * width), etag: "\"v1\"")
  let moment = ContinuousClock.now
  func data(_ block: Int) -> Data { Data(repeating: UInt8(block), count: width) }
  for damage in [false, true] {
    var table = FinderReadProofs()
    let initial = table.begin(key, entry: sample, range: 0..<sample.size, session: 1, at: moment)
    var full = try #require(initial)
    for i in 0..<count { full.received(data(i)) }
    for i in [14, 3, 8, 4, 1, 6, 0, 10, 12, 11, 15, 2, 13, 7, 5, 9, 2] {
      let range = Int64(i * width)..<Int64((i + 1) * width)
      let request = table.begin(key, entry: sample, range: range, session: 1, at: moment)
      var overlap = try #require(request)
      overlap.received(data(damage && i == 9 ? 10 : i))
      table.end(overlap, success: true, at: moment)
    }
    #expect(throws: Failure.self) {
      try table.expected(key, tag: sample.etag, session: 1, at: moment)
    }
    table.end(full, success: true, at: moment)
    let delivery = try #require(try table.expected(key, tag: sample.etag, session: 1, at: moment))
    #expect(delivery.ranges.count == count)
    let independent = DigestTransfer(
      expected: Int(sample.size), verifying: delivery.ranges, check: {})
    for i in 0..<count {
      let accepted = data(i).withUnsafeBytes {
        independent.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
      }
      try #require(accepted)
    }
    if damage {
      #expect(throws: Failure.self) { try independent.complete(count: Int(sample.size)) }
      #expect(independent.digest == nil)
    } else {
      try independent.complete(count: Int(sample.size))
      #expect(independent.digest == delivery.digest)
    }
  }
}

@Test func finderReadsBoundAlignedProofsAcrossFilesAndKeepStaleDeletesBlocked() throws {
  let width = NativeReadFlights.width
  let file = Entry(name: "item", size: width * 3, etag: "\"one\"")
  let start = ContinuousClock.now
  let other = SHA256.hash(data: Data("other".utf8))
  let fixed = Data(repeating: 7, count: Int(width))
  var table = FinderReadProofs(blockBudget: 2)
  func read(
    _ key: FinderReadProofs.Key, _ block: Int64?, _ at: ContinuousClock.Instant,
    wrong: Bool = false
  ) throws {
    let part = block.map { ($0 * width)..<(($0 + 1) * width) } ?? (0..<file.size)
    let result = table.begin(key, entry: file, range: part, session: 1, at: at)
    var reader = try #require(result)
    for _ in 0..<(block == nil ? 3 : 1) {
      reader.received(wrong ? Data(repeating: 9, count: fixed.count) : fixed)
    }
    table.end(reader, success: true, at: at)
  }
  func ready(_ key: FinderReadProofs.Key, at now: ContinuousClock.Instant) throws -> Int {
    try #require(try table.expected(key, tag: file.etag, session: 1, at: now)).ranges.count
  }
  try read(key, nil, start)
  try read(key, 0, start)
  try read(key, 1, start)
  try read(key, 1, start)
  #expect(try ready(key, at: start) == 2)
  try read(other, nil, start)
  try read(other, 0, start)
  #expect(throws: Failure.self) { try ready(other, at: start) }
  #expect(try ready(key, at: start) == 2)
  let later = start + .seconds(121)
  try read(other, nil, later)
  try read(other, 0, later)
  #expect(try ready(other, at: later) == 1)
  #expect(throws: Failure.self) { try ready(key, at: later) }
  try read(other, 0, later, wrong: true)
  #expect(throws: Failure.self) { try ready(other, at: later) }
  try read(key, nil, later)
  try read(key, 0, later)
  try read(key, 1, later)
  #expect(try ready(key, at: later) == 2)
}

@Test func finderReadsBindEditsToTheContentAcrossMetadataOnlyRefreshes() throws {
  let owner = FinderVersions(editing: true)
  let name = "Caf\u{e9}.txt"
  let decomposed = name.decomposedStringWithCanonicalMapping
  let server = Entry(name: name, size: 5)
  #expect(try owner.reviewed(name, entry: server, session: 5) == nil)
  var read = try #require(owner.beginRead(decomposed, server, range: 0..<5, session: 5))
  read.received(bytes)
  #expect(throws: Failure.self) { try owner.reviewed(name, entry: server, session: 5) }
  owner.endRead(read, success: true)
  let correct = try owner.reviewed(name, entry: server, session: 5)
  #expect(correct?.digest == digest)
  for different in [
    Entry(name: decomposed, size: 5), Entry(name: name, size: 6),
    Entry(name: name, size: 5, modified: Date(timeIntervalSince1970: 1)),
    Entry(name: name, size: 5, etag: "\"next\""), Entry(name: name, directory: true, size: 5),
  ] {
    owner.observe(name, different, session: 5)
    #expect(throws: Failure.self) { try owner.reviewed(name, entry: different, session: 5) }
  }
  #expect(throws: Failure.self) { try owner.reviewed(name, entry: server, session: 6) }
  #expect(try owner.reviewed(name, entry: server, session: 5)?.digest == digest)
  let changed = Data(SHA256.hash(data: Data("Saved".utf8)))
  owner.advanced(decomposed, entry: server, digest: changed, session: 5)
  #expect(try owner.reviewed(name, entry: server, session: 5)?.digest == changed)
  var second = try #require(owner.beginRead(name, server, range: 0..<5, session: 5))
  second.received(bytes)
  owner.endRead(second, success: true)
  #expect(throws: Failure.self) { try owner.reviewed(name, entry: server, session: 5) }
}

@Test func finderPreviewRequiresTheSameIdentityAndNeverAuthorizesAnEdit() throws {
  let owner = FinderVersions(editing: true)
  let name = "São.bin"
  let spelling = name.decomposedStringWithCanonicalMapping
  let server = Entry(name: name, size: 5, etag: "\"revision\"")
  func rejected(_ item: Entry?, session: UInt64 = 9, reading: Bool) throws {
    do {
      _ = try owner.reviewed(name, entry: item, session: session)
      Issue.record("Unexpected write permission after an incomplete preview")
    } catch let failure as Failure {
      #expect(failure.status == 412)
      #expect(failure.incompleteFinderRead == reading)
    }
  }
  var preview = try #require(owner.beginRead(spelling, server, range: 0..<5, session: 9))
  preview.received(bytes.prefix(3))
  try rejected(server, reading: true)
  owner.endRead(preview, success: false)
  try rejected(server, reading: true)
  try rejected(nil, reading: false)
  try rejected(server, session: 10, reading: false)
  for peer in [
    Entry(name: spelling, size: 5, etag: server.etag),
    Entry(name: name, size: 6, etag: server.etag),
    Entry(name: name, size: 5, etag: "\"peer\""),
    Entry(name: name, size: 5, modified: .now, etag: server.etag),
  ] {
    try rejected(peer, reading: false)
  }
  var whole = try #require(owner.beginRead(name, server, range: 0..<5, session: 9))
  whole.received(bytes)
  owner.endRead(whole, success: true)
  #expect(try owner.reviewed(name, entry: server, session: 9)?.digest == digest)
  // A peer may preserve every attribute while changing the body.
  var other = try #require(owner.beginRead(name, server, range: 0..<5, session: 9))
  other.received(Data("other".utf8))
  owner.endRead(other, success: true)
  try rejected(server, reading: false)
}

@Test func finderReadsPermitALongEditWithoutExtendingTrashApproval() throws {
  var table = FinderReadProofs()
  let now = ContinuousClock.now
  let firstRead = table.begin(
    key, entry: entry, range: 0..<5, session: 1, at: now, editing: true)
  var first = try #require(firstRead)
  first.received(bytes)
  table.end(first, success: true, at: now)
  let later = now + .seconds(86_400)
  #expect(throws: Failure.self) {
    try table.expected(key, tag: entry.etag, session: 1, at: later)
  }
  #expect(try table.forSave(key, entry: entry, session: 1)?.digest == digest)
  let replayRead = table.begin(
    key, entry: entry, range: 0..<5, session: 1, at: later, editing: true)
  var replay = try #require(replayRead)
  replay.received(Data("other".utf8))
  table.end(replay, success: true, at: later)
  #expect(throws: Failure.self) { try table.forSave(key, entry: entry, session: 1) }
}

@Test func finderReadsRefuseAnUnfinishedOverlappingOrEvictedEdit() throws {
  let owner = FinderVersions(editing: true)
  var small = try #require(owner.beginRead("small", entry, range: 0..<1, session: 4))
  small.received(bytes.prefix(1))
  owner.endRead(small, success: true)
  #expect(throws: Failure.self) { try owner.reviewed("small", entry: entry, session: 4) }
  var completed = try #require(owner.beginRead("file", entry, range: 0..<5, session: 4))
  completed.received(bytes)
  owner.endRead(completed, success: true)
  let tail = try #require(owner.beginRead("file", entry, range: 3..<5, session: 4))
  owner.advanced("file", entry: entry, digest: digest, session: 4)
  owner.endRead(tail, success: false)
  #expect(throws: Failure.self) { try owner.reviewed("file", entry: entry, session: 4) }
  for n in 0..<FinderReadProofs.capacity {
    var next = try #require(owner.beginRead("other\(n)", entry, range: 0..<5, session: 4))
    next.received(bytes)
    owner.endRead(next, success: true)
  }
  #expect(throws: Failure.self) { try owner.reviewed("file", entry: entry, session: 4) }
  #expect(throws: Failure.self) { try owner.reviewed("small", entry: entry, session: 4) }
}

@Test func finderReadsStillAllowAnUnrelatedNewDocumentAfterCopyingALargeDirectory() throws {
  let versions = FinderVersions(editing: true)
  let first = "Batch/caf\u{00e9}.txt"
  let recent = "A file open for editing"
  func read(_ path: String) throws {
    var reader = try #require(versions.beginRead(path, entry, range: 0..<5, session: 7))
    reader.received(bytes)
    versions.endRead(reader, success: true)
  }
  try read(first)
  for i in 1..<(FinderReadProofs.capacity - 1) { try read("Batch/\(i)") }
  try read(recent)
  try read("One more")
  for spelling in [first, "Batch/cafe\u{0301}.txt"] {
    #expect(throws: Failure.self) { try versions.reviewed(spelling, entry: nil, session: 7) }
    #expect(throws: Failure.self) { try versions.reviewed(spelling, entry: entry, session: 7) }
    #expect(throws: Failure.self) { try versions.take(spelling, ifMatch: entry.etag, session: 7) }
  }
  let selected = try versions.reviewed(recent, entry: entry, session: 7)
  #expect(selected?.digest == digest)
  let save = FinderDocumentSave(target: "New.txt", versions: versions, previous: nil)
  #expect(try save.review("New.txt", current: nil, session: 7) == nil)
  #expect(throws: Failure.self) { try save.review("New.txt", current: entry, session: 7) }
  try read(first)
  #expect(try versions.reviewed(first, entry: entry, session: 7)?.digest == digest)
}

// WebDAVFS reads the first blocks, cancels the full GET and later
// reopens with If-Range and a suffix which can overlap the prefix.
@Test func finderReadsAuthorizeOnlyProtectedS3TrashAfterVerifiedResume() throws {
  var table = FinderReadProofs()
  let start = ContinuousClock.now
  func candidate(_ now: ContinuousClock.Instant) throws -> FinderDelivery? {
    try table.expected(key, tag: entry.etag, session: 1, at: now, protectedS3: true)
  }
  let opening = table.begin(key, entry: entry, range: 0..<5, session: 1, at: start, editing: true)
  var prefix = try #require(opening)
  prefix.verifiedNativeBody(digest)
  prefix.received(bytes.prefix(4))
  table.end(prefix, success: false, at: start)
  #expect(throws: Failure.self) { try candidate(start) }
  for low in [2, 3, 2] {
    let range = Int64(low)..<5
    let request = table.begin(key, entry: entry, range: range, session: 1, at: start, editing: true)
    var suffix = try #require(request)
    #expect(throws: Failure.self) { try candidate(start) }
    suffix.verifiedNativeBody(digest)
    suffix.received(bytes[low...])
    table.end(suffix, success: true, at: start)
    #expect(throws: Failure.self) { try table.forSave(key, entry: entry, session: 1) }
    #expect(throws: Failure.self) {
      try table.expected(key, tag: entry.etag, session: 1, at: start)
    }
  }
  let delivery = try #require(try candidate(start + .seconds(119)))
  #expect(delivery.digest == digest)
  #expect(delivery.ranges.map(\.range) == [0..<4, 2..<5, 3..<5])
  for proof in delivery.ranges {
    let contents = bytes[Int(proof.range.lowerBound)..<Int(proof.range.upperBound)]
    #expect(proof.digest == Data(SHA256.hash(data: contents)))
  }
  #expect(throws: Failure.self) { try candidate(start + .seconds(120)) }
  #expect(throws: Failure.self) {
    try table.expected(key, tag: entry.etag, session: 2, at: start, protectedS3: true)
  }
}

@Test func finderReadsRejectMissingOrInconsistentResumesForTrash() throws {
  let start = ContinuousClock.now
  for scenario in [
    "unstaged", "noPrefix", "unknown", "gap", "short", "changed", "lost", "partial",
    "cancelled", "expired", "otherSession", "otherETag", "conflicting", "newRead",
  ] {
    var table = FinderReadProofs()
    let opening = table.begin(key, entry: entry, range: 0..<5, session: 1, at: start, editing: true)
    var first = try #require(opening)
    if scenario != "unstaged" { first.verifiedNativeBody(digest) }
    if scenario != "noPrefix" { first.received(bytes.prefix(3)) }
    table.end(first, success: false, at: start)
    let now = start + .seconds(scenario == "expired" ? 121 : 1)
    let low = scenario == "gap" ? 4 : 2
    let high = scenario == "short" ? 4 : 5
    let session: UInt64 = scenario == "otherSession" ? 2 : 1
    let version =
      scenario == "otherETag" ? Entry(name: "file", size: 5, etag: "\"updated\"") : entry
    if var tail = table.begin(
      key, entry: version, range: Int64(low)..<Int64(high), session: session, at: now, editing: true
    ) {
      if scenario != "unknown" {
        tail.verifiedNativeBody(scenario == "changed" ? Data(repeating: 0, count: 32) : digest)
      }
      if scenario == "newRead" {
        _ = table.begin(key, entry: entry, range: 0..<5, session: session, at: now, editing: true)
      }
      if scenario != "lost" {
        tail.received(bytes[low..<(scenario == "partial" ? high - 1 : high)])
      }
      table.end(tail, success: scenario != "cancelled", at: now)
    }
    if scenario == "conflicting" {
      let second = table.begin(key, entry: entry, range: 2..<5, session: 1, at: now, editing: true)
      var changed = try #require(second)
      changed.verifiedNativeBody(digest)
      changed.received(Data(repeating: 0, count: 3))
      table.end(changed, success: true, at: now)
    }
    #expect(throws: Failure.self, "\(scenario)") {
      try table.expected(key, tag: entry.etag, session: 1, at: now, protectedS3: true)
    }
    #expect(throws: Failure.self) { try table.forSave(key, entry: entry, session: 1) }
  }
}

@Test func finderReadsKeepTheOriginalS3IdentityThroughAListingRefresh() throws {
  for resumed in [false, true] {
    let owner = FinderVersions(editing: true)
    let name = "Folder/Café"
    let item = Entry(
      name: "Café", size: 5, modified: Date(timeIntervalSince1970: 123), etag: entry.etag)
    owner.observe(name, item, session: 1)
    var whole = try #require(owner.beginRead(name, item, range: 0..<5, session: 1))
    whole.verifiedNativeBody(digest)
    whole.received(bytes.prefix(resumed ? 4 : 5))
    owner.endRead(whole, success: !resumed)
    if resumed {
      var tail = try #require(owner.beginRead(name, item, range: 3..<5, session: 1))
      tail.verifiedNativeBody(digest)
      tail.received(bytes.suffix(2))
      owner.endRead(tail, success: true)
    }
    var newer = item
    newer.modified.addTimeInterval(1)
    owner.observe(name, newer, session: 1)
    let selection = try owner.take(name, ifMatch: nil, session: 1, protectedS3: true)
    #expect(selection.matches(item, on: .s3))
    #expect(!selection.matches(newer, on: .s3))
    var longer = item
    longer.size += 1
    #expect(!selection.matches(longer, on: .s3))
    let alias = Entry(
      name: item.name.decomposedStringWithCanonicalMapping, size: 5, modified: item.modified,
      etag: item.etag)
    #expect(!selection.matches(alias, on: .s3))
  }
}
