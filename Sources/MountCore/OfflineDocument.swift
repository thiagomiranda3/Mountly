import Foundation

/// Synchronous by design. Darwin's materialization policy belongs to a
/// thread. Never suspend or change a process-wide setting while it is active.
enum OfflineDocument {
  static var unavailable: Failure {
    Failure(
      L(
        "Escolha um arquivo já baixado em um disco local, fora dos volumes do Mountly e sem links."),
      412)
  }

  static var mounted: Failure {
    Failure(L("O arquivo está em um volume do Mountly. Selecione uma cópia salva neste Mac."), 412)
  }

  static var changed: Failure {
    Failure(L("O arquivo mudou durante a conferência. Confira novamente."), 412)
  }

  static func withoutDownloads<T>(_ read: () throws -> T) throws -> T {
    let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let scope = IOPOL_SCOPE_THREAD
    let prior = getiopolicy_np(type, scope)
    let off = IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    if prior == off { return try read() }
    guard
      prior == IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT
        || prior == IOPOL_MATERIALIZE_DATALESS_FILES_ON,
      setiopolicy_np(type, scope, off) == 0
    else { throw unavailable }
    defer { _ = setiopolicy_np(type, scope, prior) }
    return try read()
  }

  private static func comparable(_ input: String) -> String {
    MountTable.comparable(input).lowercased().precomposedStringWithCanonicalMapping
  }

  private static func contains(_ normalized: String, under volume: String) -> Bool {
    let root = comparable(volume)
    return normalized == root || normalized.utf8.starts(with: (root + "/").utf8)
  }

  static func requireUnmanaged(_ path: String, excluding mounts: [URL]) throws {
    let normalized = comparable(path)
    guard !mounts.contains(where: { contains(normalized, under: $0.path) }) else { throw mounted }
  }

  /// A Mountly disk can report MNT_LOCAL while loading data on demand.
  /// Reject it and known network mount points before opening the file.
  static func path(_ file: URL, excluding mounts: [URL]) throws -> String {
    guard file.isFileURL, file.host == nil || file.host == "" || file.host == "localhost",
      file.query == nil, file.fragment == nil, file.user == nil, file.password == nil,
      file.port == nil, file.baseURL == nil, !file.hasDirectoryPath
    else { throw unavailable }
    let name = file.path
    // Foundation preserves encoded separators and NUL in URL.path.
    // A literal percent in a real filename must still round trip once.
    guard let decoded = file.path(percentEncoded: true).removingPercentEncoding,
      name.utf8.elementsEqual(decoded.utf8), name.hasPrefix("/"),
      !name.utf8.contains(0), name.utf8.count < MAXPATHLEN,
      !name.utf8.split(separator: 47).contains(where: {
        $0.elementsEqual("..".utf8) || $0.elementsEqual(".".utf8)
      }), !name.contains("//")
    else { throw unavailable }
    try requireUnmanaged(name, excluding: mounts)
    let normalized = comparable(name)
    for volume in try MountTable.entries() where volume.f_flags & UInt32(MNT_LOCAL) == 0 {
      let point = withUnsafeBytes(of: volume.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      guard !contains(normalized, under: point) else { throw unavailable }
    }
    // The panel and temporary directories can use either system alias.
    return name.utf8.starts(with: "/var/".utf8) || name.utf8.starts(with: "/tmp/".utf8)
      ? "/private" + name : name
  }

  static func read<T>(
    _ file: URL, excluding mounts: [URL], body: (Int32, CopyStamp) throws -> T
  ) throws -> T {
    try Task.checkCancellation()
    return try withoutDownloads {
      let location = try path(file, excluding: mounts)
      let flags = O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
      let probe = Darwin.open(location, O_EVTONLY | flags)
      guard probe >= 0 else { throw unavailable }
      defer { close(probe) }
      var info = stat()
      var fs = statfs()
      guard fstat(probe, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
        info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
        fstatfs(probe, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0
      else { throw unavailable }
      let stamp = try CopyStamp(info)
      let fd = Darwin.open(location, O_RDONLY | flags)
      guard fd >= 0 else { throw unavailable }
      defer { close(fd) }
      guard (try? CopyStamp(fd)) == stamp else { throw changed }
      let result = try body(fd, stamp)
      try Task.checkCancellation()
      let current = Darwin.open(location, O_EVTONLY | flags)
      guard current >= 0 else { throw changed }
      defer { close(current) }
      guard (try? CopyStamp(current)) == stamp, (try? CopyStamp(fd)) == stamp else {
        throw changed
      }
      return result
    }
  }
}

#if DEBUG || MOUNTLY_BENCH
  extension CloudCopyRecord {
    @concurrent package static func expectOfflineExclusion(_ url: URL, mounts: [URL]) async throws {
      do {
        try OfflineDocument.read(url, excluding: mounts) { _, _ in
          throw Failure("Opened a managed file as an offline document")
        }
      } catch let error as Failure
        where error.status == 412
        && error.message == OfflineDocument.mounted.message
      {
        return
      }
    }
  }
#endif

extension CloudCopyIntent {
  func matchesLocal(
    _ file: URL, excluding mounts: [URL], progress: (@Sendable (Double) -> Void)?
  ) throws -> Bool {
    try OfflineDocument.read(file, excluding: mounts) { fd, stamp in
      guard stamp.modified.bytes == size else { return false }
      let accepting: (stat) throws -> Bool = {
        guard (try? CopyStamp($0)) == stamp else { throw OfflineDocument.changed }
        return true
      }
      progress?(0)
      switch destination {
      case .googleDrive, .oneDrive:
        return try fileDigest(descriptor: fd, progress: progress, accepting: accepting)
          == fingerprint
      case .dropbox, .dropboxFolder:
        var digest = DropboxDigest()
        try readStableBytes(descriptor: fd, progress: progress, accepting: accepting) {
          digest.append($0)
        }
        return digest.finishBytes() == fingerprint
      }
    }
  }
}
