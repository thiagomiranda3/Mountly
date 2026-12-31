import Foundation
import Testing

@testable import MountCore

/// The origin accepts a request and drops its reply on an established
/// connection. Another writer immediately takes over. Count requests on
/// the wire, since one call of channel_run can hide a transport retry.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_REPLAY_PORT"] != nil))
func httpPublicationLosesReusedConnection() throws {
  let env = ProcessInfo.processInfo.environment
  let port = try #require(env["MOUNTLY_REPLAY_PORT"].flatMap(Int.init))
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: base) }
  let file = base.appendingPathComponent("source")
  let empty = base.appendingPathComponent("empty")
  let bytes = Data((0..<131073).map { UInt8(truncatingIfNeeded: $0) })
  try bytes.write(to: file, options: .withoutOverwriting)
  try Data().write(to: empty, options: .withoutOverwriting)
  let snapshot = try UploadSnapshot(file, directory: base)
  let zero = try UploadSnapshot(empty, directory: base)
  for kind in [Provider.s3, .dav] {
    var profile = Profile()
    profile.kind = kind
    profile.name = "Lost reply"
    profile.host = "127.0.0.1"
    profile.port = port
    profile.allowPlain = true
    profile.user = "fixture"
    profile.readOnly = false
    if kind == .s3 { profile.bucket = "mountly-test" }
    let remote = Remote(Account(profile, secret: "test-only"))
    let modes =
      kind == .s3
      ? ["body", "part", "empty", "POST", "DELETE"]
      : ["body", "empty", "COPY", "MOVE", "MKCOL", "DELETE"]
    for mode in modes {
      let key = try profile.url(mode)
      let target = try profile.url("destination")
      try remote.call(key, method: "HEAD")
      do {
        switch mode {
        case "body":
          try remote.call(key, headers: ["If-None-Match: *"], upload: file, snapshot: snapshot)
        case "empty":
          try remote.call(key, headers: ["If-None-Match: *"], upload: empty, snapshot: zero)
        case "part":
          try remote.call(key, upload: file, snapshot: snapshot, partOffset: 127, partSize: 65537)
        case "POST":
          try remote.call(key, method: mode, headers: ["If-None-Match: *"], upload: file)
        case "MOVE", "COPY":
          try remote.call(key, method: mode, headers: ["Destination: " + target, "Overwrite: F"])
        default:
          try remote.call(key, method: mode)
        }
        Issue.record("Unexpected confirmation for \(mode)")
      } catch let failure as Failure {
        #expect(failure.status == 502 && failure.interrupted, "\(kind) \(mode) should be uncertain")
      }
      #expect(try remote.call(key) == Data("other writer".utf8))
    }
    // Explicit, independent operations still reuse their healthy connection.
    for index in 0..<3 {
      try remote.call(
        profile.url("next-\(index)"), headers: ["If-None-Match: *"],
        upload: file, snapshot: snapshot)
    }
  }
  #expect(try Data(contentsOf: file) == bytes)
}
