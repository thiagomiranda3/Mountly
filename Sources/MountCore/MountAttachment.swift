import Foundation

extension Mount {
  /// The OS can attach the device and still fail to mount its directory.
  /// Keep the directory identity separate from the eventual volume identity.
  struct Directory: Sendable {
    let point: URL
    private let device: dev_t
    private let inode: ino_t

    init(_ point: URL) throws {
      var s = stat()
      guard try !MountTable.contains(point), lstat(point.path, &s) == 0,
        s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid()
      else { throw DiskAttachments.unavailable }
      self.point = point
      device = s.st_dev
      inode = s.st_ino
    }

    func removeEmpty() {
      var s = stat()
      guard (try? MountTable.contains(point)) == false, lstat(point.path, &s) == 0,
        s.st_mode & S_IFMT == S_IFDIR, s.st_dev == device, s.st_ino == inode,
        s.st_uid == geteuid()
      else { return }
      rmdir(point.path)
    }
  }

  struct Attachment: Sendable {
    let directory: Directory
    let source: URL
    let shadow: URL?
    var fileSystem = "exfat"
    var volume: MountTable.Volume?
    var writeRefresh: FinderWriteRefresh?

    func confirmImage() async throws -> MountTable.Volume {
      let point = directory.point
      guard let before = try MountTable.volume(at: point), before.kind == fileSystem,
        fileSystem == "exfat" || fileSystem == "hfs",
        before.source.hasPrefix("/dev/disk"),
        try await DiskAttachments.current().owns(
          source, point: point, shadow: shadow, device: before.source),
        try MountTable.volume(at: point) == before
      else { throw DiskAttachments.unavailable }
      return before
    }
  }

  /// Keep serving the disk and holding its edit lock, but do not expose it
  /// to uploads or report success until the situation is known. Recovery is
  /// read-only and driven by an ejection event or an explicit user action.
  package final class Unconfirmed: LocalizedError, Sendable {
    let bridges: [Bridge]

    init(_ bridges: [Bridge]) { self.bridges = bridges }

    package convenience init(holding bridge: Bridge) { self.init([bridge]) }

    package var errorDescription: String? {
      L(
        "Estado do volume incerto. Verifique no Utilitário de Disco se o disco do Mountly foi ejetado e confira novamente."
      )
    }

    package func includes(_ point: URL) -> Bool {
      return bridges.contains { bridge in
        guard let claim = bridge.attachment.withLock({ $0 }) else { return false }
        return Mount.samePoint(claim.directory.point, point)
      }
    }

    @concurrent package func detached() async -> Bool {
      let claims = bridges.compactMap { $0.attachment.withLock { $0 } }
      guard claims.count == bridges.count, !claims.isEmpty else { return false }
      do {
        if try claims.contains(where: { try MountTable.contains($0.directory.point) }) {
          return false
        }
        if bridges.contains(where: { $0.isLocal }) {
          let report = try await DiskAttachments.current()
          for claim in claims {
            guard !report.contains(claim.source) else { return false }
            if let shadow = claim.shadow { try report.requireDetached(shadow) }
          }
        }
        try Task.checkCancellation()
        guard try !claims.contains(where: { try MountTable.contains($0.directory.point) }) else {
          return false
        }
      } catch { return false }
      return true
    }

    @concurrent package func releaseIfDetached() async -> Bool {
      guard await detached() else { return false }
      for bridge in bridges { bridge.finishUnmount() }
      return true
    }
  }

  package static func samePoint(_ lhs: URL, _ rhs: URL) -> Bool {
    guard let left = MountTable.localPath(lhs), let right = MountTable.localPath(rhs) else {
      return false
    }
    return left == right
  }

  package enum Presence: Sendable { case present, absent, replaced }

  // An already cancelled shortcut still needs to reconcile an ejection.
  // No file or directory on the volume is opened by this check.
  @concurrent package static func presence(_ point: URL, owner: Bridge?) async throws -> Presence {
    guard let current = try MountTable.volume(at: point) else { return .absent }
    guard let owner else { return .present }
    guard let claim = owner.attachment.withLock({ $0 }), samePoint(claim.directory.point, point),
      let expected = claim.volume
    else { throw DiskAttachments.unavailable }
    return current == expected ? .present : .replaced
  }

  static func checkOwner(_ owner: Bridge?, at url: URL) throws {
    guard let owner else { return }
    guard let claim = owner.attachment.withLock({ $0 }), let expected = claim.volume,
      samePoint(claim.directory.point, url),
      try MountTable.volume(at: url) == expected
    else { throw Failure(L("O volume mudou. Confira as edições e tente ejetar novamente.")) }
  }
}

extension Bridge {
  package func finishUnmount() {
    stop()
    attachment.withLock { $0 }?.directory.removeEmpty()
  }
}
