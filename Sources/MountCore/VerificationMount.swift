import CryptoKit
import Foundation

/// A private mount lives under a random directory locked for its entire
/// lifetime. The receipt contains no share name, account or filename.
struct VerificationMount: Sendable {
  private let lock: ExclusiveLease
  private let parent: URL
  var point: URL { parent.appendingPathComponent("read", isDirectory: true) }
  private var note: URL { parent.appendingPathComponent("owner.plist", isDirectory: false) }

  private static var unavailable: Failure {
    Failure(L("O Mac não abriu uma montagem separada para conferência."))
  }

  struct Identity: Codable, Equatable {
    let first: Int32
    let second: Int32
    let kind: Provider
    let source: String
  }
  struct Receipt: Codable {
    let directory: String
    let identity: Identity?
  }

  static func source(of fs: statfs) throws -> String {
    try withUnsafeBytes(of: fs.f_mntfromname) {
      let name = $0.prefix(while: { $0 != 0 })
      guard !name.isEmpty else { throw unavailable }
      return Data(SHA256.hash(data: Data(name))).base64EncodedString()
    }
  }

  // The query must not touch an unresponsive network share at login.
  private func identify() throws -> Identity? {
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    guard n >= 0, n <= 8192 else { throw Self.unavailable }
    var entries = Array(repeating: statfs(), count: Int(n) + 8)
    let count = entries.withUnsafeMutableBytes {
      getfsstat($0.bindMemory(to: statfs.self).baseAddress, Int32($0.count), MNT_NOWAIT)
    }
    guard count >= 0, count < entries.count else { throw Self.unavailable }
    let requested = point.path.utf8
    for fs in entries.prefix(Int(count)) {
      let matched = withUnsafeBytes(of: fs.f_mntonname) {
        $0.prefix(while: { $0 != 0 }).elementsEqual(requested)
      }
      guard matched else { continue }
      let type = withUnsafeBytes(of: fs.f_fstypename) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      let flags = UInt32(MNT_RDONLY | MNT_DONTBROWSE | MNT_NOSUID | MNT_NODEV | MNT_NOEXEC)
      guard fs.f_owner == getuid(), fs.f_flags & flags == flags, type == "nfs" || type == "smbfs"
      else { throw Self.unavailable }
      return Identity(
        first: fs.f_fsid.val.0, second: fs.f_fsid.val.1,
        kind: type == "nfs" ? .nfs : .smb, source: try Self.source(of: fs))
    }
    return nil
  }

  static func base(_ temporary: URL = .temporaryDirectory) throws -> URL {
    try ShareVerification.directoryPath(temporary)
      .appendingPathComponent("Mountly-Checks.noindex", isDirectory: true)
  }

  private static func isPrivate(_ dir: URL) -> Bool {
    var info = stat()
    return lstat(dir.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
      && info.st_uid == getuid() && info.st_mode & 0o077 == 0
  }

  private init(_ parent: URL) throws {
    guard Self.isPrivate(parent) else { throw Self.unavailable }
    let fd = open(
      parent.path, O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    self.parent = parent
    lock = ExclusiveLease(fd)
  }

  static func create(in base: URL) throws -> Self {
    guard mkdir(base.path, 0o700) == 0 || errno == EEXIST, isPrivate(base) else {
      throw unavailable
    }
    let parent = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    guard mkdir(parent.path, 0o700) == 0 else { throw unavailable }
    let mount = try Self(parent)
    do {
      guard mkdir(mount.point.path, 0o700) == 0 else { throw unavailable }
      try mount.save(nil)
      return mount
    } catch {
      try? mount.retire()
      throw error
    }
  }
  private func save(_ identity: Identity?) throws {
    try DiskState.write(
      Receipt(directory: parent.lastPathComponent, identity: identity),
      to: note, durable: true)
  }

  func attach(_ profile: Profile) async throws -> URL {
    var readOnly = profile
    readOnly.readOnly = true
    let mounted = try await Mount.attachShare(readOnly, interactive: false, at: point)
    guard let current = try identify(), current.kind == profile.kind else { throw Self.unavailable }
    do { try save(current) } catch {
      if try identify() == current { try await Mount.detach(point) }
      throw error
    }
    return mounted
  }

  // Never recursively remove a directory used as a mount point.
  private func retire() throws {
    guard rmdir(point.path) == 0 || errno == ENOENT else { throw Self.unavailable }
    guard
      try FileManager.default.contentsOfDirectory(atPath: parent.path)
        .allSatisfy({ $0 == note.lastPathComponent })
    else { throw Self.unavailable }
    guard unlink(note.path) == 0 || errno == ENOENT else { throw Self.unavailable }
    guard rmdir(parent.path) == 0 || errno == ENOENT else { throw Self.unavailable }
  }

  func close() async throws {
    defer { lock.finish() }
    let receipt = try DiskState.read(
      Receipt.self, from: note, maximumBytes: 4096,
      allowLegacy: { _ in false })
    guard receipt.directory == parent.lastPathComponent else { throw Self.unavailable }
    if let actual = try identify() {
      guard actual == receipt.identity else { throw Self.unavailable }
      try await Mount.detach(point)
      guard try identify() == nil else { throw Self.unavailable }
    }
    try retire()
  }

  /// One pass at launch. Skip active checks and keep unrecognized mounts.
  @concurrent static func recover(in base: URL) async -> Int {
    guard isPrivate(base),
      let folders = try? FileManager.default.contentsOfDirectory(atPath: base.path)
    else { return 0 }
    var unresolved = 0
    for name in folders where UUID(uuidString: name)?.uuidString == name {
      let parent = base.appendingPathComponent(name, isDirectory: true)
      do {
        let owner = try Self(parent)
        try await owner.close()
      } catch let e as POSIXError where e.code.rawValue == EWOULDBLOCK {
        continue
      } catch { unresolved += 1 }
    }
    return unresolved
  }
}
