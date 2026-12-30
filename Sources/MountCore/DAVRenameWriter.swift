import Foundation
import Synchronization

/// Keep at most one active recovery copy per batch. The stream supplying
/// the digest also supplies this file, without the Finder's read cache.
private final class RenameOriginal: Sendable {
  let folder: URL
  let url: URL
  let files: JournalFiles
  let output: DigestCopy

  init(in record: URL, index: Int, size: Int64) throws {
    let free = try record.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    try EditSession.requireFreeSpace(free.map(Int64.init), incoming: size, backup: 0)
    folder = record.appendingPathComponent(String(index), isDirectory: true)
    guard mkdir(folder.path, 0o700) == 0 else { throw Journal.unavailable }
    files = try JournalFiles(folder)
    try files.create("upload.data")
    url = folder.appendingPathComponent("upload.data")
    output = DigestCopy(try files.destination(url))
  }

  func seal(size: Int64, digest: Data) throws {
    let fd = output.handle.fileDescriptor
    try files.checkDestination(url, fd: fd, count: size)
    try RecoverySync.commit(fd)
    try output.handle.close()
    guard try files.verifiedDigest(url) == digest else { throw BatchReceipts.damaged }
    try RecoverySync.directory(folder)
    try RecoverySync.directory(folder.deletingLastPathComponent())
  }
}

private final class RenameWriter: Sendable {
  private typealias Record = DAVRenameRecord
  private let header: DAVRenameRecord.Header
  private let files: JournalFiles
  private let lock: ClaimWitness
  private let ledger: JournalFiles.Ledger
  private let node: CopyNode
  private let receipts = Mutex(0)
  let folder: URL

  init(_ review: DAVRenameReview, base: URL) throws {
    let plan = review.preview
    let profile = plan.storage.profile
    let id = UUID()
    try Journal.prepareDirectory(for: profile.id, base: base)
    let parent = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
    folder = parent.appendingPathComponent(id.uuidString, isDirectory: true)
    guard mkdir(folder.path, 0o700) == 0 else { throw Journal.unavailable }
    node = try JournalFiles.Directory(folder).node
    files = try JournalFiles(folder)
    lock = try ClaimWitness(folder: folder, create: true)
    try files.remember("writer.lock")
    ledger = try files.appendOnly(Record.steps, witness: lock)
    var info = stat()
    guard fstat(ledger.fileDescriptor, &info) == 0 else { throw BatchReceipts.damaged }
    try RecoverySync.commit(ledger.fileDescriptor)
    header = Record.Header(
      format: 1, id: id, profile: profile.id, target: profile.recoveryTarget(plan.path),
      started: Date(), folder: plan.path, pairs: plan.pairs, digests: review.digests,
      witness: lock.identity, ledger: CopyNode(info))
    try header.validate(for: profile, at: folder, lock: lock)
    try DiskState.write(
      header, to: folder.appendingPathComponent(Record.manifest),
      durable: true, exclusive: true)
    try files.remember(Record.manifest)
    try RecoverySync.directory(parent)
    try RecoverySync.directory(base)
    try RecoverySync.directory(base.deletingLastPathComponent())
  }

  var result: DAVRenameRecord {
    DAVRenameRecord(url: folder, header: header, receipts: receipts.withLock { $0 }, node: node)
  }

  /// An odd ordinal is the durable intent immediately before MOVE.
  /// The next even ordinal requires both a response and independent GET.
  private func commit(_ ordinal: Int) throws {
    try files.requireOriginal(Record.manifest)
    try files.append(
      BatchReceipts.stamp(header.prefix, ordinal), to: ledger, at: Int64(ordinal - 1) * 32)
    try RecoverySync.commit(ledger.fileDescriptor)
    receipts.withLock { $0 = ordinal }
  }

  func finish() throws {
    try files.requireOriginal(Record.manifest)
    try files.requireOriginal(Record.steps)
    let record = Record.Finish(id: header.id, count: result.receipts)
    try DiskState.write(
      record, to: folder.appendingPathComponent(Record.completion),
      durable: true, exclusive: true)
  }

  func move(_ index: Int, plan: DAVRenameFolder.Preview, on channel: DAVRenameTransport)
    async throws
  {
    let storage = plan.storage
    let session = plan.session
    let pair = header.pairs[index]
    let source = pair.source(in: plan.path)
    let destination = pair.destination(in: plan.path)
    let expected = header.digests[index]
    let copy = try await RecoveryIO.readCopy(on: RecoveryIO.files) { [self] in
      try files.requireOriginal(Record.manifest)
      return try RenameOriginal(in: folder, index: index, size: pair.from.size)
    }
    let actual: Data
    do {
      actual = try await channel.digest(
        source, entry: pair.from, retaining: copy.output)
      try await RecoveryIO.readCopy(on: RecoveryIO.files) {
        try copy.seal(size: pair.from.size, digest: actual)
      }
    } catch {
      // An interrupted GET never issues MOVE. Verify the saved prefix
      // on the file queue before reclaiming space, even on cancellation.
      await withTaskExecutorPreference(RecoveryIO.files) {
        copy.files.removeIfUnchanged(payload: copy.output.written)
      }
      throw error
    }
    defer {
      if result.uncertain != index { copy.files.removeIfUnchanged(payload: actual) }
    }
    guard actual == expected else { throw DAVRenameFolder.changed }
    try Task.checkCancellation()
    try storage.checkSession(session)
    defer {
      let result = result
      if result.confirmed > index || result.uncertain == index {
        storage.fileHistory.record(
          .move, result.confirmed > index ? .confirmed : .needsReview,
          path: source, to: destination)
      }
    }
    try await channel.move(pair, in: plan.path) { [self] in
      try copy.files.requireVerified(copy.url, digest: expected)
      try commit(2 * index + 1)
      try copy.files.requireVerified(copy.url, digest: expected)
    }
    let observed = try await channel.listing(plan.path)
    guard let final = Record.singleEntry(pair, observed),
      final.name.utf8.elementsEqual(pair.to.utf8), !final.directory, final.versioned,
      final.size == pair.from.size
    else { throw DAVRenameFolder.changed }
    let digest = try await channel.digest(
      destination, entry: final)
    let after = try await channel.listing(plan.path)
    guard digest == expected, Record.singleEntry(pair, after) == final else {
      throw DAVRenameFolder.changed
    }
    try await RecoveryIO.readCopy(on: RecoveryIO.files) { [self] in
      try storage.checkSession(session)
      try copy.files.requireVerified(copy.url, digest: expected)
      try commit(2 * index + 2)
    }
  }
}

extension DAVRenameReview {
  package struct Result: Sendable {
    package let record: DAVRenameRecord
    package let interruption: String?
  }

  /// A failure before creating a journal cannot have issued a MOVE.
  /// Afterwards return the partial report and never attempt another row.
  @concurrent package func execute(
    base: URL = DAVRenameRecord.root,
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Result {
    try claim()
    try Task.checkCancellation()
    let storage = preview.storage
    let paths = preview.pairs.flatMap {
      [$0.source(in: preview.path), $0.destination(in: preview.path)]
    }
    let ticket = try MutationGuard.shared.reserve(storage.profile, paths)
    defer { MutationGuard.shared.release(ticket) }
    let channel = try await storage.renameTransport(preview.session)
    try await preview.validate(on: channel)
    let writer = try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try RenameWriter(self, base: base)
    }
    var interruption: String?
    do {
      for i in preview.pairs.indices {
        try Task.checkCancellation()
        try storage.checkSession(preview.session)
        try await writer.move(i, plan: preview, on: channel)
        await progress(i + 1)
      }
    } catch {
      interruption =
        error is CancellationError ? L("Operação cancelada.") : error.localizedDescription
    }
    // Record the final count on ordinary cancellation too. This never
    // authorizes cleanup of a pending copy, completion or another MOVE.
    do {
      try await withTaskExecutorPreference(RecoveryIO.files) { try writer.finish() }
    } catch {
      interruption = interruption ?? error.localizedDescription
    }
    return Result(record: writer.result, interruption: interruption)
  }
}
