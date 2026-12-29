import Foundation
import Testing

@testable import MountCore

/// Transport calls only. A new storage per directory excludes setup requests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_WRITE_COUNTS"] == "1"))
func writeCounts() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  for (kind, port) in zip(fixtureProviders, ports) {
    var p = Profile()
    p.name = "Write lab"
    p.kind = kind
    p.port = port
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
    p.allowPlain = true
    p.readOnly = false
    p.root = "External-" + kind.rawValue
    if kind == .s3 {
      p.bucket = "mountly-test"
      p.root = "prefix/" + p.root
    }
    let account = Account(p, secret: "test-only")
    let setup = Remote(account)
    var parent = ""
    for depth in 0...3 {
      if depth > 0 {
        parent = parent.appendingRemote("Level-\(depth)")
        if kind != .s3 { try setup.mkdir(parent) }
      }
      if depth != 0 && depth != 3 { continue }
      let path = parent.appendingRemote("note.txt")
      let storage = try Storage(account)
      var previous: Entry?
      for operation in ["create", "update"] {
        let data = Data(repeating: previous == nil ? 65 : 66, count: 8192)
        let job = try Journal(
          profile: p, path: path, size: Int64(data.count),
          version: previous?.etag ?? "", base: root)
        try data.write(to: job.file)
        let digest = try fileDigest(job.file)
        try job.beginUpload(digest)
        let before = storage.transportHealth
        let result = try await storage.apply(
          .put(job.file, previous), to: path,
          expected: digest, journal: job)
        let after = storage.transportHealth
        let saved: Entry = try #require(result)
        previous = saved
        try job.confirmed()
        let diff = after.operations.keys.sorted().compactMap { key -> String? in
          let calls = after.operations[key, default: 0] - before.operations[key, default: 0]
          return calls == 0 ? nil : "\(key)=\(calls)"
        }.joined(separator: ",")
        let total = after.requests - before.requests
        #expect(total > 0 && after.failures == before.failures)
        if kind.usesRename {
          let listings =
            after.operations["LIST", default: 0] - before.operations["LIST", default: 0]
          let maximum = (operation == "create" ? 6 : 8) + 4 * depth
          #expect(listings <= maximum, "Unexpected extra directory read on \(kind)")
        }
        let fresh = try Storage(account)
        let current = try await fresh.stat(path)
        let content = try await fresh.read(path, entry: current, at: 0, count: data.count)
        #expect(content == data)
        print("WRITE_CALLS", kind.rawValue, depth, operation, total, diff)
      }
    }
  }
}
