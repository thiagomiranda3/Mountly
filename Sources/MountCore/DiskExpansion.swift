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

  package enum Format: Sendable { case hfs, exfat, unsealed }

  private struct Header: Decodable {
    let sealed: Bool?
    let image: LocalImage.StoredFormat
  }

  @concurrent package static func format(_ id: UUID, base: URL = EditSession.root) async throws
    -> Format
  {
    let url = base.appendingPathComponent(id.uuidString).appendingPathComponent("base.plist")
    let header = try DiskState.read(Header.self, from: url) {
      $0.sealed == nil && !$0.image.isHFS
    }
    try Task.checkCancellation()
    guard header.sealed == true else {
      guard !header.image.isHFS else { throw damaged }
      return .unsealed
    }
    return header.image.isHFS ? .hfs : .exfat
  }

  static var damaged: Failure {
    Failure(L("Não foi possível conferir a nova cópia. O disco anterior foi preservado."))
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
    else { throw Failure(L("Resolva os envios pendentes antes de alterar o disco.")) }
  }

  static func checkSpace(
    _ capacity: EditCapacity, in base: URL, limit: Int64?, upgrading: Bool = false
  ) throws {
    guard upgrading || capacity != .standard else {
      throw Failure(L("Escolha uma capacidade maior que a atual."))
    }
    let available = try base.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity.map(Int64.init)
    guard let available else { throw Failure(L("Espaço insuficiente no Mac."), 507) }
    // A 32 GiB upgrade has the same two-copy requirement as an expansion.
    try EditSession.requireFreeSpace(
      min(available, limit ?? Int64.max), incoming: Int64(capacity.bytes),
      backup: Int64(capacity.bytes))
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
        let names = try CheckedDirectory(current, device: s.st_dev).verified()
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
          stack.append(relative.isEmpty ? name : relative + "/" + name)
        }
      }
      guard let target, let source else { continue }
      let top = relative.remoteParts.first ?? ""
      if ["session.lock", "OfflineStaging", "ListStaging", "RecoveryStaging"].contains(top) {
        continue
      }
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
            throw Failure(L("Não foi possível clonar os dados locais. Esta operação requer APFS."))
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
      try await Mount.ejectImage(point, owner: bridge)
      defer { bridge.finishUnmount() }
      guard let session = bridge.edits else { throw damaged }
      try await session.sealAfterEjection(point)
    }
  }

  /// The commit check runs after the new volume has been ejected, mounted
  /// again and fully compared. It can only veto a commit, never authorize it.
  @concurrent package static func run(
    _ requested: Account, to capacity: EditCapacity, upgrading: Bool = false,
    base: URL = EditSession.root,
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
      !upgrading || (account.profile.editCapacity ?? .standard) == capacity,
      fm.fileExists(atPath: folder.appendingPathComponent("base.plist").path)
    else { throw damaged }
    try checkPending(id, journals)
    try checkSpace(capacity, in: folder, limit: spaceLimit, upgrading: upgrading)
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
    // Remove the entry before awaiting the eject. An ambiguous result
    // must never cause the outer cleanup to eject the same device twice.
    func closeLast() async throws {
      let view = mounts.removeLast()
      do {
        try await view.close()
      } catch {
        safeToRemove = false
        let pending = Mount.Unconfirmed(holding: view.bridge)
        if !(await pending.releaseIfDetached()) { throw pending }
        throw error
      }
    }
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
    try await target.writeExpandedBase(image, to: capacity, upgrading: upgrading)
    let larger = try await target.expansionBridge(.newMap)
    try await target.checkExpansionOriginals()
    try checkSpace(capacity, in: folder, limit: spaceLimit, upgrading: upgrading)
    try Task.checkCancellation()
    do {
      safeToRemove = false
      let a = try await Mount.attach(original, base: work.appendingPathComponent("Read"))
      mounts.append(View(bridge: original, point: a))
      let b = try await Mount.attach(larger, base: work.appendingPathComponent("Write"))
      mounts.append(View(bridge: larger, point: b))
      safeToRemove = true
      try await progress(.copying)
      let expected = try ExpansionTree.mirror(
        a, owner: original, to: b, targetOwner: larger,
        upgrade: upgrading ? await source.conversionReview() : nil)
      while !mounts.isEmpty { try await closeLast() }
      try Task.checkCancellation()
      try await progress(.checking)
      let checked = try await target.expansionBridge(.verification)
      safeToRemove = false
      let c = try await Mount.attach(checked, base: work.appendingPathComponent("Check"))
      mounts.append(View(bridge: checked, point: c))
      safeToRemove = true
      guard try ExpansionTree.digest(c, owner: checked) == expected else { throw damaged }
      try await closeLast()
    } catch {
      var held = (error as? Mount.Unconfirmed)?.bridges ?? []
      while !mounts.isEmpty {
        do { try await closeLast() } catch {
          if let pending = error as? Mount.Unconfirmed { held += pending.bridges }
        }
      }
      if !held.isEmpty { throw Mount.Unconfirmed(held) }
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
