import CryptoKit
import Foundation
import Testing

@testable import MountCore

extension DigestTransfer {
  fileprivate func feed(_ bytes: Data, at now: ContinuousClock.Instant = .now) -> Bool {
    bytes.withUnsafeBytes {
      receive($0.bindMemory(to: UInt8.self).baseAddress, count: bytes.count, now: now)
    }
  }
}

@Test func digestTransferUsesEveryByteOnce() throws {
  let prefix = Data([2, 28, 0, 19, 56])
  let body = Data(repeating: 11, count: DigestTransfer.block)
  let tail = Data([0xff, 0, 1])
  let all = prefix + body + tail
  let start = ContinuousClock.now
  let stream = DigestTransfer(expected: all.count, now: start, check: {})
  try #require(stream.feed(prefix, at: start))
  try #require(stream.receive(nil, count: 0, now: start + .seconds(30)))
  try #require(stream.feed(body, at: start + .seconds(80)))
  try #require(stream.feed(tail, at: start + .seconds(120)))
  #expect(stream.digest == nil)
  try stream.complete(count: all.count, now: start + .seconds(120))
  #expect(stream.digest == Data(SHA256.hash(data: all)))
  #expect(throws: Failure.self) { try stream.complete(count: all.count) }
}

@Test func digestTransferRejectsPartialAndExcessBodies() throws {
  for length in [1, 2, 3] {
    let stream = DigestTransfer(expected: 2, check: {})
    let accepted = stream.feed(Data(repeating: 7, count: length))
    #expect(accepted == (length <= 2))
    #expect(throws: Failure.self) { try stream.complete(count: length == 2 ? 1 : 2) }
    #expect(stream.digest == nil)
  }
  for length in [-1, 1, Int.max] {
    let stream = DigestTransfer(expected: 128, check: {})
    #expect(!stream.receive(nil, count: length))
    #expect(!stream.feed(Data(repeating: 1, count: 128)))
    #expect(throws: Failure.self) { try stream.complete(count: 128) }
    #expect(stream.digest == nil)
  }
}

@Test func digestTransferChecksProgressAndCompletion() throws {
  for moment in 0...2 {
    var cancelled = false
    let stream = DigestTransfer(expected: 8) {
      if cancelled { throw CancellationError() }
    }
    try #require(stream.feed(Data(repeating: 7, count: 4)))
    if moment == 0 { cancelled = true }
    #expect(stream.receive(nil, count: 0) == (moment > 0))
    if moment == 1 { cancelled = true }
    #expect(stream.feed(Data(repeating: 6, count: 4)) == (moment == 2))
    cancelled = true
    #expect(throws: CancellationError.self) { try stream.complete(count: 8) }
    #expect(stream.digest == nil)
  }
}

@Test func digestTransferProgressCannotExtendAStalledRead() throws {
  let start = ContinuousClock.now
  let stream = DigestTransfer(expected: DigestTransfer.block, now: start, check: {})
  for offset in [1, 30, 60, 89] {
    try #require(stream.feed(Data([1]), at: start + .seconds(offset)))
  }
  #expect(!stream.receive(nil, count: 0, now: start + .seconds(90)))
  #expect((stream.failure as? Failure)?.interrupted == true)
  #expect(throws: Failure.self) { try stream.complete(count: DigestTransfer.block) }
  #expect(stream.digest == nil)
  let stalled = DigestTransfer(expected: 1, now: start, check: {})
  try #require(stalled.feed(Data([3]), at: start))
  #expect(throws: Failure.self) {
    try stalled.complete(count: 1, now: start + .seconds(91))
  }
  #expect(stalled.digest == nil)
}

private func proofAccount() throws -> Account {
  let env = ProcessInfo.processInfo.environment
  var profile = Profile()
  profile.kind = .dav
  profile.name = "Proof"
  profile.host = "127.0.0.1"
  profile.port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  profile.allowPlain = true
  profile.root = "write-proof"
  return Account(profile, secret: "test-only")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_WRITE_PROOFS"] == "1"))
func largeWriteProofRequiresACompletePinnedResponse() throws {
  let env = ProcessInfo.processInfo.environment
  let gate = URL(fileURLWithPath: try #require(env["MOUNTLY_READER_BARRIER"]))
  let account = try proofAccount()
  let remote = Remote(account)
  let storage = try Storage(account)
  let size: Int64 = (8 << 20) + 131
  let block = Data(0...255)
  var hash = SHA256()
  for _ in 0..<(32 << 10) { hash.update(data: block) }
  hash.update(data: block.prefix(131))
  let expected = Data(hash.finalize())
  for mode in [
    "range", "drop", "wrong-range", "long", "short", "wrong-etag", "missing-etag",
    "duplicate-etag", "changed", "cancelled", "retired", "whole",
  ] {
    let entry = Entry(name: mode, size: size, etag: "\"pinned\"")
    let signal = gate.appendingPathComponent(mode)
    let generation = storage.sessionGeneration
    let before = remote.health.snapshot
    let bytes = remote.readBytes
    func check() throws {
      if mode == "cancelled" || mode == "retired" {
        if FileManager.default.fileExists(atPath: signal.path) {
          if mode == "cancelled" { throw CancellationError() }
          storage.resetSession()
        }
        try storage.checkSession(generation)
      }
    }
    let valid = mode == "range" || mode == "whole"
    do {
      let result = try remote.digest(mode, entry: entry, check: check)
      #expect(valid && result == expected, "Unexpected response for \(mode)")
    } catch is CancellationError {
      #expect(mode == "cancelled")
    } catch let error as Failure {
      #expect(!valid && mode != "cancelled", "Unexpected failure for \(mode)")
      if mode == "retired" { #expect(storage.sessionGeneration != generation) }
      if mode == "changed" { #expect(error.status == 412) }
    }
    let after = remote.health.snapshot
    #expect(remote.readBytes - bytes == (valid ? size : 0))
    #expect(after.requests == before.requests + 1, "Unexpected retry for \(mode)")
    #expect(after.failures - before.failures == (valid || mode == "cancelled" ? 0 : 1))
    print("PROOF_RESPONSE", mode, "accepted", valid, "requests", after.requests - before.requests)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PROOF_MEMORY"] == "1"))
func writeProofMemory() throws {
  let remote = try Remote(proofAccount())
  let size: Int64 = (128 << 20) + 131
  let file = Entry(name: "memory", size: size, etag: "\"pinned\"")
  var block = Data(0...255)
  for _ in 0..<8 { block += block }
  var hash = SHA256()
  for _ in 0..<2048 { hash.update(data: block) }
  hash.update(data: block.prefix(131))
  let expected = Data(hash.finalize())
  let before = try ProcessSample()
  let started = ContinuousClock.now
  let result = try remote.digest(file.name, entry: file)
  let duration = started.duration(to: .now)
  let after = try ProcessSample()
  #expect(result == expected)
  #expect(remote.requests == 1)
  #expect(remote.readBytes == size)
  #expect(after.peak - before.peak < 32 << 20)
  print(
    "PROOF_MEMORY size=\(size) requests=\(remote.requests) duration=\(duration)",
    "rss_delta=\(after.peak - before.peak) cpu_us=\(after.cpu - before.cpu)")
}

@Test func digestTransferChecksShuffledSparseOverlappingRanges() throws {
  let body = Data((0..<4097).map { UInt8(truncatingIfNeeded: $0 &* 37) })
  let spans = [
    2048..<4097, 41..<61, 42..<61, 47..<51, 12..<73, 20..<100, 40..<4096,
    300..<750, 1932..<1933, 0..<1, 0..<4097, 3077..<3078, 4096..<4097,
  ]
  let proof = spans.map { range in
    DigestTransfer.RangeProof(
      range: Int64(range.lowerBound)..<Int64(range.upperBound),
      digest: Data(SHA256.hash(data: body[range])))
  }
  func verify(_ ranges: [DigestTransfer.RangeProof], stride step: Int) throws {
    let check = DigestTransfer(expected: body.count, verifying: ranges, check: {})
    for lower in stride(from: 0, to: body.count, by: step) {
      try #require(check.feed(body[lower..<min(body.count, lower + step)]))
    }
    try check.complete(count: body.count)
    #expect(check.digest == Data(SHA256.hash(data: body)))
  }
  for step in [1, 17, 42, 61, 1031, 2048, 4097] { try verify(proof, stride: step) }
  for i in proof.indices {
    var changed = proof
    changed[i] = .init(range: proof[i].range, digest: Data(repeating: 0, count: 32))
    #expect(throws: Failure.self) { try verify(changed, stride: 43) }
  }
  for invalid: Range<Int64> in [-1..<1, 1..<1, 4096..<4098, 4097..<4098] {
    let corrupt = DigestTransfer.RangeProof(range: invalid, digest: Data(SHA256.hash(data: Data())))
    #expect(throws: Failure.self) { try verify(proof + [corrupt], stride: 256) }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_WRITE_PROOFS"] == "1"))
func largeWriteProofRejectsAnEarlySuccessfulHTTPReply() throws {
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: base) }
  let file = base.appendingPathComponent("body")
  let size = (8 << 20) + 17
  try Data(repeating: 81, count: size).write(to: file, options: .withoutOverwriting)
  let snapshot = try UploadSnapshot(file, directory: base)
  let empty = base.appendingPathComponent("empty")
  try Data().write(to: empty, options: .withoutOverwriting)
  let emptySnapshot = try UploadSnapshot(empty, directory: base)
  for provider in [Provider.dav, .s3] {
    var profile = try proofAccount().profile
    profile.kind = provider
    profile.readOnly = false
    profile.bandwidth = 8192
    profile.user = "fixture"
    if provider == .s3 { profile.bucket = "mountly-test" }
    let remote = Remote(Account(profile, secret: "test-only"))
    for mode in provider == .s3 ? ["file", "part", "manifest", "conflict"] : ["file", "conflict"] {
      let before = remote.health.snapshot
      let manifest = mode == "manifest"
      let part = mode == "part"
      do {
        try remote.call(
          profile.url("reply-" + mode), method: manifest ? "POST" : "GET",
          headers: ["If-None-Match: *"], upload: file, snapshot: manifest ? nil : snapshot,
          partOffset: part ? 2 << 20 : 0, partSize: part ? 5 << 20 : 0)
        Issue.record("Accepted abbreviated \(provider) \(mode)")
      } catch let issue as Failure {
        #expect(issue.status == (mode == "conflict" ? 412 : 502))
      }
      let metrics = remote.health.snapshot
      let sent = metrics.uploaded - before.uploaded
      #expect(sent > 0 && sent < (part ? 5 << 20 : Int64(size)))
      #expect(metrics.requests == before.requests + 1)
      #expect(metrics.failures == before.failures + 1)
      print("EARLY_UPLOAD", provider, mode, sent)
    }
    // Reuse the channel after the refusal. A zero-length file is a full
    // upload in its own right and must not inherit the last body size.
    let before = remote.health.snapshot
    try remote.call(
      profile.url("reply-empty"), headers: ["If-None-Match: *"],
      upload: empty, snapshot: emptySnapshot)
    let after = remote.health.snapshot
    #expect(after.failures == before.failures && after.uploaded == before.uploaded)
    #expect(after.requests == before.requests + 1)
  }
  #expect(try fileDigest(file) == snapshot.digest)
}
