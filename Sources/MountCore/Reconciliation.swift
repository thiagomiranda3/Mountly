import CMount
import CryptoKit
import Foundation

extension EditSession {
  package enum Difference: Sendable {
    case receive, send, identical, conflict, localMissing, remoteMissing, folderHere, folderThere
  }
  package enum Resolution: Sendable {
    case receive, send, both, acknowledge, makeLocalFolder, makeRemoteFolder
  }
  struct LocalProof: Equatable, Sendable {
    let stamp: Stamp
    let inode: ino_t
    let hash: Data
    let metadata: MacMetadata
    let attributes: Data?
  }
  package struct Proposal: Sendable, Identifiable {
    package var id: String { path }
    package let path: String
    package let difference: Difference
    package var metadata: MacMetadata { local?.metadata ?? [] }
    package var localSize: Int64? { local?.stamp.bytes }
    package var remoteSize: Int64? { remote?.size }
    let session: UUID
    let local: LocalProof?
    let remote: Entry?
    let remoteHash: Data?
    let baseline: Data?
    package internal(set) var possibleMove: String?
  }

  static func classify(base: Data?, mac: Data?, server: Data?) -> Difference? {
    if mac == server { return mac == nil || base == mac ? nil : .identical }
    if mac == nil { return base == nil ? .receive : .localMissing }
    if server == nil { return base == nil ? .send : .remoteMissing }
    if base == mac { return .receive }
    if base == server { return .send }
    return .conflict
  }
  func baseline(_ path: String) throws -> Data? {
    if let r = revisions[path] { return r.content }
    guard let entry = originalEntries[path], !entry.directory else { return nil }
    if entry.size == 0 { return Data(SHA256.hash(data: Data())) }
    return try OriginalIntegrity.digest(
      Self.savedFile(archive, path), size: entry.size, sealed: sealed)
  }

  private func localProof(_ path: String) throws -> LocalProof? {
    let url = try file(path)
    var s = stat()
    if lstat(url.path, &s) != 0 {
      if errno == ENOENT { return nil }
      throw invalid
    }
    let initial = try info(url)
    guard initial.st_mode & S_IFMT == S_IFREG else { throw changed }
    let value = try fileDigest(url)
    let after = try info(url)
    guard initial.st_ino == after.st_ino, Stamp(initial) == Stamp(after) else { throw changed }
    let metadata = try MacMetadata.inspect(url)
    return LocalProof(
      stamp: Stamp(after), inode: after.st_ino, hash: value, metadata: metadata,
      attributes: try metadata.proof(url))
  }

  private func inventory(remote: Bool) async throws -> [String: Entry] {
    var result = [String: Entry]()
    var stack = [""]
    while let parent = stack.popLast() {
      try Task.checkCancellation()
      let entries: [Entry]
      if remote {
        entries = try await storage.list(parent)
      } else {
        let url = try parent.isEmpty ? rootURL() : file(parent)
        guard try info(url).st_mode & S_IFMT == S_IFDIR else { throw invalid }
        entries = try CheckedDirectory(url, device: device).verified().map { name in
          let s = try info(url.appendingPathComponent(name))
          let type = s.st_mode & S_IFMT
          guard type == S_IFDIR || type == S_IFREG else { throw invalid }
          return Entry(name: name, directory: type == S_IFDIR)
        }
      }
      try ExFAT.validate(entries)
      for entry in entries where DiskEvents.eligible(entry.name) {
        let path = parent.appendingRemote(entry.name)
        _ = try pathParts(path)
        guard result.count < 200000, result.updateValue(entry, forKey: path) == nil else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        if entry.directory { stack.append(path) }
      }
    }
    return result
  }

  // Hints only. Pair unique equal hashes; never infer a deletion.
  private func markMoves(_ items: inout [Proposal], from: Difference, to: Difference) {
    var sources = [Data: [Int]]()
    var targets = [Data: [Int]]()
    for (i, item) in items.enumerated() {
      if item.difference == from, let hash = item.baseline,
        hash == (item.remoteHash ?? item.local?.hash)
      {
        sources[hash, default: []].append(i)
      }
      if item.difference == to, item.baseline == nil, let hash = item.remoteHash ?? item.local?.hash
      {
        targets[hash, default: []].append(i)
      }
    }
    for (hash, indices) in sources where indices.count == 1 {
      guard let matches = targets[hash], matches.count == 1 else { continue }
      let i = indices[0]
      let j = matches[0]
      items[i].possibleMove = items[j].path
      items[j].possibleMove = items[i].path
    }
  }

  /// Pure comparison. No local edits, changes to the ledger or remote mutations.
  package func compareServer(progress: @Sendable (Int, Int) async -> Void = { _, _ in })
    async throws -> [Proposal]
  {
    guard !comparing, !publishing, !preparing else { throw invalid }
    guard try offlinePlan().ready else {
      throw Failure(L("Prepare o disco para uso offline primeiro."))
    }
    comparing = true
    defer { comparing = false }
    storage.refresh()
    let there = try await inventory(remote: true)
    let here = try await inventory(remote: false)
    let paths = Set(there.keys).union(here.keys).sorted()
    var seen = [String: String]()
    var result = [Proposal]()
    var last = ContinuousClock.now
    for (index, path) in paths.enumerated() {
      try Task.checkCancellation()
      if index == 0 || last.duration(to: .now) > .milliseconds(250) {
        await progress(index, paths.count)
        last = .now
      }
      let key = path.uppercased()
      if let previous = seen[key], previous != path {
        throw Failure(L("Nomes incompatíveis no disco.") + " " + path)
      }
      seen[key] = path
      let server = there[path]
      let mac = here[path]
      if server?.directory == true || mac?.directory == true {
        if server?.directory == true && mac?.directory == true { continue }
        guard server == nil || mac == nil else {
          throw Failure(L("Nomes incompatíveis no disco.") + " " + path)
        }
        result.append(
          Proposal(
            path: path, difference: server == nil ? .folderHere : .folderThere,
            session: identity, local: nil, remote: server, remoteHash: nil, baseline: nil))
        continue
      }
      let common = try baseline(path)
      let local = try localProof(path)
      guard (local == nil) == (mac == nil) else { throw changed }
      let hash: Data?
      if let server {
        let reference = revisions[path]?.remote ?? originalEntries[path]
        // A complete WebDAV comparison is explicit. Some servers derive
        // ETags from inode, length and rounded modification time alone.
        if storage.profile.kind != .dav, server.versioned, server == reference, let common {
          hash = common
        } else {
          hash = try await Data(storage.verifyUpload(path, entry: server))
        }
      } else {
        hash = nil
      }
      var difference = Self.classify(base: common, mac: local?.hash, server: hash)
      if difference == nil, local != nil, server != nil,
        server != (revisions[path]?.remote ?? originalEntries[path])
      {
        difference = .identical
      }
      if let difference {
        result.append(
          Proposal(
            path: path, difference: difference, session: identity, local: local,
            remote: server, remoteHash: hash, baseline: common))
      }
    }
    try Task.checkCancellation()
    await progress(paths.count, paths.count)
    markMoves(&result, from: .localMissing, to: .send)
    markMoves(&result, from: .remoteMissing, to: .receive)
    return result
  }
}

extension EditSession {
  @concurrent package nonisolated func diskUsage() async throws -> Int64 {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
    guard
      let walker = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: Array(keys))
    else { return 0 }
    var size: Int64 = 0
    while let url = walker.nextObject() as? URL {
      try Task.checkCancellation()
      let metadata = try url.resourceValues(forKeys: keys)
      if metadata.isRegularFile == true { size += Int64(metadata.totalFileAllocatedSize ?? 0) }
    }
    return size
  }

  package nonisolated var recoveryFolder: URL {
    directory.appendingPathComponent("Recovery", isDirectory: true)
  }

  func verifyRemote(_ plan: Proposal) async throws {
    guard let entry = plan.remote else { throw changed }
    storage.refresh()
    guard try await storage.stat(plan.path) == entry else { throw changed }
    if !entry.versioned || storage.profile.kind == .dav {
      guard try await Data(storage.verifyUpload(plan.path, entry: entry)) == plan.remoteHash else {
        throw changed
      }
    }
  }

  private func record(_ item: Proposal) throws {
    guard let entry = item.remote, let hash = item.remoteHash,
      let local = try localProof(item.path),
      local.hash == hash
    else { throw changed }
    var updated = revisions
    updated[item.path] = Revision(
      local: local.stamp, remote: entry, content: hash, attributes: local.attributes)
    try DiskState.write(updated, to: ledger)
    revisions = updated
  }

  private func localParent(_ path: String) throws -> URL {
    var url = try rootURL()
    for name in try pathParts(path).dropLast() {
      url = url.appendingPathComponent(name)
      if mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw invalid }
      guard try info(url).st_mode & S_IFMT == S_IFDIR else { throw invalid }
    }
    return url
  }

  // A crash before the final rename leaves an unpublished staging directory.
  // The live file is never replaced before its backup has been verified.
  @discardableResult func preserve(
    _ path: String, source: URL?, expected: Data, pinned: URL? = nil
  ) async throws -> UUID {
    let fm = FileManager.default
    let id = UUID()
    let dir = directory.appendingPathComponent("RecoveryStaging", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    let dest = dir.appendingPathComponent(source == nil ? "server" : "local")
    if let source {
      try fm.copyItem(at: source, to: dest)
    } else if let pinned {
      // Copy only file data. The private integrity xattr binds the original
      // to a different pathname and must never escape into an export.
      guard copyfile(pinned.path, dest.path, nil,
        copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0
      else { throw changed }
    } else {
      try await storage.download(path, to: dest, control: DownloadControl()) { _, _ in }
    }
    try durable(dest, expected)
    let attributes = try MacMetadata.signature(dest)
    if let source { try MacMetadata.verifyCopy(from: source, to: dest) }
    try DiskState.write(
      [
        "path": path, "date": ISO8601DateFormatter().string(from: Date()),
        "digest": expected.base64EncodedString(), "attributes": attributes.base64EncodedString(),
      ],
      to: dir.appendingPathComponent("info.plist"))
    try fm.createDirectory(
      at: recoveryFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try moveExclusive(dir, recoveryFolder.appendingPathComponent(id.uuidString))
    return id
  }

  func moveExclusive(_ source: URL, _ dest: URL) throws {
    if renamex_np(source.path, dest.path, UInt32(RENAME_EXCL)) == 0 { return }
    let code = errno
    guard code == ENOTSUP || code == EINVAL || code == ENOSYS else {
      throw Failure(
        L("O arquivo está ocupado ou o destino mudou. Verifique as cópias.") + " (\(code))")
    }
    // exFAT may not implement RENAME_EXCL. Foundation refuses an existing
    // destination. Both paths are on the same mounted volume.
    try FileManager.default.moveItem(at: source, to: dest)
  }

  // Use the mounted filesystem, never rewrite the synthetic sector map.
  // Keep a durable copy outside the volume before moving the old name.
  private func receive(_ plan: Proposal, both: Bool) async throws {
    guard let entry = plan.remote, !entry.directory, let hash = plan.remoteHash else {
      throw changed
    }
    guard both || plan.metadata.isEmpty else {
      throw Failure(L("Escolha Manter ambas no Mac para preservar os atributos locais."))
    }
    let fm = FileManager.default
    try reserve(incoming: entry.size, backup: plan.localSize ?? 0)
    let target = try file(plan.path)
    let folder = try localParent(plan.path)
    let work = folder.appendingPathComponent(".Mountly-" + UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: false)
    let next = work.appendingPathComponent("incoming")
    let old = work.appendingPathComponent("original")
    defer { _ = rmdir(work.path) }
    let incoming = try await storage.stageIncoming(plan.path, in: work)
    guard try fileDigest(next, accepting: { try CopyStamp($0) == incoming }) == hash else {
      throw changed
    }
    defer {
      // Do not remove a replacement or a late edit after a failed install.
      if (try? CopyStamp(at: next.path)) == incoming,
        (try? fileDigest(next, accepting: { try CopyStamp($0) == incoming })) == hash,
        (try? CopyStamp(at: next.path)) == incoming
      {
        _ = unlink(next.path)
      }
    }
    if let proof = plan.local {
      try await preserve(plan.path, source: target, expected: proof.hash)
    }
    try await verifyRemote(plan)
    try Task.checkCancellation()
    var coordinationError: NSError?
    var replacement: Result<Void, Error>?
    NSFileCoordinator().coordinate(
      writingItemAt: target, options: .forReplacing, error: &coordinationError
    ) { coordinated in
      replacement = Result {
        guard coordinated.standardizedFileURL.path == target.standardizedFileURL.path else {
          throw changed
        }
        try install(plan, target: target, next: next, incoming: incoming, old: old, both: both)
      }
    }
    if let coordinationError { throw coordinationError }
    guard let replacement else { throw invalid }
    try replacement.get()
  }

  private func install(
    _ plan: Proposal, target: URL, next: URL, incoming: CopyStamp, old: URL, both: Bool
  ) throws {
    let folder = target.deletingLastPathComponent()
    let fm = FileManager.default
    var fd: Int32 = -1
    defer { if fd >= 0 { claim_unlock_and_close(fd) } }
    if plan.local != nil {
      fd = Darwin.open(target.path, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else {
        throw Failure(L("O arquivo está ocupado ou o destino mudou. Verifique as cópias."))
      }
    }
    guard try localProof(plan.path) == plan.local, try CopyStamp(at: next.path) == incoming
    else { throw changed }
    var prior: URL?
    if let proof = plan.local {
      let saved =
        both
        ? folder.appendingPathComponent(
          "Local-" + UUID().uuidString.prefix(8) + "-" + target.lastPathComponent) : old
      guard validComponent(saved.lastPathComponent) else { throw invalid }
      try moveExclusive(target, saved)
      prior = saved
      do {
        guard try fileDigest(saved) == proof.hash, try MacMetadata.inspect(saved) == proof.metadata,
          try proof.metadata.proof(saved) == proof.attributes
        else { throw changed }
      } catch {
        try? moveExclusive(saved, target)
        throw error
      }
    }
    do {
      guard try CopyStamp(at: next.path) == incoming else { throw changed }
      try moveExclusive(next, target)
    } catch {
      if let prior { try? moveExclusive(prior, target) }
      throw error
    }
    try record(plan)
    if !both, let prior, try fileDigest(prior) == plan.local?.hash,
      try MacMetadata.inspect(prior).isEmpty
    {
      try fm.removeItem(at: prior)
    }
  }

  func durable(_ url: URL, _ expected: Data) throws {
    let f = try FileHandle(forWritingTo: url)
    defer { try? f.close() }
    try f.synchronize()
    guard try fileDigest(url) == expected else { throw changed }
  }

  package func resolve(
    _ plan: Proposal, as action: Resolution, progress: UploadReporter? = nil
  ) async throws {
    guard plan.session == identity, !comparing, !publishing, !preparing else { throw invalid }
    comparing = true
    defer { comparing = false }
    try Task.checkCancellation()
    _ = try rootURL()
    if action == .makeLocalFolder && plan.difference == .folderThere {
      storage.refresh()
      guard try await storage.stat(plan.path).directory else { throw changed }
      _ = try localParent(plan.path + "/child")
      return
    }
    if action == .makeRemoteFolder && plan.difference == .folderHere {
      guard try info(file(plan.path)).st_mode & S_IFMT == S_IFDIR else { throw changed }
      try await storage.apply(.mkdir, to: plan.path)
      return
    }
    guard plan.difference != .folderHere && plan.difference != .folderThere,
      try baseline(plan.path) == plan.baseline, try localProof(plan.path) == plan.local
    else { throw changed }
    switch action {
    case .receive, .both:
      guard
        plan.difference == .receive || plan.difference == .localMissing
          || plan.difference == .conflict
      else { throw changed }
      try await receive(plan, both: action == .both)
    case .send:
      guard let local = plan.local,
        plan.difference == .conflict || plan.difference == .send
          || plan.difference == .remoteMissing
      else { throw changed }
      if plan.remote != nil {
        try await verifyRemote(plan)
        if plan.difference == .conflict, let hash = plan.remoteHash {
          try reserve(incoming: local.stamp.bytes, backup: plan.remoteSize ?? 0)
          try await preserve(plan.path, source: nil, expected: hash)
        }
      }
      let change = Change(
        path: plan.path, isNew: plan.remote == nil, stamp: local.stamp,
        previous: plan.remote, inode: local.inode, session: identity, metadata: local.metadata,
        reviewedContent: local.hash, reviewedAttributes: local.attributes)
      try await commit(change, replacing: plan, progress: progress)
    case .acknowledge:
      guard plan.difference == .identical else { throw changed }
      try await verifyRemote(plan)
      try record(plan)
    default: throw invalid
    }
  }
}
