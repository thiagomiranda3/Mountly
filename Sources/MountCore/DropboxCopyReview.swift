import Foundation

/// A reference to the bytes reviewed by the user, independent of any
/// permission to upload. It keeps neither a credential nor an open file.
/// Rechecking after an interruption cannot recreate the upload operation.
package struct DropboxCopyReview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  package enum Result: Sendable, Equatable { case matches, differs, missing }
  package var description: String { "DropboxCopyReview" }
  package var debugDescription: String { description }
  let connection: UUID
  let identity: CloudIdentity
  let destination: DropboxCopyTarget
  package var name: String { destination.name }
  package var folderPath: String? { destination.folder?.path }

  package static func prepare(_ source: CloudCopySource, as name: String, for account: Account)
    async throws -> Self
  {
    let folder = try await DropboxCopyFolder.resolve(for: account, writing: false)
    return try Self(DropboxCopyTarget(name, source: source, folder: folder), for: account)
  }

  package init(_ source: CloudCopySource, as name: String, for account: Account) throws {
    try self.init(DropboxCopyTarget(name, source: source), for: account)
  }

  init(_ target: DropboxCopyTarget, for account: Account) throws {
    connection = account.profile.id
    identity = try account.dropboxCopyIdentity()
    try DropboxCopyFolder.require(target.folder, for: account.profile)
    destination = target
  }

  /// The mounted account can renew only its existing read permission.
  /// Always use a separate channel so Finder listings can proceed.
  package func compare(
    for account: Account, checking source: CloudCopySource? = nil,
    progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in }
  )
    async throws -> Result
  {
    guard account.profile.id == connection, try account.dropboxCopyIdentity() == identity,
      let access = account.dropboxAccess
    else { throw CloudIdentity.unverified }
    try DropboxCopyFolder.require(destination.folder, for: account.profile)
    return try await CloudCopyTransfers.dropbox.run(for: connection, progress: progress) {
      control in
      if let source {
        guard source.dropboxHash == destination.contentHash, source.size == destination.size else {
          throw CloudCopySource.changed
        }
        try source.check()
      }
      let meter = CloudCopyProgress(size: destination.size, emit: progress)
      meter.startReading()
      let channel = try DropboxHTTP(
        access.api, bandwidth: account.profile.bandwidth, control: control, meter: meter)
      let result = try destination.compare(via: channel, using: .reader(access))
      try source?.confirmSelection()
      try Task.checkCancellation()
      return result
    }
  }
}

extension DropboxCopyTarget {
  enum ReadAccess {
    case oneTime(DropboxLease)
    case reader(DropboxAccess)

    func request<T>(_ http: DropboxHTTP, _ body: (String) throws -> T) throws -> T {
      switch self {
      case .reader(let account): return try account.authorized(http, perform: body)
      case .oneTime(let lease): return try body(lease.bearer)
      }
    }
  }

  func metadata(via channel: DropboxHTTP, using access: ReadAccess) throws -> Data {
    let body = try JSONEncoder().encode(["path": remotePath])
    return try access.request(channel) { try channel.get(.metadata, bearer: $0, body: body) }
  }

  func compare(
    via http: DropboxHTTP, using access: ReadAccess, commit: Receipt? = nil
  ) throws -> DropboxCopyReview.Result {
    try folder?.check(via: http, using: access)
    let first: Data
    do {
      first = try metadata(via: http, using: access)
    } catch DropboxCopyRefusal.missing {
      try folder?.check(via: http, using: access)
      return .missing
    } catch is DropboxCopyRefusal { throw DropboxHTTP.invalid }
    guard let start = try observed(first, listing: true) else {
      try folder?.check(via: http, using: access)
      return .differs
    }
    guard commit == nil || start == commit else { throw DropboxHTTP.changed }
    if size > 0 {
      let entry = Entry(name: name, size: size, etag: start.version.validator)
      try access.request(http) { try http.verify(entry, bearer: $0) }
    }
    // Disappearance *during* a check is a concurrent change. An earlier
    // successful read cannot confirm where the bytes are now.
    do {
      let last = try metadata(via: http, using: access)
      guard try receipt(last, listing: true) == start else { throw DropboxHTTP.changed }
    } catch is DropboxCopyRefusal { throw DropboxHTTP.changed }
    try folder?.check(via: http, using: access)
    return .matches
  }
}
