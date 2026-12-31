import Foundation
import Synchronization

/// Stay in the recommended 5–10 MiB range. Grow only after two
/// acknowledged parts at ≥5 MiB/s. A slowdown returns immediately to 5 MiB.
struct OneDrivePartSize {
  static let base: Int64 = 5 << 20
  private var fast = 0
  var bytes: Int64 { fast == 2 ? 2 * Self.base : Self.base }

  mutating func accepted(in elapsed: Duration) {
    let limit = Duration.seconds(bytes / Self.base)
    fast = elapsed > .zero && elapsed <= limit ? min(2, fast + 1) : 0
  }
}

/// One approval can create or compare one file. No update, deletion, silent
/// reauthorization or fallback to the mount's read-only credentials.
package final class OneDriveCopyPermit: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package enum Phase: Sendable, Equatable {
    case preparing
    case sending(Int64, Int64)
    case awaitingReceipt
    case verifying(Int64, Int64)
    case checkingVersion
  }
  /// The exact bytes reviewed for the final PUT. No grant, signed URL,
  /// open descriptor, file data or path back to the local original.
  package struct Check: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let connection: UUID
    let identity: CloudIdentity
    let application: String
    let destination: OneDriveAddition

    package var description: String { "OneDriveCopyPermit.Check" }
    package var debugDescription: String { description }
    package var name: String { destination.name }

    func validate(_ account: CloudIdentity, profile: Profile, client: String) throws {
      guard connection == profile.id, identity == account,
        identity.sameAccount(as: account), application == client,
        destination.directory.drive == account.drive
      else { throw CloudIdentity.unverified }
    }
  }

  package enum Outcome: Sendable, Equatable {
    case created, matchingWithoutReceipt
    case uncertain(Check)
  }
  package enum Comparison: Sendable, Equatable { case matches, different, changed, absent }
  package var description: String { "OneDriveCopyPermit" }
  package var debugDescription: String { description }
  package var folderName: String { directory.name }
  package var address: String { account.address }
  package let application: String
  private let profile: Profile
  private let account: CloudIdentity
  private let directory: OneDriveDirectory
  private let grant: OneDriveGrant
  private let api: OneDriveAPI
  private let pinned: Check?
  private let consumed = Mutex(false)
  private static let worker = DispatchQueue(label: "Mountly.onedrive.copy", qos: .utility)

  init(
    profile: Profile, account: CloudIdentity, application: String,
    grant: OneDriveGrant, directory: OneDriveDirectory, api: OneDriveAPI, pinned: Check? = nil
  ) {
    self.profile = profile
    self.account = account
    self.application = application
    self.grant = grant
    self.directory = directory
    self.api = api
    self.pinned = pinned
  }

  package static func validName(_ name: String) -> Bool { OneDriveDirectory.accepts(name) }

  private enum Request {
    case selected(CloudCopySource, String)
    case checkOnly
  }

  private func use<T: Sendable>(
    _ current: Account, _ request: Request, progress: @escaping @Sendable (Phase) -> Void,
    _ job: @escaping @Sendable (OneDriveAddition, OneDriveHTTP) throws -> T
  )
    async throws -> T
  {
    guard
      consumed.withLock({ previous in
        defer { previous = true }
        return !previous
      }), current.profile == profile, try current.oneDriveCopyIdentity() == account,
      directory.drive == account.drive
    else { throw CloudIdentity.unverified }
    let destination: OneDriveAddition
    switch (request, pinned) {
    case (.selected(let source, let name), nil):
      destination = try OneDriveAddition(name, source: source, in: directory)
    case (.checkOnly, let check?):
      try check.validate(account, profile: profile, client: application)
      guard directory == check.destination.directory else { throw CloudIdentity.unverified }
      destination = check.destination
    default:
      throw CloudIdentity.unverified
    }
    let control = DownloadControl()
    return try await withTaskCancellationHandler {
      try await RecoveryIO.readCopy(on: Self.worker) { [grant, api, profile] in
        try grant.check()
        let http = OneDriveHTTP(
          api: api, control: control, bandwidth: profile.bandwidth,
          copy: OneDriveProgress(size: destination.size, emit: progress))
        return try job(destination, http)
      }
    } onCancel: {
      control.cancel()
    }
  }

  /// Can only read the target pinned to this reauthorization. Neither a
  /// new selection nor the upload path is available with this grant.
  package func checkAttempt(for current: Account, progress: @escaping @Sendable (Phase) -> Void)
    async throws -> Comparison
  {
    try await use(current, .checkOnly, progress: progress) { [grant] destination, http in
      try destination.compare(http, grant, receipt: nil)
    }
  }

  package func compare(
    _ source: CloudCopySource, as name: String, for current: Account,
    progress: @escaping @Sendable (Phase) -> Void = { _ in }
  ) async throws -> Comparison {
    try await use(current, .selected(source, name), progress: progress) {
      [grant] destination, http in
      try source.confirmSelection()
      let result = try destination.compare(http, grant, receipt: nil)
      try source.check()
      return result
    }
  }

  package func send(
    _ source: CloudCopySource, as name: String, for current: Account,
    progress: @escaping @Sendable (Phase) -> Void
  ) async throws -> Outcome {
    try await use(current, .selected(source, name), progress: progress) {
      [grant, directory, account, profile, application] destination, http in
      progress(.preparing)
      try destination.checkDirectory(http, grant)
      guard try destination.lookup(http, grant) == nil else { throw OneDriveIssue.conflict }
      let snapshot = try source.snapshot()
      let link = try destination.start(http, grant)
      var start: Int64 = 0
      var part = OneDrivePartSize()
      while snapshot.size - start > part.bytes {
        try source.check()
        try grant.check()
        let end = start + part.bytes
        let began = ContinuousClock.now
        let response = try http.send(snapshot, range: start..<end, to: link)
        try OneDriveAddition.checkConflict(response)
        try OneDriveAddition.checkPart(response.require(202), next: end, total: snapshot.size)
        part.accepted(in: began.duration(to: .now))
        start = end
      }
      // Only the last PUT can commit a new name. Check both anchors again,
      // but rely on the service's conflictBehavior=fail for the final race.
      try destination.checkDirectory(http, grant)
      guard try destination.lookup(http, grant) == nil else { throw OneDriveIssue.conflict }
      try source.check()
      try grant.check()
      try Task.checkCancellation()

      let receipt: OneDriveItem?
      do {
        let reply = try http.send(snapshot, range: start..<snapshot.size, to: link)
        try OneDriveAddition.checkConflict(reply)
        receipt = try OneDriveItem(reply.require(201), named: name, in: directory)
      } catch let error as Failure where error.status == 409 {
        throw error
      } catch {
        // Missing or malformed final reply. Never replay an uncertain PUT.
        receipt = nil
      }
      let unknown = Outcome.uncertain(
        Check(
          connection: profile.id, identity: account, application: application,
          destination: destination))
      if Task.isCancelled { return unknown }
      do {
        let result = try destination.compare(http, grant, receipt: receipt)
        try source.check()
        guard result == .matches else { return unknown }
        return receipt == nil ? .matchingWithoutReceipt : .created
      } catch { return unknown }
    }
  }
}
