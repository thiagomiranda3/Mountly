import CryptoKit
import Foundation
import Testing

@testable import MountCore

private func object(_ name: String, _ size: Int64 = 1) -> Entry {
  Entry(name: name, size: size, etag: "\"original\"")
}

private struct PreloadDisk {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  var archive: URL { root.appendingPathComponent("Originals") }
  var folder: URL { root.appendingPathComponent("ListStaging") }
  let workspace: OfflinePreload.Workspace

  init() throws {
    let archive = root.appendingPathComponent("Originals")
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    workspace = try OfflinePreload.Workspace(
      folder: root.appendingPathComponent("ListStaging"),
      archive: archive, anchor: SelectedDirectory(root).node)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func stage(_ entry: Entry) throws -> OfflinePreload.Staged {
    try OfflinePreload.stage(.init(path: entry.name, entry: entry), in: folder) { handle in
      var hash = SHA256()
      for offset in stride(from: 0, to: Int(entry.size), by: 1 << 20) {
        let block = Data(
          repeating: UInt8(offset >> 20), count: min(1 << 20, Int(entry.size) - offset))
        try handle.write(contentsOf: block)
        hash.update(data: block)
      }
      return Data(hash.finalize())
    }
  }
}

@Test func offlinePreloadLimitsAreInclusiveAndDoNotWrap() throws {
  var plan = OfflinePreload()
  #expect(plan.decision(available: nil) == .present)
  let maximum = ListPreparation.byteLimit
  plan.include("a", entry: object("a", maximum))
  #expect(plan.decision(available: nil) == .lowSpace)
  #expect(plan.decision(available: maximum + (256 << 20) - 1) == .lowSpace)
  #expect(plan.decision(available: maximum + (256 << 20)) == nil)
  plan.include("b", entry: object("b", .max))
  #expect(plan.decision(available: .max) == .overLimit)
  #expect(plan.items.count == 1 && plan.bytes == maximum)

  plan = OfflinePreload()
  for i in 0..<ListPreparation.fileLimit { plan.include(String(i), entry: object(String(i))) }
  #expect(plan.decision(available: .max) == nil)
  for i in 0..<10_000 { plan.include(String(i), entry: object(String(i))) }
  #expect(plan.decision(available: .max) == .overLimit)
  #expect(plan.items.count == ListPreparation.fileLimit)
}

@Test(arguments: ["", "W/\"x\"", "\"\"", "weak"])
func offlinePreloadRefusesMissingOrWeakValidators(_ tag: String) throws {
  var plan = OfflinePreload()
  let entry = Entry(name: "a", size: 7, etag: tag)
  plan.include("a", entry: entry)
  #expect(plan.decision(available: .max) == .review)
  #expect(plan.items.isEmpty)
}

@Test func offlinePreloadOnlyIncludesExactMissingOriginals() throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  let stored = EditSession.savedFile(disk.archive, "Dir/b")
  try Data([4]).write(to: stored)
  let inventory = OfflineInventory(
    originals: [
      "Dir": Entry(name: "Dir", directory: true), "Dir/a": object("a", 7),
      "Dir/b": object("b"), "Dir/empty": object("empty", 0), "Dir2/b": object("b", .max),
    ],
    directories: [
      .init(path: "Dir", items: [object("a", 7), object("b"), object("empty", 0)], bytes: 0)
    ], revisions: [:], archive: disk.archive)
  let plan = try inventory.preload(selection: ["Dir", "Dir/a"])
  #expect(plan.items.map(\.path) == ["Dir/a"] && plan.bytes == 7)
  #expect(try Data(contentsOf: stored) == Data([4]))
  #expect(throws: Failure.self) { _ = try inventory.preload(selection: ["dir"]) }
}

@Test(arguments: ["note", "link", "subfolder", "alias"])
func offlinePreloadPreservesUnrecognizedStaging(_ kind: String) throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  let staged = try disk.stage(object("a"))
  let saved = disk.folder.appending(path: staged.name)
  let other = disk.root.appending(path: "other")
  try Data([7]).write(to: other)
  let stranger = disk.folder.appending(path: EditSession.savedName("different"))
  let fm = FileManager.default
  switch kind {
  case "link": try fm.createSymbolicLink(at: stranger, withDestinationURL: other)
  case "alias": try fm.linkItem(at: other, to: stranger)
  case "subfolder": try fm.createDirectory(at: stranger, withIntermediateDirectories: false)
  default: try Data([8]).write(to: disk.folder.appending(path: "note"))
  }
  disk.workspace.discard()
  #expect(fm.fileExists(atPath: saved.path))
  #expect(try Data(contentsOf: other) == Data([7]))
  #expect(
    fm.fileExists(atPath: (kind == "note" ? disk.folder.appending(path: "note") : stranger).path))
}

@Test func offlinePreloadCleanupAfterRestartNeedsTheSameMarkedFolder() throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  let fm = FileManager.default
  let owner = try SelectedDirectory(disk.root, owned: true)
  let moved = disk.root.appending(path: "Preserved")
  let file = try disk.stage(object("a"))
  try fm.moveItem(at: disk.folder, to: moved)
  try fm.copyItem(at: moved, to: disk.folder)
  ListStaging.recover(disk.folder, anchor: owner.node)
  disk.workspace.discard()
  #expect(fm.fileExists(atPath: disk.folder.appending(path: file.name).path))
  try fm.removeItem(at: disk.folder)
  try fm.moveItem(at: moved, to: disk.folder)
  ListStaging.recover(disk.folder, anchor: owner.node)
  #expect(!fm.fileExists(atPath: disk.folder.path))
}

@Test func offlinePreloadPublishesOnlyVerifiedOriginals() throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  let small = object("A")
  let big = object("B", (2 << 20) + 3)
  let staged = try [disk.stage(small), disk.stage(big)]
  #expect(try FileManager.default.contentsOfDirectory(atPath: disk.archive.path).isEmpty)
  try disk.workspace.publish(staged, checkpoint: {})
  disk.workspace.discard()
  #expect(!FileManager.default.fileExists(atPath: disk.folder.path))
  #expect(
    try EditSession.original(
      in: disk.archive, path: "B", size: big.size, offset: (1 << 20) - 1, count: 3, sealed: true)
      == Data([0, 1, 1]))
  #expect(
    try EditSession.original(
      in: disk.archive, path: "B", size: big.size, offset: (2 << 20), count: 3, sealed: true)
      == Data([2, 2, 2]))
  #expect(
    try EditSession.original(
      in: disk.archive, path: "A", size: 1, offset: 0, count: 1, sealed: true) == Data([0]))
}

private enum PreloadFault: CaseIterable, Sendable {
  case replacedBody, replacedTable, occupied, orphan, redirected, cancelled
}

@Test(arguments: PreloadFault.allCases)
private func offlinePreloadRefusesChangedFilesBeforeInstallingFirst(_ fault: PreloadFault) throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  let staged = try [disk.stage(object("A")), disk.stage(object("B", 300_000))]
  let body = EditSession.savedFile(disk.folder, "B")
  let table = body.appendingPathExtension("blocks")
  let output = EditSession.savedFile(disk.archive, "B")
  let orphan = output.appendingPathExtension("blocks")
  let other = disk.root.appendingPathComponent("Other")
  let existing = Data("existing contents".utf8)
  switch fault {
  case .replacedBody: try Data(repeating: 1, count: 300_000).write(to: body, options: .atomic)
  case .replacedTable: try Data(repeating: 2, count: 64).write(to: table, options: .atomic)
  case .occupied: try existing.write(to: output)
  case .orphan: try existing.write(to: orphan)
  case .redirected:
    try FileManager.default.moveItem(at: disk.archive, to: other)
    try FileManager.default.createSymbolicLink(at: disk.archive, withDestinationURL: other)
  case .cancelled: break
  }
  #expect(throws: (any Error).self) {
    try disk.workspace.publish(staged) { if fault == .cancelled { throw CancellationError() } }
  }
  #expect(!FileManager.default.fileExists(atPath: EditSession.savedFile(disk.archive, "A").path))
  if fault == .occupied {
    #expect(try Data(contentsOf: output) == existing)
  } else {
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }
  if fault == .orphan {
    #expect(try Data(contentsOf: orphan) == existing)
  } else {
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
  }
}

@Test func offlinePreloadRequiresExactFinalListing() async throws {
  var plan = OfflinePreload()
  plan.include("A", entry: object("A"))
  let snapshot = plan
  try await snapshot.verify { _ in [object("A"), object("Other")] }
  for rows: [Entry] in [
    [], [object("a")], [object("A", 2)], [object("A"), object("a")],
    [Entry(name: "A", size: 1, etag: "\"new\"")],
  ] {
    await #expect(throws: Failure.self) { try await snapshot.verify { _ in rows } }
  }
}

@Test func offlinePreloadDropsInterruptedAndShortResponses() throws {
  let disk = try PreloadDisk()
  defer { disk.remove() }
  for disconnected in [true, false] {
    #expect(throws: (any Error).self) {
      _ = try OfflinePreload.stage(
        .init(path: "A", entry: object("A", (1 << 20) + 1)), in: disk.folder
      ) { handle in
        let prefix = Data(count: 1 << 20)
        try handle.write(contentsOf: prefix)
        if disconnected { throw CancellationError() }
        return Data(SHA256.hash(data: prefix))
      }
    }
  }
  disk.workspace.discard()
  #expect(try FileManager.default.contentsOfDirectory(atPath: disk.archive.path).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: disk.folder.path))
}

extension SharedReadServer {
  @Test func offlinePreloadNeverJoinsDifferentResponses() async throws {
    var profile = Profile()
    profile.name = "Offline preload"
    profile.kind = .dav
    profile.host = "127.0.0.1"
    profile.port = try #require(SharedReadServer.port)
    profile.allowPlain = true
    profile.saveBattery = false
    let storage = try Storage(Account(profile), memory: ReadMemory(bytes: 8 << 20))
    guard storage.permitsOfflineCheck else { return }
    let reader = storage.offlineReader(session: storage.sessionGeneration)
    try #require(reader.lane != nil)
    let disk = try PreloadDisk()
    defer { disk.remove() }
    for name in [
      "cache-switch", "short-switch", "no-first-tag", "bad-first-tag", "bad-first-range",
    ] {
      let entry = try await storage.stat(name)
      let item = OfflinePreload.Item(path: name, entry: entry)
      let before = await storage.statistics()
      if name.hasSuffix("-switch") {
        // The fixture keeps size and ETag, but returns a different byte
        // for a request whose starting offset is greater than zero.
        let file = try await reader.stage(item, in: disk.folder)
        try disk.workspace.publish([file], checkpoint: {})
        let actual = try EditSession.original(
          in: disk.archive, path: name, size: entry.size, offset: 0, count: Int(entry.size),
          sealed: true)
        #expect(actual == Data(repeating: 0x35, count: Int(entry.size)))
        #expect(await storage.statistics().bytes - before.bytes == entry.size)
      } else {
        await #expect(throws: Failure.self) {
          _ = try await reader.stage(item, in: disk.folder)
        }
        #expect(
          !FileManager.default.fileExists(atPath: EditSession.savedFile(disk.folder, name).path))
      }
      #expect(await storage.statistics().requests == before.requests + 1)
    }
    print(
      "PASS automatic WebDAV original in one GET, failed closed for missing and changed ETag and wrong range"
    )
  }
}

/// Run in a separate process for each protocol. Neither the local HTTP
/// fixture nor the final validation of the sealed file enters the sample.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PRELOAD_PORT"] != nil))
func measureAutomaticOriginal() async throws {
  let env = ProcessInfo.processInfo.environment
  var p = Profile()
  p.name = "Automatic original"
  p.kind = env["MOUNTLY_PRELOAD_S3"] == "1" ? .s3 : .dav
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_PRELOAD_PORT"].flatMap(Int.init))
  p.allowPlain = true
  p.saveBattery = false
  p.user = "fixture"
  if p.kind == .s3 { p.bucket = "mountly-test" }
  let storage = try Storage(Account(p, secret: "fixture"))
  let reader = storage.offlineReader(session: storage.sessionGeneration)
  try #require(storage.permitsOfflineCheck && reader.lane != nil)
  let receive = env["MOUNTLY_PRELOAD_INCOMING"] == "1"
  let maximum = receive ? ("incoming", OfflineInbox.capacity) : ("maximum", ListPreparation.byteLimit)
  for (path, size) in [("warm", Int64(1 << 20)), maximum] {
    let disk = try PreloadDisk()
    defer { disk.remove() }
    let entry = object(path, size)
    let anchor = try SelectedDirectory(disk.root).node
    let lists = OfflineSelectionStore(
      directory: disk.root, anchor: anchor, profile: p.id, target: EditSession.diskTarget(p))
    let list = try lists.save(
      name: "Measurement", paths: [path],
      originals: [path: Entry(name: path, size: size, etag: "\"before\"")])
    var plan = OfflinePreload()
    plan.include(path, entry: entry)
    let target = receive ? disk.root.appending(path: OfflineInbox.name) : disk.archive
    let baseline = await storage.statistics()
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let file = try await reader.stage(plan.items[0], in: disk.folder, confirm: receive)
    if receive {
      let batch = try OfflineInbox.prepare(
        in: disk.workspace, profile: p, anchor: anchor, item: list, plan: plan, files: [file])
      try batch.publish {}
    } else {
      try disk.workspace.publish([file], checkpoint: {})
    }
    let elapsed = start.duration(to: .now)
    let after = try ProcessSample()
    let total = await storage.statistics()
    #expect(total.requests == baseline.requests + (receive ? 2 : 1))
    #expect(total.bytes == baseline.bytes + size * (receive ? 2 : 1))
    print(
      receive ? "INCOMING_MEMORY" : "PRELOAD_MEMORY", p.kind.rawValue, path, "bytes", size, "elapsed", elapsed, "cpu_us",
      after.cpu - before.cpu, "footprint_delta", Int64(after.memory) - Int64(before.memory),
      "peak_delta", after.peak - before.peak)
    let block = Data(repeating: 0x35, count: 64 << 10)
    var expected = SHA256()
    for _ in 0..<(Int(size) / block.count) { expected.update(data: block) }
    let url = EditSession.savedFile(target, path)
    #expect(
      try OriginalIntegrity.digest(url, size: size, sealed: true) == Data(expected.finalize()))
  }
}

@Test func offlinePreloadS3RequiresAnExactConditionBeforeConnecting() throws {
  var p = Profile()
  p.name = "Pinned GET"
  p.kind = .s3
  p.bucket = "mountly-test"
  p.host = "127.0.0.1"
  p.port = 1
  p.user = "fixture"
  p.allowPlain = true
  let account = Account(p, secret: "fixture")
  let remote = Remote(account)
  let owner = try Storage(account)
  let tag = "\"initial\""
  func refuse(_ expected: String?, headers: [String]) throws {
    let body = DigestTransfer(expected: 1, check: {})
    do {
      _ = try remote.call(
        p.url("file"), headers: headers, count: 1, fullSize: 1, version: expected, proof: body)
      Issue.record("Unpinned S3 original was accepted")
    } catch let issue as Failure {
      #expect(issue.status == 405)
    }
    #expect(remote.requests == 0)
  }
  try refuse(tag, headers: ["If-Match: " + tag])
  remote.readSession = .init(owner: owner, generation: owner.sessionGeneration)
  try refuse(nil, headers: [])
  try refuse(tag, headers: [])
  try refuse(tag, headers: ["If-Match: \"other\""])
  try refuse(tag, headers: ["If-Match: " + tag, "If-Match: *"])
  try refuse("W/\"weak\"", headers: ["If-Match: W/\"weak\""])
  try refuse("\"é\"", headers: ["If-Match: \"e\u{301}\""])
}

extension SharedReadServer {
  @Test func offlineInboxRequiresMatchingCompleteConditionalBodies() async throws {
    var profile = Profile()
    profile.name = "Incoming"
    profile.kind = .dav
    profile.host = "127.0.0.1"
    profile.port = try #require(Self.port)
    profile.allowPlain = true
    profile.saveBattery = false
    let storage = try Storage(Account(profile), memory: ReadMemory(bytes: 8 << 20))
    guard storage.permitsOfflineCheck else { return }
    let reader = storage.offlineReader(session: storage.sessionGeneration)
    try #require(reader.lane != nil)
    for name in ["incoming-switch", "incoming-cut", "incoming-stable"] {
      let disk = try PreloadDisk()
      defer { disk.remove() }
      let entry = try await storage.stat(name)
      let item = OfflinePreload.Item(path: name, entry: entry)
      let before = await storage.statistics()
      if name == "incoming-stable" {
        let file = try await reader.stage(item, in: disk.folder, confirm: true)
        #expect(
          file.digest == Data(SHA256.hash(data: Data(repeating: 0x35, count: Int(entry.size)))))
        #expect(await storage.statistics().bytes - before.bytes == entry.size * 2)
      } else {
        await #expect(throws: (any Error).self) {
          _ = try await reader.stage(item, in: disk.folder, confirm: true)
        }
        #expect(await storage.statistics().bytes - before.bytes >= entry.size)
      }
      disk.workspace.discard()
      #expect(try FileManager.default.contentsOfDirectory(atPath: disk.archive.path).isEmpty)
      #expect(!FileManager.default.fileExists(atPath: disk.folder.path))
    }
  }
}
