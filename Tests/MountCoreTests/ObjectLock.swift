import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ARCHIVE_TEST"] == "1"))
func objectLock() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
  var p = Profile()
  p.kind = .s3
  p.name = "Object Lock"
  p.host = "127.0.0.1"
  p.port = try #require(Int(ports[3]))
  p.user = "fixture"
  p.readOnly = false
  p.allowPlain = true
  p.bucket = "mountly-retention"
  let store = try Storage(Account(p, secret: "test-only"))
  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  try Data("pending".utf8).write(to: temp)
  for name in ["held", "retained"] {
    let entry = try await store.stat(name)
    let info = try await store.objectInfo(name, entry: entry)
    try #require(info.protected)
    for change in [
      Storage.Change.put(temp, entry), .delete, .copyS3("copy", entry), .move("moved"),
    ] {
      do {
        try await store.apply(change, to: name)
        Issue.record("Object Lock operation accepted")
      } catch let error as Failure { #expect(error.status == 423) }
    }
    #expect(try Data(contentsOf: temp) == Data("pending".utf8))
    print("PASS protected version retained", name)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func markerDelete() throws {
  var p = Profile()
  p.kind = .s3
  p.name = "Marker"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.user = "fixture"
  p.readOnly = false
  p.allowPlain = true
  p.bucket = "mountly-test"
  let remote = Remote(Account(p, secret: "test-only"))
  for name in ["marker-nonempty", "marker-locked", "marker-stale"] {
    do {
      try remote.delete(name, entry: Entry(name: name, directory: true))
      Issue.record("Unsafe folder removal")
    } catch let failure as Failure {
      #expect(failure.status == (name == "marker-locked" ? 423 : 412))
    }
  }
  try remote.delete("marker-empty", entry: Entry(name: "marker-empty", directory: true))
}
