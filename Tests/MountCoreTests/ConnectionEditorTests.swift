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
    #expect(try await draft.testConnection() == .available)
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
