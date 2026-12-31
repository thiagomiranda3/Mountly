import CryptoKit
import Foundation

extension Remote {
  func ftpCommand(_ commands: [String]) throws {
    try call(p.url("", directory: true), method: "HEAD", quote: commands)
  }

  // Runs synchronously on the owning transport queue.
  // Always bypass read caches for content proofs.
  func digest(
    _ path: String, entry: Entry, retaining: DigestCopy? = nil,
    verifying ranges: [DigestTransfer.RangeProof] = [], check: () throws -> Void = {}
  ) throws -> Data {
    guard !entry.directory, entry.size >= 0 else { throw Failure(L("Arquivo inválido.")) }
    if !ranges.isEmpty
      || (entry.size > DigestTransfer.block && (p.kind.usesRename || p.kind == .dav))
    {
      return try streamDigest(
        path, entry: entry, retaining: retaining, verifying: ranges, check: check)
    }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < entry.size {
      try check()
      let n = min(DigestTransfer.block, Int(entry.size - offset))
      let bytes = try read(path, entry: entry, at: offset, count: n)
      guard bytes.count == n else { throw Failure(L("Leitura incompleta."), 502) }
      try retaining?.handle.write(contentsOf: bytes)
      hash.update(data: bytes)
      offset += Int64(n)
    }
    let digest = Data(hash.finalize())
    retaining?.record(digest)
    return digest
  }

  /// Proof before a replacement, rollback or acknowledgement. A DAV
  /// listing token can be unquoted. Test the proposed strong validator
  /// against the actual response, including a zero-byte one. A writer
  /// may borrow a read session for its S3 proof only during this GET.
  func publicationDigest(
    _ path: String, entry: Entry, verifying ranges: [DigestTransfer.RangeProof] = [],
    reading session: Storage.ReadSession? = nil, check: () throws -> Void
  ) throws -> Data {
    if p.kind == .dav {
      guard let candidate = entry.davRetentionProbe else { throw FinderVersions.documentChanged }
      return try digestDAVFile(path, entry: candidate, verifying: ranges, check: check)
    }
    guard p.kind == .s3, let session else {
      return try digest(path, entry: entry, verifying: ranges, check: check)
    }
    guard session.owner.profile.id == p.id, entry.versioned else {
      throw FinderVersions.documentChanged
    }
    let previous = readSession
    readSession = session
    defer { readSession = previous }
    if entry.size == 0 {
      guard ranges.isEmpty else { throw FinderVersions.documentChanged }
      return try digestEmptyWebFile(path, entry: entry, check: check)
    }
    return try streamDigest(path, entry: entry, retaining: nil, verifying: ranges, check: check)
  }

  /// One response for the complete file, including any retained copy.
  /// A later range can belong to a different version on a server that
  /// reuses a validator. Discard interrupted transfers without splicing.
  func streamDigest(
    _ path: String, entry: Entry, retaining: DigestCopy?,
    verifying ranges: [DigestTransfer.RangeProof] = [], check: () throws -> Void
  ) throws -> Data {
    guard !entry.directory, entry.size > 0 else { throw DigestTransfer.incomplete }
    try check()
    // channel_run invokes and clears the callback synchronously. Keep
    // the original session guard alive only through this transfer.
    return try withoutActuallyEscaping(check) { check in
      let proof = DigestTransfer(
        expected: Int(entry.size), retaining: retaining?.handle, verifying: ranges, check: check)
      defer { retaining?.record(proof.written) }
      let headers = entry.versioned ? ["If-Match: " + entry.etag] : []
      try call(
        p.url(path), headers: headers, count: proof.expected, fullSize: entry.size,
        version: entry.versioned ? entry.etag : nil, proof: proof)
      guard let digest = proof.digest else { throw DigestTransfer.incomplete }
      readBytes += entry.size
      return digest
    }
  }

  /// This is not compare-and-swap. Keep the replaced file on the server, even when
  /// another writer preserved the timestamp and length. Never replay a failed rename.
  func stagedPut(
    _ path: String, source: URL, previous: Entry?, snapshot: UploadSnapshot, baseline: Data?,
    locations: WriteLocations?,
    recordOriginal: (Int64, Data) throws -> Void,
    check: () throws -> Void
  )
    throws
  {
    let folder = parent(path)
    let transaction = (locations?.transaction ?? UUID()).uuidString
    let temporaryName = "Mountly-upload-" + transaction + ".partial"
    let backupName = locations?.backup?.remoteName ?? "Mountly-backup-" + transaction
    let temp = folder.appendingRemote(temporaryName)
    let backup = folder.appendingRemote(backupName)
    let bytes = snapshot.size
    let content = snapshot.digest
    guard let name = path.remoteName else {
      throw Failure(L("Arquivo inválido."))
    }
    if p.kind == .sftp { _ = try sshArgument(path) }
    if p.kind == .dav, let previous { _ = try previous.writeValidator(.dav) }
    try check()
    let original =
      try baseline ?? previous.map { try publicationDigest(path, entry: $0, check: check) }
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
    try call(
      p.url(temp), headers: p.kind == .dav ? ["If-None-Match: *"] : [],
      upload: source, snapshot: snapshot)
    #if DEBUG
      onWriteStage?("staged")
    #endif
    try check()
    // The UUID prevents accidental collisions. It is not proof of ownership.
    // Leave an unconfirmed stage in place, even on transports with DELETE.
    let listing = try list(folder)
    let editor = EditorSignal(path, profile: p)
    if let editor, editor.present(in: listing) { throw editor }
    guard lookup(listing, name) == previous,
      let staged = lookup(listing, temporaryName), !staged.directory, staged.size == bytes
    else { throw changed }
    if p.kind == .dav { _ = try staged.writeValidator(.dav) }
    if let previous {
      // Do not displace a good original for a known bad upload, even if the
      // upload could subsequently be repaired or rolled back.
      try verifyStage(temp, staged: staged, content: content, check: check)
      guard let original, try publicationDigest(path, entry: previous, check: check) == original
      else {
        throw changed
      }
      try check()
      try recordOriginal(previous.size, original)
    }

    _ = try publishStage(
      temp, staged: staged, content: content, to: path, replacing: previous,
      original: original, backup: backup, transaction: transaction, editor: editor,
      check: check)
  }

  private func verifyStage(
    _ temp: String, staged: Entry, content: Data, reading session: Storage.ReadSession? = nil,
    check: () throws -> Void
  ) throws {
    try check()
    guard try publicationDigest(temp, entry: staged, reading: session, check: check) == content
    else {
      throw Failure(
        L("O conteúdo enviado não foi confirmado. A cópia local foi preservada."), 502)
    }
    try check()
  }

  /// A stage may have been uploaded by Mountly or saved by AppKit on
  /// this same volume. In both cases verify the displaced bytes, publish
  /// to a vacant name and never retry a rename after an uncertain reply.
  func publishStage(
    _ temp: String, staged: Entry, content: Data, to path: String, replacing previous: Entry?,
    original: Data?, backup: String, transaction: String, editor: EditorSignal?,
    moveContext: (root: URL, session: Storage.ReadSession)? = nil,
    check: () throws -> Void
  ) throws -> Entry? {
    let folder = parent(path)
    let changed = Failure(L("O destino mudou durante o envio."), 412)
    guard let name = path.remoteName, let backupName = backup.remoteName,
      parent(backup).utf8.elementsEqual(folder.utf8)
    else { throw changed }
    func lookup(_ entries: [Entry], _ key: String) -> Entry? {
      entries.first { $0.name == key }
    }
    func movedBackup() throws -> Entry? {
      if p.kind == .dav {
        // MOVE can change the validator. Request the exact new name without
        // conditioning it on the old ETag. The final MOVE still lists the
        // folder afresh to recheck the backup, stage and destination.
        if let item = try davFileIfSupported(backup) { return item }
        try check()
      }
      return try lookup(list(folder), backupName)
    }
    var confirmed: Entry?
    // A failed first rename (including a missing reply) does not establish
    // that any file now occupying the backup name was put there by us.
    var originalMoved = false
    do {
      if let previous {
        try check()
        #if DEBUG
          onWriteStage?("moving")
        #endif
        try move(
          path, backup, entry: previous, editor: editor, moveContext: moveContext, check: check)
        originalMoved = true
        #if DEBUG
          onWriteStage?("moved")
        #endif
      }
      #if DEBUG
        try beforePublish?(path)
      #endif
      try check()
      var saved: Entry?
      if let previous {
        guard let item = try movedBackup(), !item.directory,
          item.size == previous.size,
          try publicationDigest(backup, entry: item, reading: moveContext?.session, check: check)
            == original
        else { throw changed }
        saved = item
      }
      // Other programs can reuse length, timestamp and even the DAV ETag
      // while we are checking the backup. Re-read the staged bytes now.
      try verifyStage(
        temp, staged: staged, content: content, reading: moveContext?.session, check: check)
      confirmed = try move(
        temp, path, entry: staged, preserving: saved, editor: editor, moveContext: moveContext,
        check: check)
      #if DEBUG
        onWriteStage?("published")
      #endif
    } catch {
      // A lost reply can mean publication succeeded. Only restore a verified
      // original to a vacant name, and never cross a session boundary.
      if originalMoved, let previous, let original, (try? check()) != nil,
        let listing = try? list(folder),
        lookup(listing, name) == nil, let saved = lookup(listing, backupName),
        !saved.directory, saved.size == previous.size,
        (try? publicationDigest(backup, entry: saved, reading: moveContext?.session, check: check))
          == original
      {
        _ = try? move(backup, path, entry: saved, moveContext: moveContext, check: check)
      }
      let marker = error as? EditorSignal
      if let marker, !originalMoved { throw marker }
      // A lock may have appeared after the preflight. The first MOVE
      // may already have completed. Keep the publication unconfirmed.
      let warning: String
      if p.kind == .dav, (error as? Failure)?.status == 423 {
        warning = L("O servidor WebDAV informou um bloqueio durante a publicação.") + "\n"
      } else {
        warning = marker.map { $0.conflict.message + "\n" } ?? ""
      }
      throw Failure(
        warning + L("Publicação sem confirmação. Confira a pasta e a cópia ") + transaction + ".",
        502)
    }
    // Even an empty backup could be filled between LIST and an unconditional
    // delete. Keep it under the same recovery policy as all other backups.
    return confirmed
  }
}
