import Foundation

extension Profile {
  package var canCheckS3Vault: Bool { kind == .s3 && !usesLocalDisk }

  // This is the raw address shown on the upload receipt. It is not a
  // URL to decode, normalize or visit. Only this mount chooses the server.
  package func vaultAddress(_ prefix: String) -> String {
    (["s3:", "", bucket] + root.remoteParts + [prefix, ""]).joined(separator: "/")
  }

  package func vaultPrefix(_ input: String) throws -> String {
    let source = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let value = source.hasSuffix("/") ? String(source.dropLast()) : source
    let start = "Mountly-"
    guard canCheckS3Vault, let name = value.remoteName, name.hasPrefix(start),
      let uuid = UUID(uuidString: String(name.dropFirst(start.count))),
      name.utf8.elementsEqual((start + uuid.uuidString.lowercased()).utf8),
      value.utf8.elementsEqual(name.utf8)
        || (value + "/").utf8.elementsEqual(vaultAddress(name).utf8)
    else {
      throw Failure(L("Use o nome Mountly-… ou o caminho s3:// da cópia nessa conexão."))
    }
    return name
  }
}

/// This review is independent of the journal. An MV1 value supplied by
/// the user is the only trusted identity for the encrypted collection.
/// The metadata preview is not proof of content, nor permission to write.
package struct S3VaultCheck: Sendable {
  private struct Snapshot: Equatable, Sendable {
    let entries: [String: Entry]
    let parents: Set<String>
    let markers: [String: Data]

    static func read(
      _ prefix: String, using reader: Storage.OfflineReader, control: DownloadControl
    ) async throws -> Self {
      let tree = try await S3VaultListing.read(
        prefix, from: reader, limit: VaultCatalog.maxEntries + 1, control: control)
      // Even an empty selection of files has a receipt and at least
      // one other object. Its encrypted receipt lives directly at root.
      guard tree.entries.count >= 2,
        tree.entries.contains(where: { !$0.value.directory && $0.key.remoteParent == prefix })
      else { throw VaultReference.mismatch }
      var proofs = [String: Data]()
      for (key, entry) in tree.entries where entry.directory {
        try await control.checkpoint()
        proofs[key] = try await reader.vaultMarker(key)
      }
      return Self(entries: tree.entries, parents: tree.parents, markers: proofs)
    }
  }

  package let profileID: UUID
  package let prefix: String
  package let bytes: Int64
  package var count: Int { snapshot.entries.count }
  private let expected: VaultReference
  private let session: Storage.Session
  private let snapshot: Snapshot

  @concurrent package static func review(
    on storage: Storage, location: String, expecting reference: VaultReference,
    control: DownloadControl
  ) async throws -> Self {
    let prefix = try storage.profile.vaultPrefix(location)
    let session = storage.currentSession
    let reader = storage.offlineReader(session: session.generation)
    let snapshot = try await Snapshot.read(prefix, using: reader, control: control)
    var bytes: Int64 = 0
    for entry in snapshot.entries.values {
      guard entry.size <= Int64.max - bytes else { throw VaultCatalog.limit }
      bytes += entry.size
    }
    try control.checkCancelled()
    try storage.checkSession(session)
    return Self(
      profileID: storage.profile.id, prefix: prefix, bytes: bytes,
      expected: reference, session: session, snapshot: snapshot)
  }

  package func requireSource(_ storage: Storage) throws {
    guard storage.profile.id == profileID, storage.profile.canCheckS3Vault else {
      throw S3BatchRecord.mismatched
    }
    try storage.checkSession(session)
  }

  /// Sequences are retained across objects, never across mount sessions.
  /// After a pause, renew the listing and restart only the unfinished file.
  @concurrent package func verify(
    on storage: Storage, control: DownloadControl,
    observe: (@Sendable (Int64, Int64) -> Void)? = nil
  ) async throws {
    try await readContents(on: storage, control: control, saving: nil, observe: observe)
  }

  func readContents(
    on storage: Storage, control: DownloadControl, saving tree: RecoveryTreeStage?,
    observe: (@Sendable (Int64, Int64) -> Void)?
  ) async throws {
    try requireSource(storage)
    let lease = storage.offlineReader(session: session.generation)
    func freshReader() -> Storage.OfflineReader {
      .init(owner: storage, session: session.generation, lane: lease.lane)
    }
    var reader = lease
    func compare(_ current: Storage.OfflineReader) async throws {
      try requireSource(storage)
      let fresh = try await DownloadControl.interruptibleRead(control) {
        try await Snapshot.read(prefix, using: current, control: DownloadControl())
      }
      guard fresh == snapshot else { throw FolderComparison.changed }
      try requireSource(storage)
    }
    var sequence = try await control.review { _ in
      reader = freshReader()
      try await compare(reader)
    }.sequence
    var signature = VaultReference.Inventory()
    var done: Int64 = 0
    let paths = snapshot.parents.union(snapshot.entries.keys)
    for path in paths.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
      try control.checkCancelled()
      let relative = String(path.dropFirst(prefix.count + 1))
      guard let entry = snapshot.entries[path], !entry.directory else {
        try signature.append(relative)
        if let tree {
          try await control.checkpoint()
          try tree.addDirectory(relative)
        }
        continue
      }
      let output = try tree?.writer(for: relative)
      var recorded = false
      defer { if !recorded { output?.discard() } }
      let base = done
      let result = try await control.review { current in
        if current != sequence {
          reader = freshReader()
          try await compare(reader)
        }
        try requireSource(storage)
        let source = reader
        try output?.restart()
        return try await DownloadControl.interruptibleRead(control) {
          try await source.digest(path, entry: entry, retaining: output) { part in
            observe?(base + part, bytes)
          }
        }
      }
      sequence = result.sequence
      try signature.append(relative, file: (entry.size, result.value))
      if let tree, let output {
        try tree.record(relative, file: output, bytes: entry.size)
        recorded = true
      }
      done += entry.size
      observe?(done, bytes)
    }
    try control.checkCancelled()
    try requireSource(storage)
    guard done == bytes, try signature.reference() == expected else {
      throw VaultReference.mismatch
    }
    while true {
      let final = try await control.review { current in
        try requireSource(storage)
        let local = try tree?.verify(
          expecting: expected, using: CopyVerification(control: control, sequence: current))
        if current != sequence { reader = freshReader() }
        try await compare(reader)
        return local
      }
      try control.checkCancelled()
      try requireSource(storage)
      guard let tree, let local = final.value else { return }
      func ready() throws {
        try requireSource(storage)
        guard try control.ready(since: final.sequence) else { throw DownloadPaused() }
      }
      // Publication cannot be retried after a successful rename. Keep it
      // outside the read loop that discards results on a late pause.
      do {
        try tree.finish(local, beforeInstall: ready, validate: ready)
        return
      } catch is DownloadPaused {
        continue
      }
    }
  }
}
