import Foundation

extension Remote {
  func ftpCommand(_ commands: [String]) throws {
    try call(p.url("", directory: true), method: "HEAD", quote: commands)
  }

  /// This is not compare-and-swap. Keep the replaced file on the server, even when
  /// another writer preserved the timestamp and length. Never replay a failed rename.
  func stagedPut(_ path: String, source: URL, previous: Entry?) throws {
    let folder = parent(path)
    let transaction = UUID().uuidString
    let temp = folder.appendingRemote("Mountly-upload-" + transaction + ".partial")
    let backup = folder.appendingRemote("Mountly-backup-" + transaction)
    let bytes = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64
    guard let bytes, let name = path.split(separator: "/").last else {
      throw Failure(L("Arquivo inválido."))
    }
    let staged = Entry(name: temp, size: bytes)
    if p.kind == .sftp { _ = try sshArgument(path) }
    try call(p.url(temp), upload: source)
    do {
      let listing = try list(folder)
      let actual = listing.first { $0.name == String(name) }
      guard actual == previous else { throw Failure(L("O destino mudou durante o envio."), 412) }
      guard
        listing.contains(where: {
          $0.name == "Mountly-upload-" + transaction + ".partial" && $0.size == bytes
        })
      else {
        throw Failure(L("Não foi possível validar o tamanho do envio."), 502)
      }
    } catch {
      try? delete(temp, entry: staged)
      throw error
    }

    if let previous { try move(path, backup, entry: previous) }
    do {
      try move(temp, path, entry: staged)
    } catch {
      // A lost reply can mean publication succeeded. Inspect the directory
      // before restoring the old name, and never overwrite a visible replacement.
      if let previous, let listing = try? list(folder),
        !listing.contains(where: { $0.name == String(name) }),
        listing.contains(where: { $0.name == "Mountly-backup-" + transaction })
      {
        try? move(backup, path, entry: previous)
      }
      throw Failure(
        L("Publicação sem confirmação. Confira a pasta e a cópia ") + transaction + ".", 502)
    }
    if let previous {
      // macOS creates a zero-byte placeholder before the actual upload.
      if previous.size == 0,
        let old = try? list(folder).first(where: { $0.name == "Mountly-backup-" + transaction }),
        old.size == 0
      {
        try? delete(backup, entry: old)
      }
    }
  }
}
