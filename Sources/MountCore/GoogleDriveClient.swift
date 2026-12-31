import Foundation

extension Profile {
  package var offersGoogleDriveCopy: Bool {
    kind == .drive && browserLogin == true && readOnly && (root.isEmpty || root == "/")
  }
}

extension Account {
  package var googleDriveCopyAddress: String? { (try? googleDriveCopyIdentity())?.address }

  func googleDriveCopyIdentity() throws -> CloudIdentity {
    try profile.validate()
    guard profile.offersGoogleDriveCopy, try checkedConfiguration() != nil,
      let identity = cloudAccess?.identity, identity.provider == .drive,
      identity.drive == nil, identity.homeKind == nil, identity.library == nil,
      identity.appKey == nil, !identity.subject.isEmpty, !identity.address.isEmpty
    else { throw CloudIdentity.unverified }
    return identity
  }
}

/// Desktop registrations belong to the user. Never trust a URL in the
/// selected file or write its contents to preferences, logs or a profile.
package struct GoogleDriveClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  package var description: String { "GoogleDriveClient" }
  package var debugDescription: String { description }
  package let id: String
  private let secret: String?

  static var invalid: Failure {
    Failure(L("Escolha o JSON de um cliente OAuth para computador do Google."))
  }

  package static func read(_ url: URL) async throws -> Self {
    let folder = try await LocalCopyFolder.inspect(url.deletingLastPathComponent())
    let file = try await EditSession.RetainedCopy.select(url, in: folder)
    return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      guard (1...65536).contains(file.bytes) else { throw invalid }
      let reader = try file.independentReader()
      let stamp = try CopyStamp(reader.fileDescriptor)
      let data = try reader.read(upToCount: 65537) ?? Data()
      guard data.count == file.bytes, try CopyStamp(reader.fileDescriptor) == stamp else {
        throw invalid
      }
      try file.validate()
      return try Self(data)
    }
  }

  init(_ data: Data) throws {
    struct Config: Decodable {
      struct Installed: Decodable {
        let clientID, authURI, tokenURI: String
        let clientSecret: String?
        let redirectURIs: [String]

        enum CodingKeys: String, CodingKey {
          case clientID = "client_id"
          case authURI = "auth_uri"
          case tokenURI = "token_uri"
          case clientSecret = "client_secret"
          case redirectURIs = "redirect_uris"
        }
      }
      let installed: Installed
    }
    guard data.count <= 65536, let settings = try? JSONDecoder().decode(Config.self, from: data)
    else { throw Self.invalid }
    let client = settings.installed
    guard Self.accepts(client.clientID),
      ["https://accounts.google.com/o/oauth2/auth", "https://accounts.google.com/o/oauth2/v2/auth"]
        .contains(client.authURI),
      client.tokenURI == "https://oauth2.googleapis.com/token",
      client.redirectURIs.contains(where: {
        ["http://localhost", "http://localhost/", "http://127.0.0.1", "http://127.0.0.1/"].contains(
          $0)
      })
    else { throw Self.invalid }
    if let secret = client.clientSecret {
      guard (1...512).contains(secret.utf8.count),
        secret.utf8.allSatisfy({ 33...126 ~= $0 })
      else { throw Self.invalid }
    }
    id = client.clientID
    secret = client.clientSecret
  }

  static func accepts(_ id: String) -> Bool {
    id.utf8.count <= 256
      && id.wholeMatch(of: /[0-9]+(?:-[a-zA-Z0-9_-]+)?\.apps\.googleusercontent\.com/) != nil
  }

  func fields(for answer: GoogleDriveBrowser.Answer) -> [(String, String)] {
    var form = [
      ("client_id", id), ("grant_type", "authorization_code"),
      ("redirect_uri", answer.redirect), ("code", answer.code),
      ("code_verifier", answer.verifier),
    ]
    if let secret { form.append(("client_secret", secret)) }
    return form
  }
}
