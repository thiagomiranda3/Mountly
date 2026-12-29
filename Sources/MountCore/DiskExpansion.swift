import CryptoKit
import Foundation

/// A migration operates on snapshots, never on the attached user's disk. Each
/// view gets its own shadow, session lock and private mount point. The only
/// mutation to the original tree is a final atomic directory exchange.
package enum DiskExpansion {
  package enum Step: Sendable, Equatable {
    case preparing, copying, checking, replacing
  }
  package struct Receipt: Sendable {
    package let prior: URL
    package let synchronized: Bool
  }

  static var damaged: Failure {
    Failure(L("Não foi possível conferir o disco ampliado. O disco anterior foi preservado."))
  }

  /// Both trees use the same volume. Keep the ID as the last path component
  /// because the disk-state seals include the directory name.
  package static func archive(_ id: UUID, base: URL = EditSession.root) -> URL {
    base.appendingPathComponent("Expansion", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
  }

  private static func checkPending(_ id: UUID, _ root: URL) throws {
    let folder = root.appendingPathComponent(id.uuidString)
    var info = stat()
    if lstat(folder.path, &info) != 0 {
      guard errno == ENOENT else { throw damaged }
      return
    }
    guard info.st_mode & S_IFMT == S_IFDIR,
      try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty
    else { throw Failure(L("Resolva os envios pendentes antes de ampliar o disco.")) }
  }

  static func checkSpace(_ capacity: EditCapacity, in base: URL, limit: Int64?) throws {
    guard capacity != .standard else {
      throw Failure(L("Escolha uma capacidade maior que a atual."))
    }
    let available = try base.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity.map(Int64.init)
    try capacity.check(available: available.map { min($0, limit ?? Int64.max) }, originals: 0)
  }

  private static func make(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == geteuid(), info.st_mode & 0o077 == 0
    else { throw damaged }
  }

  /// Clone regular files individually so large offline archives stay shared on
  /// APFS. Do not follow aliases or nested volumes. Bind the complete set of
  /// names and identities to catch changes to the ejected disk during copying.
  private static func fingerprint(_ root: URL, source: URL? = nil, target: URL? = nil) throws
    -> Data
  {
    var first = stat()
    guard lstat(root.path, &first) == 0, first.st_mode & S_IFMT == S_IFDIR,
      first.st_uid == geteuid()
    else { throw damaged }
    var hash = SHA256()
    var stack = [""]
    while let relative = stack.popLast() {
      try Task.checkCancellation()
      let current = relative.isEmpty ? root : root.appendingPathComponent(relative)
      var s = stat()
      guard lstat(current.path, &s) == 0, first.st_dev == s.st_dev, s.st_uid == first.st_uid,
        s.st_mode & S_IFMT == S_IFDIR || (s.st_mode & S_IFMT == S_IFREG && s.st_nlink == 1)
      else { throw damaged }
      hash.update(data: Data(relative.utf8))
      hash.update(data: Data([0]))
      for n in [
        UInt64(bitPattern: Int64(s.st_dev)), UInt64(s.st_ino), UInt64(s.st_mode), UInt64(s.st_size),
        UInt64(bitPattern: Int64(s.st_ctimespec.tv_sec)), UInt64(s.st_ctimespec.tv_nsec),
        UInt64(bitPattern: Int64(s.st_mtimespec.tv_sec)), UInt64(s.st_mtimespec.tv_nsec),
      ] {
        withUnsafeBytes(of: n.bigEndian) { hash.update(bufferPointer: $0) }
      }
      let directory = s.st_mode & S_IFMT == S_IFDIR
      if directory {
        let names = try FileManager.default.contentsOfDirectory(atPath: current.path)
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
          stack.append(relative.isEmpty ? name : relative + "/" + name)
        }
      }
      guard let target, let source else { continue }
      let top = relative.split(separator: "/").first.map(String.init) ?? ""
      if ["session.lock", "OfflineStaging", "RecoveryStaging"].contains(top) { continue }
      var destinations = [URL]()
      if !["writes.shadow", "mount-point.plist", "base.plist"].contains(top) {
        destinations.append(target)
      }
      if [
        "", "base.plist", "versions.plist", "mount-point.plist", "writes.shadow", "Originals",
        "drafts.plist",
      ].contains(top) {
        destinations.append(source)
      }
      for destination in destinations {
        let to = relative.isEmpty ? destination : destination.appendingPathComponent(relative)
        if directory {
          try make(to)
        } else {
          guard clonefile(current.path, to.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            if errno == ENOSPC { throw Failure(L("Espaço insuficiente no Mac."), 507) }
            throw Failure(L("Não foi possível clonar os dados locais. A expansão requer APFS."))
          }
        }
      }
    }
    return Data(hash.finalize())
  }

  private struct View {
    let bridge: Bridge
    let point: URL
    func close() async throws {
      try await Mount.ejectImage(point)
      defer {
        bridge.stop()
        _ = rmdir(point.path)
      }
      guard let session = bridge.edits else { throw damaged }
      try await session.sealAfterEjection(point)
    }
  }

  /// The commit check runs after the new volume has been ejected, mounted
  /// again and fully compared. It can only veto a commit, never authorize it.
  @concurrent package static func run(
    _ requested: Account, to capacity: EditCapacity, base: URL = EditSession.root,
    journals: URL = Journal.root, spaceLimit: Int64? = nil,
    progress: @Sendable (Step) async throws -> Void = { _ in }
  ) async throws -> Receipt {
    var account = requested
    account.profile.hideLocalDisk = true
    let id = account.profile.id
    let folder = base.appendingPathComponent(id.uuidString, isDirectory: true)
    let support = archive(id, base: base)
    let work = support.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let old = work.appendingPathComponent("Source")
    let replacement = work.appendingPathComponent("Previous")
    let prior = replacement.appendingPathComponent(id.uuidString, isDirectory: true)
    let fm = FileManager.default
    guard account.profile.writableDisk,
      fm.fileExists(atPath: folder.appendingPathComponent("base.plist").path)
    else { throw damaged }
    try checkPending(id, journals)
    try checkSpace(capacity, in: folder, limit: spaceLimit)
    // Keep the active disk locked for the entire operation, including exchange.
    let owner = try EditSession(storage: Storage(account), base: base, journals: journals)
    defer { withExtendedLifetime(owner) {} }
    try await owner.requireClosedForExpansion()
    try await progress(.preparing)
    try make(support.deletingLastPathComponent())
    try make(support)
    try make(work)
    var installed = false
    var mounts = [View]()
    var safeToRemove = true
    defer {
      // Never descend into a mount point, even on an attach or eject error.
      if safeToRemove && mounts.isEmpty {
        if installed { try? fm.removeItem(at: old) } else { try? fm.removeItem(at: work) }
      }
    }
    let seal = try fingerprint(
      folder, source: old.appendingPathComponent(id.uuidString), target: prior)
    let source = try EditSession(storage: Storage(account), base: old, journals: journals)
    let target = try EditSession(storage: Storage(account), base: replacement, journals: journals)
    defer { withExtendedLifetime(target) {} }
    let original = try await source.expansionBridge(.source)
    guard let image = original.image else { throw damaged }
    try await target.writeExpandedBase(image, to: capacity)
    let larger = try await target.expansionBridge(.newMap)
    try await target.checkExpansionOriginals()
    try checkSpace(capacity, in: folder, limit: spaceLimit)
    try Task.checkCancellation()
    do {
      safeToRemove = false
      let a = try await Mount.attach(original, base: work.appendingPathComponent("Read"))
      mounts.append(View(bridge: original, point: a))
      let b = try await Mount.attach(larger, base: work.appendingPathComponent("Write"))
      mounts.append(View(bridge: larger, point: b))
      safeToRemove = true
      try await progress(.copying)
      let expected = try ExpansionTree.mirror(a, to: b)
      while let view = mounts.last {
        try await view.close()
        mounts.removeLast()
      }
      try Task.checkCancellation()
      try await progress(.checking)
      let checked = try await target.expansionBridge(.verification)
      safeToRemove = false
      let c = try await Mount.attach(checked, base: work.appendingPathComponent("Check"))
      mounts.append(View(bridge: checked, point: c))
      safeToRemove = true
      guard try ExpansionTree.digest(c) == expected else { throw damaged }
      try await mounts[0].close()
      mounts.removeLast()
    } catch {
      for view in mounts.reversed() {
        do { try await view.close() } catch { safeToRemove = false }
      }
      mounts.removeAll()
      throw error
    }
    // Do not trust the destination just because the remount worked. Bind the
    // detached tree before yielding to the UI and before flushing the shadow.
    let checkedTree = try fingerprint(prior)
    try await progress(.replacing)
    try await target.checkExpansionSeal()
    try RecoverySync.directory(prior)
    try RecoverySync.directory(replacement)
    try RecoverySync.directory(work)
    try RecoverySync.directory(support)
    try RecoverySync.directory(support.deletingLastPathComponent())
    try await owner.requireClosedForExpansion()
    guard try fingerprint(folder) == seal, try fingerprint(prior) == checkedTree
    else { throw damaged }
    try checkPending(id, journals)
    try Task.checkCancellation()
    guard renamex_np(folder.path, prior.path, UInt32(RENAME_SWAP)) == 0 else { throw damaged }
    installed = true
    do {
      try RecoverySync.directory(base)
      try RecoverySync.directory(replacement)
      return Receipt(prior: prior, synchronized: true)
    } catch {
      // A successful exchange must never be reported as a pre-commit failure.
      return Receipt(prior: prior, synchronized: false)
    }
  }
}
