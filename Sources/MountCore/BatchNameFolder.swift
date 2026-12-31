import Foundation
import Synchronization

/// These values are persisted. The first format remains compatible with
/// WebDAV rename receipts written before S3 duplicates were introduced.
package enum BatchNameOperation: Int, Codable, Sendable {
  case renameDAV = 1
  case duplicateS3 = 2
  case duplicateDAV = 3
  case renameS3 = 4

  package var provider: Provider {
    switch self {
    case .renameDAV, .duplicateDAV: .dav
    case .duplicateS3, .renameS3: .s3
    }
  }
  package var duplicating: Bool { self == .duplicateDAV || self == .duplicateS3 }

  // Duplicates check both streams after copying. S3 renames also
  // verify the destination after a confirmed deletion marker.
  var byteLimit: Int64 {
    if self == .renameS3 { return Int64.max / 4 }
    return duplicating ? Int64.max / 3 : Int64.max
  }

  func acceptsVersion(_ entry: Entry) -> Bool {
    switch self {
    case .renameDAV: true
    case .duplicateDAV: entry.etag.utf8.count > 2
    case .duplicateS3, .renameS3: BatchNameFolder.canDuplicate(entry)
    }
  }

  package init?(_ kind: Provider) {
    switch kind {
    case .dav: self = .renameDAV
    case .s3: self = .duplicateS3
    default: return nil
    }
  }

  package var root: URL {
    let folder =
      switch self {
      case .renameDAV: "DAVRenames"
      case .duplicateDAV: "DAVDuplicates"
      case .duplicateS3: "S3Duplicates"
      case .renameS3: "S3Renames"
      }
    return Journal.root.deletingLastPathComponent().appendingPathComponent(
      folder, isDirectory: true)
  }
}

extension Profile {
  package var batchNameOperation: BatchNameOperation? {
    guard canWrite, !usesLocalDisk else { return nil }
    return BatchNameOperation(kind)
  }
  package func allowsBatch(_ operation: BatchNameOperation) -> Bool {
    kind == operation.provider && canWrite && !usesLocalDisk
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

  /// ASCII has no width variants or multi-scalar case mappings. Keep
  /// the full Finder comparison for any name containing other bytes.
  private struct Name {
    let value: String
    let key: String
    let ascii: Bool

    init(_ value: String) {
      self.value = value
      ascii = value.utf8.withContiguousStorageIfAvailable { $0.allSatisfy { $0 < 128 } } == true
      key =
        ascii
        ? value.lowercased()
        : TransferPreview.folded(value.folding(options: .widthInsensitive, locale: nil))
    }

    var allowed: Bool {
      let bytes = value.utf8
      guard let first = bytes.first, let last = bytes.last, bytes.count <= 255,
        first != 46, last != 46, !bytes.starts(with: [126, 36])
      else { return false }
      if ascii {
        // Same component and whitespace rules as the Unicode path.
        guard first != 32, last != 32,
          bytes.allSatisfy({ $0 >= 32 && $0 != 127 && $0 != 47 && $0 != 58 && $0 != 92 })
        else { return false }
      } else {
        guard validComponent(value), !bytes.contains(58), !bytes.contains(92),
          bytes.elementsEqual(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        else { return false }
      }
      guard !EditSession.excluded(value) else { return false }
      return !key.hasPrefix("mountly-") || !Self.reserved.contains { key.hasPrefix($0) }
    }

    private static let reserved = [
      "mountly-upload-", "mountly-backup-", "mountly-lock-", "mountly-trash-",
    ]
  }

  static func key(_ name: String) -> String { Name(name).key }
  static func allowed(_ name: String) -> Bool { Name(name).allowed }

  private static func regularVersion(_ entry: Entry) -> Bool {
    !entry.directory && entry.versioned && entry.etag.utf8.count <= 4096
      && entry.size >= 0 && entry.modified.timeIntervalSince1970.isFinite
  }

  static func eligible(_ entry: Entry) -> Bool {
    regularVersion(entry) && allowed(entry.name)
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

  init(
    _ storage: Storage, path: String, session: Storage.Session, entries: [Entry],
    operation requested: BatchNameOperation? = nil
  ) throws {
    guard let action = requested ?? storage.profile.batchNameOperation,
      storage.profile.allowsBatch(action)
    else { throw Self.unavailable }
    operation = action
    try Self.requirePath(path)
    try storage.checkSession(session)
    var index = Set<String>()
    index.reserveCapacity(entries.count)
    var ambiguous = Set<String>()
    var candidates = [Entry]()
    for (i, entry) in entries.enumerated() {
      if i.isMultiple(of: 512) { try Task.checkCancellation() }
      let name = Name(entry.name)
      guard index.insert(name.key).inserted else {
        ambiguous.insert(name.key)
        continue
      }
      // Index even unsupported, locked and hidden siblings. Most
      // directories need no second normalization pass for aliases.
      if Self.regularVersion(entry), name.allowed,
        action.acceptsVersion(entry)
      {
        candidates.append(entry)
      }
    }
    if !ambiguous.isEmpty {
      candidates.removeAll { ambiguous.contains(Self.key($0.name)) }
    }
    try Task.checkCancellation()
    candidates.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    try Task.checkCancellation()
    try storage.checkSession(session)
    self.path = path
    self.storage = storage
    self.session = session
    names = index
    files = candidates
    excluded = entries.count - files.count
  }

  @concurrent package static func open(
    _ storage: Storage, path: String,
    operation: BatchNameOperation? = nil
  ) async throws -> Self {
    if let operation, !storage.profile.allowsBatch(operation) { throw Self.unavailable }
    let session = storage.currentSession
    let entries = try await storage.batchNameTransport(session).listing(path)
    try Task.checkCancellation()
    return try Self(storage, path: path, session: session, entries: entries, operation: operation)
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
    let directories: BatchDirectories
    package var path: String { directories.source }
    package var copyTo: String? { directories.copyTo }
    let session: Storage.Session
    package let predecessor: BatchNameRecord?

    fileprivate init(
      folder: BatchNameFolder, directories: BatchDirectories, pairs: [Pair], bytes: Int64
    ) {
      self.pairs = pairs
      self.bytes = bytes
      operation = folder.operation
      self.directories = directories
      session = folder.session
      storage = folder.storage
      predecessor = nil
    }

    fileprivate init(remaining record: BatchNameRecord, storage: Storage, session: Storage.Session)
      throws
    {
      pairs = Array(record.pairs.suffix(record.unattempted))
      // Receipt validation checked the sum, including for a resumed DAV copy.
      bytes = pairs.reduce(0) { $0 + $1.from.size }
      operation = record.header.format
      directories = try record.header.directories()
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
      var revisions = [Data]()
      for pair in pairs {
        try Task.checkCancellation()
        try storage.checkSession(session)
        let source = pair.source(in: path)
        if operation == .renameS3 {
          let revision = try await channel.reviewS3Rename(source, entry: pair.from)
          if let previous = predecessor {
            let index = previous.pairs.count - pairs.count + digests.count
            guard previous.header.revisions?[index] == revision else {
              throw BatchNameFolder.changed
            }
          }
          revisions.append(revision)
        }
        let digest = try await channel.digest(source, entry: pair.from)
        if let previous = predecessor {
          let index = previous.pairs.count - pairs.count + digests.count
          guard previous.header.digests[index] == digest else { throw BatchNameFolder.changed }
        }
        digests.append(digest)
        await progress(digests.count)
      }
      try await validate(on: channel)
      return BatchNameReview(
        preview: self, digests: digests, revisions: revisions.isEmpty ? nil : revisions)
    }

    func validate(on channel: BatchNameTransport) async throws {
      try Task.checkCancellation()
      let entries = try await channel.listings(directories)
      try BatchNameFolder.validate(
        pairs, against: entries.source, in: path, profile: storage.profile,
        destination: entries.separate)
      try storage.checkSession(session)
    }
  }

  package func preview(_ selection: Set<Int>, rule: Rule) throws -> Preview {
    try plan(selection, rule: rule, directories: BatchDirectories(path))
  }

  /// The native panel may return a decomposed name. Resolve that spelling
  /// only at selection time. Every subsequent preview, write and resumed
  /// review uses the server's exact UTF-8 bytes.
  @concurrent package func selectedDestination(_ visible: String) async throws -> String? {
    guard operation.duplicating else { throw Self.unavailable }
    try storage.checkSession(session)
    try Self.requirePath(visible)
    var remote = visible
    if visible.utf8.contains(where: { $0 >= 128 }) {
      let (canonical, entry) = try await storage.resolvedItem(
        visible, session: session.generation)
      guard entry?.directory == true, canonical == visible else { throw Self.changed }
      remote = canonical
    }
    try Task.checkCancellation()
    try storage.checkSession(session)
    if remote.utf8.elementsEqual(path.utf8) { return nil }
    return try BatchDirectories(path, copyTo: remote).copyTo
  }

  /// The destination is checked from a fresh listing on the same mount.
  /// Keep only the two paths and the selected rows once the preview is ready.
  @concurrent package func preview(
    _ selection: Set<Int>, rule: Rule, copyTo destination: String
  ) async throws -> Preview {
    guard operation.duplicating else { throw Self.unavailable }
    let directories = try BatchDirectories(path, copyTo: destination)
    let preview = try plan(selection, rule: rule, directories: directories)
    try await preview.validate(on: storage.batchNameTransport(session))
    return preview
  }

  private func plan(_ selection: Set<Int>, rule: Rule, directories: BatchDirectories) throws
    -> Preview
  {
    try storage.checkSession(session)
    guard directories.source.utf8.elementsEqual(path.utf8),
      directories.copyTo == nil || operation.duplicating
    else { throw Self.unavailable }
    guard (1...Self.limit).contains(selection.count) else { throw Self.unavailable }
    var targets = Set<String>()
    var pairs = [Pair]()
    var total: Int64 = 0
    for i in selection.sorted() {
      guard files.indices.contains(i) else { throw Self.changed }
      let entry = files[i]
      // A plain copy to another folder preserves the exact spelling,
      // including the Unicode representation of the original S3 key.
      let newName = try rule == Rule() ? entry.name : rule.apply(entry.name)
      let key = Self.key(newName)
      // Reject even swaps and case-only changes. There are no temporary
      // remote names and no order in which an existing name may be reused.
      guard directories.copyTo != nil || !names.contains(key), targets.insert(key).inserted else {
        throw Failure(L("Nome repetido ou já usado na pasta.") + " " + newName, 409)
      }
      let pair = Pair(from: entry, to: newName)
      for target in [pair.source(in: path), pair.destination(in: directories.destination)] {
        try Self.checkKey(target, profile: storage.profile)
      }
      guard entry.size <= operation.byteLimit - total else { throw Self.unavailable }
      total += entry.size
      pairs.append(pair)
    }
    return Preview(folder: self, directories: directories, pairs: pairs, bytes: total)
  }

  static func validate(
    _ pairs: [Pair], against entries: [Entry], in path: String, profile: Profile,
    destination: (path: String, entries: [Entry])? = nil,
    check: () throws -> Void = { try Task.checkCancellation() }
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
    var markers = [Entry]()
    for (i, item) in entries.enumerated() {
      if i.isMultiple(of: 512) { try check() }
      if item.name.hasPrefix("~$") || item.name.hasPrefix(".~lock.") { markers.append(item) }
      let key = key(item.name)
      guard destination != nil || !targets.contains(key) else { throw changed }
      if let original = expected[key] {
        guard found.insert(key).inserted, original.matchesExactly(item) else { throw changed }
      }
    }
    guard found.count == pairs.count else { throw changed }
    try check()
    func checkEditor(_ target: String, markers: [Entry]) throws {
      if !markers.isEmpty,
        let signal = EditorSignal(target, profile: profile, reviewingBatch: true),
        signal.present(in: markers)
      {
        throw signal
      }
    }
    var destinationMarkers = [Entry]()
    if let destination {
      for (i, item) in destination.entries.enumerated() {
        if i.isMultiple(of: 512) { try check() }
        guard !targets.contains(key(item.name)) else { throw changed }
        if item.name.hasPrefix("~$") || item.name.hasPrefix(".~lock.") {
          destinationMarkers.append(item)
        }
      }
    } else {
      destinationMarkers = markers
    }
    if !markers.isEmpty || !destinationMarkers.isEmpty {
      for pair in pairs {
        try check()
        try checkEditor(pair.source(in: path), markers: markers)
        try checkEditor(
          pair.destination(in: destination?.path ?? path), markers: destinationMarkers)
      }
    }
    try check()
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
    let plan = try BatchNameFolder.Preview(remaining: self, storage: storage, session: session)
    try await plan.validate(on: storage.batchNameTransport(session))
    return plan
  }
}

/// A review is bound to one live Storage instance. Even if two UI actions
/// arrive together the approval is consumed once, including after failure.
package final class BatchNameReview: Sendable {
  package let preview: BatchNameFolder.Preview
  let digests: [Data]
  let revisions: [Data]?
  private let used = Mutex(false)
  fileprivate init(preview: BatchNameFolder.Preview, digests: [Data], revisions: [Data]?) {
    self.revisions = revisions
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
