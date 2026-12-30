import Foundation
import Testing

@testable import MountCore

@Test func sshHostReviewAcceptsBothLibcurlRepresentations() throws {
  let key = Data("public example".utf8)
  let raw = try #require(SSHHostReview.digest(key, encoded: false))
  #expect(raw.hasPrefix("SHA256:") && !raw.contains("="))
  #expect(raw == SSHHostReview.digest(key.base64EncodedData(), encoded: true))
  #expect(SSHHostReview.digest(Data([0xfe, 0xff]), encoded: true) == nil)
  #expect(SSHHostReview.digest(Data(), encoded: false) == nil)
  #expect(SSHHostReview.digest(Data(count: 16385), encoded: false) == nil)
  let other = Data("other public example".utf8)
  #expect(raw != SSHHostReview.digest(other, encoded: false))
}

@Test func sshHostReviewVetoesAmbiguousMatchesBeforeLogin() {
  let missing = SSHHostReview()
  #expect(!missing.recordMatch(nil))
  #expect(!missing.recordMatch("first"))
  #expect(missing.rejection?.reason == .unverified)

  let changing = SSHHostReview()
  #expect(changing.recordMatch("first"))
  #expect(changing.recordMatch("first"))
  #expect(!changing.recordMatch("second"))
  #expect(!changing.recordMatch("first"))
  #expect(changing.rejection?.reason == .unverified)
}

@Test func sshHostReviewRequiresReadableRegularFilesBeforeConnecting() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  var p = Profile()
  p.kind = .sftp
  p.name = "Test"
  p.host = "test.invalid"
  p.user = "test"
  let standard = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts").path
  #expect(p.knownFile == standard)
  p.known = "~/.ssh/known_hosts"
  #expect(p.knownFile == standard)
  p.key = "~/.ssh/example"
  #expect(
    p.privateKeyFile == fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/example").path)
  let file = root.appendingPathComponent("known_hosts")
  let pipe = root.appendingPathComponent("pipe")
  try #require(mkfifo(pipe.path, 0o600) == 0)
  try Data().write(to: file)
  for bad in [
    root.path, pipe.path, file.path + "\0suffix", root.appendingPathComponent("absent").path,
  ] {
    p.known = bad
    p.key = ""
    #expect(throws: Failure.self) { try p.validate() }
    p.known = file.path
    p.key = bad
    #expect(throws: Failure.self) { try p.validate() }
  }
  p.key = ""
  try p.validate()
}

@Test func sshDraftRejectsLateCredentialsAcrossKeysUsersTrustFilesAndPorts() throws {
  var original = Profile()
  original.kind = .sftp
  original.host = "server.example"
  original.user = "test"
  original.known = "/Users/Example/known"
  original.key = "/Users/Example/Clé"
  let changes: [(inout Profile) -> Void] = [
    { $0.user = "other" }, { $0.host = "other.example" }, { $0.port = 2222 },
    { $0.known = "other" }, { $0.key = "" }, { $0.key = "/Users/Example/Cle\u{301}" },
  ]
  for change in changes {
    var account = Account(original, secret: "passphrase")
    account.editServer(change)
    #expect(account.secret.isEmpty)
    #expect(!account.profile.acceptsSecret(from: original))
  }
  var current = Account(original, secret: "passphrase")
  current.editServer {
    $0.root = "photos"
    $0.name = "Volume"
  }
  #expect(current.profile.acceptsSecret(from: original))
  #expect(current.secret == "passphrase")
  current.editServer { $0.key = "" }
  #expect(current.secret.isEmpty)
  let password = current.profile
  current.secret = "password"
  current.editServer { $0.key = original.key }
  #expect(current.secret.isEmpty)
  #expect(!current.profile.acceptsSecret(from: password))
}
