import Foundation

extension S3BatchRecord {
  /// Use exactly the same fields as the writer, independent of the profile's
  /// display name, revision or read-only switch. Never store account secrets.
  package struct Destination: Equatable, Sendable {
    private let key: String

    package init?(_ profile: Profile) {
      guard profile.kind == .s3 else { return nil }
      key = profile.recoveryTarget("")
    }
  }

  /// An archive entry identifies a local directory, not a remote target.
  /// Several historical destinations can share one connection UUID.
  package struct ArchiveFolder: Identifiable, Sendable {
    package let id: UUID
    package let updated: Date
    fileprivate let url: URL
    fileprivate let node: CopyNode
    fileprivate let rootNode: CopyNode

    private func validate() throws {
      try Task.checkCancellation()
      guard let base = try Journal.checkedDirectory(at: url.deletingLastPathComponent().path),
        CopyNode(base) == rootNode, let current = try Journal.checkedDirectory(at: url.path),
        CopyNode(current) == node
      else { throw damaged }
    }

    @concurrent package func history(index: Int = 0) async throws -> HistoryPage {
      try validate()
      let page = try await S3BatchRecord.history(
        id, index: index, base: url.deletingLastPathComponent())
      try validate()
      return page
    }

    @concurrent package func locate(_ item: Summary? = nil) async throws -> URL {
      try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
        try validate()
        guard let item else { return url }
        guard item.recognized, let info = try FolderCopy.info(item.id.deletingLastPathComponent()),
          CopyNode(info) == node
        else { throw damaged }
        let child = url.appendingPathComponent(item.id.lastPathComponent, isDirectory: true)
        guard let state = try Journal.checkedDirectory(at: child.path), CopyNode(state) == item.node
        else { throw damaged }
        try validate()
        return child
      }
    }
  }

  package struct Archive: Sendable {
    package let folders: [ArchiveFolder]
    package let unidentified: Bool
    fileprivate let root: URL
    fileprivate let node: CopyNode?

    @concurrent package func locate() async throws -> URL {
      try Task.checkCancellation()
      guard let node, let actual = try Journal.checkedDirectory(at: root.path),
        CopyNode(actual) == node
      else { throw damaged }
      return root
    }
  }

  /// Called only when the user opens local data settings. Inspect at most
  /// the first candidate per profile, without opening receipts or pages.
  @concurrent package static func archive(base: URL = root) async throws -> Archive {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      guard let original = try Journal.checkedDirectory(at: base.path) else {
        return Archive(folders: [], unidentified: false, root: base, node: nil)
      }
      let rootNode = CopyNode(original)
      var folders = [ArchiveFolder]()
      var unidentified = false
      try CheckedDirectory.details(base, initial: original) { name, info in
        try Task.checkCancellation()
        if name == ".DS_Store", info.st_mode & S_IFMT == S_IFREG { return }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
          let id = UUID(uuidString: name), id.uuidString == name
        else {
          unidentified = true
          return
        }
        let url = base.appendingPathComponent(name, isDirectory: true)
        do {
          guard
            try CheckedDirectory.contains(
              url, initial: info,
              matching: {
                Journal.pendingItem($0, in: url)
              })
          else { return }
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          unidentified = true
          return
        }
        let modified = info.st_mtimespec
        let updated = Date(
          timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
        folders.append(
          .init(id: id, updated: updated, url: url, node: CopyNode(info), rootNode: rootNode))
      }
      try Task.checkCancellation()
      folders.sort {
        $0.updated == $1.updated ? $0.id.uuidString < $1.id.uuidString : $0.updated > $1.updated
      }
      try Task.checkCancellation()
      return Archive(folders: folders, unidentified: unidentified, root: base, node: rootNode)
    }
  }
}
