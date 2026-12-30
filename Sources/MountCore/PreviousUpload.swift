import Foundation

/// Independent evidence of the last contents of a path before a rename.
/// Keep this separate from locations so a lost receipt does not prevent
/// manual inspection of the server or release of a witnessed claim.
struct PreviousReceipt: Codable, Sendable, Equatable {
  let transaction: UUID
  let edit: Data
  let size: Int64
  let digest: Data
  static func location(_ folder: URL) -> URL { folder.appendingPathComponent("previous.plist") }
}

extension Journal {
  /// Called only after comparing a fresh read of the original against the
  /// reviewed version. The original must remain in place if sealing fails.
  func recordPrevious(
    profile: Profile, transaction: UUID, edit: Data, size: Int64, digest: Data
  ) throws {
    let item = try PendingUpload(folder: folder)
    guard profile.kind.usesRename || profile.kind == .dav, item.matches(profile),
      item.state == "uploading", item.sealedUpload == edit, size >= 0, digest.count == 32,
      let names = item.locations, names.transaction == transaction, names.backup != nil
    else { throw Failure(L("Registro incompleto.")) }
    let receipt = PreviousReceipt(transaction: transaction, edit: edit, size: size, digest: digest)
    try DiskState.write(
      receipt, to: PreviousReceipt.location(folder), durable: true, exclusive: true)
    try files.remember("previous.plist")
  }
}

struct DownloadProof: Sendable {
  let path: String
  let size: Int64
  let digest: Data
  let reviewed: OfflineServerCopy?
  let validate: @Sendable () throws -> Void

  init(
    path: String, size: Int64, digest: Data, reviewed: OfflineServerCopy? = nil,
    validate: @escaping @Sendable () throws -> Void
  ) {
    self.path = path
    self.size = size
    self.digest = digest
    self.reviewed = reviewed
    self.validate = validate
  }

  var mismatch: Failure { reviewed == nil ? Self.unavailable : OfflineServerCopy.changed }
  static var unavailable: Failure {
    Failure(L("Não foi possível confirmar a versão anterior. O destino foi preservado."), 412)
  }
}

extension PendingUpload {
  func previousReceipt(for profile: Profile) -> PreviousReceipt? {
    guard profile.kind.usesRename || profile.kind == .dav, sameTarget(profile),
      let names = locations, names.backup != nil,
      let receipt = try? DiskState.read(
        PreviousReceipt.self, from: PreviousReceipt.location(id), allowLegacy: { _ in false }),
      receipt.transaction == names.transaction, receipt.edit == sealedUpload,
      receipt.size >= 0, receipt.digest.count == 32
    else { return nil }
    return receipt
  }

  package func canSavePrevious(using profile: Profile) -> Bool {
    previousReceipt(for: profile) != nil
  }

  /// Read-only recovery. A path, timestamp or matching ETag is not enough.
  /// A valid receipt can rescue the original even with a damaged local edit.
  @concurrent package func savePrevious(
    using storage: Storage, to destination: URL, control: DownloadControl,
    approval: CopyApproval? = nil, progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let profile = storage.profile
    let session = storage.sessionGeneration
    guard let receipt = previousReceipt(for: profile), let backup = locations?.backup,
      !path.isEmpty, try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8)
    else { throw DownloadProof.unavailable }
    let ticket = try MutationGuard.shared.reserve(profile, [path, backup])
    defer { MutationGuard.shared.release(ticket) }
    let proof = DownloadProof(path: backup, size: receipt.size, digest: receipt.digest) {
      try storage.checkReadSession(session)
      let current = try PendingUpload(folder: id)
      guard current == self, current.previousReceipt(for: profile) == receipt,
        current.locations?.backup?.utf8.elementsEqual(backup.utf8) == true
      else { throw DownloadProof.unavailable }
    }
    try await storage.download(
      backup, to: destination, control: control, batchEntry: nil, verifiedCopy: true,
      required: proof, approval: approval, progress: progress)
  }
}
