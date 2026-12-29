import CMount
import CryptoKit
import Foundation

/// One independent, synchronous content check on the writer's connection.
/// The C channel owns the receive buffer. No chunks are retained or shared
/// with Finder, even when the server supplies a strong validator.
final class DigestTransfer {
  static let block = 4 << 20
  let expected: Int
  private let check: () throws -> Void
  private var hash = SHA256()
  private var received = 0
  private var lastBlock = 0
  private var deadline: ContinuousClock.Instant
  private(set) var digest: Data?
  private(set) var failure: (any Error)?

  init(expected: Int, now: ContinuousClock.Instant = .now, check: @escaping () throws -> Void) {
    self.expected = expected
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
      hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: count))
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
    digest = Data(hash.finalize())
  }

  static var incomplete: Failure { Failure(L("Leitura incompleta."), 502) }
}
