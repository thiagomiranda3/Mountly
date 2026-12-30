import CryptoKit
import Foundation

/// An on-demand snapshot of the initial bytes that can be recovered
/// without mounting the disk. Names and sizes are hints only. A selection
/// cannot authorize either an upload or a read from a different snapshot.
package struct StoredOriginals: Sendable {
  package struct Item: Identifiable, Sendable {
    package var id: String { path }
    package let path: String
    package let size: Int64
    fileprivate let scan: UUID
    fileprivate let stamp: CopyStamp?
  }

  package struct Page: Sendable {
    package let items: [Item]
    package let matches: Int
  }

  package let profile: UUID
  package let missing: Int
  package let incomplete: Int
  package var count: Int { files.count }
  package let bytes: Int64
  private let scan: UUID
  private let target: String
  private let identity: StoredOriginalAccess.Identity
  private let folder: URL
  private let files: [Item]

  package func matches(_ current: Profile) -> Bool {
    profile == current.id && target == EditSession.diskTarget(current)
  }

  package static func read(_ profile: Profile) async throws -> Self {
    try await read(profile, in: EditSession.root)
  }

  static func read(_ profile: Profile, in base: URL) async throws -> Self {
    let id = profile.id
    let target = EditSession.diskTarget(profile)
    let folder = base.appendingPathComponent(id.uuidString, isDirectory: true)
    return try await RecoveryIO.transfer(for: id) {
      let access = try StoredOriginalAccess(folder)
      try await access.requireDetached()
      return try autoreleasepool {
        try Self(
          profile: id, target: target, access: access,
          directories: access.directories(target: target))
      }
    }
  }

  private init(
    profile: UUID, target: String, access: StoredOriginalAccess, directories: [LocalImage.Directory]
  ) throws {
    let revision = UUID()
    var items = [Item]()
    var seen = Set<String>()
    var listed = Set<String>()
    var missing = 0
    var incomplete = 0
    var bytes: Int64 = 0
    let invalid = Failure(L("O disco de edição não está disponível."))
    guard directories.count <= 4097 else { throw invalid }
    for directory in directories where directory.path != "/" {
      try Task.checkCancellation()
      let path = directory.path
      guard try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8),
        listed.insert(path).inserted, directory.items.count <= 200_000 - seen.count
      else { throw invalid }
      for entry in directory.items {
        try Task.checkCancellation()
        let name = path.appendingRemote(entry.name)
        guard validComponent(entry.name), name.utf8.count <= 4096, seen.insert(name).inserted,
          entry.size >= 0
        else { throw invalid }
        if entry.directory { continue }
        var stamp: CopyStamp?
        if entry.size > 0 {
          var info = stat()
          let key = EditSession.savedName(name)
          if fstatat(access.descriptor, key, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { missing += 1 } else { incomplete += 1 }
            continue
          }
          guard let observed = try? CopyStamp(info),
            observed.node.device == access.identity.archive.device,
            observed.modified.bytes == entry.size
          else {
            incomplete += 1
            continue
          }
          stamp = observed
        }
        guard entry.size <= (16 << 40) - bytes else { throw invalid }
        bytes += entry.size
        items.append(Item(path: name, size: entry.size, scan: revision, stamp: stamp))
      }
    }
    guard listed.contains("") else { throw invalid }
    var comparisons = 0
    try items.sort { lhs, rhs in
      comparisons += 1
      if comparisons.isMultiple(of: 1024) { try Task.checkCancellation() }
      return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
    }
    try access.validate()
    self.profile = profile
    self.target = target
    folder = access.folder
    identity = access.identity
    files = items
    scan = revision
    self.bytes = bytes
    self.missing = missing
    self.incomplete = incomplete
  }

  @concurrent package func page(matching filter: String, offset: Int = 0, limit: Int = 8)
    async throws -> Page
  {
    try Task.checkCancellation()
    guard offset >= 0, (1...64).contains(limit) else { throw CopyNode.changed }
    if filter.isEmpty {
      return Page(items: Array(files.dropFirst(offset).prefix(limit)), matches: files.count)
    }
    var total = 0
    var result = [Item]()
    for file in files {
      try Task.checkCancellation()
      guard autoreleasepool(invoking: { file.path.localizedCaseInsensitiveContains(filter) })
      else { continue }
      if total >= offset && result.count < limit { result.append(file) }
      total += 1
    }
    return Page(items: result, matches: total)
  }

  package func export(_ item: Item, to destination: URL, in parent: LocalCopyFolder) async throws {
    guard item.scan == scan else { throw CopyNode.changed }
    try await RecoveryIO.transfer(for: profile) {
      let access = try StoredOriginalAccess(folder, expected: identity)
      try await access.requireDetached()
      try parent.requireOutside(folder.deletingLastPathComponent())
      let target = try ExportFile(destination, in: parent)
      try copy(item, from: access, to: target)
    }
  }

  private func copy(_ item: Item, from access: StoredOriginalAccess, to target: ExportFile) throws {
    let file = EditSession.savedFile(access.archive, item.path)
    var digest: Data?
    try target.publish(requiredBytes: item.size) { output, _ in
      try access.validate()
      if let stamp = item.stamp {
        var info = stat()
        guard fstatat(access.descriptor, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
          try CopyStamp(info) == stamp
        else { throw CopyNode.changed }
        digest = try OriginalIntegrity.verifiedBytes(file, in: access.descriptor, observed: info) {
          block in
          try autoreleasepool { try output.write(contentsOf: block) }
        }
      } else if item.size == 0 {
        digest = Data(SHA256.hash(data: Data()))
      } else {
        throw CopyNode.changed
      }
    } verify: { output in
      guard let digest,
        try fileDigest(descriptor: output.fileDescriptor, accepting: { $0.st_size == item.size })
          == digest
      else { throw CopyNode.changed }
      if let stamp = item.stamp {
        guard try CopyStamp(at: file.lastPathComponent, in: access.descriptor) == stamp else {
          throw CopyNode.changed
        }
      }
      try access.validate()
    }
  }
}
