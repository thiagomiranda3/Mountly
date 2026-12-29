import Foundation

/// A point-in-time data comparison. Never uses the current share's data
/// cache as confirmation and never replays an unacknowledged write.
package struct ShareVerification: Sendable {
  package struct Sample: Sendable {
    package let bytes: Int64
    package let checksum: String
    fileprivate init(
      _ path: URL, _ stamp: FileStamp, progress: @escaping @Sendable (Double) -> Void
    ) throws {
      bytes = stamp.modified.bytes
      let hash = try fileDigest(
        path, noLinks: true, progress: progress,
        accepting: { FileStamp($0) == stamp })
      try stamp.recheck(path)
      checksum = hash.map { String(format: "%02x", $0) }.joined()
    }
  }
  package let local: Sample
  package let remote: Sample
  package var identical: Bool { local.bytes == remote.bytes && local.checksum == remote.checksum }

  package enum Phase: Sendable {
    case local(Double)
    case mounting
    case remote(Double)
    case ejecting
  }

  private static var changed: Failure { Failure(L("Arquivo modificado durante a cópia.")) }
  private static var invalid: Failure {
    Failure(L("Selecione um arquivo deste volume e uma cópia em um disco local."))
  }

  fileprivate struct FileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let modified: EditSession.Stamp
    let seconds: Int
    let nanos: Int
    let kind: mode_t
    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      modified = EditSession.Stamp(info)
      seconds = info.st_ctimespec.tv_sec
      nanos = info.st_ctimespec.tv_nsec
      kind = info.st_mode & S_IFMT
    }
    init(at file: URL) throws {
      var info = stat()
      guard file.isFileURL, lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG
      else { throw invalid }
      self.init(info)
    }
    func recheck(_ url: URL) throws {
      guard try Self(at: url) == self else { throw changed }
    }
  }

  private struct Volume: Equatable, Sendable {
    let device: dev_t
    let fsid0: Int32
    let fsid1: Int32
    let source: String
    init(_ url: URL, kind: Provider, requireReadOnly: Bool = false) throws {
      var fs = statfs()
      var info = stat()
      guard kind.native, url.isFileURL, statfs(url.path, &fs) == 0, lstat(url.path, &info) == 0,
        info.st_mode & S_IFMT == S_IFDIR,
        !requireReadOnly || (fs.f_flags & UInt32(MNT_RDONLY)) != 0
      else { throw invalid }
      let type = withUnsafeBytes(of: fs.f_fstypename) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      let root = withUnsafeBytes(of: fs.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      guard type == (kind == .smb ? "smbfs" : "nfs"),
        URL(fileURLWithPath: root).standardizedFileURL.path == url.standardizedFileURL.path
      else { throw invalid }
      device = info.st_dev
      fsid0 = fs.f_fsid.val.0
      fsid1 = fs.f_fsid.val.1
      source = try VerificationMount.source(of: fs)
    }
  }

  // Foundation can shorten /private/var back to /var even after
  // resolvingSymlinksInPath. O_NOFOLLOW_ANY needs the actual directory.
  static func directoryPath(_ url: URL) throws -> URL {
    guard url.isFileURL, let value = realpath(url.path, nil) else { throw invalid }
    defer { free(value) }
    return URL(fileURLWithFileSystemRepresentation: value, isDirectory: true, relativeTo: nil)
  }

  package static func relative(_ file: URL, under volume: URL) throws -> String {
    let prefix = volume.standardizedFileURL.path + "/"
    let path = file.standardizedFileURL.path
    guard file.isFileURL, volume.isFileURL, path.utf8.starts(with: prefix.utf8) else {
      throw invalid
    }
    let name = String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    guard !name.isEmpty, try pathParts(name).joined(separator: "/") == name else { throw invalid }
    return name
  }

  @concurrent package static func compare(
    profile: Profile, on volume: URL, file: URL, with reference: URL,
    progress: @escaping @Sendable (Phase) -> Void = { _ in }
  ) async throws -> Self {
    try Task.checkCancellation()
    let current = try Volume(volume, kind: profile.kind)
    let name = try relative(file, under: volume)
    let selected = try FileStamp(at: file)
    guard selected.device == current.device, reference.isFileURL else { throw invalid }
    // Resolve the Mac's /var and /tmp aliases, never the selected filename.
    let local = try directoryPath(reference.deletingLastPathComponent())
      .appendingPathComponent(reference.lastPathComponent, isDirectory: false)
    let original = try FileStamp(at: local)
    var fs = statfs()
    guard statfs(local.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
      original.device != current.device
    else { throw invalid }
    progress(.local(0))
    let a = try Sample(local, original) { progress(.local($0)) }
    try Task.checkCancellation()
    let mount = try VerificationMount.create(in: VerificationMount.base())
    let result: Result<Self, Error>
    do {
      progress(.mounting)
      let check = try await mount.attach(profile)
      let receipt = try Volume(check, kind: profile.kind, requireReadOnly: true)
      guard receipt.source == current.source, receipt.device != current.device else {
        throw invalid
      }
      try Task.checkCancellation()
      let remote = mount.point.appendingPathComponent(name, isDirectory: false)
      let recorded = try FileStamp(at: remote)
      guard recorded.device == receipt.device else { throw invalid }
      progress(.remote(0))
      let b = try Sample(remote, recorded) { progress(.remote($0)) }
      try original.recheck(local)
      try selected.recheck(file)
      guard try Volume(volume, kind: profile.kind) == current,
        try Volume(check, kind: profile.kind, requireReadOnly: true) == receipt
      else { throw changed }
      result = .success(Self(local: a, remote: b))
    } catch { result = .failure(error) }
    progress(.ejecting)
    try await mount.close()
    try Task.checkCancellation()
    return try result.get()
  }

  @concurrent package static func recoverAbandoned() async -> Int {
    guard let base = try? VerificationMount.base() else { return 0 }
    return await VerificationMount.recover(in: base)
  }
}
