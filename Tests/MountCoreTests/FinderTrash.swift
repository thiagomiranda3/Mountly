import Foundation
import Testing

@testable import MountCore

@Test func finderVersionWitnessIsBoundedAndSingleUse() throws {
  let cache = FinderVersions()
  let now = ContinuousClock.now
  let entry = Entry(name: "x", etag: "\"one\"")
  cache.observe("a", entry, session: 0, at: now)
  #expect(try cache.take("a", ifMatch: nil, session: 0, at: now).tag == "\"one\"")
  #expect(throws: Failure.self) { try cache.take("a", ifMatch: "*", session: 0) }
  cache.observe("a", entry, session: 0, at: now)
  #expect(throws: Failure.self) {
    try cache.take("a", ifMatch: nil, session: 0, at: now.advanced(by: .seconds(120)))
  }
  cache.observe("a", entry, session: 0)
  #expect(throws: Failure.self) { try cache.take("a", ifMatch: nil, session: 1) }
  cache.observe("b", entry, session: 0)
  #expect(throws: Failure.self) { try cache.take("b", ifMatch: "\"different\"", session: 0) }
  #expect(throws: Failure.self) { try cache.take("x", ifMatch: "W/\"one\"", session: 1) }
  cache.observe("café", entry, session: 0)
  #expect(throws: Failure.self) { try cache.take("cafe\u{301}", ifMatch: nil, session: 0) }
  for item in 0...512 { cache.observe(String(item), entry, session: 0) }
  #expect(throws: Failure.self) { try cache.take("0", ifMatch: nil, session: 0) }
  #expect(try cache.take("512", ifMatch: nil, session: 0).tag == "\"one\"")
  #expect(
    try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(Profile()))
      .protectFinderDeletes == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TRASH_DAV"] != nil))
func finderTrashLaboratory() async throws {
  let env = ProcessInfo.processInfo.environment
  let points = URL(filePath: try #require(env["MOUNTLY_TRASH_POINTS"]), directoryHint: .isDirectory)
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  func make(_ kind: Provider, port: Int, bucket: String = "") throws -> Storage {
    var p = Profile()
    p.name = "Retention " + String(p.id.uuidString.prefix(6))
    p.kind = kind
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.known = env["MOUNTLY_TEST_HOSTS"]!
    p.bucket = bucket
    p.port = port
    p.allowPlain = true
    p.readOnly = false
    p.protectFinderDeletes = true
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    return try Storage(Account(p, secret: "test-only"))
  }
  let strong = try make(.dav, port: #require(Int(env["MOUNTLY_TRASH_DAV"] ?? "")))
  let s3 = try make(.s3, port: #require(Int(ports[3])), bucket: "mountly-protected")
  let unversioned = try make(.s3, port: #require(Int(ports[3])), bucket: "mountly-test")
  let unsafe = try await unversioned.stat("no-history.txt")
  await #expect(throws: Failure.self) {
    try await unversioned.deleteFromFinder(
      "no-history.txt", ifMatch: unsafe.etag, versions: FinderVersions())
  }
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) where kind != .s3 {
    let client = try make(kind, port: #require(Int(port)))
    let witness = FinderVersions()
    let entry = try await client.stat("unsafe.txt")
    witness.observe("unsafe.txt", entry, session: client.sessionGeneration)
    if kind == .dav && entry.versioned { continue }
    await #expect(throws: Failure.self) {
      try await client.deleteFromFinder("unsafe.txt", ifMatch: nil, versions: witness)
    }
    client.refresh()
    #expect(try await client.stat("unsafe.txt") == entry)
    print("PASS protected Finder deletion refused", kind)
  }

  for name in ["restore.txt", "collision.txt", "empty", "race.txt", "lost.txt"] {
    let entry = try await strong.stat(name)
    let retained = try #require(S3Trash.destination(name))
    let move = Storage.Change.trashDAV(retained, entry, restoring: false)
    if ["race.txt", "lost.txt"].contains(name) {
      await #expect(throws: Failure.self) { try await strong.apply(move, to: name) }
      continue
    }
    try await strong.apply(move, to: name)
    let saved = try await strong.stat(retained)
    let restore = Storage.Change.trashDAV(name, saved, restoring: true)
    if name == "restore.txt" {
      try await strong.apply(restore, to: retained)
      #expect(try await strong.stat(name).size == entry.size)
    } else if name == "collision.txt" {
      await #expect(throws: Failure.self) { try await strong.apply(restore, to: retained) }
    }
    #expect(try await strong.stat(retained) == saved)
  }

  try await checkFinderDAVToken(strong)

  for client in [strong, s3] {
    client.refresh()
    let bridge = try Bridge(client)
    let point = try await Mount.attach(bridge, base: points)
    do {
      let item = point.appendingPathComponent("finder.txt")
      let expected = Data("protected content".utf8)
      try #require(
        try FileManager.default.contentsOfDirectory(atPath: point.path).contains("finder.txt"))
      try #require(try Data(contentsOf: item) == expected)
      try FileManager.default.removeItem(at: item)
      client.refresh()
      let entries = try await client.list("")
      #expect(!entries.contains { $0.name == "finder.txt" })
      let kept = try #require(entries.first { S3Trash.original($0.name) == "finder.txt" })
      #expect(
        try await client.read(kept.name, entry: kept, at: 0, count: expected.count) == expected)
      await #expect(throws: Failure.self) {
        try await client.deleteFromFinder(kept.name, ifMatch: kept.etag, versions: FinderVersions())
      }
      print("PASS macOS WebDAV client removal retained one protected file", client.profile.kind)
    } catch {
      try await Mount.detach(point)
      bridge.stop()
      throw error
    }
    try await Mount.detach(point)
    bridge.stop()
    rmdir(point.path)
  }
}

@Test func finderAutoRefreshCannotApproveAnUnopenedReplacement() throws {
  let name = "Report.txt"
  let now = ContinuousClock.now
  let file = Entry(name: name, size: 5, etag: "\"A\"")
  var other = file
  other.etag = "\"B\""
  var changedDate = file
  changedDate.modified.addTimeInterval(1)
  var changedLength = file
  changedLength.size += 1
  for dav in [false, true] {
    for scenario in ["tag", "modified", "size", "missing", "session", "eviction", "retry"] {
      let cache = FinderVersions(webDAV: dav, editing: true)
      cache.observe(name, file, session: 0, at: now)
      let session: UInt64 = scenario == "session" ? 1 : 0
      let replacement =
        scenario == "modified" ? changedDate : scenario == "size" ? changedLength : other
      if scenario == "missing" {
        cache.observe(name, Entry(name: name), session: 0, at: now)
      } else if scenario == "eviction" {
        for i in 0..<FinderReadProofs.capacity {
          cache.observe("copy-\(i)", file, session: 0, at: now)
        }
      } else if scenario == "retry" {
        let old = try cache.take(name, ifMatch: nil, session: 0, at: now)
        #expect(!old.matches(replacement, on: dav ? .dav : .s3))
      }
      for match in [nil, "*"] as [String?] {
        cache.observe(name, replacement, session: session, at: now + .seconds(1))
        cache.observe(name, replacement, session: session, at: now + .seconds(2))
        #expect(throws: Failure.self, "\(scenario) WebDAV=\(dav)") {
          try cache.take(name, ifMatch: match, session: session, at: now + .seconds(3))
        }
      }
      cache.observe(name, replacement, session: session, at: now + .seconds(4))
      let explicit = try cache.take(
        name, ifMatch: replacement.etag, session: session, at: now + .seconds(4))
      #expect(explicit.matches(replacement, on: dav ? .dav : .s3))
    }
  }
}

@Test func finderListingRejectsReusedTagsBeforeDeletion() throws {
  let file = Entry(name: "Café.txt", size: 5, etag: "\"A\"")
  var changed = file
  changed.modified.addTimeInterval(1)
  var longer = file
  longer.size += 1
  let alias = Entry(name: file.name.decomposedStringWithCanonicalMapping, size: 5, etag: file.etag)
  for kind: Provider in [.s3, .dav] {
    let cache = FinderVersions(webDAV: kind == .dav, editing: true)
    cache.observe(file.name, file, session: 1)
    cache.observe(file.name, file, session: 1)
    let selected = try cache.take(file.name, ifMatch: nil, session: 1)
    #expect(selected.matches(file, on: kind))
    for stale in [changed, longer, alias] {
      #expect(!selected.matches(stale, on: kind))
    }
  }
}

@Test func finderPublicationRequiresFinderToSeeTheExactResult() throws {
  let name = "Retry.bin"
  let content = Entry(name: name, size: 22, etag: "\"body\"")
  let peer = Entry(name: name, size: 22, etag: "\"peer\"")
  for mode in ["ours", "unseen", "race", "no-reservation"] {
    let owner = FinderVersions(editing: true)
    if mode != "no-reservation" {
      owner.observe(name, Entry(name: name, etag: "\"empty\""), session: 0)
    }
    owner.advanced(name, entry: content, digest: Data(repeating: 9, count: 32), session: 0)
    if mode == "ours" {
      owner.observe(name, content, session: 0)
      #expect(try owner.take(name, ifMatch: nil, session: 0).matches(content, on: .s3))
    } else {
      if mode != "unseen" { owner.observe(name, peer, session: 0) }
      #expect(throws: Failure.self, "\(mode)") {
        try owner.take(name, ifMatch: nil, session: 0)
      }
    }
  }
}
