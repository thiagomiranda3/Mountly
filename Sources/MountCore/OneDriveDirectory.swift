import Foundation

extension Profile {
  package var offersOneDriveCopy: Bool {
    kind == .onedrive && readOnly && browserLogin == true && (root.isEmpty || root == "/")
  }
}

extension Account {
  package var oneDriveCopyAddress: String? { (try? oneDriveCopyIdentity())?.address }

  func oneDriveCopyIdentity() throws -> CloudIdentity {
    try profile.validate()
    guard profile.offersOneDriveCopy, try checkedConfiguration() != nil,
      let identity = cloudAccess?.identity, identity.provider == .onedrive,
      identity.library == nil, identity.homeKind != nil, let drive = identity.drive,
      OneDriveDirectory.identifier(drive)
    else { throw CloudIdentity.unverified }
    return identity
  }
}

enum OneDriveIssue {
  static var invalid: Failure { Failure(L("O OneDrive não confirmou os dados esperados."), 502) }
  static var expired: Failure {
    Failure(L("O acesso temporário ao OneDrive expirou. Autorize novamente."), 401)
  }
  static var denied: Failure {
    Failure(
      L("O OneDrive recusou o acesso. Confira a conta e a permissão da pasta do aplicativo."), 403)
  }
  static var conflict: Failure {
    Failure(L("Este nome já existe no OneDrive. Escolha outro para preservar as duas cópias."), 409)
  }
  static var unavailable: Failure {
    Failure(L("A comunicação com o OneDrive foi interrompida."), 502, interrupted: true)
  }
}

/// The Microsoft app folder is bound to a drive, an application and a
/// provider-side item ID. Only fixed routes and validated components are used.
struct OneDriveDirectory: Equatable, Sendable {
  let drive: String
  let id: String
  let name: String
  let host: String

  static func identifier(_ value: String) -> Bool {
    value.utf8.count <= 512 && value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9!_.\-]*/) != nil
  }

  static func accepts(_ name: String) -> Bool {
    let lower = name.lowercased()
    let stem = lower.split(separator: ".", omittingEmptySubsequences: false).first ?? ""
    return validComponent(name) && !name.hasPrefix(".") && !name.hasPrefix("~")
      && !name.hasSuffix(".") && !lower.contains("_vti_") && lower != "desktop.ini"
      && stem.wholeMatch(of: /con|prn|aux|nul|com[0-9]|lpt[0-9]/) == nil
      && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
      && name.rangeOfCharacter(from: CharacterSet(charactersIn: "\\*<>?:|\"#%")) == nil
      && !name.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint }
  }

  private struct Special: Decodable { let name: String }
  private struct Parent: Decodable { let driveId: String }
  private struct Folder: Decodable {
    let id, name, webUrl: String
    let specialFolder: Special
    let parentReference: Parent
    let folder: Facet
    let remoteItem, file, deleted, package: Facet?
  }

  struct Facet: Decodable {
    private enum Field: String, CodingKey { case marker }
    init(from decoder: Decoder) throws { _ = try decoder.container(keyedBy: Field.self) }
  }

  init(_ data: Data, drive: String) throws {
    guard let entry = try? JSONDecoder().decode(Folder.self, from: data),
      entry.parentReference.driveId == drive, entry.specialFolder.name == "approot",
      entry.remoteItem == nil, entry.file == nil, entry.deleted == nil, entry.package == nil,
      let server = OneDriveLink.host(entry.webUrl)
    else { throw OneDriveIssue.invalid }
    try self.init(drive: drive, id: entry.id, name: entry.name, host: server)
  }

  static func validFolder(id: String, name: String, host: String) -> Bool {
    identifier(id) && validComponent(name)
      && !name.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
      && OneDriveLink.host("https://" + host + "/") == host
      && (host == "onedrive.live.com" || host.hasSuffix(".sharepoint.com"))
  }

  init(drive: String, id: String, name: String, host: String) throws {
    guard Self.identifier(drive), Self.validFolder(id: id, name: name, host: host)
    else { throw OneDriveIssue.invalid }
    self.drive = drive
    self.id = id
    self.name = name
    self.host = host
  }

  var route: String { "/drives/" + escape(drive) + "/items/" + escape(id) }
}

/// Pre-authorized transfer URLs stay opaque, off disk and off the OAuth
/// transport. No redirect, user-info, arbitrary port or re-encoded query.
struct OneDriveLink: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  var description: String { "OneDriveLink" }
  var debugDescription: String { description }
  let address: String

  static func host(_ address: String) -> String? {
    guard address.utf8.count <= 16 << 10, address.hasPrefix("https://"),
      address.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 && $0 != 35 }),
      let url = URL(string: address, encodingInvalidCharacters: false),
      url.absoluteString == address, let host = url.host, !host.isEmpty,
      address.hasPrefix("https://" + host + "/"),
      host.utf8.count <= 253,
      host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
        $0.utf8.count <= 63 && $0.wholeMatch(of: /[a-zA-Z0-9](?:[a-zA-Z0-9\-]*[a-zA-Z0-9])?/) != nil
      })
    else { return nil }
    return host.lowercased()
  }

  init(_ url: String, in directory: OneDriveDirectory) throws {
    guard let host = Self.host(url),
      host == directory.host || host.hasSuffix(".1drv.com") || host.hasSuffix(".storage.live.com")
    else { throw OneDriveIssue.invalid }
    address = url
  }
}
