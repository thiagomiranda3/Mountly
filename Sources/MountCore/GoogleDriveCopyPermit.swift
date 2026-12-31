import Foundation
import Synchronization

/// A reviewed file, fixed destination ID and one approval to create.
package final class GoogleDriveCopyPermit: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package enum Comparison: Sendable, Equatable { case matches, different, changed, unavailable }
  package enum Outcome: Sendable, Equatable {
    case created, matchingWithoutReceipt
    case uncertain(Check)
  }

  /// No local descriptor, content, path, session URL or access token.
  package struct Check: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let connection: UUID
    let identity: CloudIdentity
    let application: String
    let destination: GoogleDriveAddition
    package var fileID: String { destination.file.value }
    package var name: String { destination.name }
    package var description: String { "GoogleDriveCopyPermit.Check" }
    package var debugDescription: String { description }

    func validate(_ account: CloudIdentity, profile: Profile, client: String) throws {
      guard connection == profile.id, identity == account, identity.sameAccount(as: account),
        account.address.utf8.elementsEqual(identity.address.utf8),
        destination.owner.utf8.elementsEqual(account.subject.utf8), application == client
      else { throw CloudIdentity.unverified }
    }
  }

  package var description: String { "GoogleDriveCopyPermit" }
  package var debugDescription: String { description }
  package var fileID: String { attempt.fileID }
  package var name: String { attempt.name }
  package var address: String { attempt.identity.address }
  private let profile: Profile
  private let api: GoogleDriveAPI
  private let grant: GoogleDriveGrant
  private let source: CloudCopySource
  private let attempt: Check
  private let used = Mutex(false)
  private static let worker = DispatchQueue(label: "Mountly.googleDrive.copy", qos: .utility)

  package static func validName(_ name: String) -> Bool {
    (try? GoogleDriveAddition.fileName(name)) != nil
  }

  private init(
    profile: Profile, api: GoogleDriveAPI, grant: GoogleDriveGrant,
    source: CloudCopySource, attempt: Check
  ) {
    self.profile = profile
    self.api = api
    self.grant = grant
    self.source = source
    self.attempt = attempt
  }

  fileprivate static func run<T: Sendable>(
    _ grant: GoogleDriveGrant, profile: Profile, api: GoogleDriveAPI,
    size: Int64? = nil, progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in },
    _ operation: @escaping @Sendable (GoogleDriveHTTP) throws -> T
  ) async throws -> T {
    let control = DownloadControl()
    return try await withTaskCancellationHandler {
      try await RecoveryIO.readCopy(on: worker) {
        try grant.check()
        let meter = size.map { CloudCopyProgress(size: $0, emit: progress) }
        let http = GoogleDriveHTTP(
          api: api, grant: grant, control: control, bandwidth: profile.bandwidth, meter: meter)
        return try operation(http)
      }
    } onCancel: {
      control.cancel()
    }
  }

  package static func prepare(
    _ source: CloudCopySource, as name: String, for current: Account,
    using access: GoogleDriveCopyAccess
  ) async throws -> GoogleDriveCopyPermit {
    try await prepare(source, as: name, for: current, using: access, api: .google)
  }

  static func prepare(
    _ source: CloudCopySource, as name: String, for current: Account,
    using access: GoogleDriveCopyAccess, api: GoogleDriveAPI
  ) async throws -> GoogleDriveCopyPermit {
    let grant = try access.claim(for: current)
    guard source.service == .googleDrive else { throw GoogleDriveIssue.invalid }
    let name = try GoogleDriveAddition.fileName(name)
    let expected = access.identity
    let profile = access.profile
    let file = try await run(grant, profile: profile, api: api) { http in
      try source.check()
      return try http.reserve()
    }
    try grant.check()
    let item = try GoogleDriveAddition(file, name: name, source: source, owner: expected.subject)
    let check = Check(
      connection: profile.id, identity: expected, application: access.application, destination: item
    )
    return GoogleDriveCopyPermit(
      profile: profile, api: api, grant: grant, source: source, attempt: check)
  }

  package func send(
    for current: Account,
    progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in }
  ) async throws -> Outcome {
    guard
      used.withLock({ previous in
        defer { previous = true }
        return !previous
      }), current.profile == profile
    else { throw CloudIdentity.unverified }
    try attempt.validate(
      current.googleDriveCopyIdentity(), profile: profile, client: attempt.application)
    let item = attempt.destination
    return try await Self.run(
      grant, profile: profile, api: api, size: item.size, progress: progress
    ) {
      [source, grant, attempt] http in
      progress(.preparing)
      let snapshot = try source.snapshot()
      let session = try http.start(item)
      var offset: Int64 = 0
      var part = CloudPartSize()
      while snapshot.size - offset > part.bytes {
        try source.check()
        let end = offset + part.bytes
        let began = ContinuousClock.now
        try http.append(snapshot, offset..<end, to: session)
        part.accepted(in: began.duration(to: .now))
        offset = end
      }
      try source.check()
      try grant.check()

      // From the first byte of the final PUT the new ID might be visible.
      // Never retry it. Preserve the fingerprint even after cancellation.
      let unknown = Outcome.uncertain(attempt)
      let receipt: GoogleDriveVersion?
      do {
        let body = try http.finish(snapshot, from: offset, to: session)
        guard let version = try? item.version(body) else { return unknown }
        receipt = version
      } catch let error as Failure where error.interrupted {
        receipt = nil
      } catch {
        return unknown
      }
      guard !Task.isCancelled else { return unknown }
      do {
        let result = try item.compare(http, receipt: receipt)
        try source.check()
        guard result == .matches else { return unknown }
        return receipt == nil ? .matchingWithoutReceipt : .created
      } catch {
        return unknown
      }
    }
  }
}

extension GoogleDriveCopyPermit.Check {
  package func compare(
    for current: Account, using access: GoogleDriveCopyAccess,
    progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in }
  ) async throws -> GoogleDriveCopyPermit.Comparison {
    try await compare(for: current, using: access, api: .google, progress: progress)
  }

  func compare(
    for current: Account, using access: GoogleDriveCopyAccess, api: GoogleDriveAPI,
    progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in }
  ) async throws -> GoogleDriveCopyPermit.Comparison {
    let grant = try access.claim(for: current, checking: self)
    return try await GoogleDriveCopyPermit.run(
      grant, profile: current.profile, api: api, size: destination.size, progress: progress
    ) { http in
      try destination.compare(http, receipt: nil)
    }
  }
}
