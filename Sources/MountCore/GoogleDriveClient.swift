import CryptoKit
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
  let registrationDigest: Data
  static let registrationLimit = 65_536

  package static var selectedRegistration: Failure {
    Failure(
      L("O arquivo escolhido é o JSON de autorização. Escolha outro arquivo para enviar."), 400)
  }

  static var invalid: Failure {
    Failure(L("Escolha o JSON de um cliente OAuth para computador do Google."))
  }

  package static func read(
    _ url: URL, excluding mounts: [URL] = [], isolation: isolated (any Actor)? = #isolation
  ) async throws -> Self {
    try await RecoveryIO.readCopy(on: RecoveryIO.files, isolation: isolation) {
      try OfflineDocument.read(url, excluding: mounts) { fd, stamp in
        let size = stamp.modified.bytes
        guard (1...Int64(registrationLimit)).contains(size) else { throw invalid }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try reader.read(upToCount: registrationLimit + 1) ?? Data()
        guard data.count == size else { throw invalid }
        return try Self(data)
      }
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
    guard data.count <= Self.registrationLimit,
      let settings = try? JSONDecoder().decode(Config.self, from: data)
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
    registrationDigest = Data(SHA256.hash(data: data))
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

/// Keeps the reviewed path and fingerprint only while the window is open.
/// Read the JSON again just before consent and refuse a changed registration.
package struct GoogleDriveRegistration: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package var description: String { "GoogleDriveRegistration" }
  package var debugDescription: String { description }
  package let id: String
  private let url: URL
  private let digest: Data

  package init(
    _ url: URL, excluding mounts: [URL] = [], isolation: isolated (any Actor)? = #isolation
  ) async throws {
    let client = try await GoogleDriveClient.read(url, excluding: mounts, isolation: isolation)
    self.url = url
    id = client.id
    digest = client.registrationDigest
  }

  package func allows(_ source: CloudCopySource) -> Bool {
    source.allowsGoogleDriveUpload(using: digest)
  }

  package func requireLocal(excluding mounts: [URL]) throws {
    try OfflineDocument.requireUnmanaged(url.path, excluding: mounts)
  }

  package func open(excluding mounts: [URL] = [], isolation: isolated (any Actor)? = #isolation)
    async throws -> GoogleDriveClient
  {
    let client = try await GoogleDriveClient.read(url, excluding: mounts, isolation: isolation)
    guard client.id == id, client.registrationDigest == digest else {
      throw Failure(L("O JSON de autorização mudou. Selecione o arquivo novamente."), 412)
    }
    return client
  }
}
