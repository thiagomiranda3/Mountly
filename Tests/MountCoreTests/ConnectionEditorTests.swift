import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_EDITOR_SERVERS"] == "1"))
func connectionEditorProviders() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) })
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) {
    var profile = Profile()
    profile.kind = kind
    profile.host = "127.0.0.1"
    profile.port = port
    profile.user = "fixture"
    profile.allowPlain = true
    profile.readOnly = false
    profile.known = try #require(env["MOUNTLY_TEST_HOSTS"])
    if kind == .s3 {
      profile.bucket = "mountly-test"
      profile.root = "prefix"
    }
    var draft = Account(profile, secret: "test-only")
    if kind == .s3, env["MOUNTLY_MINIO"]?.isEmpty == false {
      var setup = S3Setup(.minio)
      setup.server = profile.host
      setup.port = String(port)
      setup.localHTTP = true
      draft.profile.host = ""
      draft.profile.port = 443
      draft.profile.allowPlain = false
      try draft.applyS3Endpoint(#require(setup.endpoint))
      try #require(draft.profile.user.isEmpty && draft.secret.isEmpty && draft.profile.readOnly)
      draft.profile.user = "fixture"
      draft.secret = "test-only"
      print("PASS MinIO preset switched to loopback and dropped previous credentials")
    }
    if kind == .sftp {
      try await checkServerIdentity(draft)
    } else {
      #expect(try await draft.testConnection() == .available)
    }
    #expect(draft.profile.name.isEmpty)
    if kind == .s3 {
      draft.profile.root = "empty-prefix-\(UUID().uuidString)"
      #expect(try await draft.testConnection() == .emptyPrefix)
      draft.profile.root = ""
      #expect(try await draft.testConnection() == .available)
    }
    print("PASS editor read through loopback", kind.rawValue)
  }
}

private func checkServerIdentity(_ draft: Account) async throws {
  let env = ProcessInfo.processInfo.environment
  let expected = try #require(env["MOUNTLY_HOST_FINGERPRINT"])
  let variants: [(String, SSHHostIssue.Reason)] = [
    ("MOUNTLY_HOST_MISSING", .missing), ("MOUNTLY_HOST_CHANGED", .changed),
  ]
  for (name, reason) in variants {
    var rejected = draft
    rejected.profile.known = try #require(env[name])
    do {
      _ = try await rejected.testConnection()
      Issue.record("Accepted untrusted host \(reason)")
    } catch let issue as SSHHostIssue {
      #expect(issue.reason == reason)
      #expect(issue.fingerprint == expected)
      #expect(!issue.localizedDescription.contains(expected))
    }
    // Normal mounted sessions retain their own strict verification.
    rejected.profile.name = "Mountly"
    let volume = try Storage(rejected)
    do {
      _ = try await volume.list("")
      Issue.record("Accepted an untrusted host in a mounted session")
    } catch let error as Failure {
      #expect(error.status == 403 && !error.interrupted)
    }
    print("PASS SSH editor", reason)
  }
  #expect(try await draft.testConnection() == .verifiedSSH(expected))
  let encrypted = try #require(env["MOUNTLY_ENCRYPTED_KEY"])
  var protected = draft
  protected.editServer { $0.key = encrypted }
  #expect(protected.secret.isEmpty)
  protected.secret = "local-key-phrase"
  #expect(try await protected.testConnection() == .verifiedSSH(expected))
  protected.editServer { $0.key = "" }
  #expect(protected.secret.isEmpty)
  print("PASS SSH editor fingerprint matches the fixture's independent OpenSSH fingerprint")
}
