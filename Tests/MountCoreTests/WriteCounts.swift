import Foundation
import Testing

@testable import MountCore

private func writeAccounts() throws -> [Account] {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  return try zip(fixtureProviders, ports).map { kind, port in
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
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    return Account(p, secret: "test-only")
  }
}

/// Transport calls only. A new storage per directory excludes setup requests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_WRITE_COUNTS"] == "1"))
func writeCounts() async throws {
  let env = ProcessInfo.processInfo.environment
  let length = try #require(Int(env["MOUNTLY_WRITE_BYTES"] ?? "8192"))
  try #require((1...(16 << 20)).contains(length))
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  for account in try writeAccounts() {
    let p = account.profile
    let kind = p.kind
    let setup = Remote(account)
    var parent = ""
    for depth in 0...(length > 4 << 20 ? 0 : 3) {
      if depth > 0 {
        parent = parent.appendingRemote("Level-\(depth)")
        if kind != .s3 { try setup.mkdir(parent) }
      }
      if depth != 0 && depth != 3 { continue }
      let path = parent.appendingRemote("note.txt")
      let storage = try Storage(account)
      var previous: Entry?
      for operation in ["create", "update"] {
        var data = Data(repeating: previous == nil ? 65 : 66, count: length)
        for offset in stride(from: 8191, to: length, by: 8191) {
          data[offset] = UInt8(truncatingIfNeeded: offset)
        }
        let job = try Journal(
          profile: p, path: path, size: Int64(data.count),
          version: previous?.etag ?? "", base: root)
        try data.write(to: job.file)
        let digest = try fileDigest(job.file)
        try job.beginUpload(digest)
        let before = storage.transportHealth
        let start = ContinuousClock.now
        let result = try await storage.apply(
          .put(job.file, previous), to: path,
          expected: digest, journal: job)
        let elapsed = start.duration(to: .now)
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
        if kind.usesRename || kind == .dav {
          // Each independent proof (including the second stage check
          // after displacement) reads every byte in one transfer.
          let expected = operation == "create" ? 2 : 6
          let reads = after.operations["GET", default: 0] - before.operations["GET", default: 0]
          #expect(reads == expected, "\(kind) \(operation) content proofs")
          #expect(after.downloaded - before.downloaded >= Int64(expected * length))
        }
        if kind.usesRename {
          let listings =
            after.operations["LIST", default: 0] - before.operations["LIST", default: 0]
          let maximum = (operation == "create" ? 6 : 8) + 4 * depth
          #expect(listings <= maximum, "Unexpected extra directory read on \(kind)")
        }
        if kind == .s3 {
          // Two full walks plus a single directory for the pre-GET ETag.
          // These synthetic folders all fit on a single page.
          let listings = after.operations["LIST", default: 0] - before.operations["LIST", default: 0]
          #expect(listings == 3 + 2 * depth, "S3 listing count for \(operation), depth \(depth)")
        }
        let fresh = try Storage(account)
        let current = try await fresh.stat(path)
        try #require(current.size == Int64(length))
        let content = try await fresh.read(path, entry: current, at: 0, count: data.count)
        #expect(content == data)
        print("WRITE_CALLS", kind.rawValue, depth, operation, total, diff)
        print(
          "WRITE_SAMPLE", kind.rawValue, depth, operation, "size=\(length)",
          "received=\(after.downloaded - before.downloaded)", "elapsed=\(elapsed)")
      }
    }
  }
}

#if DEBUG
  /// A second client changes only the last byte, after the first complete
  /// check but before the final rename. Never publish or restore those bytes.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_WRITE_PROOFS"] == "1"))
  func largeWriteProofRejectsAnotherClientsTail() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let count = (8 << 20) + 131
    let original = Data(repeating: 65, count: count)
    let mine = Data(repeating: 66, count: count)
    let initial = root.appendingPathComponent("original")
    try original.write(to: initial)
    for account in try writeAccounts() where account.profile.kind != .s3 {
      for backup in [false, true] {
        let path = backup ? "backup.bin" : "stage.bin"
        try Remote(account).call(account.profile.url(path), upload: initial)
        let client = try Storage(account)
        let previous = try await client.stat(path)
        let job = try Journal(
          profile: account.profile, path: path, size: Int64(count), version: previous.etag,
          base: root)
        try mine.write(to: job.file)
        let digest = try fileDigest(job.file)
        try job.beginUpload(digest)
        let folder = job.folder
        var other = backup ? original : mine
        other[count - 1] = 67
        let changed = root.appendingPathComponent("other")
        try other.write(to: changed)
        try await client.interceptPublication { _ in
          let record = try PendingUpload(folder: folder)
          guard let locations = record.locations, let saved = locations.backup else {
            throw Failure("Missing staged names")
          }
          let target = backup ? saved : locations.temporary
          try Remote(account).call(account.profile.url(target), upload: changed)
        }
        await #expect(throws: Failure.self) {
          try await client.apply(
            .put(job.file, previous), to: path, expected: digest, journal: job)
        }
        try job.record("unconfirmed")
        let pending = try PendingUpload(folder: folder)
        try #require(try pending.hasVerifiedPayload())
        #expect(try Data(contentsOf: pending.file) == mine)
        let locations = try #require(pending.locations)
        let saved = try #require(locations.backup)
        let fresh = try Storage(account)
        let names = try await fresh.list("").map(\.name)
        func bytes(_ key: String) async throws -> Data {
          let entry = try await fresh.stat(key)
          try #require(entry.size == Int64(count))
          return try await fresh.read(key, entry: entry, at: 0, count: count)
        }
        if backup {
          #expect(!names.contains(path))
          #expect(try await bytes(saved) == other)
          #expect(try await bytes(locations.temporary) == mine)
        } else {
          #expect(try await bytes(path) == original)
          #expect(try await bytes(locations.temporary) == other)
        }
        print("PASS large proof rejected changed tail", account.profile.kind.rawValue, path)
      }
    }
  }
#endif
