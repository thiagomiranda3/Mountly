import Foundation
import Synchronization

extension Account {
  package var dropboxCopyFolderPath: String? { try? DropboxCopyFolder.path(for: profile) }
  package var dropboxCopyAddress: String? { (try? dropboxCopyIdentity())?.address }

  func dropboxCopyIdentity() throws -> CloudIdentity {
    try profile.validate()
    _ = try checkedConfiguration()
    guard let access = dropboxAccess, profile.kind == .dropbox, profile.readOnly,
      profile.browserLogin == true
    else { throw CloudIdentity.unverified }
    _ = try DropboxCopyFolder.path(for: profile)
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
  private let folder: DropboxCopyFolder?
  package var folderPath: String? { folder?.path }
  package var folderID: String? { folder?.id }
  package var shared: Bool { folder?.shared == true }
  private let profile: Profile
  private let identity: CloudIdentity
  private let lease: DropboxLease
  private let api: DropboxAPI
  private let consumed = Mutex(false)

  init(
    profile: Profile, identity: CloudIdentity, lease: DropboxLease, api: DropboxAPI,
    folder: DropboxCopyFolder?
  ) {
    self.folder = folder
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

  package func review(_ source: CloudCopySource, as name: String, for account: Account) throws
    -> DropboxCopyReview
  {
    guard account.profile == profile, account.profile.root.utf8.elementsEqual(profile.root.utf8),
      try account.dropboxCopyIdentity() == identity
    else { throw CloudIdentity.unverified }
    return try DropboxCopyReview(
      DropboxCopyTarget(name, source: source, folder: folder), for: account)
  }

  package func send(
    _ source: CloudCopySource, as name: String, for account: Account, recordingAt base: URL,
    confirmingSharedFolder: Bool = false, progress: @escaping @Sendable (Phase) -> Void
  ) async throws -> Outcome {
    guard
      consumed.withLock({ used in
        defer { used = true }
        return !used
      }),
      shared == confirmingSharedFolder,
      account.profile == profile, account.profile.root.utf8.elementsEqual(profile.root.utf8),
      try account.dropboxCopyIdentity() == identity,
      ContinuousClock.now < lease.expires
    else { throw CloudIdentity.unverified }
    let upload = try DropboxAddition(name, source: source, folder: folder)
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
      // The entire upload bypasses the read client's renewal and retry
      // logic. Only a direct POST or finish can expose a file at the path.
      let meter = CloudCopyProgress(size: snapshot.size, emit: progress)
      let channel = try DropboxHTTP(
        api, bandwidth: profile.bandwidth, control: control, meter: meter)
      func check() throws {
        try channel.check()
        try source.check()
        guard ContinuousClock.now < lease.expires else { throw DropboxHTTP.needsLogin }
      }
      let commit = try upload.prepare(
        snapshot: snapshot, via: channel, bearer: lease.bearer, check: check)
      let publisher: DropboxHTTP
      if commit.route == .finish {
        try check()
        try requireFree(destination, control: control)
        // Do not expose the one publication POST to libcurl's stale
        // keep-alive recovery on a connection used for previous parts.
        publisher = try DropboxHTTP(api, bandwidth: profile.bandwidth, control: control)
      } else {
        publisher = channel
      }
      let record = try CloudCopyWriter.prepare(intent, base: base) {
        try check()
        if commit.route == .upload { meter.sending(0) }
      }
      defer { withExtendedLifetime(record) {} }
      let receipt: DropboxCopyTarget.Receipt?
      do {
        let data = try publisher.post(commit, snapshot: snapshot, bearer: lease.bearer)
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
      // A missing child can also mean the whole folder disappeared.
      // Validate its identity last, just before the direct POST or finish.
      try folder?.check(via: http, using: .oneTime(lease), writing: true)
      return
    } catch is DropboxCopyRefusal { throw DropboxHTTP.invalid }
  }
}
