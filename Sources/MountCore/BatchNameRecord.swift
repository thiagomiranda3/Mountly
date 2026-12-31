import Foundation

/// A snapshot of the observed result. This type cannot run a mutation.
/// Even a complete receipt only describes the instant of verification.
package struct BatchNameRecord: Sendable {
  static let manifest = "rename.plist"
  static let steps = "steps"
  static let completion = "finish.plist"
  struct Finish: Codable, Sendable {
    let id: UUID
    let count: Int
    // A receipt can have at most one successor, including when two
    // processes reviewed the same pending rows before either approved.
    var successor: UUID?
    // Older releases reject a non-nil successor on MOVE receipts. Keep their
    // field empty so they can still export the unresolved original.
    var renameSuccessor: UUID?

    var nextID: UUID? { successor ?? renameSuccessor }

    func matches(_ operation: BatchNameOperation) -> Bool {
      operation.duplicating ? renameSuccessor == nil : successor == nil
    }
  }
  struct Header: Codable, Sendable {
    let format: BatchNameOperation
    let id, profile: UUID
    let target: String
    let started: Date
    let folder: String
    let pairs: [BatchNameFolder.Pair]
    let digests: [Data]
    let witness: ClaimWitness.Identity
    let ledger: CopyNode
    var copyTo: String?
    // Only S3 renames can remove a key and require an immutable revision.
    var revisions: [Data]?

    func directories() throws -> BatchDirectories {
      guard format.duplicating || copyTo == nil else { throw BatchReceipts.damaged }
      return try BatchDirectories(folder, copyTo: copyTo)
    }

    var prefix: String {
      let kind =
        switch format {
        case .renameDAV: "rename"
        case .duplicateS3: "s3-copy"
        case .duplicateDAV: "dav-copy"
        case .renameS3: "s3-rename"
        }
      return "\(kind)/\(id.uuidString)/\(target)/"
    }

    func validate(for profile: Profile, at url: URL, lock: ClaimWitness) throws {
      let observed = lock.identity
      let directories = try directories()
      guard format.provider == profile.kind, id.uuidString == url.lastPathComponent,
        self.profile == profile.id, target == directories.target(profile),
        witness.volume == observed.volume, witness.inode == observed.inode,
        witness.seconds == observed.seconds, witness.nanos == observed.nanos,
        started.timeIntervalSince1970.isFinite,
        (1...BatchNameFolder.limit).contains(pairs.count), digests.count == pairs.count,
        digests.allSatisfy({ $0.count == 32 })
      else { throw BatchReceipts.damaged }
      if format == .renameS3 {
        guard let revisions, revisions.count == pairs.count, revisions.allSatisfy({ $0.count == 32 })
        else { throw BatchReceipts.damaged }
      } else if revisions != nil {
        throw BatchReceipts.damaged
      }
      var sources = Set<String>()
      var targets = Set<String>()
      var total: Int64 = 0
      for pair in pairs {
        guard BatchNameFolder.eligible(pair.from), BatchNameFolder.allowed(pair.to),
          sources.insert(BatchNameFolder.key(pair.from.name)).inserted,
          targets.insert(BatchNameFolder.key(pair.to)).inserted
        else { throw BatchReceipts.damaged }
        guard pair.from.size <= format.byteLimit - total else { throw BatchReceipts.damaged }
        total += pair.from.size
        if !format.acceptsVersion(pair.from) {
          throw BatchReceipts.damaged
        }
        try BatchNameFolder.checkKey(pair.source(in: folder), profile: profile)
        try BatchNameFolder.checkKey(
          pair.destination(in: directories.destination), profile: profile)
      }
      guard copyTo != nil || sources.isDisjoint(with: targets) else { throw BatchReceipts.damaged }
    }
  }

  package enum Outcome: Sendable { case confirmed, uncertain, unattempted, missing }
  package var pairs: [BatchNameFolder.Pair] { header.pairs }
  package var directory: String { header.folder }
  package var copyTo: String? { header.copyTo }
  package var started: Date { header.started }
  package var confirmed: Int { receipts / 2 }
  package var uncertain: Int? { receipts.isMultiple(of: 2) ? nil : confirmed }
  package var complete: Bool { confirmed == pairs.count }
  package let url: URL
  let header: Header
  let receipts: Int
  let node: CopyNode
  let finish: Finish?
  package var unattempted: Int { pairs.count - (receipts + 1) / 2 }
  package var continued: Bool { finish?.nextID != nil }
  package var canContinue: Bool {
    unattempted > 0 && finish != nil && !continued
  }

  package func outcome(_ index: Int) -> Outcome {
    if index == uncertain { return .uncertain }
    guard pairs.indices.contains(index) else { return .missing }
    if index < confirmed { return .confirmed }
    return finish == nil ? .missing : .unattempted
  }

  @concurrent package static func load(
    _ summary: BatchReceipts.Summary, profile: Profile, base: URL,
    operation: BatchNameOperation? = nil
  ) async throws -> Self {
    try await RecoveryIO.read(for: profile.id) {
      let url = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
        .appendingPathComponent(summary.id.lastPathComponent, isDirectory: true)
      guard summary.recognized else { throw BatchReceipts.damaged }
      return try inspect(url, matching: summary.node, profile: profile) { record in
        guard record.header.format == (operation ?? BatchNameOperation(profile.kind)) else {
          throw BatchReceipts.damaged
        }
        return record
      }
    }
  }

  /// Keep the exclusive claim until the caller finishes checking or
  /// recording the successor. No network work happens under this lock.
  static func inspect<Value>(
    _ url: URL, matching node: CopyNode, profile: Profile, _ body: (Self) throws -> Value
  ) throws -> Value {
    try Journal.checkDirectory(url)
    let directory = try JournalFiles.Directory(url)
    guard directory.node == node else { throw BatchReceipts.damaged }
    let lock = try ClaimWitness(folder: url, create: false)
    defer { lock.finishReview() }
    let header = try BatchReceipts.read(Header.self, manifest, in: url, maximum: 8 << 20)
    try header.validate(for: profile, at: url, lock: lock)
    let receipts = try BatchReceipts.acknowledged(
      in: url, file: steps, limit: header.pairs.count * 2,
      node: header.ledger, prefix: header.prefix)
    // A stopped process may not have a final count. If present, it
    // must agree even when damage erased a whole number of records.
    var finish: Finish?
    if try FolderCopy.info(url.appendingPathComponent(completion)) != nil {
      let marker = try BatchReceipts.read(Finish.self, completion, in: url, maximum: 4096)
      guard marker.id == header.id, marker.count == receipts,
        marker.matches(header.format),
        marker.nextID == nil
          || (marker.nextID != header.id && (receipts + 1) / 2 < header.pairs.count),
        try JournalFiles.File(at: url.appendingPathComponent(steps).path).stamp.bytes
          == Int64(receipts * 32)
      else { throw BatchReceipts.damaged }
      finish = marker
    }
    try directory.check()
    try Task.checkCancellation()
    return try body(Self(url: url, header: header, receipts: receipts, node: node, finish: finish))
  }

  /// Only the unresolved operation can have a retained original.
  /// ExportFile validates the digest before its exclusive publication.
  @concurrent package func saveOriginal(to destination: URL, in parent: LocalCopyFolder)
    async throws
  {
    guard !header.format.duplicating, let i = uncertain else { throw BatchReceipts.damaged }
    try await RecoveryIO.perform(for: header.profile) {
      try Journal.checkDirectory(url)
      guard try JournalFiles.Directory(url).node == node else { throw BatchReceipts.damaged }
      let lock = try ClaimWitness(folder: url, create: false)
      defer { lock.finishReview() }
      let archive = url.appendingPathComponent(String(i), isDirectory: true)
      let directory = try JournalFiles.Directory(archive)
      let file = archive.appendingPathComponent("upload.data")
      let observed = try JournalFiles.File(at: file.path)
      let container = url.standardizedFileURL.resolvingSymlinksInPath().path
      let output = destination.deletingLastPathComponent().standardizedFileURL
        .resolvingSymlinksInPath().path
      guard container != output, output.relativeLocalPath(to: container + "/") == nil,
        observed.stamp.bytes == pairs[i].from.size
      else { throw BatchReceipts.damaged }
      let export = try ExportFile(destination, in: parent)
      try export.copy(from: file, digest: header.digests[i]) {
        try directory.check()
        guard try JournalFiles.Directory(url).node == node,
          try JournalFiles.File(at: file.path) == observed
        else { throw BatchReceipts.damaged }
      }
    }
  }

  package enum Observation: Sendable { case original, renamed, duplicated, inconclusive }

  /// A follow-up is an observation, never a new approval or a retry.
  @concurrent package func observe(on storage: Storage) async throws -> Observation {
    guard let index = uncertain, storage.profile.kind == header.format.provider,
      storage.profile.id == header.profile,
      try header.directories().target(storage.profile) == header.target
    else {
      throw BatchNameFolder.changed
    }
    let session = storage.currentSession
    let pair = pairs[index]
    let channel = try await storage.batchNameTransport(session)
    if header.format.duplicating {
      return try await observeDuplicate(pair, expected: header.digests[index], on: channel)
    }
    let entries = try await channel.listing(directory)
    guard let entry = Self.singleEntry(pair, entries),
      entry.versioned, !entry.directory, entry.size == pair.from.size
    else { return .inconclusive }
    let path = directory.appendingRemote(entry.name)
    let digest = try await channel.digest(path, entry: entry)
    let after = try await channel.listing(directory)
    guard Self.singleEntry(pair, after) == entry, digest == header.digests[index] else {
      return .inconclusive
    }
    return entry.name.utf8.elementsEqual(pair.to.utf8) ? .renamed : .original
  }

  /// Accept exactly one of the two spellings, without case/width aliases
  /// or duplicate names. A newly created source keeps the result uncertain.
  static func singleEntry(_ pair: BatchNameFolder.Pair, _ entries: [Entry]) -> Entry? {
    let source = BatchNameFolder.key(pair.from.name)
    let target = BatchNameFolder.key(pair.to)
    var match: Entry?
    for entry in entries {
      let key = BatchNameFolder.key(entry.name)
      guard key == source || key == target else { continue }
      guard match == nil,
        entry.name.utf8.elementsEqual(pair.from.name.utf8)
          || entry.name.utf8.elementsEqual(pair.to.utf8)
      else { return nil }
      match = entry
    }
    return match
  }
}
