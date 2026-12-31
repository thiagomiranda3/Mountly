import Foundation

/// Install and verify the comparison reference before the one request
/// whose response can be lost after the remote has committed the file.
struct CloudCopyWriter: Sendable {
  private let inventory: JournalFiles
  private let lock: ClaimWitness
  let folder: URL

  static func prepare(_ intent: CloudCopyIntent, base: URL, beforeCommit: () throws -> Void)
    throws -> Self
  {
    let record: Self
    do {
      record = try Self(intent, base: base)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw Failure(
        L("Não foi possível guardar a referência da cópia. O envio final foi interrompido."), 507)
    }
    do {
      // A sync can take time. Check the selection and grant once more.
      try beforeCommit()
      try Task.checkCancellation()
      return record
    } catch {
      record.finish()
      throw error
    }
  }

  init(_ intent: CloudCopyIntent, base: URL) throws {
    try Task.checkCancellation()
    try intent.validate()
    let id = UUID()
    let parent = base.appendingPathComponent(intent.connection.uuidString, isDirectory: true)
    let directory = parent.appendingPathComponent(id.uuidString, isDirectory: true)
    try Journal.prepareDirectory(for: intent.connection, base: base)
    let root = try JournalFiles.Directory(base)
    let connection = try JournalFiles.Directory(parent)
    guard mkdir(directory.path, 0o700) == 0 else { throw Journal.unavailable }
    let path = try JournalFiles.Directory(directory)
    let files = try JournalFiles(directory)
    var ready = false
    defer { if !ready { files.removeIfUnchanged(payload: nil) } }
    let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw Journal.unavailable }
    defer { close(fd) }
    func validate() throws {
      try root.check()
      try connection.check()
      try path.check()
      var info = stat()
      guard fstat(fd, &info) == 0, CopyNode(info) == path.node else {
        throw CloudCopyRecord.damaged
      }
    }
    try validate()
    let writer = try ClaimWitness(folder: directory, create: true)
    try files.remember("writer.lock")
    let header = CloudCopyRecord.Header(
      format: 1, id: id, started: Date(), witness: writer.identity, intent: intent)
    let file = CloudCopyRecord.filename
    try DiskState.create(
      header, at: directory.appendingPathComponent(file), relativeTo: fd,
      maximumBytes: CloudCopyRecord.limit
    ) {
      try validate()
      try files.requireOriginal("writer.lock")
    }
    try files.remember(file)
    try RecoverySync.directory(parent)
    try RecoverySync.directory(base)
    try RecoverySync.directory(base.deletingLastPathComponent())
    try validate()
    let (stored, _) = try CloudCopyRecord.read(
      in: directory, node: path.node, lock: writer, connection: intent.connection)
    guard stored == header else { throw CloudCopyRecord.damaged }
    try files.requireOriginal(file)
    folder = directory
    inventory = files
    lock = writer
    ready = true
  }

  func finish() {
    // Only the live writer knows exactly which two files it created.
    // A changed or incomplete record must survive for inspection.
    withExtendedLifetime(lock) { inventory.removeIfUnchanged(payload: nil) }
  }
}
