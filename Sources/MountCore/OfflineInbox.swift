import Foundation

/// An immutable, explicitly requested set of incoming versions. It is
/// never a source for an edit, a receipt, a cache hit or a Finder read.
package struct OfflineInbox: Identifiable, Sendable {
  static let name = "Incoming.noindex"
  static let index = "received.plist"
  private static let maxIndex = 2 << 20
  static let capacity = ListPreparation.byteLimit / 2

  struct Member: Codable, Sendable {
    let path: String
    let entry: Entry
    let digest: Data
  }
  struct Record: Codable, Sendable {
    let version: Int
    let profile: UUID
    let target: String
    let id: UUID
    let received: Date
    let label: String
    let selection: OfflineSelectionReference
    let bytes: Int64
    let files: [Member]

    func plan(at destination: URL) throws -> FolderSnapshot {
      guard version == 1, selection.isValid, validComponent(label), label.count <= 80,
        (1...ListPreparation.fileLimit).contains(files.count),
        (1...OfflineInbox.capacity).contains(bytes), received.timeIntervalSince1970.isFinite
      else { throw CopyNode.changed }
      var builder = try OriginalPlanBuilder(destination)
      var previous: String?
      for file in files {
        let entry = file.entry
        guard !entry.directory, entry.size > 0, entry.size <= bytes, entry.versioned,
          entry.etag.utf8.count > 2, entry.etag.utf8.count <= 4096, file.digest.count == 32,
          previous?.utf8.lexicographicallyPrecedes(file.path.utf8) ?? true
        else { throw CopyNode.changed }
        try builder.include(file.path, entry) { _ in }
        previous = file.path
      }
      return try builder.finish(
        source: "Mountly-incoming-1/" + profile.uuidString + "/" + id.uuidString,
        count: files.count,
        bytes: bytes)
    }
  }

  let folder: URL
  private let parent: CopyNode
  private let root: CopyNode
  private let manifest: CopyStamp
  private let seal: Data
  private let record: Record
  package var id: UUID { record.id }
  package var profile: UUID { record.profile }
  package var label: String { record.label }
  package var received: Date { record.received }
  package var count: Int { record.files.count }
  package var bytes: Int64 { record.bytes }
  package var paths: [String] { record.files.map(\.path) }

  static func occupied(in directory: URL, anchor: CopyNode) throws -> Bool {
    let parent = try checked(directory, expecting: anchor)
    var info = stat()
    if fstatat(parent.handle.fileDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
    guard errno == ENOENT else { throw CopyNode.changed }
    return false
  }

  private static func checked(_ path: URL, expecting expected: CopyNode? = nil) throws
    -> SelectedDirectory
  {
    let dir = try SelectedDirectory(path, owned: true)
    guard expected == nil || expected == dir.node else { throw CopyNode.changed }
    try dir.validate()
    return dir
  }

  private static func memberNames(_ record: Record) -> Set<String> {
    var names: Set<String> = [index]
    for file in record.files {
      let name = EditSession.savedName(file.path)
      names.insert(name)
      if file.entry.size > OriginalIntegrity.blockSize { names.insert(name + ".blocks") }
    }
    return names
  }

  /// Run serialization and durable sync off the edit-session actor. The
  /// seal binds the *final* directory name while the descriptor still
  /// points to private staging. No manifest ever references a partial.
  static func prepare(
    in workspace: OfflinePreload.Workspace, profile: Profile, anchor: CopyNode,
    item: SavedOfflineSelection, plan: OfflinePreload, files: [OfflinePreload.Staged]
  ) throws -> Pending {
    guard profile.kind.web, plan.skip == nil, plan.items.count == files.count else {
      throw CopyNode.changed
    }
    try workspace.validate()
    let directory = workspace.folder.deletingLastPathComponent()
    let parent = try checked(directory, expecting: anchor)
    try parent.requireFree(name)
    let source = try checked(workspace.folder)
    let fd = source.handle.fileDescriptor
    let entries = try zip(plan.items, files).map { request, staged -> Member in
      try Task.checkCancellation()
      guard staged.name == EditSession.savedName(request.path),
        try CopyStamp(at: staged.name, in: fd) == staged.stamp,
        staged.stamp.modified.bytes == request.entry.size,
        (request.entry.size > OriginalIntegrity.blockSize) == (staged.blocks != nil)
      else { throw CopyNode.changed }
      if let table = staged.blocks {
        guard try CopyStamp(at: staged.name + ".blocks", in: fd) == table else {
          throw CopyNode.changed
        }
      }
      return Member(path: request.path, entry: request.entry, digest: staged.digest)
    }.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    let record = Record(
      version: 1, profile: profile.id, target: EditSession.diskTarget(profile),
      id: UUID(), received: Date(), label: item.name, selection: item.reference,
      bytes: plan.bytes, files: entries)
    _ = try record.plan(at: URL(filePath: "/Incoming"))
    let finalIndex = directory.appending(path: name).appending(path: index)
    try DiskState.create(
      record, at: finalIndex, relativeTo: fd, maximumBytes: maxIndex,
      validate: workspace.validate)
    let loaded = try DiskState.read(
      Record.self, from: finalIndex, maximumBytes: maxIndex,
      relativeTo: fd, allowLegacy: { _ in false })
    guard loaded.id == record.id,
      try members(workspace.folder, device: anchor.device) == memberNames(record)
    else { throw CopyNode.changed }
    return Pending(
      parent: parent, workspace: workspace, source: source,
      manifest: try CopyStamp(at: index, in: fd), files: files, names: memberNames(record))
  }

  private static func members(_ folder: URL, device: dev_t) throws -> Set<String> {
    try Set(
      CheckedDirectory(folder, device: device, maxEntries: 1 + 2 * ListPreparation.fileLimit)
        .verified())
  }

  struct Pending: Sendable {
    let parent: SelectedDirectory
    let workspace: OfflinePreload.Workspace
    let source: SelectedDirectory
    let manifest: CopyStamp
    let files: [OfflinePreload.Staged]
    let names: Set<String>

    func publish(checkpoint: () throws -> Void) throws {
      try parent.requireParent(of: workspace.folder)
      try workspace.validate()
      try source.validate()
      let dir = parent.handle.fileDescriptor
      let fd = source.handle.fileDescriptor
      for file in files {
        try checkpoint()
        guard try CopyStamp(at: file.name, in: fd) == file.stamp else { throw CopyNode.changed }
        if let table = file.blocks {
          guard try CopyStamp(at: file.name + ".blocks", in: fd) == table else {
            throw CopyNode.changed
          }
        }
      }
      try checkpoint()
      let from = workspace.folder.lastPathComponent
      var state = stat()
      guard try OfflineInbox.members(workspace.folder, device: parent.node.device) == names,
        try CopyStamp(at: OfflineInbox.index, in: fd) == manifest,
        fstatat(dir, from, &state, AT_SYMLINK_NOFOLLOW) == 0, CopyNode(state) == source.node
      else { throw CopyNode.changed }
      try parent.requireFree(OfflineInbox.name)
      try ListStaging.disarm(source)
      guard renameatx_np(dir, from, dir, OfflineInbox.name, UInt32(RENAME_EXCL)) == 0,
        fstatat(dir, OfflineInbox.name, &state, AT_SYMLINK_NOFOLLOW) == 0,
        CopyNode(state) == source.node
      else { throw CopyNode.changed }
      try RecoverySync.commit(dir)
    }
  }
}

extension OfflineInbox {
  package func matches(_ current: Profile) -> Bool {
    current.id == profile && EditSession.diskTarget(current) == record.target
  }

  package static func read(_ current: Profile) async throws -> Self? {
    try await read(current, in: EditSession.root)
  }

  static func read(_ current: Profile, in base: URL) async throws -> Self? {
    let disk = base.appendingPathComponent(current.id.uuidString, isDirectory: true)
    return try await RecoveryIO.read(for: current.id) {
      let parent = try checked(disk)
      guard try occupied(in: disk, anchor: parent.node) else { return nil }
      let folder = disk.appending(path: name)
      let received = try checked(folder)
      let fd = received.handle.fileDescriptor
      let stamp = try CopyStamp(at: index, in: fd)
      let loaded = try DiskState.readWithSeal(
        Record.self, from: folder.appending(path: index), maximumBytes: maxIndex, relativeTo: fd,
        allowLegacy: { _ in false })
      guard let seal = loaded.seal, received.node.device == parent.node.device,
        stamp.node.device == received.node.device, try CopyStamp(at: index, in: fd) == stamp
      else { throw CopyNode.changed }
      let batch = Self(
        folder: folder, parent: parent.node, root: received.node,
        manifest: stamp, seal: seal, record: loaded.value)
      guard batch.matches(current) else { throw CopyNode.changed }
      _ = try batch.record.plan(at: URL(filePath: "/Incoming"))
      try received.validate()
      try parent.validate()
      return batch
    }
  }

  /// Acquire a new nonblocking lease on each attempt. A paused export
  /// retains no descriptor and can never switch to a later batch.
  private struct Access: Sendable {
    let directory: SelectedDirectory
    let file: FileHandle
    let stamps: [CopyStamp]
    let tables: [CopyStamp?]
  }

  private func open(exclusive: Bool) throws -> Access {
    try Task.checkCancellation()
    _ = try Self.checked(folder.deletingLastPathComponent(), expecting: parent)
    let directory = try Self.checked(folder, expecting: root)
    let fd = directory.handle.fileDescriptor
    let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (exclusive ? O_EXLOCK : O_SHLOCK)
    let raw = openat(fd, Self.index, flags)
    guard raw >= 0 else { throw CopyNode.changed }
    let handle = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
    guard try CopyStamp(raw) == manifest else { throw CopyNode.changed }
    let current = try DiskState.readWithSeal(
      Record.self, from: folder.appending(path: Self.index),
      maximumBytes: Self.maxIndex, relativeTo: fd, allowLegacy: { _ in false })
    guard current.seal == seal else { throw CopyNode.changed }
    var stamps = [CopyStamp]()
    var tables = [CopyStamp?]()
    for member in record.files {
      try Task.checkCancellation()
      let name = EditSession.savedName(member.path)
      let stamp = try CopyStamp(at: name, in: fd)
      guard stamp.modified.bytes == member.entry.size, stamp.node.device == root.device else {
        throw CopyNode.changed
      }
      stamps.append(stamp)
      tables.append(
        member.entry.size > OriginalIntegrity.blockSize
          ? try CopyStamp(at: name + ".blocks", in: fd) : nil)
    }
    let access = Access(directory: directory, file: handle, stamps: stamps, tables: tables)
    try validate(access)
    return access
  }

  private func validate(_ access: Access, contents: Bool = false) throws {
    try Task.checkCancellation()
    _ = try Self.checked(folder.deletingLastPathComponent(), expecting: parent)
    _ = try Self.checked(folder, expecting: root)
    try access.directory.validate()
    let fd = access.directory.handle.fileDescriptor
    guard try CopyStamp(access.file.fileDescriptor) == manifest,
      try CopyStamp(at: Self.index, in: fd) == manifest
    else { throw CopyNode.changed }
    if contents {
      for (i, member) in record.files.enumerated() {
        try Task.checkCancellation()
        let name = EditSession.savedName(member.path)
        guard try CopyStamp(at: name, in: fd) == access.stamps[i] else { throw CopyNode.changed }
        if let table = access.tables[i] {
          guard try CopyStamp(at: name + ".blocks", in: fd) == table else { throw CopyNode.changed }
        }
      }
    }
  }

  package func save(
    to destination: URL, in parent: LocalCopyFolder, control: DownloadControl,
    progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    try await OriginalFolderTransfer.save(
      for: profile, to: destination, in: parent, control: control, progress: progress
    ) {
      try parent.requireParent(of: destination)
      try parent.requireOutside(folder.deletingLastPathComponent().deletingLastPathComponent())
      let access = try open(exclusive: false)
      let plan = try record.plan(at: destination)
      return OriginalFolderTransfer(
        archive: folder, plan: plan,
        check: {
          try parent.requireParent(of: destination)
          try validate(access)
        },
        review: { try validate(access, contents: true) },
        expected: { index, path in
          guard index < record.files.count, path.utf8.elementsEqual(record.files[index].path.utf8)
          else { throw CopyNode.changed }
          return access.stamps[index]
        }, expectedDigest: { record.files[$0].digest })
    }
  }
}

extension OfflineInbox {
  /// Only after an explicit confirmation. No recursive deletion, even
  /// on a failed transfer. Do not move an altered or unrecognized item.
  package func trash() async throws {
    try await retire { folder in
      try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
    }
  }

  func retire(moving: @escaping @Sendable (URL) throws -> Void) async throws {
    try await RecoveryIO.perform(for: profile) {
      let access = try open(exclusive: true)
      let fd = access.directory.handle.fileDescriptor
      for (i, file) in record.files.enumerated() {
        let url = EditSession.savedFile(folder, file.path)
        var info = stat()
        guard fstatat(fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
          try CopyStamp(info) == access.stamps[i],
          try OriginalIntegrity.verifiedBytes(
            url, in: fd, observed: info,
            consume: { _ in
              try Task.checkCancellation()
            }) == file.digest
        else { throw CopyNode.changed }
      }
      guard try Self.members(folder, device: root.device) == Self.memberNames(record)
      else { throw CopyNode.changed }
      try validate(access, contents: true)
      try withExtendedLifetime(access) {
        try Task.checkCancellation()
        try moving(folder)
      }
    }
  }
}
