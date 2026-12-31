import Foundation

/// Remote checks require the original connection and fresh consent.
/// There is deliberately no method to upload or repeat the publication.
package struct CloudCopyRecord: Identifiable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package static let root = Journal.root.deletingLastPathComponent().appendingPathComponent(
    "CloudChecks.noindex", isDirectory: true)
  static let filename = "attempt.plist"
  static let limit = 16 << 10
  static var damaged: Failure { CloudCopyIntent.damaged }

  struct Header: Codable, Equatable, Sendable {
    let format: Int
    let id: UUID
    let started: Date
    let witness: ClaimWitness.Identity
    let intent: CloudCopyIntent
  }

  private let header: Header
  private let folder: URL
  private let node: CopyNode
  private let seal: Data

  package var description: String { "CloudCopyRecord" }
  package var debugDescription: String { description }
  package var id: UUID { header.id }
  package var date: Date { header.started }
  package var name: String { header.intent.name }
  package var size: Int64 { header.intent.size }
  package var fileID: String? {
    if case .googleDrive(let id) = header.intent.destination { return id }
    return nil
  }
  package var folderName: String? {
    if case .oneDrive(_, let name, _) = header.intent.destination { return name }
    return header.intent.dropboxFolder?.path
  }

  /// The initial button needs only a count. Skip the page scan and
  /// individual timestamps until the user actually opens the history.
  package static func count(
    for profile: UUID, base: URL = root, isolation: isolated (any Actor)? = #isolation
  ) async throws -> Int {
    try await RecoveryIO.readCopy(isolation: isolation) {
      return try Journal.displayCount(profile, base: base)
    }
  }

  package static func history(
    for profile: UUID, index: Int = 0, base: URL = root,
    isolation: isolated (any Actor)? = #isolation
  ) async throws -> BatchReceipts.HistoryPage {
    try await BatchReceipts.history(profile, index: index, base: base, isolation: isolation)
  }

  /// Require the original witness and birth time on the same local
  /// volume. Device numbers alone can change across a restart.
  static func read(
    in folder: URL, node: CopyNode, lock: ClaimWitness, connection: UUID
  ) throws -> (Header, Data) {
    try Task.checkCancellation()
    try Journal.checkDirectory(folder)
    let fd = Darwin.open(folder.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw damaged }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, CopyNode(info) == node, info.st_mode & 0o077 == 0 else {
      throw damaged
    }
    let file = try JournalFiles.File(at: filename, in: fd)
    let checked = try DiskState.readWithSeal(
      Header.self, from: folder.appendingPathComponent(filename), maximumBytes: limit,
      relativeTo: fd, allowLegacy: { _ in false })
    let header = checked.value
    let owner = lock.identity
    guard let seal = checked.seal, header.format == 1,
      header.id.uuidString == folder.lastPathComponent,
      header.intent.connection == connection,
      folder.deletingLastPathComponent().lastPathComponent == connection.uuidString,
      header.started.timeIntervalSince1970.isFinite,
      header.witness.volume == owner.volume, header.witness.inode == owner.inode,
      header.witness.seconds == owner.seconds, header.witness.nanos == owner.nanos,
      try JournalFiles.File(at: filename, in: fd) == file,
      ClaimWitness.stillOwns(folder, identity: owner),
      try FolderCopy.info(folder).map(CopyNode.init) == node
    else { throw damaged }
    try header.intent.validate()
    return (header, seal)
  }

  package static func open(
    _ selected: BatchReceipts.Summary, for current: Account, base: URL = root,
    isolation: isolated (any Actor)? = #isolation
  ) async throws -> Self {
    try await RecoveryIO.readCopy(isolation: isolation) {
      let record = try reviewed(selected, profile: current.profile.id, base: base)
      _ = try record.header.intent.owner(for: current)
      return record
    }
  }

  /// Keep this private. A caller without the original account can obtain
  /// a local comparison result only, never the record or its operations.
  private static func reviewed(
    _ selected: BatchReceipts.Summary, profile: UUID, base: URL
  ) throws -> Self {
    try Task.checkCancellation()
    let name = selected.id.lastPathComponent
    guard selected.recognized, UUID(uuidString: name)?.uuidString == name else { throw damaged }
    let folder = base.appendingPathComponent(profile.uuidString, isDirectory: true)
      .appendingPathComponent(name, isDirectory: true)
    try Journal.checkDirectory(folder)
    guard try FolderCopy.info(folder).map(CopyNode.init) == selected.node else { throw damaged }
    let lock = try ClaimWitness(folder: folder, create: false)
    defer { lock.finishReview() }
    let (header, seal) = try read(
      in: folder, node: selected.node, lock: lock, connection: profile)
    return Self(header: header, folder: folder, node: selected.node, seal: seal)
  }

  /// Compare only the data fork of a user-selected file with a sealed
  /// attempt. Do not retain the witness lock while reading a large file.
  package static func compareLocal(
    _ selected: BatchReceipts.Summary, in group: BatchReceipts.ArchiveFolder,
    file: URL, excluding mounts: [URL], base: URL = root,
    isolation: isolated (any Actor)? = #isolation, progress: (@Sendable (Double) -> Void)? = nil
  ) async throws -> Bool {
    let path = try await group.locate(selected, isolation: isolation)
    let result = try await RecoveryIO.readCopy(on: RecoveryIO.files, isolation: isolation) {
      let record = try reviewed(selected, profile: group.id, base: base)
      guard path.path.utf8.elementsEqual(record.folder.path.utf8) else { throw damaged }
      let matches = try record.header.intent.matchesLocal(
        file, excluding: mounts, progress: progress)
      try record.withReviewedRecord { _ in }
      return matches
    }
    _ = try await group.locate(selected, isolation: isolation)
    try Task.checkCancellation()
    return result
  }

  private func withReviewedRecord<T>(_ body: (CloudCopyIntent) throws -> T) throws -> T {
    try Task.checkCancellation()
    try Journal.checkDirectory(folder)
    guard try FolderCopy.info(folder).map(CopyNode.init) == node else { throw Self.damaged }
    let lock = try ClaimWitness(folder: folder, create: false)
    defer { lock.finishReview() }
    let (observed, digest) = try Self.read(
      in: folder, node: node, lock: lock, connection: header.intent.connection)
    guard digest == seal, observed == header else { throw Self.damaged }
    try Task.checkCancellation()
    return try body(observed.intent)
  }

  package func dropboxCheck(for current: Account, isolation: isolated (any Actor)? = #isolation)
    async throws -> DropboxCopyReview
  {
    try await RecoveryIO.readCopy(isolation: isolation) {
      try withReviewedRecord { try $0.dropboxCheck(for: current) }
    }
  }

  package func googleCheck(
    for current: Account, clientID: String, isolation: isolated (any Actor)? = #isolation
  ) async throws
    -> GoogleDriveCopyPermit.Check
  {
    try await RecoveryIO.readCopy(isolation: isolation) {
      try withReviewedRecord { try $0.googleCheck(for: current, clientID: clientID) }
    }
  }

  package func oneDriveCheck(
    for current: Account, clientID: String, isolation: isolated (any Actor)? = #isolation
  ) async throws
    -> OneDriveCopyPermit.Check
  {
    try await RecoveryIO.readCopy(isolation: isolation) {
      try withReviewedRecord { try $0.oneDriveCheck(for: current, clientID: clientID) }
    }
  }

  /// This is a separate user action. A recovered comparison never removes
  /// a record, even on a match, nor does it look up any local source path.
  @concurrent package func trash() async throws {
    try moveRecord { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
  }

  #if DEBUG
    @concurrent package func previewTrash(to destination: URL) async throws {
      try moveRecord { try FileManager.default.moveItem(at: $0, to: destination) }
    }
  #endif

  func moveRecord(_ move: (URL) throws -> Void) throws {
    try withReviewedRecord { _ in
      let children = try CheckedDirectory(folder, device: node.device).verified()
      guard Set(children) == [Self.filename, "writer.lock"],
        try FolderCopy.info(folder).map(CopyNode.init) == node
      else { throw Self.damaged }
      try Task.checkCancellation()
      try move(folder)
    }
  }
}
