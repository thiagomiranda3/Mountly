import CMount
import CryptoKit
import Foundation
import Synchronization

/// A private, single-use staging file. Capture a receipt once per
/// request, even if only a prefix arrived. Cleanup must only remove
/// bytes that we know this transfer wrote.
final class DigestCopy: Sendable {
  let handle: FileHandle
  private let saved = Mutex<Data?>(nil)
  init(_ handle: FileHandle) { self.handle = handle }
  func record(_ digest: Data) { saved.withLock { $0 = digest } }
  var written: Data { saved.withLock { $0 } ?? Data(SHA256.hash(data: Data())) }
}

/// One independent, synchronous content check on the writer's connection.
/// The C channel owns the receive buffer. No chunks are retained or shared
/// with Finder, even when the server supplies a strong validator.
final class DigestTransfer {
  /// Subsets of a completed Finder read, checked on the same independent
  /// stream as the complete file. A validator alone cannot prove the bytes.
  struct RangeProof: Sendable {
    let range: Range<Int64>
    let digest: Data
  }

  private struct RangeCheck {
    let proof: RangeProof
    var hash = SHA256()

    mutating func append(_ block: UnsafeRawBufferPointer, at start: Int64) {
      let end = start + Int64(block.count)
      guard start < proof.range.upperBound, end > proof.range.lowerBound else { return }
      let lower = Int(max(start, proof.range.lowerBound) - start)
      let upper = Int(min(end, proof.range.upperBound) - start)
      hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: block[lower..<upper]))
    }
  }

  /// Shared by synchronous publication checks and asynchronous editor
  /// reads. Each byte is checked at its offset in the same complete stream.
  struct RangeVerifier {
    // Pop proofs in ascending offset order. Only partially consumed
    // ranges need a running hash. A late proof must never be skipped,
    // even when the transport crosses many boundaries in one callback.
    private var waiting: [RangeProof]
    private var active = [RangeCheck]()
    private var matched = true
    private let expected: Int64

    init?(expected: Int64, proofs: [RangeProof]) {
      guard !proofs.isEmpty else { return nil }
      self.expected = expected
      waiting = proofs.sorted { $0.range.lowerBound > $1.range.lowerBound }
    }

    mutating func append(_ data: Data, at start: Int64) {
      data.withUnsafeBytes { append($0, at: start) }
    }

    func requireComplete() throws {
      guard matched, waiting.isEmpty, active.isEmpty else { throw FinderVersions.changed }
    }

    mutating func append(_ block: UnsafeRawBufferPointer, at start: Int64) {
      guard matched else { return }
      let end = start + Int64(block.count)
      for i in active.indices.reversed() {
        active[i].append(block, at: start)
        if active[i].proof.range.upperBound <= end {
          let slice = active.remove(at: i)
          if Data(slice.hash.finalize()) != slice.proof.digest { matched = false }
        }
      }
      while let next = waiting.last, next.range.lowerBound < end {
        waiting.removeLast()
        guard !next.range.isEmpty, next.range.lowerBound >= start,
          next.range.upperBound <= expected
        else {
          matched = false
          return
        }
        var slice = RangeCheck(proof: next)
        slice.append(block, at: start)
        if next.range.upperBound > end {
          active.append(slice)
        } else if Data(slice.hash.finalize()) != next.digest {
          matched = false
        }
      }
    }
  }

  private var verifier: RangeVerifier?
  static let block = 4 << 20
  let expected: Int
  private let check: () throws -> Void
  private let retaining: FileHandle?
  private var hash = SHA256()
  private var received = 0
  private var lastBlock = 0
  private var deadline: ContinuousClock.Instant
  private(set) var digest: Data?
  /// Never use a prefix receipt as a successful content proof.
  var written: Data { digest ?? Data(hash.finalize()) }
  private(set) var failure: (any Error)?

  init(
    expected: Int, retaining: FileHandle? = nil, verifying ranges: [RangeProof] = [],
    now: ContinuousClock.Instant = .now,
    check: @escaping () throws -> Void
  ) {
    self.expected = expected
    self.retaining = retaining
    verifier = RangeVerifier(expected: Int64(expected), proofs: ranges)
    self.check = check
    deadline = now + .seconds(90)
  }

  static let receiver: receive_fn = { context, bytes, count in
    guard let context else { return 0 }
    let transfer = Unmanaged<DigestTransfer>.fromOpaque(context).takeUnretainedValue()
    return transfer.receive(bytes, count: count) ? 1 : 0
  }

  func receive(
    _ bytes: UnsafePointer<UInt8>?, count: Int, now: ContinuousClock.Instant = .now
  ) -> Bool {
    guard failure == nil else { return false }
    do {
      // Progress callbacks pass no bytes. They must still notice cancellation,
      // a retired session or a connection that is only trickling data.
      try check()
      guard now < deadline else {
        throw Failure(L("Leitura incompleta."), 502, interrupted: true)
      }
      guard digest == nil, expected > 0, count >= 0, count <= expected - received
      else { throw Self.incomplete }
      guard count != 0 else { return true }
      guard let bytes else { throw Self.incomplete }
      let block = UnsafeRawBufferPointer(start: bytes, count: count)
      try retaining?.write(contentsOf: block)
      hash.update(bufferPointer: block)
      verifier?.append(block, at: Int64(received))
      received += count
      // Preserve the previous 90 s allowance per 4 MiB without imposing a
      // single 90 s limit on the entire file.
      if received - lastBlock >= Self.block {
        lastBlock = received - received % Self.block
        deadline = now + .seconds(90)
      }
      return true
    } catch {
      failure = error
      return false
    }
  }

  /// Called only after the transport has also validated status and headers.
  func complete(count: Int, now: ContinuousClock.Instant = .now) throws {
    if let failure { throw failure }
    try check()
    guard now < deadline else { throw Failure(L("Leitura incompleta."), 502, interrupted: true) }
    guard digest == nil, expected > 0, received == expected, count == expected else {
      throw Self.incomplete
    }
    try verifier?.requireComplete()
    digest = Data(hash.finalize())
  }

  static var incomplete: Failure { Failure(L("Leitura incompleta."), 502) }
}
