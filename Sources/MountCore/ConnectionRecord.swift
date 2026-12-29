import Foundation

/// The two sides of an interrupted menu update. Only encoded menu summaries
/// belong here. Credentials stay in the Keychain. No previous list is kept
/// once an edit has been committed.
package struct ConnectionRecord: Codable, Equatable, Sendable {
  package let current: Data?
  package let preparing: Data?
  package init(current: Data?, preparing: Data? = nil) {
    self.current = current
    self.preparing = preparing
  }

  private static func file(in folder: URL) -> URL {
    folder.appendingPathComponent("Index.plist", isDirectory: false)
  }

  package static func read(in folder: URL) throws -> ConnectionRecord? {
    let url = file(in: folder)
    var info = stat()
    if lstat(folder.path, &info) != 0 && errno == ENOENT { return nil }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0
    else {
      throw Failure(L("Não foi possível abrir os perfis salvos."))
    }
    if lstat(url.path, &info) != 0 && errno == ENOENT { return nil }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
      info.st_mode & 0o077 == 0
    else {
      throw Failure(L("Não foi possível abrir os perfis salvos."))
    }
    return try DiskState.read(
      Self.self, from: url, maximumBytes: 16 << 20, allowLegacy: { _ in false })
  }

  package func save(in folder: URL) throws {
    guard (current?.count ?? 0) <= 7 << 20, (preparing?.count ?? 0) <= 7 << 20 else {
      throw Failure(L("A lista de conexões excede o limite de tamanho."))
    }
    try DiskState.write(self, to: Self.file(in: folder), durable: true)
  }

  package struct Reservation: Sendable {
    fileprivate let lease: ExclusiveLease
    package func validate(in folder: URL) throws {
      guard lease.holdsDirectory(at: folder.path) else {
        throw Failure(L("A lista de conexões mudou. Recarregue para usar a versão mais recente."))
      }
    }
    package func finish() { lease.finish() }
  }

  /// Recovery re-reads the reviewed accounts while excluding other editors.
  /// The nonblocking lease can cross suspension points without tying up a thread.
  @concurrent package static func reserve(in folder: URL) async throws -> Reservation {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) {
      try Task.checkCancellation()
      return try acquire(in: folder)
    }
  }

  /// Serialize app instances without a process, timer or descriptor at rest.
  package static func locked<T>(in folder: URL, _ operation: () throws -> T) throws -> T {
    let reservation = try acquire(in: folder)
    defer { reservation.finish() }
    return try operation()
  }

  private static func acquire(in folder: URL) throws -> Reservation {
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(
      folder.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY | O_EXLOCK | O_NONBLOCK)
    var info = stat()
    guard fd >= 0 else {
      throw Failure(L("Não foi possível reservar a lista para edição. Tente novamente."))
    }
    let lease = ExclusiveLease(fd)
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
      lease.finish()
      throw Failure(L("Não foi possível abrir os perfis salvos."))
    }
    return Reservation(lease: lease)
  }
}
