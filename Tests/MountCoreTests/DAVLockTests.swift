import Foundation
import Testing

@testable import MountCore

private func lockReply(
  _ properties: String, href: String = "/Project/file",
  suffix: String = ""
) throws -> DAVLockState {
  let xml = """
    <D:multistatus xmlns:D="DAV:" xmlns:X="https://example.invalid/">
      <D:response><D:href>\(href)</D:href>
        <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>8</D:getcontentlength>
          <D:getetag>"version"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        \(properties)
      </D:response>\(suffix)
    </D:multistatus>
    """
  let reader = DAVLockReader()
  let parser = DAVListing(
    base: URL(string: "https://example.invalid/Project/")!,
    folder: "Project", remaining: 1, query: .item("file"), lock: reader)
  let items = try parser.parse(Data(xml.utf8))
  try #require(items.count == 1)
  return reader.result
}

private func lockProperty(_ body: String = "", code: Int = 200) -> String {
  "<D:propstat><D:status>HTTP/1.1 \(code) Reported</D:status><D:prop><D:lockdiscovery>\(body)</D:lockdiscovery></D:prop></D:propstat>"
}

private let writer = """
  <D:activelock><D:lockscope><D:shared/></D:lockscope>
  <D:locktype><D:write/></D:locktype><D:depth>infinity</D:depth>
  <D:owner><D:href>private-owner</D:href></D:owner><D:timeout>Second-10</D:timeout>
  <D:locktoken><D:href>urn:uuid:private-lock-reference</D:href></D:locktoken>
  <D:lockroot><D:href>/Project</D:href></D:lockroot></D:activelock>
  """

@Test func davLockRequiresAnExplicitResponseForTheExactItem() throws {
  #expect(try lockReply(lockProperty()) == .clear)
  #expect(try lockReply(lockProperty(code: 404)) == .unsupported)
  #expect(try lockReply(lockProperty(code: 501)) == .unsupported)
  #expect(try lockReply(lockProperty(code: 403)) == .incomplete)
  #expect(try lockReply(lockProperty(code: 423)) == .locked)
  #expect(try lockReply(lockProperty(writer)) == .locked)
  #expect(try lockReply(lockProperty(writer + writer)) == .locked)
  let exclusive = writer.replacingOccurrences(of: "shared", with: "exclusive")
  #expect(try lockReply(lockProperty(exclusive)) == .locked)
  for href in [
    "/Project/File", "/Project/other", "/Project/folder/../file", "/Project/file?other",
    "/Project/file/", "https://other.invalid/Project/file",
  ] {
    #expect(throws: Failure.self) { _ = try lockReply(lockProperty(), href: href) }
  }
  #expect(throws: Failure.self) { _ = try lockReply(lockProperty(), suffix: "<D:response/>") }
  #expect(throws: Failure.self) { _ = try lockReply(lockProperty(), suffix: "<D:response>") }
}

@Test func davLockUncertainMetadataNeverAuthorizesWrites() throws {
  for value in [
    "", lockProperty("unknown"), lockProperty("<D:activelock/>"),
    lockProperty("<X:activelock/>"), lockProperty(writer, code: 404),
    lockProperty() + lockProperty(code: 404), lockProperty() + lockProperty(writer),
    lockProperty(writer.replacingOccurrences(of: "D:write", with: "X:write")),
    lockProperty(writer.replacingOccurrences(of: "<D:write/>", with: "<D:write/>text")),
    lockProperty().replacingOccurrences(of: "D:lockdiscovery", with: "X:lockdiscovery"),
    lockProperty(writer.replacingOccurrences(of: "<D:write/>", with: "<D:write/><D:write/>")),
  ] {
    let state = try lockReply(value)
    #expect(state == .incomplete)
    #expect(throws: Failure.self) { try state.requireWritable() }
  }
  try DAVLockState.clear.requireWritable()
  try DAVLockState.unsupported.requireWritable()
  let state = try lockReply(lockProperty(writer))
  do {
    try state.requireWritable()
    Issue.record("Accepted a locked original")
  } catch let reason as Failure {
    #expect(reason.status == 423 && reason.lockedBeforeWriting)
    #expect(!reason.message.contains("private-"))
  }
  #expect(!DAVLockState.lockedFailure.lockedBeforeWriting)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_LOCK_SERVER"] != nil))
func davLockLaboratory() async throws {
  let env = ProcessInfo.processInfo.environment
  var profile = Profile()
  profile.name = "Lock-" + String(profile.id.uuidString.prefix(8))
  profile.kind = .dav
  profile.host = "127.0.0.1"
  profile.port = try #require(env["MOUNTLY_DAV_LOCK_SERVER"].flatMap(Int.init))
  profile.allowPlain = true
  profile.user = "fixture"
  profile.readOnly = false
  profile.localEdits = true
  profile.hideLocalDisk = true
  let base = URL(fileURLWithPath: try #require(env["MOUNTLY_DAV_LOCK_ROOT"]), isDirectory: true)
  let logs = base.appendingPathComponent("pending")
  let storage = try Storage(Account(profile, secret: "test-only"))
  let bridge = try await Bridge.editing(
    storage, base: base.appendingPathComponent("client"), journals: logs)
  defer { bridge.stop() }
  let session = try #require(bridge.edits)
  let disk = try await Mount.attach(bridge)
  do {
    try await session.prepareOffline(control: DownloadControl()) { _, _ in }
    let states: [String: DAVLockState] = [
      "blocked.txt": .locked, "late.txt": .clear, "incomplete.txt": .incomplete,
      "unsupported.txt": .unsupported, "method.txt": .unsupported, "denied.txt": .incomplete,
    ]
    for (path, expected) in states {
      let entry = try await storage.stat(path)
      #expect(try await storage.checkDAVLock(path, entry: entry) == expected)
    }
    let opaque = try await storage.stat("malformed.txt")
    await #expect(throws: Failure.self) {
      _ = try await storage.checkDAVLock("malformed.txt", entry: opaque)
    }
    for path in ["blocked.txt", "incomplete.txt", "late.txt"] {
      let original = disk.appendingPathComponent(path)
      let data = Data(("draft for " + path).utf8)
      try data.write(to: original)
      let change = try #require(
        try await session.review(compareContent: true).first { $0.path == path })
      do {
        try await session.publish(change)
        Issue.record("Unexpected publication for \(path)")
      } catch let error as Failure {
        #expect(!error.message.contains("private-owner"))
        #expect(!error.message.contains("opaquelocktoken"))
        #expect(error.status == (path == "blocked.txt" ? 423 : 502))
        if path == "late.txt" {
          #expect(
            error.message.contains(
              L("O servidor WebDAV informou um bloqueio durante a publicação.")))
          #expect(
            error.message.contains(L("Publicação sem confirmação. Confira a pasta e a cópia ")))
        }
        #expect(error.lockedBeforeWriting == (path == "blocked.txt"))
      }
      let records = try Journal.pending(profile.id, base: logs).map {
        try PendingUpload(folder: $0)
      }
      let record = try #require(records.first { $0.path == path })
      #expect(record.state == (path == "blocked.txt" ? "editing" : "unconfirmed"))
      #expect(try Data(contentsOf: record.file) == data)
      #expect(try Data(contentsOf: original) == data)
      #expect(try await session.review(compareContent: true).contains { $0.path == path })
    }
    let available = "unsupported.txt"
    try Data("explicitly unsupported".utf8).write(to: disk.appendingPathComponent(available))
    let change = try #require(
      try await session.review(compareContent: true).first { $0.path == available })
    try await session.publish(change)
    #expect(try Journal.pending(profile.id, base: logs).count == 3)
    print(
      "PASS mounted WebDAV, early lock, incomplete query, late HTTP 423, drafts retained, explicit unsupported"
    )
  } catch { Issue.record(error) }
  try await Mount.ejectImage(disk, owner: bridge)
  try await session.sealAfterEjection(disk)
  bridge.finishUnmount()

  profile.id = UUID()
  profile.localEdits = false
  profile.localDisk = false
  profile.protectFinderDeletes = false
  let network = try await NetworkVolume(Storage(Account(profile, secret: "test-only")), logs: logs)
  defer { network.stop() }
  let source = "blocked.txt"
  let target = network.root.appendingPathComponent("new-name.txt")
  let moved = try await network.call("MOVE", source, ["Destination": target.absoluteString])
  let deleted = try await network.call("DELETE", source, [:])
  let draft = Data("new Finder bytes".utf8)
  let written = try await network.call("PUT", source, [:], data: draft)
  #expect(moved.status == 423 && deleted.status == 423 && written.status == 423)
  let pending = try Journal.pending(profile.id, base: logs)
  let retained = try PendingUpload(folder: #require(pending.first))
  #expect(pending.count == 1 && retained.possibleEdit)
  #expect(try Data(contentsOf: retained.file) == draft)
  print("PASS DAV network volume refused move, delete and overwrite, retained incoming bytes")
}
