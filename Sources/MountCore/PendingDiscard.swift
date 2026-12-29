import Foundation

extension Journal {
  /// The directory lease covers every protocol, including partial receives
  /// that don't have a remote rename claim. It creates no additional file.
  static func lease(_ folder: URL) throws -> ExclusiveLease {
    let fd = Darwin.open(
      folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
    guard fd >= 0 else {
      if errno == EWOULDBLOCK {
        throw Failure(
          L("O arquivo de reserva ainda está em uso. Tente novamente após concluir a gravação."),
          412)
      }
      throw unavailable
    }
    let lease = ExclusiveLease(fd)
    var info = stat()
    guard fstat(fd, &info) == 0, let now = try checkedDirectory(at: folder.path),
      CopyNode(info) == CopyNode(now)
    else { throw unavailable }
    return lease
  }

  /// Revealing an unreadable directory in its parent must not require
  /// materializing thousands of sibling URLs or following redirects.
  package static func canOpenFolder(_ id: UUID, base: URL = root) async -> Bool {
    (try? await RecoveryIO.read(for: id) {
      let parent = base.appendingPathComponent(id.uuidString, isDirectory: true)
      return (try? checkedDirectory(at: base.path)) != nil
        && (try? checkedDirectory(at: parent.path)) != nil
    }) ?? false
  }
}

/// Metadata from the page the user saw. A matching SQLite row alone cannot
/// attest to unchanged receiving bytes, parent folders or auxiliary files.
struct PendingDiscard: Sendable {
  private static var changed: Failure {
    Failure(L("A pendência mudou. Confira os dados novamente."), 412)
  }
  private static let allowed: Set<String> = [
    "journal.sqlite", "upload.data", "payload.plist", "locations.plist", "previous.plist",
    "multipart.plist", "writer.lock", ".DS_Store",
  ]
  private let root, parent, directory: JournalFiles.Directory
  private let entries: [String: JournalFiles.File]

  init(_ folder: URL) throws {
    let profile = folder.deletingLastPathComponent()
    root = try JournalFiles.Directory(profile.deletingLastPathComponent())
    parent = try JournalFiles.Directory(profile)
    directory = try JournalFiles.Directory(folder)
    let listing = try CheckedDirectory(
      folder, device: directory.node.device, maxEntries: Self.allowed.count)
    var found = [String: JournalFiles.File]()
    for name in try listing.verified() {
      guard Self.allowed.contains(name) else { throw Self.changed }
      found[name] = try JournalFiles.File(at: folder.appendingPathComponent(name).path)
    }
    guard found["journal.sqlite"] != nil, found["upload.data"] != nil else { throw Self.changed }
    entries = found
  }

  private func checkParents() throws {
    try root.check()
    try parent.check()
    try directory.check()
  }

  func move(
    _ record: PendingUpload, id: UUID, base: URL,
    using move: (URL) throws -> Void
  ) throws {
    try Task.checkCancellation()
    let folder = record.id
    let name = folder.lastPathComponent
    // A URL returned by directory enumeration may start with /private/var
    // when the supplied base uses /var. Bind both paths by identity.
    let expectedBase = try JournalFiles.Directory(base)
    let profile = base.appendingPathComponent(id.uuidString, isDirectory: true)
    let expectedParent = try JournalFiles.Directory(profile)
    guard UUID(uuidString: name) != nil, folder.path.utf8.elementsEqual(directory.path.utf8),
      folder.deletingLastPathComponent().lastPathComponent == id.uuidString,
      expectedBase.node == root.node, expectedParent.node == parent.node
    else { throw Self.changed }
    try checkParents()
    let lease = try Journal.lease(folder)
    defer { lease.finish() }
    let claim =
      entries["writer.lock"] != nil ? try ClaimWitness(folder: folder, create: false) : nil
    defer { claim?.finishReview() }
    // Older publishers and S3 multipart reviews coordinate on the payload.
    guard let payload = MultipartRecord.lock(record.file) else { throw Self.changed }
    defer { payload.finish() }
    try checkParents()
    guard try PendingUpload(folder: folder) == record else { throw Self.changed }
    if let expected = record.locations?.witness {
      guard let observed = claim?.identity, observed.volume == expected.volume,
        observed.inode == expected.inode, observed.seconds == expected.seconds,
        observed.nanos == expected.nanos
      else { throw Self.changed }
    }
    if let digest = record.sealedUpload {
      guard
        try fileDigest(
          record.file, accepting: { try JournalFiles.File($0) == entries["upload.data"] }) == digest
      else { throw Self.changed }
    }
    let names = try CheckedDirectory(
      folder, device: directory.node.device, maxEntries: Self.allowed.count
    ).verified()
    guard names.count == entries.count else { throw Self.changed }
    for name in names {
      guard let selected = entries[name],
        try JournalFiles.File(at: folder.appendingPathComponent(name).path) == selected
      else { throw Self.changed }
    }
    try expectedBase.check()
    try expectedParent.check()
    try checkParents()
    try Task.checkCancellation()
    try move(folder)
  }
}

extension PendingPage.Row {
  package var canDiscard: Bool { record != nil && selection != nil }

  package func trash(profile: UUID) async throws {
    try await moveRecord(profile: profile, base: Journal.root) { url in
      try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
  }

  func moveRecord(
    profile: UUID, base: URL, using move: @escaping @Sendable (URL) throws -> Void
  ) async throws {
    guard let record, let selection else {
      throw Failure(L("A pendência mudou. Confira os dados novamente."), 412)
    }
    try await RecoveryIO.perform(for: profile) {
      try selection.move(record, id: profile, base: base, using: move)
    }
  }
}
