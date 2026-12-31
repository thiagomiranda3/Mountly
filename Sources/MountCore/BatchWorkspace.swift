import CryptoKit
import Foundation

/// Keep the verified parent open across the transfer. A late replacement
/// must not receive bytes, even if the entire batch is subsequently refused.
struct BatchTarget: Sendable {
  let url: URL
  fileprivate let directory: FileHandle
  fileprivate let node: CopyNode

  func validate() throws {
    let parent = url.deletingLastPathComponent()
    guard let current = try FolderCopy.info(parent), current.st_mode & S_IFMT == S_IFDIR,
      current.st_uid == geteuid(), current.st_mode & 0o077 == 0, CopyNode(current) == node
    else { throw FolderCopy.conflict(parent.lastPathComponent) }
  }

  func syncDirectory(using sync: OriginalDurability) throws {
    try validate()
    try sync.write(directory.fileDescriptor)
  }

  func current() throws -> CopyStamp? {
    try validate()
    var info = stat()
    if fstatat(directory.fileDescriptor, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      return try CopyStamp(info)
    }
    guard errno == ENOENT else { throw CopyNode.changed }
    return nil
  }

  func digest(matching stamp: CopyStamp, using verification: CopyVerification) throws -> Data {
    try validate()
    let result = try verification.digest(
      at: url.lastPathComponent, in: directory.fileDescriptor, matching: stamp)
    try validate()
    return result
  }

  func remove(_ stamp: CopyStamp) throws {
    try validate()
    try stamp.remove(url.lastPathComponent, in: directory.fileDescriptor)
  }

  func install(_ source: String, in folder: Int32, as destination: URL) throws {
    try validate()
    guard url.path.utf8.elementsEqual(destination.path.utf8), let name = url.path.remoteName,
      validComponent(name),
      renameatx_np(folder, source, directory.fileDescriptor, name, UInt32(RENAME_EXCL)) == 0
    else { throw FolderCopy.conflict(destination.lastPathComponent) }
  }
}

/// One locked workspace per folder download or cross-server delivery.
/// The header also identifies the directories and journal on disk. No
/// pathname from a receipt is ever used as an instruction to create a file.
final class FolderCopy {
  let root: URL, tree: URL
  private let destinationPath: String
  private let directory: FileHandle, journal: FileHandle
  private let folder: CopyNode
  private let directories: [String: CopyNode]
  let identity: Data
  var rootDescriptor: Int32 { directory.fileDescriptor }
  private let count: Int
  private var progress: CopyStamp
  static let recordSize = 64
  static let headerSize = 32

  deinit { _ = flock(directory.fileDescriptor, LOCK_UN) }

  static func staging(_ destination: URL) -> URL {
    CopyCheckpoint.folder(for: destination).deletingPathExtension().appendingPathExtension("batch")
  }

  static func conflict(_ path: String) -> Failure {
    Failure(
      L("A cópia da pasta mudou ou está em uso. Preserve a cópia parcial e escolha outro nome.")
        + " " + path, 412)
  }

  static func info(_ url: URL) throws -> stat? {
    var value = stat()
    if lstat(url.path, &value) == 0 { return value }
    guard errno == ENOENT else { throw conflict(url.lastPathComponent) }
    return nil
  }

  private static func owned(_ attributes: stat) -> Bool {
    attributes.st_mode & S_IFMT == S_IFDIR && attributes.st_uid == geteuid()
      && attributes.st_mode & 0o077 == 0
  }

  static func child(_ name: String, in fd: Int32, device: dev_t) throws -> FileHandle {
    let path = name.isEmpty ? "contents" : "contents/" + name
    let opened = openat(fd, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard opened >= 0 else { throw conflict(name) }
    let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    var info = stat()
    guard fstat(opened, &info) == 0, owned(info), info.st_dev == device else {
      throw conflict(name)
    }
    return handle
  }

  static func node(_ handle: FileHandle) throws -> CopyNode {
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, owned(info) else { throw conflict("contents") }
    return CopyNode(info)
  }

  init(
    _ destination: URL, plan: FolderSnapshot, emptyFolders: Int = 0,
    selected: LocalCopyFolder? = nil, choice: Choice? = nil
  ) throws {
    guard destination.isFileURL, try Self.info(destination) == nil else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    destinationPath = destination.path
    root = Self.staging(destination)
    tree = root.appendingPathComponent("contents", isDirectory: true)
    let error = Self.conflict(destination.lastPathComponent)
    guard plan.identity.count == Self.headerSize, plan.directories.first == "",
      (0...200_000).contains(emptyFolders), plan.files.count <= 200_000 - emptyFolders,
      plan.directories.count <= 200_001
    else { throw error }
    // S3 needs two additional durable records per empty leaf. The first
    // fences an uncertain PUT, the second pins the acknowledged object.
    count = plan.files.count + 2 * emptyFolders
    let preparation = try BatchPreparation(
      root, selected: selected, policy: choice?.policy ?? .either)
    directory = preparation.handle
    let fd = directory.fileDescriptor
    let fresh = preparation.fresh
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw error }
    let node = try Self.node(directory)
    folder = node
    try preparation.check(node)
    var createdJournal: CopyStamp?
    var nodes = [String: CopyNode]()
    var activated = false
    defer {
      if fresh && !activated {
        preparation.discard(node, journal: createdJournal, names: plan.directories, nodes: nodes)
      }
    }
    let log = openat(
      fd, "progress", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (fresh ? O_CREAT | O_EXCL : 0),
      0o600)
    guard log >= 0 else { throw error }
    journal = FileHandle(fileDescriptor: log, closeOnDealloc: true)
    let initial = try CopyStamp(log)
    guard initial.node.device == folder.device, !fresh || initial.modified.bytes == 0,
      initial.modified.bytes <= Self.headerSize + count * Self.recordSize,
      try CopyStamp(at: "progress", in: fd) == initial
    else { throw error }

    if case .resume(let snapshot) = choice {
      guard !fresh, snapshot.root == node, snapshot.progress == initial,
        try fileDigest(descriptor: log, accepting: { try CopyStamp($0) == initial })
          == snapshot.digest
      else { throw error }
    }
    createdJournal = initial
    let volume = CopyVolume(at: preparation.path, device: folder.device)
    var binding = SHA256()
    binding.update(data: Data("Mountly workspace 2\0".utf8))
    binding.update(data: plan.identity)
    binding.update(data: Data((volume.uuid?.uuidString ?? String(folder.device)).utf8))
    Self.bind(folder, to: &binding)
    Self.bind(initial.node, to: &binding)

    // Create each child under a known parent. Reopening a partial copy
    // must never recreate a directory that has been moved or deleted.
    for name in plan.directories {
      try Task.checkCancellation()
      if name.isEmpty {
        if fresh && mkdirat(fd, "contents", 0o700) != 0 { throw error }
      } else {
        let ancestor = parent(name)
        guard let expected = nodes[ancestor], let leaf = name.remoteName, validComponent(leaf),
          nodes[name] == nil
        else { throw Self.conflict(name) }
        if fresh {
          let handle = try Self.child(ancestor, in: fd, device: folder.device)
          guard try Self.node(handle) == expected,
            mkdirat(handle.fileDescriptor, leaf, 0o700) == 0
          else { throw Self.conflict(name) }
        }
      }
      let handle = try Self.child(name, in: fd, device: folder.device)
      let current = try Self.node(handle)
      Self.bind(current, to: &binding)
      nodes[name] = current
      #if DEBUG
        if fresh { try BatchPreparation.inspect?(preparation.path, .created(name)) }
      #endif
    }
    directories = nodes
    identity = Data(binding.finalize())
    if case .resume(let snapshot) = choice {
      guard snapshot.tree == nodes[""], snapshot.header == identity else { throw error }
    }
    try preparation.check(node)
    guard try CopyStamp(log) == initial, try CopyStamp(at: "progress", in: fd) == initial
    else { throw error }
    if fresh {
      try journal.write(contentsOf: identity)
      try journal.synchronize()
      try journal.seek(toOffset: 0)
    }
    let header = try CopyStamp(log)
    guard header.node == initial.node,
      fresh ? header.modified.bytes == Self.headerSize : header == initial,
      try journal.readChunk(upToCount: identity.count) == identity,
      try CopyStamp(log) == header
    else { throw error }
    progress = header
    createdJournal = header
    try preparation.activate(node, journal: progress)
    activated = true
    try validate()
  }

  private static func bind(_ node: CopyNode, to hash: inout SHA256) {
    hash.update(data: Data("\0\(node.inode)/\(node.birth)/\(node.nanos)".utf8))
  }

  private func validateRoot() throws {
    guard let current = try Self.info(root), Self.owned(current), CopyNode(current) == folder,
      try CopyStamp(at: "progress", in: directory.fileDescriptor) == progress
    else { throw Self.conflict(root.lastPathComponent) }
  }

  func validate() throws {
    try validateRoot()
    guard let info = try Self.info(tree), Self.owned(info), CopyNode(info) == directories[""]
    else { throw Self.conflict(tree.lastPathComponent) }
  }

  func target(_ relative: String) throws -> BatchTarget {
    try validate()
    let name = parent(relative)
    guard let expected = directories[name], !relative.isEmpty,
      try pathParts(relative).joined(separator: "/").utf8.elementsEqual(relative.utf8)
    else { throw Self.conflict(relative) }
    let handle = try Self.child(name, in: directory.fileDescriptor, device: folder.device)
    guard try Self.node(handle) == expected else { throw Self.conflict(relative) }
    return BatchTarget(
      url: tree.appendingPathComponent(relative), directory: handle, node: expected)
  }

  static func receipt(_ index: Int, _ digest: Data, identity: Data) -> Data {
    digest + Data(SHA256.hash(data: identity + Data(String(index).utf8) + digest))
  }

  private func offset(_ index: Int) throws -> UInt64 {
    guard (0..<count).contains(index) else { throw Self.conflict("progress") }
    return UInt64(Self.headerSize + index * Self.recordSize)
  }

  func record(_ index: Int, _ digest: Data) throws {
    guard digest.count == 32 else { throw Failure(L("Leitura incompleta.")) }
    try validate()
    let position = try offset(index)
    // Never overwrite a completed receipt or leave a gap. A torn final
    // record is filled only after its bytes were rechecked at the source.
    guard progress.modified.bytes >= position,
      progress.modified.bytes < position + UInt64(Self.recordSize)
    else { throw Self.conflict("progress") }
    try writeProgress(
      Self.receipt(index, digest, identity: identity), at: position, sync: index % 128 == 127)
  }

  private func writeProgress(_ data: Data, at position: UInt64, sync: Bool) throws {
    try journal.seek(toOffset: position)
    try journal.write(contentsOf: data)
    if sync { try journal.synchronize() }
    let current = try CopyStamp(journal.fileDescriptor)
    guard current.node == progress.node,
      current.modified.bytes == position + UInt64(data.count)
    else {
      throw Self.conflict("progress")
    }
    progress = current
  }

  /// Only the local original exporter uses the first half of an unfinished
  /// receipt to identify its one active file. A short record is never proof
  /// of completion. A full receipt replaces it after exclusive installation.
  func originalStage(_ index: Int, size: Int64) throws -> CopyStage {
    try validate()
    let position = try offset(index)
    let existing = progress.modified.bytes != position
    let url = root.appendingPathComponent("content")
    let stage: CopyStage
    if existing {
      guard progress.modified.bytes == position + 32 else { throw CopyNode.changed }
      let fd = openat(
        rootDescriptor, "content", O_RDWR | O_APPEND | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw CopyNode.changed }
      stage = try CopyStage(
        FileHandle(fileDescriptor: fd, closeOnDealloc: true), at: url, parent: directory)
    } else {
      stage = try CopyStage(exclusive: url, parent: directory)
    }
    let node = stage.stamp.node
    guard node.device == folder.device, stage.stamp.modified.bytes <= size else {
      throw CopyNode.changed
    }
    var hash = SHA256()
    hash.update(data: Data("Mountly-local-stage-1\0".utf8))
    hash.update(data: identity)
    hash.update(data: Data(String(index).utf8))
    Self.bind(node, to: &hash)
    let token = Data(hash.finalize())
    try validate()
    if existing {
      try journal.seek(toOffset: position)
      guard try journal.readChunk(upToCount: token.count) == token else { throw CopyNode.changed }
    } else {
      try writeProgress(token, at: position, sync: true)
    }
    try validate()
    try stage.validate()
    return stage
  }

  func proof(_ index: Int) throws -> Data? {
    try validate()
    let position = try offset(index)
    if progress.modified.bytes < position + UInt64(Self.recordSize) { return nil }
    try journal.seek(toOffset: position)
    guard let bytes = try journal.readChunk(upToCount: Self.recordSize),
      bytes.count == Self.recordSize,
      bytes == Self.receipt(index, bytes.prefix(32), identity: identity)
    else { throw Self.conflict("progress") }
    return bytes.prefix(32)
  }

  /// Only for local original exports. The journal, workspace, stages and
  /// destination directories are all pinned to this device when opened.
  func syncOriginals() throws -> Bool {
    try validate()
    try RecoverySync.submit(rootDescriptor)
    return try RecoverySync.fullSync(journal.fileDescriptor)
  }

  func flush(durable: Bool = false) throws {
    try validate()
    if durable {
      try RecoverySync.commit(journal.fileDescriptor)
    } else {
      try journal.synchronize()
    }
  }

  private func finish() throws {
    try flush()
    guard progress.modified.bytes == Self.headerSize + count * Self.recordSize,
      Set(try CheckedDirectory(root, device: folder.device).verified()) == ["contents", "progress"]
    else { throw Self.conflict(root.lastPathComponent) }
    let fd = directory.fileDescriptor
    for (name, node) in directories where !name.isEmpty {
      try Task.checkCancellation()
      let handle = try Self.child(name, in: fd, device: folder.device)
      guard try Self.node(handle) == node else { throw Self.conflict(name) }
    }
    try validate()
  }

  private func cleanup() {
    // Do not turn a successful publication into a retry. Leave anything
    // unexpected for manual review and never recursively remove the root.
    do {
      try validateRoot()
      guard unlinkat(directory.fileDescriptor, "progress", 0) == 0,
        try Self.info(root).map(CopyNode.init) == folder
      else { return }
      _ = rmdir(root.path)
    } catch { return }
  }

  func retire() throws {
    try finish()
    guard unlinkat(directory.fileDescriptor, "contents", AT_REMOVEDIR) == 0 else {
      throw Self.conflict(tree.lastPathComponent)
    }
    cleanup()
  }

  @discardableResult
  func publish(
    _ destination: URL, selected: LocalCopyFolder? = nil,
    review: () async throws -> Void, ready: () throws -> Bool
  ) async throws -> Bool {
    guard destination.path.utf8.elementsEqual(destinationPath.utf8) else {
      throw Self.conflict(destination.lastPathComponent)
    }
    // Any potentially long journal flush or directory walk must precede
    // the last file check. Only constant-time guards follow that review.
    try finish()
    try await review()
    try validate()
    guard try ready() else { return false }
    try LocalCopyFolder.install(
      "contents", from: directory.fileDescriptor, to: destination, parent: selected,
      failure: Self.conflict(destination.lastPathComponent))
    cleanup()
    return true
  }
}
