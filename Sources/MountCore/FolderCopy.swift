import CryptoKit
import Foundation

/// Only names from a fresh, complete listing are used as paths. An old
/// checkpoint supplies evidence for that listing, never instructions to copy.
struct FolderSnapshot {
  struct File {
    let relative: String
    let entry: Entry
  }
  var files = [File]()
  var directories = [""]
  var bytes: Int64 = 0
  var identity = Data()

  static func capture(
    _ storage: Storage, source: String, destination: URL,
    control: DownloadControl, selection: [String: Bool]? = nil
  ) async throws -> Self {
    // A restricted snapshot must never fall back to the entire parent.
    // Validate the selected types too: a file replaced by a directory could
    // otherwise cause an unexpected recursive download.
    if let selection {
      guard !selection.isEmpty, selection.keys.allSatisfy(validComponent) else {
        throw FolderCopy.conflict(source)
      }
    }
    storage.refresh()
    guard !source.isEmpty || selection != nil,
      try pathParts(source).joined(separator: "/") == source,
      try await storage.stat(source).directory
    else { throw Failure(L("Pasta inexistente."), 404) }
    var plan = Self()
    var hash = SHA256()
    func bind(_ value: String) {
      hash.update(data: Data(value.utf8))
      hash.update(data: Data([0]))
    }
    bind(selection == nil ? "Mountly-folder-1" : "Mountly-selection-1")
    bind(storage.profile.recoveryTarget(source))
    bind(destination.standardizedFileURL.path)
    var cursor = 0
    while cursor < plan.directories.count {
      try await control.checkpoint()
      let folder = plan.directories[cursor]
      cursor += 1
      let remote = folder.isEmpty ? source : source.appendingRemote(folder)
      let items: [Entry]
      if folder.isEmpty, let selection, storage.profile.usesLargeCatalog {
        // Never re-list a million siblings for a small Finder selection.
        // Reconfirm the selected objects and prefixes directly. Descendants
        // still need a complete, fresh listing for the folder manifest.
        guard selection.count <= 200_000 else { throw FolderCopy.conflict(source) }
        var picked = [Entry]()
        for (name, directory) in selection {
          try await control.checkpoint()
          let item = try await storage.stat(remote.appendingRemote(name))
          guard item.name == name, item.directory == directory else {
            throw FolderCopy.conflict(source)
          }
          picked.append(item)
        }
        items = picked
      } else {
        let listed = try await storage.list(remote)
        if folder.isEmpty, let selection {
          items = listed.filter { selection[$0.name] == $0.directory }
          guard items.count == selection.count else { throw FolderCopy.conflict(source) }
        } else {
          items = listed
        }
      }
      guard items.count + plan.files.count + plan.directories.count <= 200_001 else {
        throw Failure(L("Escolha uma subpasta ou use o modo de rede."))
      }
      var names = Set<String>()
      for item in items.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
        let path = folder.appendingRemote(item.name)
        guard validComponent(item.name), item.size >= 0,
          names.insert(item.name.folding(options: .caseInsensitive, locale: nil)).inserted,
          destination.path.utf8.count + path.utf8.count < 900
        else {
          throw FolderCopy.conflict(path)
        }
        _ = try pathParts(source.appendingRemote(path))
        bind(path)
        bind(item.directory ? "D" : "F")
        if item.directory {
          plan.directories.append(path)
        } else {
          guard item.size <= Int64.max - plan.bytes else {
            throw Failure(L("Espaço insuficiente no Mac."), 507)
          }
          bind(String(item.size))
          bind(item.etag)
          if !item.versioned {
            bind(String(item.modified.timeIntervalSinceReferenceDate.bitPattern))
          }
          plan.bytes += item.size
          plan.files.append(File(relative: path, entry: item))
        }
      }
    }
    plan.identity = Data(hash.finalize())
    return plan
  }
}

/// All data stays private until the final exclusive directory rename.
/// Fixed-length records allow a torn receipt to be checked against the
/// server without trusting a decoded filename or overwriting a local file.
final class FolderCopy {
  let root: URL, tree: URL
  private let directory: FileHandle, journal: FileHandle
  private let identity: Data
  private let recordSize = 64
  private let treeInode: ino_t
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
  init(_ destination: URL, plan: FolderSnapshot) throws {
    guard destination.isFileURL, try Self.info(destination) == nil else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    identity = plan.identity
    root = Self.staging(destination)
    tree = root.appendingPathComponent("contents", isDirectory: true)
    let error = Self.conflict(destination.lastPathComponent)
    let fresh = mkdir(root.path, 0o700) == 0
    guard fresh || errno == EEXIST else { throw error }
    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw error }
    directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var attributes = stat()
    guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &attributes) == 0,
      attributes.st_uid == geteuid(), attributes.st_mode & 0o077 == 0
    else { throw error }
    let log = openat(
      fd, "progress", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (fresh ? O_CREAT | O_EXCL : 0),
      0o600)
    guard log >= 0 else { throw error }
    journal = FileHandle(fileDescriptor: log, closeOnDealloc: true)
    guard fstat(log, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
      attributes.st_nlink == 1, attributes.st_uid == geteuid(),
      attributes.st_size <= identity.count + plan.files.count * recordSize
    else { throw error }
    if fresh {
      try journal.write(contentsOf: identity)
      try journal.synchronize()
    } else {
      guard try journal.read(upToCount: identity.count) == identity,
        try Self.info(tree) != nil
      else { throw error }
    }
    for name in plan.directories {
      let url = name.isEmpty ? tree : tree.appendingPathComponent(name, isDirectory: true)
      if let existing = try Self.info(url) {
        guard existing.st_mode & S_IFMT == S_IFDIR, existing.st_uid == geteuid(),
          existing.st_mode & 0o077 == 0
        else { throw Self.conflict(name) }
      } else if mkdir(url.path, 0o700) != 0 {
        throw Self.conflict(name)
      }
    }
    guard let info = try Self.info(tree), info.st_mode & S_IFMT == S_IFDIR else { throw error }
    treeInode = info.st_ino
  }
  private func receipt(_ index: Int, _ digest: Data) -> Data {
    digest + Data(SHA256.hash(data: identity + Data(String(index).utf8) + digest))
  }
  func record(_ index: Int, _ digest: Data) throws {
    guard digest.count == 32 else { throw Failure(L("Leitura incompleta.")) }
    try journal.seek(toOffset: UInt64(identity.count + index * recordSize))
    try journal.write(contentsOf: receipt(index, digest))
    if index % 128 == 127 { try journal.synchronize() }
  }
  func proof(_ index: Int) throws -> Data? {
    try journal.seek(toOffset: UInt64(identity.count + index * recordSize))
    guard let bytes = try journal.read(upToCount: recordSize), bytes.count == recordSize,
      bytes == receipt(index, bytes.prefix(32))
    else { return nil }
    return bytes.prefix(32)
  }
  func flush() throws { try journal.synchronize() }
  func retire() throws {
    try flush()
    guard rmdir(tree.path) == 0 else { throw Self.conflict(tree.lastPathComponent) }
    unlinkat(directory.fileDescriptor, "progress", 0)
    rmdir(root.path)
  }
  func publish(_ destination: URL) throws {
    try journal.synchronize()
    var location = stat()
    var file = stat()
    let fd = directory.fileDescriptor
    guard fstat(fd, &location) == 0, fstat(journal.fileDescriptor, &file) == 0,
      let current = try Self.info(root), current.st_dev == location.st_dev,
      current.st_ino == location.st_ino, let contents = try Self.info(tree),
      contents.st_ino == treeInode, contents.st_dev == location.st_dev,
      let receipt = try Self.info(root.appendingPathComponent("progress")),
      receipt.st_ino == file.st_ino, receipt.st_dev == file.st_dev,
      renameatx_np(fd, "contents", AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0
    else {
      throw Self.conflict(destination.lastPathComponent)
    }
    unlinkat(directory.fileDescriptor, "progress", 0)
    rmdir(root.path)
  }
}

extension Storage {
  @concurrent package func downloadFolder(
    _ source: String, to destination: URL, control: DownloadControl,
    selection: [String: Bool]? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let session = sessionGeneration
    guard destination.isFileURL, try FolderCopy.info(destination) == nil else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    let plan = try await FolderSnapshot.capture(
      self, source: source, destination: destination, control: control, selection: selection)
    try checkReadSession(session)
    let batch = try FolderCopy(destination, plan: plan)
    var done: Int64 = 0
    let total = plan.bytes
    await progress(done, total)
    for (index, file) in plan.files.enumerated() {
      try await control.checkpoint()
      try checkReadSession(session)
      let target = batch.tree.appendingPathComponent(file.relative)
      let remotePath = source.appendingRemote(file.relative)
      let proof = try batch.proof(index)
      if let local = try FolderCopy.info(target) {
        guard local.st_mode & S_IFMT == S_IFREG, local.st_nlink == 1,
          local.st_size == file.entry.size
        else {
          throw FolderCopy.conflict(file.relative)
        }
        let digest = try fileDigest(target)
        if let proof {
          guard proof == digest else { throw FolderCopy.conflict(file.relative) }
        } else {
          // The app may have exited between the exclusive rename and receipt.
          guard try await Data(verifyUpload(remotePath, entry: file.entry)) == digest else {
            throw FolderCopy.conflict(file.relative)
          }
          try batch.record(index, digest)
        }
      } else {
        guard proof == nil else { throw FolderCopy.conflict(file.relative) }
        let offset = done
        let work = batch.root.appendingPathComponent("transfer-\(index)")
        guard
          let digest = try await download(
            remotePath, to: target, control: control,
            batchEntry: file.entry, verifiedCopy: true, captureOriginalHash: true, workspace: work,
            progress: { value, size in
              if value > 0 && value < size { await progress(offset + value, total) }
            })
        else { throw FolderCopy.conflict(file.relative) }
        try batch.record(index, digest)
      }
      done += file.entry.size
      await progress(done, total)
    }
    // Revalidate weak versions by content, not only size and timestamp.
    for (index, file) in plan.files.enumerated()
    where !file.entry.versioned && profile.kind != .demo {
      try await control.checkpoint()
      try checkReadSession(session)
      let remote = try await Data(
        verifyUpload(source.appendingRemote(file.relative), entry: file.entry))
      guard try batch.proof(index) == remote else { throw FolderCopy.conflict(file.relative) }
    }
    let latest = try await FolderSnapshot.capture(
      self, source: source, destination: destination, control: control, selection: selection)
    guard latest.identity == plan.identity else { throw FolderCopy.conflict(source) }
    var remaining = plan.files.count + plan.directories.count - 1
    for name in plan.directories {
      try await control.checkpoint()
      let dir = name.isEmpty ? batch.tree : batch.tree.appendingPathComponent(name)
      guard try FolderCopy.info(dir).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true else {
        throw FolderCopy.conflict(name)
      }
      remaining -= try FileManager.default.contentsOfDirectory(atPath: dir.path).count
    }
    guard remaining == 0 else { throw FolderCopy.conflict(source) }
    for (index, file) in plan.files.enumerated() {
      try await control.checkpoint()
      let target = batch.tree.appendingPathComponent(file.relative)
      guard let local = try FolderCopy.info(target), local.st_mode & S_IFMT == S_IFREG,
        local.st_nlink == 1, local.st_size == file.entry.size,
        try batch.proof(index) == fileDigest(target)
      else { throw FolderCopy.conflict(file.relative) }
    }
    try await control.checkpoint()
    try checkReadSession(session)
    try batch.publish(destination)
  }
}
