import Foundation

/// The account root has no path component that can be replaced. For a
/// subfolder, keep the exact visible path for review but address the child
/// through the provider-issued folder ID, never through the displayed path.
struct DropboxCopyFolder: Codable, Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  let path: String
  let id: String
  let share: String?
  let parentShare: String?
  var shared: Bool { share != nil || parentShare != nil }
  var description: String { "DropboxCopyFolder" }
  var debugDescription: String { description }

  static var changed: Failure {
    Failure(
      L(
        "A pasta do Dropbox mudou ou não está disponível. Confira o caminho e o compartilhamento antes de continuar."
      ), 412)
  }

  /// Use the reader's spelling. Never let an empty component silently
  /// redirect a subfolder action to the root of the account.
  static func path(for profile: Profile) throws -> String {
    if profile.root.isEmpty || profile.root == "/" { return "" }
    let path = "/" + (try profile.path(""))
    guard valid(path) else { throw changed }
    return path
  }

  private static func valid(_ path: String) -> Bool {
    guard let parts = try? pathParts(path), !parts.isEmpty,
      path.utf8.elementsEqual(("/" + parts.joined(separator: "/")).utf8)
    else { return false }
    return parts.allSatisfy { part in
      guard let canonical = try? DropboxCopyTarget.fileName(part) else { return false }
      return canonical.utf8.elementsEqual(part.utf8)
    }
  }

  var valid: Bool {
    Self.valid(path) && id.utf8.count <= 256 && id.wholeMatch(of: /id:[A-Za-z0-9_-]+/) != nil
      && [share, parentShare].compactMap { $0 }.allSatisfy {
        $0.utf8.count <= 128 && $0.wholeMatch(of: /[0-9]+/) != nil
      }
  }

  static func require(_ folder: Self?, for profile: Profile) throws {
    let expected = try path(for: profile)
    guard (folder?.path ?? "").utf8.elementsEqual(expected.utf8), folder?.valid != false else {
      throw changed
    }
  }

  private struct Metadata: Decodable {
    struct Sharing: Decodable {
      let readOnly: Bool
      let traverseOnly: Bool?
      let noAccess: Bool?
      let sharedFolderId: String?
      let parentSharedFolderId: String?
    }
    let tag: String
    let name: String
    let id: String
    let pathDisplay: String
    let sharingInfo: Sharing?
    let sharedFolderId: String?
    enum CodingKeys: String, CodingKey {
      case tag = ".tag"
      case name, id, pathDisplay, sharingInfo, sharedFolderId
    }
  }

  init(_ data: Data, path: String, writing: Bool) throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let folder = try? decoder.decode(Metadata.self, from: data),
      folder.tag == "folder", let last = path.remoteName,
      folder.name.utf8.elementsEqual(last.utf8),
      folder.pathDisplay.utf8.elementsEqual(path.utf8)
    else { throw Self.changed }
    let access = folder.sharingInfo
    self.path = path
    id = folder.id
    share = access?.sharedFolderId
    parentShare = access?.parentSharedFolderId
    guard valid, shared == (access != nil),
      folder.sharedFolderId == nil || folder.sharedFolderId == share,
      access?.noAccess != true, access?.traverseOnly != true
    else { throw Self.changed }
    if writing && access?.readOnly == true {
      throw Failure(L("Esta pasta compartilhada do Dropbox permite apenas leitura."), 403)
    }
  }

  private static func lookup(
    _ path: String, via http: DropboxHTTP,
    using access: DropboxCopyTarget.ReadAccess, writing: Bool
  ) throws -> Self {
    let body = try JSONEncoder().encode(["path": path])
    do {
      let data = try access.request(http) { try http.get(.metadata, bearer: $0, body: body) }
      return try Self(data, path: path, writing: writing)
    } catch is DropboxCopyRefusal { throw changed }
  }

  /// Resolve using only the mounted read permission before opening a
  /// browser. Never block the serial directory listing channel.
  static func resolve(for account: Account, writing: Bool) async throws -> Self? {
    _ = try account.dropboxCopyIdentity()
    let path = try path(for: account.profile)
    if path.isEmpty { return nil }
    guard let access = account.dropboxAccess else { throw CloudIdentity.unverified }
    return try await CloudCopyTransfers.dropboxConsent.run(for: account.profile.id) { control in
      let channel = try DropboxHTTP(access.api, control: control)
      let result = try lookup(path, via: channel, using: .reader(access), writing: writing)
      try control.checkCancelled()
      return result
    }
  }

  func check(
    via http: DropboxHTTP, using access: DropboxCopyTarget.ReadAccess, writing: Bool = false
  ) throws {
    guard try Self.lookup(path, via: http, using: access, writing: writing) == self
    else { throw Self.changed }
  }
}
