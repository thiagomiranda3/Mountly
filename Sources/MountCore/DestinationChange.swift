import Foundation

extension Profile {
  /// Use the same byte-level destination as recovery. Canonically equivalent
  /// Swift strings can still designate different objects on the server.
  package func checkDestinationChange(
    from previous: Profile, disks: URL = EditSession.root, uploads: URL = Journal.root
  ) throws {
    guard id == previous.id else {
      throw Failure(L("A conexão mudou. Abra novamente os detalhes antes de continuar."))
    }
    guard awsProfile != previous.awsProfile || recoveryTarget("") != previous.recoveryTarget("")
    else { return }
    if try EditSession.hasStoredFiles(id, base: disks) {
      throw Failure(L("Há um disco de edição salvo. Crie outra conexão para mudar o destino."))
    }
    if try Journal.hasPending(id, base: uploads) {
      throw Failure(
        L("Há envios pendentes. Resolva-os ou crie outra conexão para mudar o destino."))
    }
  }
}

extension EditSession {
  /// For mutations only. A missing base.plist alone cannot rule out an
  /// interrupted preparation, a surviving shadow or archived originals.
  package static func hasStoredFiles(_ id: UUID, base: URL = root) throws -> Bool {
    try Journal.hasStoredFiles(id, base: base) { name, directory in
      switch name {
      case "session.lock":
        let path = directory.appendingPathComponent(name).path
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else {
          return true
        }
        let fd = Darwin.open(path, O_RDONLY | O_SHLOCK | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var held = stat()
        return fstat(fd, &held) != 0 || CopyNode(held) != CopyNode(info) || held.st_size != 0
      case "Originals":
        let folder = directory.appendingPathComponent(name)
        guard let original = try Journal.checkedDirectory(at: folder.path) else {
          throw Journal.unavailable
        }
        return try CheckedDirectory.contains(folder, initial: original) {
          Journal.pendingItem($0, in: folder)
        }
      default:
        return Journal.pendingItem(name, in: directory)
      }
    }
  }
}
