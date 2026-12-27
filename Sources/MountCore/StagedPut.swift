import CryptoKit
import Foundation

extension Remote {
  func ftpCommand(_ commands: [String]) throws {
    try call(p.url("", directory: true), method: "HEAD", quote: commands)
  }

  // Called only from the volume queue while a mutation is reserved.
  // Always bypass read caches for content proofs.
  func digest(_ path: String, entry: Entry) throws -> Data {
    guard !entry.directory, entry.size >= 0 else { throw Failure(L("Arquivo inválido.")) }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < entry.size {
      let n = min(4 << 20, Int(entry.size - offset))
      let bytes = try read(path, entry: entry, at: offset, count: n)
      guard bytes.count == n else { throw Failure(L("Leitura incompleta."), 502) }
      hash.update(data: bytes)
      offset += Int64(n)
    }
    return Data(hash.finalize())
  }

  /// This is not compare-and-swap. Keep the replaced file on the server, even when
  /// another writer preserved the timestamp and length. Never replay a failed rename.
  func stagedPut(_ path: String, source: URL, previous: Entry?, content: Data, baseline: Data?)
    throws
  {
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
    let original = try baseline ?? previous.map { try digest(path, entry: $0) }
    let changed = Failure(L("O destino mudou durante o envio."), 412)
    try call(p.url(temp), upload: source)
    do {
      guard try digest(temp, entry: staged) == content else {
        throw Failure(
          L("O conteúdo enviado não foi confirmado. A cópia local foi preservada."), 502)
      }
      if let previous, try digest(path, entry: previous) != original { throw changed }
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

    do {
      if let previous {
        try move(path, backup, entry: previous)
        // Detect a change between the check and the first rename. Do not
        // replace a new file that appeared while the public name was free.
        guard try digest(backup, entry: previous) == original else { throw changed }
      }
      let latest = try list(folder)
      guard !latest.contains(where: { $0.name == String(name) }),
        latest.contains(where: {
          $0.name == "Mountly-upload-" + transaction + ".partial" && $0.size == bytes
            && !$0.directory
        }),
        previous == nil
          || latest.contains(where: {
            $0.name == "Mountly-backup-" + transaction && $0.size == previous?.size && !$0.directory
          })
      else { throw changed }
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
