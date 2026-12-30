import CryptoKit
import Foundation

/// Used only for explicit copies to a user-selected local destination. Each
/// checkpoint describes a synchronized prefix, never a completed destination.
final class CopyCheckpoint {
  private struct Record: Codable {
    let source: String
    let version: Data
    let size: Int64
    let offset: Int64
    let digest: Data
    let volume: UUID?
    let folder: CopyNode
    let content: CopyNode
    let receipt: CopyNode
  }
  struct Snapshot: Sendable, Equatable {
    let folder: CopyNode
    let content: CopyStamp
    let progress: CopyStamp
    let receipt: Data
    let offset: Int64
    let size: Int64
  }

  enum Choice: Sendable {
    case fresh
    case resume(Snapshot)
    var policy: LocalCopyFolder.WorkspacePolicy {
      switch self {
      case .fresh: .fresh
      case .resume: .existing
      }
    }
  }

  private static func identity(
    profile: Profile, path: String, version: String, size: Int64, destination: URL
  ) -> String {
    let fields = [
      profile.recoveryTarget(path), version, String(size), destination.lastPathComponent,
    ].joined(separator: "\0")
    return Data(SHA256.hash(data: Data(fields.utf8))).base64EncodedString()
  }

  private static func decode(
    _ progress: CopyProgress, folder: CopyNode, volume: CopyVolume, content: CopyStamp
  ) throws -> Record {
    // A legacy receipt did not identify these files. Preserve all of it.
    guard let record = try? PropertyListDecoder().decode(Record.self, from: progress.data),
      record.folder.device == record.content.device, record.folder.device == record.receipt.device,
      volume.matches(record.folder, volume: record.volume, current: folder),
      volume.matches(record.content, volume: record.volume, current: content.node),
      volume.matches(record.receipt, volume: record.volume, current: progress.stamp.node),
      record.digest.count == 32, record.size >= 0, (0...record.size).contains(record.offset),
      (record.offset...record.size).contains(content.modified.bytes)
    else { throw incompatible }
    return record
  }

  /// Return nil for an occupied but unrecognized name. Do not read content,
  /// change timestamps, truncate a tail, or open the checkpoint for writing.
  static func inspect(
    profile: Profile, path: String, destination: URL, parent: LocalCopyFolder
  ) throws -> Choice? {
    try Task.checkCancellation()
    let folder = folder(for: destination)
    try parent.requireParent(of: folder)
    let root = parent.handle.fileDescriptor
    let name = folder.lastPathComponent
    var state = stat()
    guard fstatat(root, name, &state, AT_SYMLINK_NOFOLLOW) == 0 else {
      return errno == ENOENT ? .fresh : nil
    }
    guard state.st_mode & S_IFMT == S_IFDIR, state.st_uid == geteuid(),
      state.st_mode & 0o077 == 0, state.st_dev == parent.node.device
    else { return nil }
    let node = CopyNode(state)
    let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_DIRECTORY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return nil }
    defer { _ = flock(fd, LOCK_UN) }
    guard fstat(fd, &state) == 0, CopyNode(state) == node,
      state.st_uid == geteuid(), state.st_mode & 0o077 == 0,
      let content = try? CopyStamp(at: "content", in: fd),
      let progress = try? CopyProgress.read(in: fd)
    else { return nil }
    let volume = CopyVolume(at: folder, device: node.device)
    guard let record = try? decode(progress, folder: node, volume: volume, content: content),
      let version = String(data: record.version, encoding: .utf8),
      Entry(name: "", size: record.size, etag: version).versioned,
      record.source
        == identity(
          profile: profile, path: path, version: version, size: record.size,
          destination: destination),
      fstatat(root, name, &state, AT_SYMLINK_NOFOLLOW) == 0, CopyNode(state) == node,
      state.st_uid == geteuid(), state.st_mode & 0o077 == 0,
      (try? CopyStamp(at: "content", in: fd)) == content,
      (try? CopyStamp(at: CopyProgress.name, in: fd)) == progress.stamp
    else { return nil }
    try Task.checkCancellation()
    return .resume(
      Snapshot(
        folder: node, content: content, progress: progress.stamp, receipt: progress.data,
        offset: record.offset, size: record.size))
  }

  static func folder(for destination: URL) -> URL {
    let name = lowerHex(SHA256.hash(data: Data(destination.lastPathComponent.utf8)))
    return destination.deletingLastPathComponent().appendingPathComponent(
      ".Mountly-" + name + ".partial", isDirectory: true)
  }

  private let directoryPath: String
  private let lockFD: Int32
  #if DEBUG
    func duplicateLockForTest() -> Int32 { dup(lockFD) }
  #endif
  private let source: String
  private let entry: Entry
  private let folder: CopyNode
  private let volume: CopyVolume
  private var progress: CopyProgress?
  let stage: CopyStage
  var temp: URL { stage.url }
  private var file: FileHandle { stage.file }
  private(set) var hash = SHA256()
  private(set) var offset: Int64 = 0
  private var durable: Int64 = 0
  private var savedStamp: CopyStamp?

  private static var incompatible: Failure { CopyNode.changed }

  init(
    profile: Profile, path: String, entry: Entry, destination: URL,
    selected: LocalCopyFolder? = nil, choice: Choice? = nil,
    control: DownloadControl = DownloadControl(), sequence: UInt64? = nil,
    revalidate: () async throws -> Void = {}, checkTarget: () throws -> Void = {}
  ) async throws {
    try Task.checkCancellation()
    guard profile.kind.web, entry.versioned, entry.size >= 0 else { throw Self.incompatible }
    // Bind the version and destination as well as the profile. An accidental
    // single-field change in a plist must not retarget a previous prefix.
    source = Self.identity(
      profile: profile, path: path, version: entry.etag, size: entry.size, destination: destination)
    self.entry = entry
    let directory = Self.folder(for: destination)
    directoryPath = directory.path
    let temp = directory.appendingPathComponent("content")
    let (dirFD, created) = try LocalCopyFolder.workspace(
      directory, parent: selected, policy: choice?.policy ?? .either, failure: Self.incompatible)
    var info = stat()
    do {
      guard flock(dirFD, LOCK_EX | LOCK_NB) == 0, fstat(dirFD, &info) == 0,
        info.st_uid == geteuid(), info.st_mode & 0o077 == 0
      else { throw Self.incompatible }
      folder = CopyNode(info)
      volume = CopyVolume(at: directory, device: info.st_dev)
      let fd = openat(
        dirFD, "content",
        O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (created ? O_CREAT | O_EXCL : 0),
        0o600)
      guard fd >= 0 else { throw Self.incompatible }
      stage = try CopyStage(FileHandle(fileDescriptor: fd, closeOnDealloc: true), at: temp)
      guard !created || stage.stamp.modified.bytes == 0 else { throw Self.incompatible }
      lockFD = dirFD
    } catch {
      close(dirFD)
      throw error
    }
    if created {
      do { try save() } catch {
        clean()
        throw error
      }
    } else {
      try await restore(
        choice, control: control, since: sequence ?? control.pauseSequence,
        revalidate: revalidate, checkTarget: checkTarget)
    }
  }

  deinit {
    // Closing just one descriptor does not release flock when a child or
    // another descriptor still references the same open file description.
    _ = flock(lockFD, LOCK_UN)
    close(lockFD)
  }

  private func checkFolder() throws {
    var info = stat()
    guard lstat(directoryPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == geteuid(), info.st_mode & 0o077 == 0, CopyNode(info) == folder
    else { throw Self.incompatible }
  }

  func validate() throws {
    try checkFolder()
    try progress?.validate(in: lockFD)
    try stage.validate()
  }

  private func restore(
    _ choice: Choice?, control: DownloadControl, since initial: UInt64,
    revalidate: () async throws -> Void, checkTarget: () throws -> Void
  ) async throws {
    try checkFolder()
    let saved = try CopyProgress.read(in: lockFD)
    let record = try Self.decode(saved, folder: folder, volume: volume, content: stage.stamp)
    guard record.source == source, record.version == Data(entry.etag.utf8),
      record.size == entry.size
    else { throw Self.incompatible }
    if case .resume(let reviewed) = choice {
      guard reviewed.folder == folder, reviewed.content == stage.stamp,
        reviewed.progress == saved.stamp, reviewed.receipt == saved.data
      else { throw Self.incompatible }
    }
    progress = saved
    // Keep the file cursor and the running hash in this task. A pause
    // releases the executor and holds neither a volume queue nor a reader.
    // No data or receipt may change until the complete prefix is verified.
    var sequence = initial
    let oldPhase =
      record.offset > 0
      ? control.setPhase(.checkingLocal(checked: 0, saved: record.offset)) : nil
    defer { if let oldPhase { control.setPhase(oldPhase) } }
    var reader = CopyDigestReader()
    while true {
      if try !control.ready(since: sequence) {
        reader.releaseBuffer()
        sequence = try await control.resumeReview(since: sequence, validate: revalidate)
        try checkTarget()
        try validate()
        continue
      }
      if offset == record.offset {
        guard Data(hash.finalize()) == record.digest else { throw Self.incompatible }
        // The mount, destination or control can change during local I/O.
        try checkTarget()
        try validate()
        if try control.ready(since: sequence) { break }
        continue
      }
      offset = try reader.read(file.fileDescriptor, at: offset, until: record.offset, into: &hash)
      if offset < record.offset, reader.shouldReport() {
        control.setPhase(.checkingLocal(checked: offset, saved: record.offset))
      }
    }
    // Discard only bytes beyond a verified checkpoint after a process exit.
    if stage.stamp.modified.bytes == offset { savedStamp = stage.stamp }
    try stage.restorePrefix(offset)
    durable = offset
  }

  func append(_ bytes: Data) throws {
    guard Int64(bytes.count) <= entry.size - offset else { throw Self.incompatible }
    try checkFolder()
    try progress?.validate(in: lockFD)
    try stage.append(bytes, contentIn: lockFD)
    hash.update(data: bytes)
    offset += Int64(bytes.count)
    if offset - durable >= 16 << 20 { try save() }
  }

  func save() throws {
    try validate()
    guard stage.stamp.modified.bytes == offset else { throw Self.incompatible }
    // Cancellation, publication and an exact checkpoint boundary can all
    // request the same receipt. The name checks above still run every time.
    if offset == durable && savedStamp == stage.stamp { return }
    try file.synchronize()
    let digest = Data(hash.finalize())
    progress = try CopyProgress.write(in: lockFD, replacing: progress) { receipt in
      let record = Record(
        source: source, version: Data(entry.etag.utf8), size: entry.size,
        offset: offset, digest: digest, volume: volume.uuid, folder: folder,
        content: stage.stamp.node, receipt: receipt)
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      return try encoder.encode(record)
    } validate: {
      try checkFolder()
      try stage.validate()
    }
    durable = offset
    savedStamp = stage.stamp
  }

  func publish(
    to destination: URL, target: BatchTarget? = nil, selected: LocalCopyFolder? = nil
  ) throws {
    guard durable == entry.size, offset == durable, progress != nil else { throw Self.incompatible }
    try validate()
    try stage.publish(
      to: destination, size: entry.size, directory: lockFD, target: target, selected: selected)
  }

  func clean(published: Bool = false) {
    do {
      try checkFolder()
      try progress?.validate(in: lockFD)
      if published {
        // The file has already moved out. Never remove a new occupant.
        var info = stat()
        guard fstatat(lockFD, "content", &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
          return
        }
      } else {
        try stage.validate()
        guard try CopyStamp(at: "content", in: lockFD) == stage.stamp,
          unlinkat(lockFD, "content", 0) == 0
        else { return }
      }
      if let progress {
        try progress.validate(in: lockFD)
        guard unlinkat(lockFD, CopyProgress.name, 0) == 0 else { return }
      }
      try checkFolder()
      _ = rmdir(directoryPath)
    } catch {
      // Leaving a partial directory is safer than removing a changed file.
    }
  }
}
