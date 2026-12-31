import CryptoKit
import Foundation

/// A comparison reference only. Never encode the account, local source,
/// OAuth client, permission, upload URL or any command to perform a write.
struct CloudCopyIntent: Codable, Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  enum Destination: Codable, Sendable, Equatable {
    case dropbox
    case dropboxFolder(DropboxCopyFolder)
    case googleDrive(fileID: String)
    case oneDrive(folderID: String, name: String, host: String)
  }

  let connection: UUID
  let accountBinding: Data
  let clientBinding: Data
  let destination: Destination
  let name: String
  let size: Int64
  let fingerprint: Data

  var description: String { "CloudCopyIntent" }
  var debugDescription: String { description }

  static var mismatch: Failure {
    Failure(L("Esta tentativa pertence a outra conta ou a outro aplicativo."), 412)
  }
  static var damaged: Failure {
    Failure(L("O registro da cópia está incompleto ou mudou. Preserve a pasta para revisão."), 412)
  }

  // Hash the exact bytes of each field independently of locale, Unicode
  // equivalence or delimiters. A binding is not an authorization.
  private static func binding(_ id: UUID, _ fields: String...) -> Data {
    var hash = SHA256()
    hash.update(data: Data(id.uuidString.utf8))
    for field in fields {
      var length = UInt64(field.utf8.count).bigEndian
      withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
      hash.update(data: Data(field.utf8))
    }
    return Data(hash.finalize())
  }

  private static func account(_ profile: UUID, _ owner: CloudIdentity) -> Data {
    binding(
      profile, "account-v1", owner.provider.rawValue, owner.subject, owner.address,
      owner.drive ?? "", owner.homeKind?.rawValue ?? "", owner.appKey ?? "")
  }

  init(_ attempt: DropboxCopyReview) throws {
    guard let key = attempt.identity.appKey else { throw Self.mismatch }
    connection = attempt.connection
    accountBinding = Self.account(connection, attempt.identity)
    clientBinding = Self.binding(connection, "client-v1", key)
    destination = attempt.destination.folder.map(Destination.dropboxFolder) ?? .dropbox
    name = attempt.name
    size = attempt.destination.size
    // Dropbox binds the 4 MiB block digest in both the request and
    // the revision metadata. Preserve exactly that algorithm here.
    fingerprint = attempt.destination.contentHash
  }

  init(_ attempt: GoogleDriveCopyPermit.Check) {
    connection = attempt.connection
    accountBinding = Self.account(connection, attempt.identity)
    clientBinding = Self.binding(connection, "client-v1", attempt.application)
    destination = .googleDrive(fileID: attempt.fileID)
    name = attempt.name
    size = attempt.destination.size
    fingerprint = attempt.destination.fingerprint
  }

  init(_ attempt: OneDriveCopyPermit.Check) {
    connection = attempt.connection
    accountBinding = Self.account(connection, attempt.identity)
    clientBinding = Self.binding(connection, "client-v1", attempt.application)
    let directory = attempt.destination.directory
    destination = .oneDrive(folderID: directory.id, name: directory.name, host: directory.host)
    name = attempt.name
    size = attempt.destination.size
    fingerprint = attempt.destination.fingerprint
  }

  func validate() throws {
    guard fingerprint.count == 32,
      accountBinding.count == 32, clientBinding.count == 32
    else { throw Self.damaged }
    switch destination {
    case .dropbox, .dropboxFolder:
      guard
        let target = try? DropboxCopyTarget(
          name, size: size, contentHash: fingerprint, folder: dropboxFolder),
        target.name.utf8.elementsEqual(name.utf8)
      else { throw Self.damaged }
    case .googleDrive(let id):
      guard (1...CloudCopySource.chunkedLimit).contains(size), GoogleDriveID.accepts(id),
        let canonical = try? GoogleDriveAddition.fileName(name),
        canonical.utf8.elementsEqual(name.utf8)
      else { throw Self.damaged }
    case .oneDrive(let id, let folder, let host):
      guard (1...CloudCopySource.chunkedLimit).contains(size), OneDriveDirectory.accepts(name),
        OneDriveDirectory.validFolder(id: id, name: folder, host: host)
      else { throw Self.damaged }
    }
  }

  func owner(for current: Account) throws -> CloudIdentity {
    try validate()
    guard connection == current.profile.id else { throw Self.mismatch }
    let owner: CloudIdentity
    switch destination {
    case .dropbox, .dropboxFolder:
      owner = try current.dropboxCopyIdentity()
      try DropboxCopyFolder.require(dropboxFolder, for: current.profile)
      guard let key = owner.appKey, clientBinding == Self.binding(connection, "client-v1", key)
      else { throw Self.mismatch }
    case .googleDrive: owner = try current.googleDriveCopyIdentity()
    case .oneDrive: owner = try current.oneDriveCopyIdentity()
    }
    guard accountBinding == Self.account(connection, owner) else { throw Self.mismatch }
    return owner
  }

  var dropboxFolder: DropboxCopyFolder? {
    if case .dropboxFolder(let folder) = destination { return folder }
    return nil
  }

  func dropboxCheck(for current: Account) throws -> DropboxCopyReview {
    guard try owner(for: current).provider == .dropbox else { throw Self.mismatch }
    let target = try DropboxCopyTarget(
      name, size: size, contentHash: fingerprint, folder: dropboxFolder)
    return try DropboxCopyReview(target, for: current)
  }

  func googleCheck(for current: Account, clientID: String) throws -> GoogleDriveCopyPermit.Check {
    let owner = try owner(for: current)
    guard case .googleDrive(let id) = destination, GoogleDriveClient.accepts(clientID),
      clientBinding == Self.binding(connection, "client-v1", clientID)
    else { throw Self.mismatch }
    let item = try GoogleDriveAddition(
      GoogleDriveID(reviewed: id), name: name, size: size, fingerprint: fingerprint,
      owner: owner.subject)
    let check = GoogleDriveCopyPermit.Check(
      connection: connection, identity: owner, application: clientID, destination: item)
    try check.validate(owner, profile: current.profile, client: clientID)
    return check
  }

  func oneDriveCheck(for current: Account, clientID: String) throws -> OneDriveCopyPermit.Check {
    let owner = try owner(for: current)
    guard case .oneDrive(let id, let folder, let host) = destination, let drive = owner.drive,
      OneDriveCopyLogin.accepts(clientID),
      clientBinding == Self.binding(connection, "client-v1", clientID.lowercased())
    else { throw Self.mismatch }
    let directory = try OneDriveDirectory(drive: drive, id: id, name: folder, host: host)
    let item = try OneDriveAddition(name, size: size, fingerprint: fingerprint, in: directory)
    let check = OneDriveCopyPermit.Check(
      connection: connection, identity: owner, application: clientID.lowercased(), destination: item
    )
    try check.validate(owner, profile: current.profile, client: clientID.lowercased())
    return check
  }
}
