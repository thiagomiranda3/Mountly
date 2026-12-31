import Foundation

extension Remote {
  func s3RenameRevision(
    _ path: String, entry: Entry, check: () throws -> Void
  ) throws -> S3RenameRevision {
    guard p.kind == .s3, readSession != nil, BatchNameFolder.eligible(entry),
      BatchNameOperation.renameS3.acceptsVersion(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else { throw BatchNameFolder.unavailable }
    return try relocationRevision(path, entry: entry, check: check)
  }

  /// The writer already sealed the original and recorded a durable intent.
  /// A copy is never permission to delete a different source version. No
  /// rollback or automatic retry is safe once the copy is on the wire.
  func renameReviewedS3(
    _ pair: BatchNameFolder.Pair, in directories: BatchDirectories, expected: Data,
    pinned: S3RenameRevision, session: Storage.ReadSession, protect: () throws -> Void,
    check: () throws -> Void
  ) throws {
    let source = pair.source(in: directories.source)
    let destination = pair.destination(in: directories.source)
    try check()
    try protect()
    let operation = S3Relocation(source, entry: pair.from, to: destination, original: pinned)
    readSession = nil
    let copy = try copyS3(
      source, destination, entry: pair.from, reviewed: (expected, session, directories),
      relocating: operation,
      check: check)
    readSession = session
    #if DEBUG
      onWriteStage?("s3RenameCopied")
    #endif
    try requireRenamePair(pair, copy: copy, in: directories, check: check)
    try check()
    try protect()
    readSession = nil
    try deleteS3(source, entry: pair.from, expectedVersion: pinned.version) {
      try check()
      try protect()
    }
    readSession = session
    #if DEBUG
      onWriteStage?("s3RenameDeleted")
    #endif
    try operation.confirmSource(on: self, underMarker: true)
    guard try batchS3Digest(destination, copy, check: check) == expected else {
      throw BatchNameFolder.changed
    }
    try operation.confirmCopy(copy, on: self)
    guard
      try BatchNameRecord.singleEntry(pair, directories.read(check: check) { try list($0) }.source)
        == copy
    else { throw BatchNameFolder.changed }
    try check()
    try protect()
  }

  private func requireRenamePair(
    _ pair: BatchNameFolder.Pair, copy: Entry, in directories: BatchDirectories,
    check: () throws -> Void
  ) throws {
    let entries = try directories.read(check: check) { try list($0) }.source
    guard BatchNameRecord.Copies(pair, entries: entries)?.duplicate == copy else {
      throw BatchNameFolder.changed
    }
    for path in [pair.source(in: directories.source), pair.destination(in: directories.source)] {
      try check()
      if let marker = EditorSignal(path, profile: p, reviewingBatch: true),
        marker.present(in: entries)
      {
        throw marker
      }
    }
  }
}
