import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_S3_MOVE_PORT"] != nil))
  func s3MoveLaboratory() async throws {
    let env = ProcessInfo.processInfo.environment
    let phase = try #require(env["MOUNTLY_S3_MOVE_PHASE"])
    let mode = try #require(env["MOUNTLY_S3_MOVE_CASE"])
    var p = Profile()
    p.name = "Disposable S3 Move"
    p.kind = .s3
    p.id = try #require(env["MOUNTLY_S3_MOVE_ID"].flatMap(UUID.init(uuidString:)))
    p.host = "127.0.0.1"
    p.port = try #require(env["MOUNTLY_S3_MOVE_PORT"].flatMap(Int.init))
    p.user = "fixture"
    p.bucket = "mountly-test"
    p.root = try #require(env["MOUNTLY_S3_MOVE_PREFIX"])
    try #require(UUID(uuidString: p.root) != nil)
    p.allowPlain = true
    p.readOnly = false
    p.localDisk = false
    let root = URL(filePath: try #require(env["MOUNTLY_S3_MOVE_ROOT"]), directoryHint: .isDirectory)
    try #require(root.lastPathComponent.hasPrefix("mountly-s3-move-"))
    let recovery =
      mode == "no-space" ? root.appending(path: "volume", directoryHint: .isDirectory) : root
    let logs = recovery.appending(path: "pending")
    let source = mode + "/source.bin"
    let dest = mode + "/new.bin"
    let direct = mode.hasPrefix("delete-")
    let denied = [
      "unversioned", "suspended", "config-denied", "history-denied", "version-denied",
      "bad-config", "missing-history",
    ].contains(mode)
    let success = ["clean", "empty", "large", "versioned"].contains(mode)
    if phase == "inspect" {
      let page = try await PendingPage.load(id: p.id, profile: p, index: 0, base: logs)
      if success || direct || denied || mode.hasPrefix("empty-") || mode == "no-space"
        || mode == "copy-denied" || mode == "dest-version"
      {
        #expect(page.total == 0)
      } else {
        try #require(page.total == 1)
        let row = try #require(page.rows.first)
        let item = try #require(row.record)
        #expect(!row.canSend && !item.canRecover)
        #expect(item.path == source && item.moveDestination == dest)
        let folder = try await LocalCopyFolder.inspect(root)
        let output = root.appending(path: mode + "-saved.bin")
        let verified = try item.export(to: output, in: folder)
        #expect(verified == (mode != "local-change"))
        #expect(throws: (any Error).self) { _ = try item.export(to: output, in: folder) }
      }
      print("PASS S3 move after restart", mode, page.total, "pending")
      return
    }
    try #require(phase == "move")
    let store = try Storage(Account(p, secret: "test-only"), idleSeconds: 1)
    let events = Mutex([String]())
    let volume = try await NetworkVolume(store, logs: logs) { event in
      switch event.stage {
      case .s3DeletionFailed: events.withLock { $0.append("delete-failed") }
      case .moving: events.withLock { $0.append("moving") }
      case .moved: events.withLock { $0.append("moved") }
      case .moveFailed(let error):
        print("MOVE interrupted", mode, error)
        events.withLock { $0.append("failed") }
      default: events.withLock { $0.append("other") }
      }
    }
    defer { volume.stop() }
    func finishSession() async throws {
      // Verify normal idle closure with the listener still mounted. On
      // other paths, drain the asynchronous teardown before this short
      // process exits so libcurl can join its resolver threads.
      if mode == "clean" || mode == "unversioned" {
        let active = await store.statistics()
        try await Task.sleep(for: .milliseconds(1600))
        let idle = await store.statistics()
        #expect(!idle.connected && idle.requests == active.requests)
        print("PASS idle connection closed without network traffic", mode, idle.requests)
      }
      volume.stop()
      store.resetSession()
      #expect(await store.statistics().connected == false)
    }
    try await store.observeWriteStages { point in
      if (point == "moveSealed" && mode == "before") || (point == "moveDeleted" && mode == "after")
      {
        do {
          try Data(point.utf8).write(
            to: root.appending(path: mode + "-stopped"), options: .withoutOverwriting)
        } catch { Darwin._exit(84) }
        Darwin._exit(mode == "before" ? 81 : 82)
      }
      if point == "moveDeleted" && mode == "reset" { store.resetSession() }
    }
    if direct {
      let result = try await volume.call("DELETE", source, [:])
      if mode == "delete-clean" {
        #expect(result.status == 204)
        #expect(events.withLock { $0.isEmpty })
      } else {
        #expect(result.status == 409 || result.status == 412)
        #expect(events.withLock { $0 } == ["delete-failed"])
      }
      try await finishSession()
      print("DELETE result", mode, result.status)
      return
    }
    let start = ContinuousClock.now
    let answer = try await volume.call(
      "MOVE", source,
      ["Destination": volume.root.appendingPathComponent(dest).absoluteString])
    let elapsed = start.duration(to: .now)
    print("MOVE result", mode, answer.status, elapsed)
    #expect(success ? answer.status == 201 : answer.status >= 400)
    if mode == "no-space" { #expect(answer.status == 507) }
    if denied {
      #expect(answer.status == 409)
      let refused = try await volume.call("DELETE", source, [:])
      #expect(refused.status == 409)
    }
    try await finishSession()
    let expected = ["moving", success ? "moved" : "failed"] + (denied ? ["delete-failed"] : [])
    #expect(events.withLock { $0 } == expected)
  }
#endif

@Test func s3RemovalEndpointRequiresVersionAccess() {
  var p = Profile()
  p.kind = .s3
  p.port = 443
  #expect(!p.requiresS3RemovalHistory)
  p.allowPlain = true
  #expect(p.requiresS3RemovalHistory)
  p.allowPlain = false
  p.port = 9000
  #expect(p.requiresS3RemovalHistory)
  p.port = 443
  p.host = "files.example.org"
  #expect(p.requiresS3RemovalHistory)
}

@Test func s3RemovalRequiresExactlyOneNewMarker() throws {
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-test"
  p.root = "scope"
  func version(_ id: String, _ latest: Bool = false, _ deleted: Bool = false) -> String {
    let type = deleted ? "DeleteMarker" : "Version"
    let info = deleted ? "" : #"<ETag>"orig"</ETag><Size>1</Size>"#
    return """
      <\(type)><Key>scope/source</Key><VersionId>\(id)</VersionId>
      <LastModified>2025-01-01T00:00:00Z</LastModified>
      <IsLatest>\(latest)</IsLatest>\(info)</\(type)>
      """
  }
  func page(_ rows: String) throws -> [S3Revision] {
    let xml = "<ListVersionsResult><IsTruncated>false</IsTruncated>\(rows)</ListVersionsResult>"
    return try Listing.versions(Data(xml.utf8), profile: p, path: "source").versions
  }
  let before = try page(version("orig", true) + version("previous"))
  let proof = try S3Removal(before, version: "orig", tag: "\"orig\"", size: 1)
  let marker = version("deletion", true, true)
  try proof.requireMarker(
    try page(version("orig") + marker + version("previous")), matching: "deletion")
  for rows in [
    version("orig") + marker + version("peer"),
    version("orig", true) + marker, version("orig") + version("another", true, true),
    version("orig") + version("deletion", true), marker, version("orig"),
  ] {
    #expect(throws: Failure.self) {
      try proof.requireMarker(try page(rows), matching: "deletion")
    }
  }
  #expect(throws: Failure.self) {
    try page(marker.replacingOccurrences(of: "</Key>", with: "</Key><Key>scope/other</Key>"))
  }
  #expect(throws: Failure.self) {
    try S3Removal(
      page(version("orig", true) + version("peer", true)), version: "orig", tag: "\"orig\"", size: 1
    )
  }
}
