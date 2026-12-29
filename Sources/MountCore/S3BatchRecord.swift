import CryptoKit
import Foundation
import Synchronization

/// A historical observation, never a queue entry or an authorization.
package struct S3BatchRecord: Sendable {
  package static let root = Journal.root.deletingLastPathComponent().appendingPathComponent(
    "S3Batches", isDirectory: true)
  static let pageSize = 512
  static let maximum = 200_000
  static let headerFile = "batch.plist"
  static let confirmations = "confirmed"
  static func pageFile(_ index: Int) -> String { "paths-\(index).plist" }
  static var damaged: Failure {
    Failure(L("O registro do lote está incompleto ou mudou. Preserve a pasta para revisão."), 412)
  }
  static var mismatched: Failure {
    Failure(L("Este lote pertence a outro destino. Confira a configuração da conexão."), 412)
  }

  struct Header: Codable, Sendable {
    let format: Int
    let id, profile: UUID
    let target, prefix, local: String
    let started: Date
    let count: Int
    let bytes: Int64
    let witness: ClaimWitness.Identity
    let ledger: CopyNode

    /// A torn tail can only reduce the number of acknowledged uploads.
    /// There is no random access or parallel publication in a reviewed batch.
    var receiptPrefix: String { "\(id.uuidString)/\(target)/" }
    static func stamp(_ prefix: String, _ number: Int) -> Data {
      let text = prefix + String(number)
      return Data(SHA256.hash(data: Data(text.utf8)))
    }
  }

  struct Item: Codable, Sendable {
    let key: String
    let bytes: Int64
    let digest: Data?
    var marker: Bool { digest == nil }
  }

  let header: Header
  let folder: URL
  let node: CopyNode
  let items: [Item]
  package let confirmed: Int
  package var count: Int { items.count }
  package var started: Date { header.started }
  package var bytes: Int64 { header.bytes }
  package var source: String { header.local }
  package var prefix: String { header.prefix }

  package func paths(_ range: Range<Int>) -> [String] {
    items[range.clamped(to: items.indices)].map { $0.key + ($0.marker ? "/" : "") }
  }
}

/// Before the first publication seal only the reviewed paths, sizes and
/// digests. A page at a time bounds extra memory for large selections.
/// Keep the writer lock until the final independent verification finishes.
final class S3BatchWriter: Sendable {
  // The publisher is sequential. Reserve the next ordinal before doing
  // any I/O so two callers cannot append at the same expected offset.
  private enum Progress {
    case ready(Int)
    case appending, closing, closed
  }
  private let progress = Mutex(Progress.ready(0))
  private let count: Int
  private let receiptPrefix: String
  private let files: JournalFiles
  private let lock: ClaimWitness
  private let acknowledgements: JournalFiles.Ledger

  init(selection: S3AdditionSelection, digests: [Int: Data], base: URL) throws {
    typealias Batch = S3BatchRecord
    let profile = selection.storage.profile
    let count = selection.files + selection.markers
    guard profile.kind == .s3, (1...Batch.maximum).contains(count),
      digests.count == selection.files
    else { throw Batch.damaged }
    let id = UUID()
    let parent = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
    let folder = parent.appendingPathComponent(id.uuidString, isDirectory: true)
    try Journal.prepareDirectory(for: profile.id, base: base)
    guard mkdir(folder.path, 0o700) == 0 else { throw Journal.unavailable }
    let inventory = try JournalFiles(folder)
    var ready = false
    defer { if !ready { inventory.removeIfUnchanged(payload: nil) } }
    let witness = try ClaimWitness(folder: folder, create: true)
    try inventory.remember("writer.lock")
    let ledger = try inventory.appendOnly(Batch.confirmations, witness: witness)
    var info = stat()
    guard fstat(ledger.fileDescriptor, &info) == 0 else { throw Batch.damaged }
    try RecoverySync.commit(ledger.fileDescriptor)
    let metadata = Batch.Header(
      format: 1, id: id, profile: profile.id, target: profile.recoveryTarget(selection.prefix),
      prefix: selection.prefix, local: selection.local.path, started: Date(),
      count: count, bytes: selection.bytes, witness: witness.identity, ledger: CopyNode(info))

    func store(_ value: some Encodable, as name: String) throws {
      try DiskState.write(
        value, to: folder.appendingPathComponent(name),
        durable: true, exclusive: true)
      try inventory.remember(name)
    }
    var page = [Batch.Item]()
    page.reserveCapacity(Batch.pageSize)
    var n = 0
    for item in selection.items {
      try Task.checkCancellation()
      if item.directory && !selection.empty.contains(item.key) { continue }
      let digest = digests[item.index]
      guard item.directory ? digest == nil : digest?.count == 32 else { throw Batch.damaged }
      page.append(.init(key: item.key, bytes: item.directory ? 0 : item.size, digest: digest))
      n += 1
      if page.count == Batch.pageSize || n == count {
        try store(page, as: Batch.pageFile((n - 1) / Batch.pageSize))
        page.removeAll(keepingCapacity: true)
      }
    }
    guard n == count else { throw Batch.damaged }
    try store(metadata, as: Batch.headerFile)
    try RecoverySync.directory(parent)
    try RecoverySync.directory(base)
    try RecoverySync.directory(base.deletingLastPathComponent())
    files = inventory
    lock = witness
    acknowledgements = ledger
    self.count = metadata.count
    receiptPrefix = metadata.receiptPrefix
    ready = true
  }

  /// Every record follows a successful PUT and independent verification.
  /// Never infer confirmation from the number of bytes handed to the network.
  func acknowledge(_ count: Int) throws {
    try progress.withLock { state in
      guard case .ready(let prior) = state, count == prior + 1, count <= self.count else {
        throw S3BatchRecord.damaged
      }
      state = .appending
    }
    var appended = false
    defer {
      let preserve = progress.withLock { state in
        if case .appending = state, appended {
          state = .ready(count)
          return false
        }
        // A failed write or a concurrent finish leaves the entire
        // inventory in place for review. The appender owns the final sync.
        state = .closed
        return true
      }
      if preserve { try? RecoverySync.commit(acknowledgements.fileDescriptor) }
    }
    try autoreleasepool {
      try files.append(
        S3BatchRecord.Header.stamp(receiptPrefix, count), to: acknowledgements,
        at: Int64(count - 1) * 32)
    }
    appended = true
  }

  func finish(complete: Bool) {
    defer { withExtendedLifetime(lock) {} }
    let recorded: Int? = progress.withLock { state in
      switch state {
      case .ready(let prior):
        state = .closed
        return prior
      case .appending:
        state = .closing
        return nil
      case .closing, .closed:
        return nil
      }
    }
    guard let recorded else { return }
    if complete && recorded == count {
      files.removeIfUnchanged(payload: nil)
    } else {
      // An unsynced suffix is always treated as unconfirmed after a crash.
      // Metadata and the full selection were already committed before PUT.
      try? RecoverySync.commit(acknowledgements.fileDescriptor)
    }
  }
}
