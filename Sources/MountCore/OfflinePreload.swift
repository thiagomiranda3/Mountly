import Foundation

package enum ListDownload: Sendable {
  case none, missingOriginals, incoming
}

/// One explicit saved list, once per attach. The bound is on file bodies,
/// excluding the directory listing, headers and transport overhead.
package enum ListPreparation: Equatable, Sendable {
  package static let fileLimit = 128
  package static let byteLimit: Int64 = 64 << 20
  case present
  case prepared(files: Int, bytes: Int64)
  case review, overLimit, lowSpace
  case unchanged, waitingForReview
  case received(files: Int, bytes: Int64)
}

struct OfflinePreload: Sendable {
  struct Item: Sendable {
    let path: String
    let entry: Entry
  }

  private(set) var items: [Item] = []
  private(set) var bytes: Int64 = 0
  private(set) var skip: ListPreparation?

  mutating func requireReview() {
    if skip == nil { skip = .review }
  }

  mutating func include(_ path: String, entry: Entry) {
    guard skip == nil else { return }
    guard entry.versioned, entry.etag.utf8.count > 2, !entry.directory, entry.size > 0 else {
      skip = .review
      return
    }
    guard items.count < ListPreparation.fileLimit, entry.size <= ListPreparation.byteLimit - bytes
    else {
      skip = .overLimit
      return
    }
    items.append(Item(path: path, entry: entry))
    bytes += entry.size
  }

  /// Leave room for block tables, allocation rounding and other work.
  /// Never assume unlimited space when the volume does not report it.
  func decision(available: Int64?) -> ListPreparation? {
    if let skip { return skip }
    guard !items.isEmpty else { return .present }
    guard let available, available >= bytes + (256 << 20) else { return .lowSpace }
    return nil
  }

  struct Staged: Sendable {
    let name: String
    let stamp: CopyStamp
    let blocks: CopyStamp?
    let digest: Data
  }

  /// All networking stays on the already reserved auxiliary connection.
  /// No retry, no partially trusted cache, no load of a whole file into RAM.
  static func stage(
    _ item: Item, in folder: URL,
    receive: (FileHandle) throws -> Data
  ) throws -> Staged {
    let entry = item.entry
    guard !entry.directory, entry.versioned, entry.etag.utf8.count > 2, entry.size > 0,
      entry.size <= ListPreparation.byteLimit
    else { throw CopyNode.changed }
    let partial = try CopyStage(in: folder)
    defer { try? partial.file.close() }
    let expected = try receive(partial.file)
    let received = try CopyStamp(partial.file.fileDescriptor)
    guard received.node == partial.stamp.node, received.modified.bytes == entry.size,
      try CopyStamp(at: partial.url.path) == received
    else { throw CopyNode.changed }
    let url = EditSession.savedFile(folder, item.path)
    try OriginalIntegrity.install(
      partial.url, as: url, size: entry.size, expected: expected)
    let stamp = try CopyStamp(at: url.path)
    guard stamp == (try CopyStamp(partial.file.fileDescriptor)) else { throw CopyNode.changed }
    let blocks =
      entry.size > OriginalIntegrity.blockSize
      ? try CopyStamp(at: url.appendingPathExtension("blocks").path) : nil
    return Staged(name: url.lastPathComponent, stamp: stamp, blocks: blocks, digest: expected)
  }
}

extension OfflinePreload {
  /// Keep partial payloads out of Originals, including across a crash.
  /// A foreground preparation has its own directory and cannot adopt these.
  struct Workspace: Sendable {
    let folder: URL
    private let parent: SelectedDirectory
    private let source: SelectedDirectory
    private let destination: SelectedDirectory

    init(folder: URL, archive: URL, anchor: CopyNode) throws {
      let parent = try SelectedDirectory(folder.deletingLastPathComponent(), owned: true)
      try parent.requireParent(of: archive)
      guard parent.node == anchor else { throw CopyNode.changed }
      self.folder = folder
      self.parent = parent
      destination = try SelectedDirectory(archive, owned: true)
      try destination.validate()
      guard destination.node.device == anchor.device,
        mkdirat(parent.handle.fileDescriptor, folder.lastPathComponent, 0o700) == 0
      else { throw CopyNode.changed }
      source = try SelectedDirectory(folder, owned: true)
      try source.validate()
      try ListStaging.mark(source, parent: parent)
    }

    func validate() throws {
      try source.validate()
      try destination.validate()
    }

    func discard(_ completed: [Staged] = [], manifest: CopyStamp? = nil) {
      do {
        try ListStaging.discard(
          folder, parent: parent, source: source, completed: completed, manifest: manifest)
      } catch {
        // Never let a later startup adopt a file we could not identify now.
        if (try? source.validate()) != nil { try? ListStaging.disarm(source) }
      }
    }

    /// Only move files checked on this pass. Even an orphaned block table
    /// is a reason to leave the old archive intact and ask for review.
    func publish(_ staged: [Staged], checkpoint: () throws -> Void) throws {
      try validate()
      let src = source.handle.fileDescriptor
      let dst = destination.handle.fileDescriptor
      func requireFree(_ name: String, _ stamp: CopyStamp) throws {
        try destination.requireFree(name)
        guard try CopyStamp(at: name, in: src) == stamp else { throw CopyNode.changed }
      }
      func move(_ name: String, _ stamp: CopyStamp) throws {
        guard try CopyStamp(at: name, in: src) == stamp,
          renameatx_np(src, name, dst, name, UInt32(RENAME_EXCL)) == 0
        else { throw CopyNode.changed }
      }
      for file in staged {
        try checkpoint()
        try requireFree(file.name, file.stamp)
        if let blocks = file.blocks { try requireFree(file.name + ".blocks", blocks) }
      }
      for file in staged {
        try checkpoint()
        if let blocks = file.blocks { try move(file.name + ".blocks", blocks) }
        try move(file.name, file.stamp)
      }
      try validate()
    }
  }

  /// The second listing may arrive in another order. Match remote
  /// spellings byte for byte even when Swift strings compare equal.
  func requireSameChanges(_ current: Self?) throws {
    guard let current, skip == nil, current.skip == nil,
      bytes == current.bytes, items.count == current.items.count
    else { throw CopyNode.changed }
    var wanted = [String: Item](minimumCapacity: items.count)
    for item in items {
      guard wanted.updateValue(item, forKey: item.path) == nil else { throw CopyNode.changed }
    }
    for item in current.items {
      try Task.checkCancellation()
      guard let old = wanted.removeValue(forKey: item.path),
        old.path.utf8.elementsEqual(item.path.utf8), old.entry == item.entry
      else { throw CopyNode.changed }
    }
  }

  /// A changed size, spelling, timestamp or ETag after the last GET
  /// invalidates the batch. List only parents of missing originals.
  @concurrent func verify(list: @Sendable (String) async throws -> [Entry]) async throws {
    for (directory, batch) in Dictionary(grouping: items, by: { parent($0.path) }) {
      try Task.checkCancellation()
      let rows = try await list(directory)
      try ExFAT.validate(rows, in: directory)
      try OfflineVersionReport.requireSameFiles(
        batch.map(\.entry), rows, wanted: Set(batch.map(\.path)))
    }
  }
}
