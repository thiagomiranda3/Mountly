import Foundation

enum GoogleDriveIssue: CloudCopyService {
  static var invalid: Failure {
    Failure(L("O Google Drive não confirmou os dados esperados."), 502)
  }
  static var unavailable: Failure {
    Failure(L("A comunicação com o Google Drive foi interrompida."), 502, interrupted: true)
  }
  static func refusal(_ status: Int) -> Failure {
    switch status {
    case 401: return Failure(L("O acesso ao Google Drive expirou. Autorize novamente."), 401)
    case 403:
      return Failure(
        L("O Google Drive recusou o acesso. Confira a conta e a permissão do aplicativo."), 403)
    case 409:
      return Failure(L("O identificador já existe no Google Drive. A cópia foi interrompida."), 409)
    case 429:
      return Failure(L("O Google Drive limitou as consultas. Aguarde e tente novamente."), 429)
    default: return invalid
    }
  }
}

/// A new files.create uses this pre-generated identifier exactly once.
/// My Drive permits duplicate names, so names never identify a transfer.
struct GoogleDriveID: Equatable, Sendable {
  let value: String

  static func accepts(_ value: String) -> Bool {
    (10...256).contains(value.utf8.count)
      && value.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil
      && value != "generateIds" && value != "appDataFolder"
  }

  init(_ data: Data) throws {
    struct Generated: Decodable {
      let kind, space: String
      let ids: [String]
    }
    guard let result = try? JSONDecoder().decode(Generated.self, from: data),
      result.kind == "drive#generatedIds", result.space == "drive",
      result.ids.count == 1
    else { throw GoogleDriveIssue.invalid }
    try self.init(reviewed: result.ids[0])
  }

  init(reviewed: String) throws {
    guard Self.accepts(reviewed) else { throw GoogleDriveIssue.invalid }
    value = reviewed
  }
}

/// Only binary data owned by the selected user in My Drive. Each read
/// must preserve the same revision, version, owner, name and parent.
struct GoogleDriveVersion: Equatable, Sendable {
  static let fields =
    "id,name,mimeType,ownedByMe,owners(permissionId),trashed,driveId,parents,size,version,headRevisionId,sha256Checksum"
  let size: Int64
  let version: UInt64
  let revision, parent: String
  let checksum: String?

  init(_ data: Data, file: GoogleDriveID, name: String, owner: String) throws {
    struct Owner: Decodable { let permissionId: String }
    struct Item: Decodable {
      let id, name, mimeType, version, headRevisionId, size: String
      let driveId, sha256Checksum: String?
      let trashed, ownedByMe: Bool
      let parents: [String]
      let owners: [Owner]
    }
    guard let item = try? JSONDecoder().decode(Item.self, from: data),
      item.id == file.value, item.name.utf8.elementsEqual(name.utf8),
      item.ownedByMe, !item.trashed, item.driveId == nil,
      item.owners.count == 1, item.owners[0].permissionId.utf8.elementsEqual(owner.utf8),
      item.parents.count == 1, GoogleDriveID.accepts(item.parents[0]),
      item.parents[0] != item.id,
      item.mimeType == "application/octet-stream",
      let bytes = Int64(item.size), bytes >= 0, String(bytes) == item.size,
      let number = UInt64(item.version), number > 0, String(number) == item.version,
      (1...1024).contains(item.headRevisionId.utf8.count),
      item.headRevisionId.utf8.allSatisfy({ (33...126).contains($0) })
    else { throw GoogleDriveIssue.invalid }
    if let hash = item.sha256Checksum {
      guard hash.utf8.count == 64,
        hash.utf8.allSatisfy({
          (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
        })
      else { throw GoogleDriveIssue.invalid }
    }
    version = number
    size = bytes
    revision = item.headRevisionId
    checksum = item.sha256Checksum?.lowercased()
    parent = item.parents[0]
  }
}
