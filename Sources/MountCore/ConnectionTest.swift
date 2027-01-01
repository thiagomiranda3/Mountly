import CMount
import Foundation

package enum ConnectionResult: Equatable, Sendable {
  case available, emptyBucket, emptyPrefix, nativeAddress
  case verifiedSSH(String)
}

extension Account {
  /// Always create a private read session for the test. Cancellation must
  /// never interrupt a transfer on a mounted volume with the same profile.
  @concurrent package func testConnection() async throws -> ConnectionResult {
    try Task.checkCancellation()
    var draft = self
    if draft.profile.name.isEmpty { draft.profile.name = "Mountly" }
    if draft.profile.kind.native {
      _ = try draft.profile.shareURL()
      return .nativeAddress
    }
    // The connection probe makes no mutations. Let users verify the
    // address and browse before declaring a single writer for that folder.
    if draft.profile.kind.usesFTP { draft.profile.readOnly = true }
    let storage = try Storage(draft)
    let session = storage.sessionGeneration
    do {
      return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        let result = try await storage.checkConnection(session: session)
        try Task.checkCancellation()
        return result
      } onCancel: {
        storage.resetSession()
      }
    } catch {
      try Task.checkCancellation()
      throw error
    }
  }
}

/// These options apply to a single editor request on its private
/// connection. They can never turn a probe into an authoritative listing.
enum EditorProbe {
  case s3, dav
  case ssh(SSHHostReview)

  var bounded: Bool {
    switch self {
    case .s3, .dav: true
    case .ssh: false
    }
  }

  func prepare(_ channel: OpaquePointer, provider: Provider, method: String) throws {
    switch (self, provider, method) {
    case (.s3, .s3, "GET"): break
    case (.dav, .dav, "PROPFIND"):
      channel_header(channel, "Depth: 0")
      channel_propfind(channel, DAV_RESOURCE_TYPE)
    case (.ssh(let review), .sftp, "GET"): review.attach(channel)
    default: throw Failure(L("Operação indisponível."), 405)
    }
  }
}

extension Remote {
  func checkSSHConnection() throws -> ConnectionResult {
    guard p.kind == .sftp else { throw Failure(L("Protocolo incompatível.")) }
    let review = SSHHostReview()
    let data: Data
    do {
      data = try call(p.url("", directory: true), listing: true, probe: .ssh(review))
    } catch {
      if let rejection = review.rejection { throw rejection }
      throw error
    }
    if let rejection = review.rejection { throw rejection }
    guard let fingerprint = review.fingerprint else {
      throw SSHHostIssue(reason: .unverified, fingerprint: nil)
    }
    _ = try Listing.unix(data, in: "", clock: p.listingClock())
    return .verifiedSSH(fingerprint)
  }

  func checkDAVConnection() throws -> ConnectionResult {
    let target = try p.url("", directory: true)
    guard let url = URL(string: target) else { throw Failure(L("Resposta WebDAV inválida.")) }
    let data = try call(target, method: "PROPFIND", listing: true, probe: .dav)
    _ = try DAVListing(base: url, folder: "", remaining: 0, query: .collection).parse(data)
    return .available
  }
}
