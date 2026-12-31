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
  private static let worker = DispatchQueue(label: "Mountly.dropbox.copy", qos: .utility)

  init(profile: Profile, identity: CloudIdentity, lease: DropboxLease, api: DropboxAPI) {
    self.profile = profile
    self.identity = identity
    self.lease = lease
    self.api = api
  }

  package enum Phase: Sendable { case preparing, sending, verifying }
  package enum Outcome: Sendable, Equatable {
    case created, matchingWithoutReceipt, uncertain
  }
  package static func validName(_ name: String) -> Bool {
    (try? DropboxAddition.fileName(name)) != nil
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
    _ source: DropboxCopySource, as name: String, for account: Account,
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
    let destination = try DropboxAddition(name, source: source)
    return try await RecoveryIO.readCopy(on: Self.worker) { [self] in
      progress(.preparing)
      let snapshot = try source.snapshot()
      try requireFree(destination)
      try source.check()
      try Task.checkCancellation()
      guard ContinuousClock.now < lease.expires else { throw DropboxHTTP.needsLogin }
      // Use a dedicated transport for the only mutation. Do not pass it
      // through the read client's renewal or retry logic.
      let channel = try DropboxHTTP(api, bandwidth: profile.bandwidth)
      progress(.sending)
      try Task.checkCancellation()
      let receipt: DropboxAddition.Receipt?
      do {
        let data = try channel.add(destination, snapshot: snapshot, bearer: lease.bearer)
        receipt = try destination.receipt(data, listing: false)
      } catch DropboxCopyRefusal.occupied {
        throw Self.conflict
      } catch let problem as Failure where problem.status == 403 {
        throw Self.denied
      } catch let problem as Failure where problem.status == 401 || problem.status == 429 {
        throw problem
      } catch {
        // A lost or malformed acknowledgement cannot prove non-publication.
        // Only read the current path. Never replay, rename or delete it.
        receipt = nil
      }
      if Task.isCancelled { return .uncertain }
      progress(.verifying)
      do {
        try verify(destination, commit: receipt)
        return receipt == nil ? .matchingWithoutReceipt : .created
      } catch { return .uncertain }
    }
  }

  private func metadata(_ destination: DropboxAddition, via channel: DropboxHTTP) throws -> Data {
    let body = try JSONEncoder().encode(["path": destination.path])
    return try channel.get(.metadata, bearer: lease.bearer, body: body)
  }

  private func requireFree(_ destination: DropboxAddition) throws {
    let http = try DropboxHTTP(api)
    do {
      _ = try metadata(destination, via: http)
      throw Self.conflict
    } catch DropboxCopyRefusal.missing {
      return
    } catch is DropboxCopyRefusal { throw DropboxHTTP.invalid }
  }

  private func verify(_ destination: DropboxAddition, commit: DropboxAddition.Receipt?) throws {
    let http = try DropboxHTTP(api, bandwidth: profile.bandwidth)
    func current() throws -> DropboxAddition.Receipt {
      try destination.receipt(metadata(destination, via: http), listing: true)
    }
    let observed = try current()
    guard commit == nil || observed == commit else { throw DropboxHTTP.changed }
    if destination.size > 0 {
      let frozen = Entry(
        name: String(destination.path.dropFirst()), size: destination.size,
        etag: observed.version.validator)
      try http.verify(frozen, bearer: lease.bearer)
    }
    guard try current() == observed else { throw DropboxHTTP.changed }
  }
}
