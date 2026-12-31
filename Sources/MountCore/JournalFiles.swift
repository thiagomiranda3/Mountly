import Foundation
import Synchronization

/// One writer's inventory, shared by copies of the live Journal. It is never
/// reconstructed from a folder after a crash. A fresh process can only review
/// the recovered files, never automatically remove them.
final class JournalFiles: Sendable {
  private static var changed: Failure {
    Failure(L("A pendência mudou. Confira os dados novamente."), 412)
  }
  private typealias Node = CopyNode

  /// Cache path construction, never the result of access checks. A
  /// different parent can still contain the original child directory.
  struct Directory: Sendable {
    let path: String
    let node: CopyNode

    init(_ folder: URL) throws {
      path = folder.path
      guard let info = try Journal.checkedDirectory(at: path) else { throw Journal.unavailable }
      node = Node(info)
    }

    func check() throws {
      guard let info = try Journal.checkedDirectory(at: path), Node(info) == node else {
        throw JournalFiles.changed
      }
    }
  }

  struct File: Sendable, Equatable {
    let node: CopyNode
    let stamp: EditSession.Stamp
    let changed: Int
    let nanos: Int
    init(_ info: stat) throws {
      guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1
      else { throw JournalFiles.changed }
      node = Node(info)
      stamp = EditSession.Stamp(info)
      changed = info.st_ctimespec.tv_sec
      nanos = info.st_ctimespec.tv_nsec
    }
    init(at path: String, in directory: Int32 = AT_FDCWD) throws {
      var info = stat()
      guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        throw JournalFiles.changed
      }
      try self.init(info)
    }
  }

  private struct State: Sendable {
    var entries = [String: File]()
    var verified: (File, Data)?
    var writerClaimed = false
  }

  private let folder: URL
  private let base, profile, location: Directory
  private var directory: Node { location.node }
  private let state = Mutex(State())
  private static let data = "upload.data"
  private static let sql = "journal.sqlite"

  init(_ folder: URL) throws {
    self.folder = folder
    let parent = folder.deletingLastPathComponent()
    base = try Directory(parent.deletingLastPathComponent())
    profile = try Directory(parent)
    location = try Directory(folder)
  }

  private func checkFolder() throws {
    try base.check()
    try profile.check()
    try location.check()
  }

  func create(_ name: String) throws {
    try checkFolder()
    let path = folder.appendingPathComponent(name).path
    let fd = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure(L("Falha ao reservar espaço."), 507) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, try File(info) == File(at: path) else { throw Self.changed }
    let file = try File(info)
    state.withLock { $0.entries[name] = file }
  }

  /// Receipts are installed exclusively and registered by their producer.
  func remember(_ name: String) throws {
    try checkFolder()
    let file = try File(at: folder.appendingPathComponent(name).path)
    try state.withLock {
      guard $0.entries[name] == nil else { throw Self.changed }
      $0.entries[name] = file
    }
  }

  struct Ledger: Sendable {
    fileprivate let name, path, witness: String
    fileprivate let handle: FileHandle
    var fileDescriptor: Int32 { handle.fileDescriptor }
  }

  /// Append only to the original empty file. Never truncate an intervening
  /// replacement or register it as eligible for automatic cleanup.
  func appendOnly(_ name: String, witness: ClaimWitness) throws -> Ledger {
    try create(name)
    let path = folder.appendingPathComponent(name).path
    let fd = Darwin.open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw Self.changed }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size == 0,
      try File(info) == state.withLock({ $0.entries[name] })
    else { throw Self.changed }
    let lease = folder.appendingPathComponent("writer.lock").path
    guard ClaimWitness.stillOwns(folder, identity: witness.identity),
      try File(at: lease) == state.withLock({ $0.entries["writer.lock"] })
    else { throw Self.changed }
    return Ledger(name: name, path: path, witness: lease, handle: handle)
  }

  func append(_ bytes: Data, to ledger: Ledger, at offset: Int64) throws {
    try checkFolder()
    var info = stat()
    let fd = ledger.fileDescriptor
    let (file, witness) = state.withLock { ($0.entries[ledger.name], $0.entries["writer.lock"]) }
    guard let expected = file, let witness, try File(at: ledger.witness) == witness,
      fstat(fd, &info) == 0, info.st_size == offset, try File(info) == expected,
      try File(at: ledger.path) == expected
    else { throw Self.changed }
    try ledger.handle.write(contentsOf: bytes)
    guard fstat(fd, &info) == 0, info.st_size == offset + Int64(bytes.count) else {
      throw Self.changed
    }
    let updated = try File(info)
    guard updated.node == expected.node, try File(at: ledger.path) == updated else {
      throw Self.changed
    }
    state.withLock { $0.entries[ledger.name] = updated }
  }

  func database() throws -> String {
    try checkFolder()
    guard let parent = realpath(folder.path, nil) else { throw Self.changed }
    defer { free(parent) }
    let path = String(cString: parent) + "/" + Self.sql
    guard try File(at: path) == state.withLock({ $0.entries[Self.sql] }) else { throw Self.changed }
    return path
  }

  func databaseUpdated() throws {
    let file = try File(at: folder.appendingPathComponent(Self.sql).path)
    try state.withLock {
      guard $0.entries[Self.sql]?.node == file.node else { throw Self.changed }
      $0.entries[Self.sql] = file
    }
  }

  /// Reuse the staging pass. In the usual path, cleanup needs metadata only,
  /// even for a multi-gigabyte upload.
  func snapshot(_ source: URL, progress: UploadReporter? = nil) throws -> UploadSnapshot {
    let candidate = try stagedFile(source)
    let snapshot = try UploadSnapshot(source, progress: progress)
    guard try File(at: source.path) == candidate else { throw Self.changed }
    state.withLock { $0.verified = (candidate, snapshot.digest) }
    return snapshot
  }

  private func stagedFile(_ source: URL) throws -> File {
    try checkFolder()
    let candidate = try File(at: source.path)
    guard
      source.standardizedFileURL.path
        == folder.appendingPathComponent(Self.data).standardizedFileURL.path,
      candidate.node == state.withLock({ $0.entries[Self.data]?.node })
    else { throw Self.changed }
    return candidate
  }

  /// Claim only the original empty file. Never reopen or truncate a replacement.
  func destination(_ source: URL) throws -> FileHandle {
    let original = try stagedFile(source)
    let fd = Darwin.open(source.path, O_WRONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { throw Self.changed }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size == 0, try File(info) == original else {
      throw Self.changed
    }
    try state.withLock {
      guard !$0.writerClaimed, $0.entries[Self.data] == original else { throw Self.changed }
      $0.writerClaimed = true
    }
    return file
  }

  /// APFS may retain a failed upload's full reservation even after close.
  /// Transfer only blocks past the logical EOF to an already unlinked file.
  /// Never truncate, copy or replace the journal, even when this fails.
  func releaseUnusedSpace(_ fd: Int32) {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_blocks > info.st_size / 512,
      let current = try? File(info),
      current.node == state.withLock({ $0.entries[Self.data]?.node }),
      StagingSpace.localAPFS(fd), (try? checkFolder()) != nil
    else { return }
    let parent = Darwin.open(location.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { return }
    defer { close(parent) }
    guard fstat(parent, &info) == 0, Node(info) == directory,
      (try? File(at: Self.data, in: parent)) == current
    else { return }

    let name = ".space-" + UUID().uuidString
    let scratch = openat(parent, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard scratch >= 0 else { return }
    defer { close(scratch) }
    guard fstat(scratch, &info) == 0, info.st_size == 0, let created = try? File(info),
      (try? File(at: name, in: parent)) == created, unlinkat(parent, name, 0) == 0,
      fstat(scratch, &info) == 0, info.st_nlink == 0, info.st_size == 0
    else { return }
    _ = fcntl(fd, F_TRANSFEREXTENTS, scratch)
  }

  func checkDestination(_ source: URL, fd: Int32, count: Int64) throws {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size == count,
      try File(info) == stagedFile(source)
    else { throw Self.changed }
  }

  func requireOriginal(_ name: String) throws {
    try checkFolder()
    let file = try File(at: folder.appendingPathComponent(name).path)
    guard file == state.withLock({ $0.entries[name] }) else { throw Self.changed }
  }

  func requireVerified(_ source: URL, digest: Data) throws {
    let file = try stagedFile(source)
    guard let (original, hash) = state.withLock({ $0.verified }), original == file,
      hash == digest
    else { throw Self.changed }
  }

  func verifiedDigest(_ source: URL) throws -> Data {
    let candidate = try stagedFile(source)
    let content = try fileDigest(source) { try File($0) == candidate }
    guard try File(at: source.path) == candidate else { throw Self.changed }
    state.withLock { $0.verified = (candidate, content) }
    return content
  }

  /// A changed or extra file leaves the whole confirmed journal for review.
  /// Never turn a cleanup problem into a request to repeat a completed PUT.
  func removeIfUnchanged(payload: Data?) {
    do {
      try checkFolder()
      let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, Node(info) == directory else { return }
      let saved = state.withLock { $0 }
      var files = saved.entries
      let names = try CheckedDirectory(folder, device: directory.device).verified()
      guard Set(names) == Set(files.keys) else { return }
      if let payload {
        let current = try File(at: Self.data, in: fd)
        guard current.node == files[Self.data]?.node else { return }
        if let (observed, digest) = saved.verified {
          // Even identical data may now carry a new tag or resource fork.
          guard observed == current, digest == payload else { return }
        } else {
          guard try verifiedDigest(folder.appendingPathComponent(Self.data)) == payload else {
            return
          }
        }
        files[Self.data] = current
      }
      for name in names {
        guard try File(at: name, in: fd) == files[name] else { return }
      }
      try checkFolder()
      // Never recursively delete an entry. An unexpected file arriving after
      // enumeration will survive and prevent rmdir from succeeding.
      for name in names.sorted(by: { $0 == Self.data && $1 != Self.data }) {
        guard try File(at: name, in: fd) == files[name], unlinkat(fd, name, 0) == 0 else { return }
      }
      try checkFolder()
      _ = rmdir(folder.path)
    } catch {
      // Confirmed journals are surfaced by the same recovery UI.
    }
  }
}
