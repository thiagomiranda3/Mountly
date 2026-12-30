import Foundation

/// This is a Graph drive ID. Never accept a sharing link, an item URL or a
/// bearer as input, and never derive the host of a request from user input.
package struct SharePointID: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  let value: String
  package var description: String { "SharePointID" }
  package var debugDescription: String { description }
  package init?(_ text: String) {
    guard text.utf8.count <= 528 else { return nil }
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.utf8.count <= 512,
      text.wholeMatch(of: /b![A-Za-z0-9_-]{16,510}/) != nil
    else { return nil }
    value = text
  }

  var metadataURL: URL {
    // Only the literal Graph host sees the access token.
    URL(
      string: "https://graph.microsoft.com/v1.0/drives/\(value)?$select=id,driveType,name,webUrl")!
  }

  static var unavailable: Failure {
    Failure(
      L(
        "Não foi possível abrir a biblioteca. Confira o ID, a conexão e se o administrador permite o acesso pelo rclone."
      ))
  }
  static var denied: Failure {
    Failure(
      L(
        "A Microsoft recusou o acesso. Confirme com o administrador se a conta pode ler esta biblioteca pelo rclone."
      ), 403)
  }
}

/// Only the Keychain identity retains this display information. The URL is
/// never opened, used for OAuth, or sent to rclone.
struct SharePointLibrary: Codable, Sendable, Equatable {
  let name: String
  private let webURL: String

  init(name: String, webURL: String) throws {
    self.name = name
    self.webURL = webURL
    try validate()
  }

  var location: String {
    String(webURL.dropFirst("https://".count)).removingPercentEncoding ?? ""
  }

  private static func safe(_ text: String) -> Bool {
    !text.isEmpty && text != "." && text != ".."
      && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
      && text.unicodeScalars.allSatisfy {
        !$0.properties.isDefaultIgnorableCodePoint && !CharacterSet.controlCharacters.contains($0)
          && !CharacterSet.newlines.contains($0)
      }
  }

  func validate() throws {
    guard name.utf8.count <= 512, Self.safe(name),
      webURL.utf8.count <= 2048, webURL.hasPrefix("https://"),
      let parts = URLComponents(string: webURL, encodingInvalidCharacters: false),
      let host = parts.host,
      host.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]{0,62}\.sharepoint\.com/) != nil,
      parts.user == nil, parts.password == nil, parts.port == nil,
      parts.fragment == nil, parts.query == nil,
      webURL.utf8.elementsEqual(("https://" + host + parts.percentEncodedPath).utf8),
      !parts.percentEncodedPath.contains("//")
    else { throw CloudIdentity.unverified }
    let components = parts.percentEncodedPath.split(separator: "/")
    guard !components.isEmpty,
      components.allSatisfy({ part in
        guard let decoded = part.removingPercentEncoding else { return false }
        return Self.safe(decoded) && !decoded.contains("/") && !decoded.contains("\\")
      })
    else { throw CloudIdentity.unverified }
  }
}

extension CloudIdentity {
  enum OneDriveKind: String, Codable, Sendable { case personal, business }
  var destination: String? {
    guard provider == .onedrive else { return nil }
    if let library { return "SharePoint · \(library.name)\n\(library.location)" }
    switch homeKind {
    case .personal: return L("OneDrive pessoal")
    case .business: return L("OneDrive corporativo")
    case nil: return L("OneDrive principal")
    }
  }
}

extension Account {
  package var cloudDestination: String? { loginExpectation?.destination }
  package var usesSharePoint: Bool { loginExpectation?.library != nil }

  /// A retry or a connection to a subfolder can never silently change
  /// between personal files and a shared library.
  func loginLibrary(_ requested: SharePointID?) throws -> SharePointID? {
    if let expected = loginExpectation {
      try expected.validate()
      if expected.library != nil {
        guard profile.kind == .onedrive, let id = SharePointID(expected.drive ?? ""),
          requested == nil || requested == id
        else { throw CloudApproval.wrongAccount }
        return id
      }
      guard requested == nil else { throw CloudApproval.wrongAccount }
    }
    guard requested == nil || profile.kind == .onedrive else { throw CloudIdentity.unverified }
    return requested
  }
}
