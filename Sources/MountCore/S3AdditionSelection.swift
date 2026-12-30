import Foundation

extension TransferPreview {
  package var offersS3Upload: Bool {
    guard case .local = source, case .remote(let storage, _) = destination,
      storage.profile.kind == .s3, storage.profile.canWrite, !storage.profile.usesLocalDisk
    else { return false }
    return creations > 0
  }

  /// Preserve every pre-existing prefix byte for byte. Only new
  /// components use the spelling Storage.canonical uses for new keys.
  @concurrent package func selectS3Additions(
    _ matching: [Int]? = nil, includingDotFiles: Bool = false
  ) async throws -> S3AdditionSelection {
    guard offersS3Upload, case .local(let url) = source,
      case .remote(let storage, let prefix) = destination
    else { throw Failure(L("Operação indisponível.")) }
    let requested = try creationIndices(matching)
    var hidden = Set<Int>()
    for index in requested {
      try Task.checkCancellation()
      if items[index].id.remoteParts.contains(where: { $0.hasPrefix(".") }) {
        hidden.insert(index)
      }
    }
    let indices: [Int]
    if includingDotFiles || hidden.isEmpty {
      indices = requested
    } else if let matching {
      // A filter matching only a hidden descendant must not publish its
      // visible ancestors as empty markers without an explicit selection.
      let visible = matching.filter {
        items.indices.contains($0) && items[$0].action == .create && !hidden.contains($0)
      }
      indices = visible.isEmpty ? [] : try creationIndices(visible)
    } else {
      indices = requested.filter { !hidden.contains($0) }
    }
    var new = [String: String]()
    var parents = Set<String>()
    var added = [S3AdditionSelection.Item]()
    var files = 0
    var bytes: Int64 = 0
    for index in indices {
      try Task.checkCancellation()
      let item = items[index]
      guard let entry = item.source else { throw FolderComparison.changed }
      let parent = item.id.remoteParent
      let base = new[parent] ?? (parent.isEmpty ? prefix : prefix.appendingRemote(parent))
      let key = base.appendingRemote(entry.name.precomposedStringWithCanonicalMapping)
      let object = try storage.profile.path(key)
      guard object.utf8.count + (entry.directory ? 1 : 0) <= 1024 else {
        throw Failure(L("Caminho muito longo."), 400)
      }
      if entry.directory {
        new[item.id] = key
      } else {
        files += 1
        bytes += entry.size
      }
      parents.insert(base)
      added.append(.init(index: index, key: key, directory: entry.directory, size: entry.size))
    }
    var empty = Set<String>()
    for path in new.values where !parents.contains(path) { empty.insert(path) }
    return S3AdditionSelection(
      plan: self, local: url, storage: storage, prefix: prefix, items: added, files: files,
      bytes: bytes, dotFiles: hidden.count, empty: empty)
  }
}

package struct S3AdditionSelection: Sendable {
  package struct Item: Sendable, Identifiable {
    let index: Int
    package let key: String
    package let directory: Bool
    package let size: Int64
    package var id: Int { index }
  }

  let plan: TransferPreview
  package let local: URL
  package let storage: Storage
  package let prefix: String
  package let items: [Item]
  package let files: Int
  package let bytes: Int64
  package let dotFiles: Int
  let empty: Set<String>
  package var folders: Int { items.count - files }
  package var markers: Int { empty.count }

  package func paths(_ page: Range<Int>) -> [String] {
    let profile = storage.profile
    return items[page.clamped(to: items.indices)].map { item in
      let name = profile.root.remoteParts.joined(separator: "/").appendingRemote(item.key)
      return name + (item.directory ? "/" : "")
    }
  }

  func original(_ item: Item) throws -> URL {
    try plan.checkSessions()
    let row = plan.items[item.index]
    let parent = row.id.remoteParent
    let dir = parent.isEmpty ? local : local.appendingPathComponent(parent, isDirectory: true)
    let url = local.appendingPathComponent(row.id, isDirectory: item.directory)
    guard let node = plan.roots[parent], let root = plan.roots[""],
      let entry = row.source, node.device == root.device,
      try FolderCopy.info(dir).map(CopyNode.init) == node,
      try FolderCopy.info(local).map(CopyNode.init) == root,
      let info = try FolderCopy.info(url), info.st_dev == root.device,
      ComparisonFolder.localEntry(url.lastPathComponent, info).matchesExactly(entry)
    else { throw FolderComparison.changed }
    return url
  }

  func checkVolume() throws {
    var volume = statfs()
    guard statfs(local.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
      let root = plan.roots[""], try FolderCopy.info(local).map(CopyNode.init) == root
    else { throw Failure(L("Escolha uma pasta local para o envio."), 412) }
  }

  /// Trusted local names and the reviewed SHA-256 are checked separately
  /// from the unlinked upload snapshot. Preparation performs no remote write.
  @concurrent package func prepare(
    progress: (@Sendable (S3ReviewProgress) -> Void)? = nil
  ) async throws -> ReviewedS3Additions {
    guard !items.isEmpty else { throw Failure(L("Nenhum item novo selecionado."), 400) }
    try checkVolume()
    try await plan.revalidate()
    try await storage.validateS3Base(prefix, session: plan.destinationGeneration)
    var digests = [Int: Data]()
    var hashed: Int64 = 0
    for item in items {
      let url = try original(item)
      guard !item.directory, let entry = plan.items[item.index].source else { continue }
      let step = S3ReviewProgress.Item(
        number: digests.count + 1, count: files, prior: hashed,
        name: item.key.remoteName ?? item.key)
      let reporter = step.reporter(progress)
      digests[item.index] = try fileDigest(
        url, noLinks: true, feedback: reporter?.step(.checkingSource)
      ) { info in
        ComparisonFolder.localEntry(entry.name, info).matchesExactly(entry)
      }
      hashed += entry.size
    }
    guard digests.count == files, hashed == bytes else { throw FolderComparison.changed }
    progress?(.checkingBatch)
    try await plan.revalidate()
    return ReviewedS3Additions(selection: self, digests: digests)
  }

  /// Once uploaded, a new NFC key may compare as a spelling conflict
  /// against an NFD name. Recheck the source without traversing through
  /// the destination or following a substituted directory.
  func verifyLocal() async throws {
    try plan.checkSessions()
    try checkVolume()
    var expected = [String: Entry]()
    for item in plan.items {
      if let entry = item.source { expected[item.id] = entry }
    }
    for (name, node) in plan.roots {
      try Task.checkCancellation()
      let dir = name.isEmpty ? local : local.appendingPathComponent(name, isDirectory: true)
      let fd = Darwin.open(
        dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw FolderComparison.changed }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, CopyNode(info) == node else { throw FolderComparison.changed }
      let contents: [Entry]
      if name.isEmpty, let selection = plan.selection {
        contents = try selection.current(in: dir)
      } else {
        contents = try await ComparisonFolder.local(dir).listing()
      }
      for entry in contents {
        let path = name.appendingRemote(entry.name)
        guard expected.removeValue(forKey: path)?.matchesExactly(entry) == true else {
          throw FolderComparison.changed
        }
      }
      guard try FolderCopy.info(dir).map(CopyNode.init) == node else {
        throw FolderComparison.changed
      }
    }
    guard expected.isEmpty else { throw FolderComparison.changed }
    try plan.checkSessions()
  }
}
