import Foundation

package enum RestoreTier: String, Sendable, CaseIterable {
  case standard = "Standard"
  case bulk = "Bulk"
}

/// A request always refers to the exact account, path and version the user
/// reviewed. HEAD alone cannot protect an unversioned key from replacement.
package struct S3ObjectInfo: Equatable, Sendable {
  package enum State: Sendable, Equatable {
    case online, archived, restoring
    case available(String)
    case unknown
  }
  package let path: String
  package let entry: Entry
  package let storageClass: String
  // Keep synthesized equality for all review fields without normalizing
  // the opaque version returned by S3 or duplicating its storage.
  private struct Version: Sendable, Equatable {
    let id: String
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id.utf8.elementsEqual(rhs.id.utf8) }
  }
  private let reviewedVersion: Version?
  package var version: String? { reviewedVersion?.id }
  package let state: State
  package let archiveTier: String?
  package let protected: Bool
  package let retention: String?
  package let retainUntil: String?
  package let legalHold: String?
  let target: String
  package let session: Storage.Session
  package var deep: Bool { storageClass == "DEEP_ARCHIVE" }
  package var canRequest: Bool {
    state == .archived && (storageClass == "GLACIER" || deep) && version != nil
  }
  init(
    profile: Profile, path: String, entry: Entry, fields: [String: String], session: Storage.Session
  ) throws {
    self.session = session
    self.path = path
    self.entry = entry
    target = profile.recoveryTarget(path)
    let value = fields["x-amz-storage-class"] ?? "STANDARD"
    guard value.wholeMatch(of: /[A-Z0-9_]{1,64}/) != nil else { throw S3Metadata.unavailable }
    storageClass = value
    protected = S3Metadata.protected(fields)
    retention = fields["x-amz-object-lock-mode"]
    retainUntil = fields["x-amz-object-lock-retain-until-date"]
    legalHold = fields["x-amz-object-lock-legal-hold"]
    archiveTier = fields["x-amz-archive-status"]
    reviewedVersion = fields["x-amz-version-id"].flatMap { id in
      !id.isEmpty && id != "null" && id.utf8.count <= 1024 ? Version(id: id) : nil
    }
    if let header = fields["x-amz-restore"] {
      if header == "ongoing-request=\"true\"" {
        state = .restoring
      } else if let match = header.wholeMatch(
        of: /ongoing-request="false",\s*expiry-date="([^"]+)"/)
      {
        state = .available(String(match.1))
      } else {
        state = .unknown
      }
    } else if value == "GLACIER" || value == "DEEP_ARCHIVE" || archiveTier != nil {
      state = .archived
    } else {
      state = .online
    }
  }
}

extension Remote {
  func restore(_ info: S3ObjectInfo, days: Int, tier: RestoreTier, check: () throws -> Void) throws
  {
    guard p.kind == .s3, p.canWrite, info.canRequest, let version = info.version,
      (1...30).contains(days), p.recoveryTarget(info.path) == info.target
    else {
      throw Failure(L("Restauração indisponível para este objeto."), 409)
    }
    try check()
    guard try objectInfo(info.path, entry: info.entry, session: info.session) == info else {
      throw Failure(L("Destino modificado."), 412)
    }
    let body = """
      <RestoreRequest xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Days>\(days)</Days><GlacierJobParameters><Tier>\(tier.rawValue)</Tier></GlacierJobParameters></RestoreRequest>
      """
    let request = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(body.utf8).write(to: request, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: request) }
    let url = try p.url(info.path) + "?restore=&versionId=" + escape(version)
    try check()
    // Once sent, even a lost response may have started a billable job.
    // Never retry or report that the object is already available.
    do {
      let response = try call(
        url, method: "POST", headers: ["Content-Type: application/xml"],
        upload: request, restoration: true)
      try check()
      guard response.isEmpty else { throw S3Metadata.unavailable }
    } catch {
      throw Failure(
        L("Solicitação sem confirmação. Consulte o estado no S3 antes de tentar novamente."), 502)
    }
  }
}
