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

private final class BatchNameWriter: Sendable {
  private typealias Record = BatchNameRecord
  private let header: BatchNameRecord.Header
  private let files: JournalFiles
  private let lock: ClaimWitness
  private let ledger: JournalFiles.Ledger
  private let node: CopyNode
  private let receipts = Mutex(0)
  let folder: URL

  static func prepare(_ review: BatchNameReview, base: URL) throws -> BatchNameWriter {
    let plan = review.preview
    let id = UUID()
    guard let prior = plan.predecessor else {
      return try BatchNameWriter(review, base: base, id: id)
    }
    try plan.storage.checkSession(plan.session)
    return try prior.follow(with: id, profile: plan.storage.profile, base: base) {
      try BatchNameWriter(review, base: base, id: id)
    }
  }

  private init(_ review: BatchNameReview, base: URL, id: UUID) throws {
    let plan = review.preview
    let profile = plan.storage.profile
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
      format: plan.operation, id: id, profile: profile.id,
      target: plan.directories.target(profile),
      started: Date(), folder: plan.path, pairs: plan.pairs, digests: review.digests,
      witness: lock.identity, ledger: CopyNode(info), copyTo: plan.copyTo,
      revisions: review.revisions)
    try header.validate(for: profile, at: folder, lock: lock)
    try DiskState.write(
      header, to: folder.appendingPathComponent(Record.manifest),
      durable: true, exclusive: true)
    try files.remember(Record.manifest)
    try RecoverySync.directory(parent)
    try RecoverySync.directory(base)
    try RecoverySync.directory(base.deletingLastPathComponent())
  }

  var result: BatchNameRecord { snapshot(finish: nil) }

  private func snapshot(finish: Record.Finish?) -> Record {
    Record(
      url: folder, header: header, receipts: receipts.withLock { $0 }, node: node, finish: finish)
  }

  /// An odd ordinal is the durable intent immediately before a mutation.
  /// The next even ordinal requires both a response and independent GET.
  private func commit(_ ordinal: Int) throws {
    try files.requireOriginal(Record.manifest)
    try files.append(
      BatchReceipts.stamp(header.prefix, ordinal), to: ledger, at: Int64(ordinal - 1) * 32)
    try RecoverySync.commit(ledger.fileDescriptor)
    receipts.withLock { $0 = ordinal }
  }

  func finish() throws -> BatchNameRecord {
    try files.requireOriginal(Record.manifest)
    try files.requireOriginal(Record.steps)
    let record = Record.Finish(id: header.id, count: result.receipts)
    try DiskState.write(
      record, to: folder.appendingPathComponent(Record.completion),
      durable: true, exclusive: true)
    return snapshot(finish: record)
  }

  func duplicate(_ index: Int, plan: BatchNameFolder.Preview, on channel: BatchNameTransport)
    async throws
  {
    let storage = plan.storage
    let pair = header.pairs[index]
    defer {
      let current = result
      if current.confirmed > index || current.uncertain == index {
        storage.fileHistory.record(
          .copy, current.confirmed > index ? .confirmed : .needsReview,
          path: pair.source(in: plan.path), to: pair.destination(in: plan.directories.destination))
      }
    }
    let expected = header.digests[index]
    let intent: @Sendable () throws -> Void = { [self] in try commit(2 * index + 1) }
    switch header.format {
    case .duplicateDAV:
      // Recheck the selected bytes before recording intent. COPY leaves
      // the original in place. Confirm both names and both data streams
      // after an unambiguous creation response.
      let source = pair.source(in: plan.path)
      guard try await channel.digest(source, entry: pair.from) == expected else {
        throw BatchNameFolder.changed
      }
      try await channel.changeDAV(pair, in: plan.directories, action: .copy, prepare: intent)
      guard
        try await result.observeDuplicate(pair, expected: expected, on: channel) == .duplicated
      else { throw BatchNameFolder.changed }
    case .duplicateS3:
      try await channel.duplicate(pair, in: plan.directories, expected: expected, prepare: intent)
    case .renameDAV, .renameS3: throw BatchNameFolder.unavailable
    }
    try Task.checkCancellation()
    try await RecoveryIO.readCopy(on: RecoveryIO.files) { [self] in
      try storage.checkSession(plan.session)
      try commit(2 * index + 2)
    }
  }

  func move(_ index: Int, plan: BatchNameFolder.Preview, on channel: BatchNameTransport)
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
    guard actual == expected else { throw BatchNameFolder.changed }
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
    let protect: @Sendable () throws -> Void = { [self] in
      try files.requireOriginal(Record.manifest)
      try copy.files.requireVerified(copy.url, digest: expected)
    }
    let intent: @Sendable () throws -> Void = { [self] in
      try copy.files.requireVerified(copy.url, digest: expected)
      try commit(2 * index + 1)
      try copy.files.requireVerified(copy.url, digest: expected)
    }
    if header.format == .renameS3 {
      guard let revision = header.revisions?[index] else { throw BatchReceipts.damaged }
      try await channel.renameS3(
        pair, in: plan.directories, expected: expected, revision: revision, prepare: intent,
        protect: protect)
    } else {
      try await channel.changeDAV(pair, in: plan.directories, action: .move, prepare: intent)
      let observed = try await channel.listing(plan.path)
      guard let final = Record.singleEntry(pair, observed),
        final.name.utf8.elementsEqual(pair.to.utf8), !final.directory, final.versioned,
        final.size == pair.from.size
      else { throw BatchNameFolder.changed }
      let digest = try await channel.digest(
        destination, entry: final)
      let after = try await channel.listing(plan.path)
      guard digest == expected, Record.singleEntry(pair, after) == final else {
        throw BatchNameFolder.changed
      }
    }
    try await RecoveryIO.readCopy(on: RecoveryIO.files) { [self] in
      try storage.checkSession(session)
      try copy.files.requireVerified(copy.url, digest: expected)
      try commit(2 * index + 2)
    }
  }
}

extension BatchNameReview {
  package struct Result: Sendable {
    package let record: BatchNameRecord
    package let interruption: String?
  }

  /// No changes are attempted until the journal is durable.
  /// Afterwards return the partial report and never attempt another row.
  @concurrent package func execute(
    base: URL? = nil,
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Result {
    try claim()
    try Task.checkCancellation()
    let storage = preview.storage
    let paths = preview.pairs.flatMap {
      [$0.source(in: preview.path), $0.destination(in: preview.directories.destination)]
    }
    let ticket = try MutationGuard.shared.reserve(storage.profile, paths)
    defer { MutationGuard.shared.release(ticket) }
    let channel = try await storage.batchNameTransport(preview.session)
    try await preview.validate(on: channel)
    let writer = try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try BatchNameWriter.prepare(self, base: base ?? self.preview.operation.root)
    }
    var interruption: String?
    do {
      for i in preview.pairs.indices {
        try Task.checkCancellation()
        try storage.checkSession(preview.session)
        switch preview.operation {
        case .renameDAV, .renameS3: try await writer.move(i, plan: preview, on: channel)
        case .duplicateS3, .duplicateDAV: try await writer.duplicate(i, plan: preview, on: channel)
        }
        await progress(i + 1)
      }
    } catch is CancellationError {
      interruption = L("Operação cancelada.")
    } catch let failure as Failure where failure.interrupted && writer.result.uncertain != nil {
      interruption = L("A conexão caiu antes da confirmação. Confira os dois nomes no servidor.")
    } catch {
      interruption = error.localizedDescription
    }
    // Record the final count on ordinary cancellation too. This never
    // authorizes cleanup of a pending copy, completion or another mutation.
    do {
      let record = try await withTaskExecutorPreference(RecoveryIO.files) { try writer.finish() }
      return Result(record: record, interruption: interruption)
    } catch {
      interruption = interruption ?? error.localizedDescription
    }
    return Result(record: writer.result, interruption: interruption)
  }
}
