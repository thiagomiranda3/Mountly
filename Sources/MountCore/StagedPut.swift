import CryptoKit
import Foundation

extension Remote {
  func ftpCommand(_ commands: [String]) throws {
    try call(p.url("", directory: true), method: "HEAD", quote: commands)
  }

  // Called only from the volume queue while a mutation is reserved.
  // Always bypass read caches for content proofs.
  func digest(_ path: String, entry: Entry, check: () throws -> Void = {}) throws -> Data {
    guard !entry.directory, entry.size >= 0 else { throw Failure(L("Arquivo inválido.")) }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < entry.size {
      try check()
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
  func stagedPut(
    _ path: String, source: URL, previous: Entry?, content: Data, baseline: Data?,
    transaction id: UUID,
    check: () throws -> Void
  )
    throws
  {
    let folder = parent(path)
    let transaction = id.uuidString
    let temporaryName = "Mountly-upload-" + transaction + ".partial"
    let backupName = "Mountly-backup-" + transaction
    let temp = folder.appendingRemote(temporaryName)
    let backup = folder.appendingRemote(backupName)
    let bytes = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64
    guard let bytes, let name = path.split(separator: "/").last else {
      throw Failure(L("Arquivo inválido."))
    }
    if p.kind == .sftp { _ = try sshArgument(path) }
    if p.kind == .dav, let previous { _ = try previous.writeValidator(.dav) }
    let original = try baseline ?? previous.map { try digest(path, entry: $0) }
    let changed = Failure(L("O destino mudou durante o envio."), 412)
    func lookup(_ entries: [Entry], _ key: String) -> Entry? {
      entries.first { $0.name == key }
    }
    // A DAV server may truncate a live file as soon as PUT begins. Only
    // send the body to a fresh name, even when the server accepts If-Match.
    try check()
    #if DEBUG
      onWriteStage?("staging")
    #endif
    try call(p.url(temp), headers: p.kind == .dav ? ["If-None-Match: *"] : [], upload: source)
    #if DEBUG
      onWriteStage?("staged")
    #endif
    let staged: Entry
    do {
      let probe =
        try p.kind == .dav
        ? lookup(list(folder), temporaryName) : Entry(name: temporaryName, size: bytes)
      guard let item = probe, !item.directory, item.size == bytes,
        try digest(temp, entry: item) == content
      else {
        throw Failure(
          L("O conteúdo enviado não foi confirmado. A cópia local foi preservada."), 502)
      }
      if p.kind == .dav { _ = try item.writeValidator(.dav) }
      if let previous, try digest(path, entry: previous) != original { throw changed }
      let listing = try list(folder)
      guard lookup(listing, String(name)) == previous,
        let uploaded = lookup(listing, temporaryName),
        !uploaded.directory, uploaded.size == bytes, p.kind != .dav || uploaded == item
      else {
        throw changed
      }
      staged = uploaded
      try check()
    } catch {
      // On DAV a failed validation may mean the temporary no longer belongs to us.
      if p.kind.usesRename { try? delete(temp, entry: Entry(name: temp)) }
      throw error
    }

    do {
      if let previous {
        #if DEBUG
          onWriteStage?("moving")
        #endif
        try move(path, backup, entry: previous, check: check)
        #if DEBUG
          onWriteStage?("moved")
        #endif
        // A MOVE may change the DAV validator. Read using the backup's
        // actual version, never the old URL's tag.
        let backupEntry = try p.kind == .dav ? lookup(list(folder), backupName) : previous
        guard let saved = backupEntry, !saved.directory,
          saved.size == previous.size, try digest(backup, entry: saved) == original
        else { throw changed }
      }
      let latest = try list(folder)
      guard lookup(latest, String(name)) == nil, lookup(latest, temporaryName) == staged,
        previous == nil || lookup(latest, backupName)?.size == previous?.size
      else { throw changed }
      #if DEBUG
        try beforePublish?(path)
      #endif
      try check()
      try move(temp, path, entry: staged, check: check)
      #if DEBUG
        onWriteStage?("published")
      #endif
    } catch {
      // A lost reply can mean publication succeeded. Inspect the directory
      // before restoring the old name, and never overwrite a visible replacement.
      if let previous, let original, let listing = try? list(folder),
        lookup(listing, String(name)) == nil, let saved = lookup(listing, backupName),
        !saved.directory, saved.size == previous.size,
        (try? digest(backup, entry: saved)) == original,
        let current = try? list(folder), lookup(current, String(name)) == nil,
        lookup(current, backupName) == saved
      {
        try? move(backup, path, entry: saved)
      }
      throw Failure(
        L("Publicação sem confirmação. Confira a pasta e a cópia ") + transaction + ".", 502)
    }
    if previous?.size == 0,
      let old = try? list(folder).first(where: { $0.name == backupName }),
      !old.directory, old.size == 0
    {
      // macOS creates a zero-byte placeholder before the actual upload.
      try? delete(backup, entry: old)
    }
  }
}
