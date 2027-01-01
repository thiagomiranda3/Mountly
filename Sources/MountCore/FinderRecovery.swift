import Foundation

/// An identity for one failed PUT. Keep only the sealed journal record, never
/// an open volume, a network session or a second copy of the upload.
package struct FinderRecovery: Sendable {
  private let record: PendingUpload
  package let bytes: Int64

  init?(verified record: PendingUpload, bytes: Int64) {
    guard bytes >= 0, record.canRecover, record.sealedUpload?.count == 32,
      record.attributesCopyName == nil, !record.path.isEmpty,
      let name = record.path.remoteName, !name.hasPrefix("._")
    else { return nil }
    self.record = record
    self.bytes = bytes
  }

  package func matches(_ profile: UUID, path: String) -> Bool {
    record.id.deletingLastPathComponent().lastPathComponent == profile.uuidString
      && record.path.utf8.elementsEqual(path.utf8)
  }

  package var suggestedName: String {
    PendingUpload.recoveredNames(for: record.path.remoteName ?? L("Recuperado")).document
  }

  package static var changed: Failure {
    Failure(L("A pendência mudou. Abra “Ver pendências” para conferir a versão disponível."))
  }

  /// The general salvage action can also recover partial payloads. This
  /// shortcut must publish only the bytes described in the selected warning.
  package func export(to url: URL, in folder: LocalCopyFolder) throws {
    try Task.checkCancellation()
    guard try PendingUpload(folder: record.id) == record else { throw Self.changed }
    _ = try PendingUpload.copyPayload(record.file, to: url, in: folder) { source in
      guard source.digest == record.sealedUpload, source.bytes == bytes,
        try PendingUpload(folder: record.id) == record
      else { throw Self.changed }
    }
  }
}

#if DEBUG
  extension FinderRecovery {
    package static func fixture(_ profile: Profile, path: String, data: Data) throws -> Self {
      guard Journal.root.lastPathComponent == "TestPending", profile.kind == .demo,
        CommandLine.arguments.contains("--smoke-test")
      else { throw changed }
      let log = try Journal(profile: profile, path: path, size: Int64(data.count), version: "")
      let writer = try JournalWriter(log)
      try writer.write(contentsOf: data)
      try writer.finish()
      try log.beginUpload(log.files.verifiedDigest(log.file))
      try log.record("conflict")
      guard let copy = try Self(verified: PendingUpload(folder: log.folder), bytes: writer.count)
      else { throw changed }
      return copy
    }
  }
#endif
