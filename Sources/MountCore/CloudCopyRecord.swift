import Foundation

/// The caller must supply the original connection and obtain fresh consent.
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
    return nil
  }

  /// The initial button needs only a count. Skip the page scan and
  /// individual timestamps until the user actually opens the history.
  @concurrent package static func count(for profile: UUID, base: URL = root) async throws -> Int {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      return try Journal.displayCount(profile, base: base)
    }
  }

  package static func history(
    for profile: UUID, index: Int = 0, base: URL = root
  ) async throws -> BatchReceipts.HistoryPage {
    try await BatchReceipts.history(profile, index: index, base: base)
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

  @concurrent package static func open(
    _ selected: BatchReceipts.Summary, for current: Account, base: URL = root
  ) async throws -> Self {
    try Task.checkCancellation()
    let profile = current.profile.id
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
    _ = try header.intent.owner(for: current)
    return Self(header: header, folder: folder, node: selected.node, seal: seal)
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

  @concurrent package func dropboxCheck(for current: Account) async throws -> DropboxCopyReview {
    try withReviewedRecord { try $0.dropboxCheck(for: current) }
  }

  @concurrent package func googleCheck(for current: Account, clientID: String) async throws
    -> GoogleDriveCopyPermit.Check
  {
    try withReviewedRecord { try $0.googleCheck(for: current, clientID: clientID) }
  }

  @concurrent package func oneDriveCheck(for current: Account, clientID: String) async throws
    -> OneDriveCopyPermit.Check
  {
    try withReviewedRecord { try $0.oneDriveCheck(for: current, clientID: clientID) }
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
