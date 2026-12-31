import Foundation
import Synchronization

/// These values are persisted. The first format remains compatible with
/// WebDAV rename receipts written before S3 duplicates were introduced.
package enum BatchNameOperation: Int, Codable, Sendable {
  case renameDAV = 1
  case duplicateS3 = 2

  package init?(_ kind: Provider) {
    switch kind {
    case .dav: self = .renameDAV
    case .s3: self = .duplicateS3
    default: return nil
    }
  }

  package var root: URL {
    Journal.root.deletingLastPathComponent().appendingPathComponent(
      self == .renameDAV ? "DAVRenames" : "S3Duplicates", isDirectory: true)
  }
}

extension Profile {
  package var batchNameOperation: BatchNameOperation? {
    guard canWrite, !usesLocalDisk else { return nil }
    return BatchNameOperation(kind)
  }
  package var allowsDAVRenames: Bool { batchNameOperation == .renameDAV }
}

/// A single level of the remote tree. Keep every sibling (including
/// unsupported and hidden entries) in the collision index.
package struct BatchNameFolder: Sendable {
  package static let limit = 256
  package let id = UUID()
  package let path: String
  package let operation: BatchNameOperation
  package let files: [Entry]
  package let excluded: Int
  let storage: Storage
  let session: Storage.Session
  private let names: Set<String>

  static var unavailable: Failure {
    Failure(
      L("Escolha arquivos com versão forte em uma pasta de rede S3 ou WebDAV com escrita."), 403)
  }
  static var changed: Failure {
    Failure(L("Os nomes ou o conteúdo mudaram. Confira novamente antes de continuar."), 412)
  }

  static func key(_ name: String) -> String {
    TransferPreview.folded(name.folding(options: .widthInsensitive, locale: nil))
  }

  static func allowed(_ name: String) -> Bool {
    guard validComponent(name), name.utf8.first != 46, name.utf8.last != 46,
      !name.utf8.contains(58), !name.utf8.contains(92),
      !name.utf8.starts(with: [126, 36]), !EditSession.excluded(name),
      name.utf8.elementsEqual(name.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    else { return false }
    let folded = key(name)
    return !["mountly-upload-", "mountly-backup-", "mountly-lock-", "mountly-trash-"]
      .contains { folded.hasPrefix($0) }
  }

  static func eligible(_ entry: Entry) -> Bool {
    !entry.directory && entry.versioned && entry.etag.utf8.count <= 4096
      && entry.size >= 0 && entry.modified.timeIntervalSince1970.isFinite && allowed(entry.name)
  }

  static func canDuplicate(_ entry: Entry) -> Bool {
    entry.size <= (Int64(5) << 30) * 10_000 && (try? MultipartListing.tag(entry.etag)) != nil
  }

  static func checkKey(_ path: String, profile: Profile) throws {
    _ = try pathParts(path)
    if profile.kind == .s3 {
      guard try profile.path(path).utf8.count <= 1024 else { throw Self.unavailable }
    }
    _ = try profile.url(path)
  }

  static func requirePath(_ folder: String) throws {
    let parts = try pathParts(folder)
    guard parts.count < 128, parts.joined(separator: "/").utf8.elementsEqual(folder.utf8),
      parts.allSatisfy(allowed)
    else { throw unavailable }
  }

  init(_ storage: Storage, path: String, session: Storage.Session, entries: [Entry]) throws {
    guard let action = storage.profile.batchNameOperation else { throw Self.unavailable }
    operation = action
    try Self.requirePath(path)
    try storage.checkSession(session)
    var index = Set<String>()
    var ambiguous = Set<String>()
    for entry in entries {
      let name = Self.key(entry.name)
      if !index.insert(name).inserted { ambiguous.insert(name) }
    }
    self.path = path
    self.storage = storage
    self.session = session
    names = index
    files = entries.filter {
      Self.eligible($0) && !ambiguous.contains(Self.key($0.name))
        && (action != .duplicateS3 || Self.canDuplicate($0))
    }.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    excluded = entries.count - files.count
  }

  @concurrent package static func open(_ storage: Storage, path: String) async throws -> Self {
    let session = storage.currentSession
    let entries = try await storage.batchNameTransport(session).listing(path)
    try Task.checkCancellation()
    return try Self(storage, path: path, session: session, entries: entries)
  }

  package struct Rule: Sendable, Equatable {
    package var prefix = ""
    package var suffix = ""
    package var find = ""
    package var replacement = ""
    package init() {}

    func apply(_ name: String) throws -> String {
      guard [prefix, suffix, find, replacement].allSatisfy({ $0.utf8.count <= 255 }),
        !find.isEmpty || replacement.isEmpty
      else { throw invalid }
      let ext = (name as NSString).pathExtension
      let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
      let updated = find.isEmpty ? stem : stem.replacingOccurrences(of: find, with: replacement)
      let result = (prefix + updated + suffix + (ext.isEmpty ? "" : "." + ext))
        .precomposedStringWithCanonicalMapping
      guard BatchNameFolder.allowed(result) else { throw invalid }
      return result
    }
    private var invalid: Failure {
      Failure(L("O nome final é inválido. Revise o texto e o tamanho dos nomes."), 400)
    }
  }

  package struct Pair: Codable, Sendable, Equatable {
    package let from: Entry
    package let to: String
    func source(in folder: String) -> String { folder.appendingRemote(from.name) }
    func destination(in folder: String) -> String { folder.appendingRemote(to) }
  }

  package struct Preview: Sendable {
    package let pairs: [Pair]
    package let bytes: Int64
    package let operation: BatchNameOperation
    let storage: Storage
    package let path: String
    let session: Storage.Session
    package let predecessor: BatchNameRecord?

    fileprivate init(folder: BatchNameFolder, pairs: [Pair], bytes: Int64) {
      self.pairs = pairs
      self.bytes = bytes
      operation = folder.operation
      path = folder.path
      session = folder.session
      storage = folder.storage
      predecessor = nil
    }

    fileprivate init(remaining record: BatchNameRecord, storage: Storage, session: Storage.Session)
    {
      pairs = Array(record.pairs.suffix(record.unattempted))
      // At most 256 rows, each limited to the maximum multipart size.
      bytes = pairs.reduce(0) { $0 + $1.from.size }
      operation = .duplicateS3
      path = record.directory
      self.session = session
      self.storage = storage
      predecessor = record
    }

    /// Bind the user's confirmation to the exact bytes seen in the
    /// preview, even if the server reuses an ETag for new content.
    @concurrent package func review(
      progress: @Sendable (Int) async -> Void = { _ in }
    ) async throws -> BatchNameReview {
      let channel = try await storage.batchNameTransport(session)
      try await validate(on: channel)
      var digests = [Data]()
      for pair in pairs {
        try Task.checkCancellation()
        try storage.checkSession(session)
        let digest = try await channel.digest(pair.source(in: path), entry: pair.from)
        if let previous = predecessor {
          let index = previous.pairs.count - pairs.count + digests.count
          guard previous.header.digests[index] == digest else { throw BatchNameFolder.changed }
        }
        digests.append(digest)
        await progress(digests.count)
      }
      try await validate(on: channel)
      return BatchNameReview(preview: self, digests: digests)
    }

    func validate(on channel: BatchNameTransport) async throws {
      try Task.checkCancellation()
      let entries = try await channel.listing(path)
      try BatchNameFolder.validate(pairs, against: entries, in: path, profile: storage.profile)
      try storage.checkSession(session)
    }
  }

  package func preview(_ selection: Set<Int>, rule: Rule) throws -> Preview {
    try storage.checkSession(session)
    guard (1...Self.limit).contains(selection.count) else { throw Self.unavailable }
    var targets = Set<String>()
    var pairs = [Pair]()
    var total: Int64 = 0
    for i in selection.sorted() {
      guard files.indices.contains(i) else { throw Self.changed }
      let entry = files[i]
      let newName = try rule.apply(entry.name)
      let key = Self.key(newName)
      // Reject even swaps and case-only changes. There are no temporary
      // remote names and no order in which an existing name may be reused.
      guard !names.contains(key), targets.insert(key).inserted else {
        throw Failure(L("Nome repetido ou já usado na pasta.") + " " + newName, 409)
      }
      let pair = Pair(from: entry, to: newName)
      for target in [pair.source(in: path), pair.destination(in: path)] {
        try Self.checkKey(target, profile: storage.profile)
      }
      guard total <= Int64.max - entry.size else { throw Self.unavailable }
      total += entry.size
      pairs.append(pair)
    }
    return Preview(folder: self, pairs: pairs, bytes: total)
  }

  static func validate(
    _ pairs: [Pair], against entries: [Entry], in path: String, profile: Profile
  ) throws {
    var expected = [String: Entry]()
    var targets = Set<String>()
    for pair in pairs {
      let key = key(pair.from.name)
      guard expected.updateValue(pair.from, forKey: key) == nil,
        targets.insert(Self.key(pair.to)).inserted
      else { throw changed }
    }
    var found = Set<String>()
    for item in entries {
      let key = key(item.name)
      guard !targets.contains(key) else { throw changed }
      if let original = expected[key] {
        guard found.insert(key).inserted, original.matchesExactly(item) else { throw changed }
      }
    }
    guard found.count == pairs.count else { throw changed }
    let markers = entries.filter { $0.name.hasPrefix("~$") || $0.name.hasPrefix(".~lock.") }
    if !markers.isEmpty {
      for pair in pairs {
        for target in [pair.source(in: path), pair.destination(in: path)] {
          if let signal = EditorSignal(target, profile: profile, reviewingBatch: true),
            signal.present(in: markers)
          {
            throw signal
          }
        }
      }
    }
  }
}

extension BatchNameRecord {
  /// Return names only. The separate content review checks the original
  /// digests and a new explicit approval is required before publication.
  @concurrent package func remaining(on storage: Storage) async throws -> BatchNameFolder.Preview {
    let session = storage.currentSession
    try await RecoveryIO.read(for: storage.profile.id) {
      try self.withRemaining(profile: storage.profile) { _ in }
    }
    let plan = BatchNameFolder.Preview(remaining: self, storage: storage, session: session)
    try await plan.validate(on: storage.batchNameTransport(session))
    return plan
  }
}

/// A review is bound to one live Storage instance. Even if two UI actions
/// arrive together the approval is consumed once, including after failure.
package final class BatchNameReview: Sendable {
  package let preview: BatchNameFolder.Preview
  let digests: [Data]
  private let used = Mutex(false)
  fileprivate init(preview: BatchNameFolder.Preview, digests: [Data]) {
    self.preview = preview
    self.digests = digests
  }

  func claim() throws {
    try preview.storage.checkSession(preview.session)
    try used.withLock { taken in
      guard !taken else { throw BatchNameFolder.changed }
      taken = true
    }
  }
}
