import Foundation
import Synchronization

extension Profile {
  package var offersDropboxCopy: Bool {
    kind == .dropbox && readOnly && browserLogin == true && (root.isEmpty || root == "/")
  }
}

extension Account {
  /// The root has no mutable parent path. A later subfolder flow must
  /// first bind the parent to a stable provider-side identifier.
  package var dropboxCopyAddress: String? { (try? dropboxCopyIdentity())?.address }

  func dropboxCopyIdentity() throws -> CloudIdentity {
    try profile.validate()
    _ = try checkedConfiguration()
    guard let access = dropboxAccess, profile.kind == .dropbox, profile.readOnly,
      profile.browserLogin == true
    else { throw CloudIdentity.unverified }
    guard profile.root.isEmpty || profile.root == "/" else {
      throw Failure(L("Para enviar uma cópia, use uma conexão direta com a raiz do Dropbox."))
    }
    return access.identity
  }
}

enum DropboxCopyRefusal: Error {
  case missing, occupied, other
  init(_ body: Data) {
    struct Envelope: Decodable {
      struct Path: Decodable {
        struct Reason: Decodable {
          let tag: String
          enum CodingKeys: String, CodingKey { case tag = ".tag" }
        }
        let tag: String?
        let reason: Reason?
        enum CodingKeys: String, CodingKey {
          case tag = ".tag"
          case reason
        }
      }
      struct Problem: Decodable {
        let tag: String
        let path: Path?
        enum CodingKeys: String, CodingKey {
          case tag = ".tag"
          case path
        }
      }
      let error: Problem
    }
    guard let problem = try? JSONDecoder().decode(Envelope.self, from: body).error,
      problem.tag == "path", let path = problem.path
    else {
      self = .other
      return
    }
    switch (path.tag, path.reason?.tag) {
    case ("not_found", nil): self = .missing
    case (nil, "conflict"), ("conflict", nil): self = .occupied
    default: self = .other
    }
  }
}

/// An online-only, single-use authorization. Never placed in Account,
/// the Keychain, the automatic upload queue or the mounted reader.
package final class DropboxCopyPermit: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package var description: String { "DropboxCopyPermit" }
  package var debugDescription: String { description }
  package var address: String { identity.address }
  private let profile: Profile
  private let identity: CloudIdentity
  private let lease: DropboxLease
  private let api: DropboxAPI
  private let consumed = Mutex(false)

  init(profile: Profile, identity: CloudIdentity, lease: DropboxLease, api: DropboxAPI) {
    self.profile = profile
    self.identity = identity
    self.lease = lease
    self.api = api
  }

  package typealias Phase = CloudCopyPhase
  package enum Outcome: Sendable, Equatable {
    case created, matchingWithoutReceipt, uncertain
  }
  package static func validName(_ name: String) -> Bool {
    (try? DropboxCopyTarget.fileName(name)) != nil
  }

  static var denied: Failure {
    Failure(
      L("Confira a permissão files.content.write no Dropbox antes de autorizar o envio."), 403)
  }
  static var conflict: Failure {
    Failure(
      L("Este nome já existe no Dropbox. Escolha outro nome para preservar as duas cópias."), 409)
  }

  package func send(
    _ source: CloudCopySource, as name: String, for account: Account, recordingAt base: URL,
    progress: @escaping @Sendable (Phase) -> Void
  ) async throws -> Outcome {
    guard
      consumed.withLock({ used in
        defer { used = true }
        return !used
      }),
      account.profile == profile, try account.dropboxCopyIdentity() == identity,
      ContinuousClock.now < lease.expires
    else { throw CloudIdentity.unverified }
    let upload = try DropboxAddition(name, source: source)
    let destination = upload.target
    let intent = try CloudCopyIntent(DropboxCopyReview(destination, for: account))
    return try await CloudCopyTransfers.dropbox.run(for: profile.id, progress: progress) {
      [self] control in
      guard ContinuousClock.now < lease.expires else { throw DropboxHTTP.needsLogin }
      progress(.preparing)
      let snapshot = try source.snapshot()
      try requireFree(destination, control: control)
      try source.check()
      try Task.checkCancellation()
      guard ContinuousClock.now < lease.expires else { throw DropboxHTTP.needsLogin }
      // Use a dedicated transport for the only mutation. Do not pass it
      // through the read client's renewal or retry logic.
      let meter = CloudCopyProgress(size: snapshot.size, emit: progress)
      let channel = try DropboxHTTP(
        api, bandwidth: profile.bandwidth, control: control, meter: meter)
      let record = try CloudCopyWriter.prepare(intent, base: base) {
        try source.check()
        guard ContinuousClock.now < lease.expires else { throw DropboxHTTP.needsLogin }
        meter.sending(0)
      }
      defer { withExtendedLifetime(record) {} }
      let receipt: DropboxCopyTarget.Receipt?
      do {
        let data = try channel.add(upload, snapshot: snapshot, bearer: lease.bearer)
        receipt = try destination.receipt(data, listing: false)
      } catch DropboxCopyRefusal.occupied {
        record.finish()
        throw Self.conflict
      } catch let problem as Failure where problem.status == 403 {
        record.finish()
        throw Self.denied
      } catch let problem as Failure where problem.status == 401 || problem.status == 429 {
        record.finish()
        throw problem
      } catch {
        // A lost or malformed acknowledgement cannot prove non-publication.
        // Only read the current path. Never replay, rename or delete it.
        receipt = nil
      }
      if Task.isCancelled { return .uncertain }
      meter.startReading()
      do {
        let http = try DropboxHTTP(
          api, bandwidth: profile.bandwidth, control: control, meter: meter)
        let proof = try destination.compare(via: http, using: .oneTime(lease), commit: receipt)
        guard proof == .matches else { return .uncertain }
        try source.check()
        try Task.checkCancellation()
        record.finish()
        return receipt == nil ? .matchingWithoutReceipt : .created
      } catch { return .uncertain }
    }
  }

  private func requireFree(_ destination: DropboxCopyTarget, control: DownloadControl) throws {
    let http = try DropboxHTTP(api, control: control)
    do {
      _ = try destination.metadata(via: http, using: .oneTime(lease))
      throw Self.conflict
    } catch DropboxCopyRefusal.missing {
      return
    } catch is DropboxCopyRefusal { throw DropboxHTTP.invalid }
  }
}
