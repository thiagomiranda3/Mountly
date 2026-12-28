import Foundation
import Testing

@testable import MountCore

private let fixtureEnv = ProcessInfo.processInfo.environment

@Test(.enabled(if: fixtureEnv["MOUNTLY_TEST_PORTS"] != nil))
func integrityRaces() async throws {
  let ports = try #require(fixtureEnv["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap {
    Int($0)
  }
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  for (kind, port) in zip([Provider.sftp, .ftp, .dav, .s3, .ftps], ports) {
    do {
      var p = Profile()
      p.name = "Integrity"
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.known = try #require(fixtureEnv["MOUNTLY_TEST_HOSTS"])
      p.root = "Integrity-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      let client = try Storage(Account(p, secret: "test-only"))
      let file = root.appendingPathComponent("upload")
      if kind.usesRename {
        // A marker from an idle or disconnected peer is never a lease we can steal.
        let owner = Remote(Account(p, secret: "test-only"))
        let claims = try owner.reserveNames(["Busy.txt"])
        try Data("waiting".utf8).write(to: file)
        do {
          try await client.apply(.put(file, nil), to: "busy.txt")
          Issue.record("A peer reservation was bypassed")
        } catch let error as Failure { #expect(error.status == 412) }
        let held = try owner.list("").filter { $0.name.hasPrefix("Mountly-lock-") }
        #expect(held.map(\.name) == claims)
        owner.releaseNames(claims)
        try await client.apply(.put(file, nil), to: "busy.txt")
        try Data("damage-in-transit".utf8).write(to: file)
        await #expect(throws: Failure.self) {
          try await client.apply(.put(file, nil), to: "damaged.txt")
        }
        let items = try await client.list("")
        #expect(!items.contains { $0.name == "damaged.txt" }, "bad temporary published on \(kind)")
        let prior = try await client.stat("prior.txt")
        try Data("collision".utf8).write(to: file)
        await #expect(throws: Failure.self) {
          try await client.apply(.put(file, prior), to: "prior.txt")
        }
        client.refresh()
        let end = try await client.stat("prior.txt")
        let preserved = try await client.read("prior.txt", entry: end, at: 0, count: 9)
        #expect(preserved == Data("writer-B!".utf8), "lost simultaneous writer on \(kind)")
      }
      let inputs = (0..<8).map { root.appendingPathComponent("write-\($0)") }
      for (i, source) in inputs.enumerated() {
        try Data(repeating: UInt8(i), count: 65536).write(to: source)
      }
      let clients = try inputs.map { _ in
        p.id = UUID()
        return try Storage(Account(p, secret: "test-only"))
      }
      let winners = await withTaskGroup(of: Int?.self, returning: [Int].self) { group in
        for (i, source) in inputs.enumerated() {
          group.addTask {
            do {
              try await clients[i].apply(.put(source, nil), to: "race.dat")
              return i
            } catch let error as Failure where error.status == 412 { return nil } catch {
              Issue.record(error, "Unexpected create failure")
              return nil
            }
          }
        }
        var successes = [Int]()
        for await value in group { if let value { successes.append(value) } }
        return successes
      }
      #expect(winners.count == 1, "winning writers on \(kind)")
      client.refresh()
      let current = try await client.stat("race.dat")
      let bytes = try await client.read("race.dat", entry: current, at: 0, count: 65536)
      if let first = winners.first {
        let correct = bytes == Data(repeating: UInt8(first), count: 65536)
        #expect(correct)
      }
      await #expect(throws: Failure.self) {
        try await client.apply(.move("wrong.dat"), to: "race.dat", ifMatch: "\"stale\"")
      }
      await #expect(throws: Failure.self) {
        try await client.apply(.delete, to: "race.dat", ifMatch: "\"stale\"")
      }
      client.refresh()
      #expect(try await client.stat("race.dat") == current)
      print("Concurrent creates", kind, winners.count)
    } catch { Issue.record(error, "provider \(kind)") }
  }
}

@Test(.enabled(if: fixtureEnv["MOUNTLY_INTERRUPTED_PORT"] != nil))
func integrityHTTP() async throws {
  var p = Profile()
  p.kind = .dav
  p.port = try #require(fixtureEnv["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.name = "Integrity"
  p.allowPlain = true
  p.host = "127.0.0.1"
  p.readOnly = false
  let client = try Storage(Account(p))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let old = try await client.stat("false-success")
  let source = root.appendingPathComponent("upload")
  try Data(repeating: 31, count: 4 << 20).write(to: source)
  await #expect(throws: Failure.self) {
    try await client.apply(.put(source, old), to: "false-success")
  }
  for name in ["no-first-tag", "mutating"] {
    let dest = root.appendingPathComponent(name)
    await #expect(throws: Failure.self) {
      try await client.download(name, to: dest, control: DownloadControl()) { _, _ in }
    }
    #expect(!fm.fileExists(atPath: dest.path), "unverified download \(name)")
  }
}

@Test(.enabled(if: fixtureEnv["MOUNTLY_INTERRUPTED_PORT"] != nil))
func integrityS3Copy() async throws {
  var p = Profile()
  p.kind = .s3
  p.port = try #require(fixtureEnv["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.name = "Copy"
  p.bucket = "mountly-test"
  p.user = "fixture"
  p.allowPlain = true
  p.host = "127.0.0.1"
  p.readOnly = false
  let client = try Storage(Account(p, secret: "test-only"))
  let original = try await client.stat("source")
  await #expect(throws: Failure.self) { try await client.apply(.move("copy"), to: "source") }
  client.refresh()
  let items = try await client.list("")
  #expect(items.contains(original))
  #expect(items.contains { $0.name == "copy" })
  await #expect(throws: Failure.self) { try await client.apply(.move("no-attributes"), to: "source") }
  client.refresh()
  let after = try await client.list("")
  #expect(after.contains(original))
  #expect(after.contains { $0.name == "no-attributes" })
  let denied = try await client.stat("denied")
  let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: staged) }
  try Data("new".utf8).write(to: staged)
  await #expect(throws: Failure.self) { try await client.apply(.put(staged, denied), to: "denied") }
  #expect(client.transportHealth.operations["PUT"] == nil)
  #expect(client.transportHealth.operations["DELETE"] == nil)
}

@Test func integrityS3Pages() {
  for fields in [
    "", "<IsTruncated>1</IsTruncated>", "<IsTruncated>true</IsTruncated>",
    "<IsTruncated>false</IsTruncated><NextContinuationToken>more</NextContinuationToken>",
    "<IsTruncated>true</IsTruncated><IsTruncated>false</IsTruncated>",
  ] {
    let bad = Data("<ListBucketResult>\(fields)</ListBucketResult>".utf8)
    #expect(throws: Failure.self) { try Listing.s3(bad, prefix: "") }
  }
  let hidden = Data(
    "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>folder/</Key><Size>18</Size></Contents></ListBucketResult>"
      .utf8)
  #expect(throws: Failure.self) { try Listing.s3(hidden, prefix: "folder/") }
}

@Test func integrityOverlappingMounts() throws {
  let guarder = MutationGuard()
  var p = Profile()
  p.host = "server.local"
  p.root = "docs"
  let token = try guarder.reserve(p, ["Ação/report.txt", "archive/report.txt"])
  var q = p
  q.id = UUID()
  q.host = "SERVER.LOCAL"
  q.root = "DOCS/AÇÃO"
  #expect(throws: Failure.self) { try guarder.reserve(q, ["REPORT.txt"]) }
  #expect(throws: Failure.self) { try guarder.reserve(p, ["archive"]) }
  #expect(throws: Failure.self) { try guarder.reserve(p, ["archive/report.txt/child"]) }
  let other = try guarder.reserve(q, ["other.txt"])
  guarder.release(other)
  guarder.release(token)
  guarder.release(try guarder.reserve(q, ["report.txt"]))
}

@Test func integrityQueue() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let queue = try DraftQueue(root)
  try queue.register(["draft"])
  let early = queue.paths["draft"]
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<64 {
      group.addTask { try queue.register(["draft", "item-" + String(i)]) }
      group.addTask { try queue.confirmed("draft", event: early) }
    }
    try await group.waitForAll()
  }
  let reloaded = try DraftQueue(root)
  #expect(reloaded.paths.count == 65)
  #expect(reloaded.paths["draft"] != early)
  #expect(reloaded.paths == queue.paths)
}

@Test func s3AttributeValidation() throws {
  let fields = [
    "content-type":"text/plain", "cache-control":"private", "x-amz-meta-name":"custom",
    "authorization":"omit", "x-amz-security-token":"omit", "set-cookie":"omit", "etag":"omit"
  ]
  func attributes(_ elements:String) throws -> S3Metadata {
    try S3Metadata(fields:fields,tags:Data("<Tagging><TagSet>\(elements)</TagSet></Tagging>".utf8))
  }
  let item = "<Tag><Key>é</Key><Value>value + 2</Value></Tag>"
  let other = "<Tag><Key>area</Key><Value></Value></Tag>"
  let valid = try attributes(item + other)
  #expect(try attributes(other + item) == valid)
  #expect(valid.headers.count == 4)
  #expect(!valid.headers.contains(where:{$0.contains("omit")}))
  #expect(valid.headers.contains("x-amz-tagging: %C3%A9=value%20%2B%202&area="))
  #expect(throws: Failure.self) { try attributes(item + item) }
  #expect(throws: Failure.self) { try attributes("<Tag><Key>abc</Key></Tag>") }
  #expect(throws: Failure.self) {
    try S3Metadata(fields:["x-amz-meta-k":"bad\r\nvalue"], tags:Data("<Tagging><TagSet/></Tagging>".utf8))
  }
  #expect(throws: Failure.self) { try S3Metadata(fields:fields,tags: Data("<Error/>".utf8)) }
}
