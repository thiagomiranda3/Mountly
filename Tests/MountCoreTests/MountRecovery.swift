import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private let source = URL(string: "http://127.0.0.1:12345/opaque-fixture/Mountly.dmg")!

private func inventory(
  at shadow: URL? = nil, point: URL? = nil, image: URL? = nil, duplicates: Int = 1,
  owner: uid_t = geteuid()
) throws -> Data {
  var images = [[String: Any]]()
  if let image {
    var entry: [String: Any] = ["image-path": image.absoluteString, "owner-uid": owner]
    entry["shadow-path"] = shadow?.path
    var device = ["dev-entry": "/dev/disk999"]
    device["mount-point"] = point?.path
    entry["system-entities"] = [device]
    images = Array(repeating: entry, count: duplicates)
  }
  return try PropertyListSerialization.data(
    fromPropertyList: ["images": images], format: .xml, options: 0)
}

@Test func diskAttachmentsCheckOwnersPathsAndAmbiguousResults() throws {
  let shadow = URL(filePath: "/var/folders/example/writes.shadow", directoryHint: .notDirectory)
  let other = URL(filePath: "/var/folders/different/writes.shadow", directoryHint: .notDirectory)
  let alias = URL(filePath: "/private" + shadow.path, directoryHint: .notDirectory)
  let point = URL(filePath: "/Users/example/Volumes/Test", directoryHint: .isDirectory)
  let live = try DiskAttachments.parse(inventory(at: alias, point: point, image: source))
  #expect(live.contains(source))
  #expect(throws: Failure.self) { try live.requireDetached(shadow) }
  try live.requireDetached(other)
  func owns(_ report: DiskAttachments) -> Bool {
    report.owns(source, point: point, shadow: shadow, device: "/dev/disk999")
  }
  #expect(owns(live))
  #expect(!live.owns(source, point: point, shadow: other, device: "/dev/disk999"))
  #expect(!live.owns(source, point: point, shadow: shadow, device: "/dev/disk998"))
  let unmounted = try DiskAttachments.parse(inventory(at: shadow, image: source))
  #expect(!owns(unmounted))
  #expect(throws: Failure.self) { try unmounted.requireDetached(shadow) }
  for data in [
    try inventory(), try inventory(at: shadow, point: point, image: source, duplicates: 2),
    try inventory(at: shadow, point: point, image: source, owner: geteuid() &+ 1),
    try inventory(at: shadow, point: point, image: source.deletingLastPathComponent()),
  ] {
    #expect(!owns(try DiskAttachments.parse(data)))
  }
  let unusable = try PropertyListSerialization.data(
    fromPropertyList: ["images": [["owner-uid": geteuid()]]], format: .xml, options: 0)
  for data in [Data(), Data("incomplete".utf8), unusable, Data(count: DiskAttachments.limit + 1)] {
    #expect(throws: Failure.self) { try DiskAttachments.parse(data) }
  }
}

@Test func mountDirectoryNeverRetiresAReplacementAtTheSamePath() throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let point = root.appendingPathComponent("point", isDirectory: true)
  let moved = root.appendingPathComponent("retired", isDirectory: true)
  try fm.createDirectory(at: point, withIntermediateDirectories: false)
  let claim = try Mount.Directory(point)
  try fm.moveItem(at: point, to: moved)
  try fm.createDirectory(at: point, withIntermediateDirectories: false)
  claim.removeEmpty()
  #expect(fm.fileExists(atPath: point.path))
  try fm.removeItem(at: point)
  try fm.createSymbolicLink(at: point, withDestinationURL: moved)
  claim.removeEmpty()
  #expect(try fm.destinationOfSymbolicLink(atPath: point.path) == moved.path)
  try fm.removeItem(at: point)
  try fm.moveItem(at: moved, to: point)
  claim.removeEmpty()
  #expect(!fm.fileExists(atPath: point.path))
}

@Test func mountDepartureRequiresIndependentEvidenceOfAbsence() throws {
  // No diskutil calls here. Reading the root entry must count as present.
  let root = URL(filePath: "/", directoryHint: .isDirectory)
  try #require(try MountTable.contains(root))
  #expect(throws: Failure.self) { try Mount.confirmDeparture(root) }
  #expect(throws: Failure.self) { try Mount.confirmDeparture(source) }
  try Mount.confirmDeparture(
    root.appending(path: "absent-" + UUID().uuidString, directoryHint: .isDirectory))
}

@Test func mountFailureOffersEjectionGuidanceOnlyAfterTheToolStarted() {
  let expected = String(
    format: L(
      "O macOS não confirmou a ejeção (%d). Se o volume continuar montado, aguarde o fim das cópias e feche os arquivos abertos antes de tentar de novo."
    ), 1)
  for operation in ["diskutil eject", "diskutil unmount", "diskutil image attach", "mount_webdav"] {
    for started in [false, true] {
      let error = Mount.CommandFailure(started: started, operation: operation, code: 1)
      let ejection = operation == "diskutil eject" || operation == "diskutil unmount"
      #expect(error.localizedDescription.contains(expected) == (started && ejection))
      #expect(error.localizedDescription.contains(operation))
    }
  }
}

#if DEBUG
  @Test func diskAttachmentsRejectMissingServicesAndCancellation() async throws {
    let empty = try inventory()
    try await DiskAttachments.$inventory.withValue({ empty }) {
      await DiskAttachments.$serviceAvailable.withValue(false) {
        await #expect(throws: Failure.self) { try await DiskAttachments.current() }
      }
      let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await DiskAttachments.current()
      }
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      let result = try await DiskAttachments.$serviceAvailable.withValue(true) {
        try await DiskAttachments.current()
      }
      #expect(!result.contains(source))
    }
  }

  @Test func mountCommandDistinguishesAnUnstartedToolFromALostReply() async throws {
    for started in [false, true] {
      let calls = Mutex<[Bool]>([])
      do {
        try await Mount.$commandFault.withValue({ _, completed in
          calls.withLock { $0.append(completed) }
          return completed == started ? ENOMEM : nil
        }) {
          // Harmless even if the simulated failure is accidentally removed.
          try await Mount.launch("/usr/bin/true", ["image", "attach", source.absoluteString])
        }
        Issue.record("Ignored command error")
      } catch let failure as Mount.CommandFailure {
        #expect(failure.started == started)
        #expect(failure.code == ENOMEM)
        #expect(failure.localizedDescription.contains("diskutil image attach"))
        #expect(!failure.localizedDescription.contains("opaque-fixture"))
      }
      #expect(calls.withLock { $0 } == (started ? [false, true] : [false]))
    }
  }

  @Test func launchRejectsExpiredPreparationOnlyBeforeStarting() async throws {
    for afterLaunch in [false, true] {
      var profile = Profile()
      profile.kind = .demo
      profile.name = "Opening"
      let store = try Storage(Account(profile))
      let opening = Storage.ReadSession(owner: store, generation: store.sessionGeneration)
      let phases = Mutex<[Bool]>([])
      do {
        try await Mount.$commandFault.withValue({ _, completed in
          phases.withLock { $0.append(completed) }
          if completed == afterLaunch { store.resetSession() }
          return nil
        }) {
          try await Mount.launch("/usr/bin/true", ["image", "attach"], opening: opening)
        }
        #expect(afterLaunch)
      } catch let failure as Failure {
        #expect(!afterLaunch && failure.status == 502)
      }
      #expect(phases.withLock { $0 } == (afterLaunch ? [false, true] : [false]))
    }
  }

  @Test func mountUnconfirmedKeepsTheBridgeUntilTheDeviceIsGone() async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    var p = Profile()
    p.name = "Detached"
    p.kind = .demo
    let bridge = try await Bridge.local(Storage(Account(p)))
    let claim = Mount.Attachment(directory: try Mount.Directory(root), source: source, shadow: nil)
    bridge.attachment.withLock { $0 = claim }
    let pending = Mount.Unconfirmed(holding: bridge)
    #expect(pending.includes(root))
    #expect(!pending.includes(root.deletingLastPathComponent()))
    let attached = try inventory(image: source)
    let empty = try inventory()
    await DiskAttachments.$serviceAvailable.withValue(true) {
      for data in [attached, Data("broken".utf8)] {
        let released = await DiskAttachments.$inventory.withValue({ data }) {
          await pending.releaseIfDetached()
        }
        #expect(!released)
        #expect(fm.fileExists(atPath: root.path))
      }
      let released = await DiskAttachments.$inventory.withValue({ empty }) {
        await pending.releaseIfDetached()
      }
      #expect(released)
      #expect(!fm.fileExists(atPath: root.path))
    }
  }
#endif

#if DEBUG
  /// Small detached disk fixture. Its shadow is deliberately just a sentinel,
  /// never passed to a real disk helper.
  private struct EditReservation {
    private struct Base: Codable {
      let target: String
      let image: LocalImage
      let sealed: Bool
    }
    private struct Point: Codable {
      let path: String
      let device: dev_t
      let inode: ino_t
      let shadow: ShadowIntegrity?
    }

    let root: URL
    let client: Storage
    let point: URL
    let changes: URL
    let receipt: URL
    let payload = Data("unchanged local bytes".utf8)
    let proof: Data

    init(_ root: URL, closed: Bool = true) throws {
      self.root = root
      var p = Profile()
      p.kind = .dav
      p.name = "Fixture"
      p.host = "127.0.0.1"
      p.port = 9999
      p.user = "placeholder"
      p.allowPlain = true
      p.readOnly = false
      p.localEdits = true
      client = try Storage(Account(p, secret: "fixture"))
      let folder = root.appendingPathComponent(p.id.uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let target = [
        p.kind.rawValue, p.endpoint, String(p.port), p.destinationUser,
        p.root, p.bucket, p.region,
      ].joined(separator: "\0")
      let base = try Base(
        target: lowerHex(SHA256.hash(data: Data(target.utf8))),
        image: LocalImage.directoryTestImage([]), sealed: true)
      try DiskState.write(base, to: folder.appendingPathComponent("base.plist"))
      changes = folder.appendingPathComponent("writes.shadow")
      try payload.write(to: changes)
      let identity = try #require(try ShadowIntegrity.identity(changes))
      var s = stat()
      guard lstat(root.path, &s) == 0 else { throw Failure("Cannot stat fixture") }
      point = root.appendingPathComponent(p.name, isDirectory: true)
      receipt = folder.appendingPathComponent("mount-point.plist")
      let seal = closed ? try ShadowIntegrity.capture(changes, identity) : .writing
      let old = Point(path: point.path, device: s.st_dev, inode: s.st_ino, shadow: seal)
      try DiskState.write(old, to: receipt)
      proof = try Data(contentsOf: receipt)
    }

    func open() async throws -> Bridge {
      try await Bridge.editing(client, base: root, journals: root.appendingPathComponent("journal"))
    }
  }

  @Test func mountReservationKeepsThePrivatePathAfterDirectoryCreation() async throws {
    // Under /private/var, standardizedFileURL may use a shorter spelling
    // once the mount point exists. A failed launch must still roll back.
    let local = MountTable.comparable(URL.temporaryDirectory.path)
    let base =
      local.hasPrefix("/var/") || local.hasPrefix("/tmp/")
      ? URL(filePath: "/private" + local, directoryHint: .isDirectory)
      : URL.temporaryDirectory
    let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try EditReservation(root)
    let bridge = try await fixture.open()
    let session = try #require(bridge.edits)
    try await session.reserveMount(fixture.point)
    #expect(try Data(contentsOf: fixture.receipt) != fixture.proof)
    try await session.releaseUnstarted(fixture.point)
    #expect(try Data(contentsOf: fixture.receipt) == fixture.proof)
    #expect(try Data(contentsOf: fixture.changes) == fixture.payload)
    #expect(!FileManager.default.fileExists(atPath: fixture.point.path))
    #expect(await fixture.client.statistics().requests == 0)
  }

  @Test func mountReservationRestoresCheckedProofOnlyBeforeLaunch() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try EditReservation(root)
    let bridge = try await fixture.open()
    let session = try #require(bridge.edits)
    try await session.reserveMount(fixture.point)
    #expect(try Data(contentsOf: fixture.receipt) != fixture.proof)
    try await session.releaseUnstarted(fixture.point)
    #expect(!FileManager.default.fileExists(atPath: fixture.point.path))
    #expect(try Data(contentsOf: fixture.receipt) == fixture.proof)
    #expect(try Data(contentsOf: fixture.changes) == fixture.payload)
    try await session.requireClosedForExpansion()
    try await session.reserveMount(fixture.point)
    let interrupted = try Data(contentsOf: fixture.receipt)
    try Data("a different writer".utf8).write(to: fixture.changes, options: .atomic)
    await #expect(throws: Failure.self) { try await session.releaseUnstarted(fixture.point) }
    #expect(try Data(contentsOf: fixture.receipt) == interrupted)
    #expect(try Data(contentsOf: fixture.changes) == Data("a different writer".utf8))
    #expect(await fixture.client.statistics().requests == 0)
  }

  @Test func mountInterruptedSessionRequiresAnIndependentDeviceCheck() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try EditReservation(root, closed: false)
    let attached = try inventory(at: fixture.changes, image: source)
    let empty = try inventory()
    try await DiskAttachments.$serviceAvailable.withValue(true) {
      for data in [attached, Data("incomplete".utf8)] {
        await DiskAttachments.$inventory.withValue({ data }) {
          await #expect(throws: Failure.self) { try await fixture.open() }
        }
        #expect(try Data(contentsOf: fixture.receipt) == fixture.proof)
        #expect(try Data(contentsOf: fixture.changes) == fixture.payload)
      }
      let reopened = try await DiskAttachments.$inventory.withValue({ empty }) {
        try await fixture.open()
      }
      #expect(reopened.edits?.drafts.needsReview == true)
      #expect(try Data(contentsOf: fixture.changes) == fixture.payload)
      #expect(await fixture.client.statistics().requests == 0)
    }
  }
#endif

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_MOUNT_OUTCOMES"] == "1"))
  func mountHelperConfirmsLostRepliesWithoutReplayingCommands() async throws {
    let base = URL.temporaryDirectory.appendingPathComponent(
      "Mountly-" + UUID().uuidString,
      isDirectory: true)
    defer { rmdir(base.path) }
    for image in [true, false] {
      var p = Profile()
      p.name = "ML-" + String(p.id.uuidString.prefix(7))
      p.kind = .demo
      p.hideLocalDisk = true
      let storage = try Storage(Account(p))
      let bridge = image ? try await Bridge.local(storage) : try Bridge(storage)
      let attach = image ? "diskutil image attach" : "mount_webdav"
      let detach = image ? "diskutil eject" : "diskutil unmount"
      let calls = Mutex<[String]>([])
      let point = try await Mount.$commandFault.withValue({ name, completed in
        if !completed { calls.withLock { $0.append(name) } }
        return name == attach && completed ? EIO : nil
      }) {
        try await Mount.attach(bridge, base: base)
      }
      @Sendable func eject() async throws {
        if image {
          try await Mount.ejectImage(point, owner: bridge)
        } else {
          try await Mount.detach(point, owner: bridge)
        }
      }
      #expect(calls.withLock { $0 } == [attach])
      #expect(try MountTable.contains(point))
      #expect(try await Mount.presence(point, owner: bridge) == .present)
      let original = try #require(bridge.attachment.withLock { $0?.volume })
      bridge.attachment.withLock {
        $0?.volume = MountTable.Volume(
          first: original.first &+ 1, second: original.second, owner: original.owner,
          kind: original.kind, source: original.source, flags: original.flags)
      }
      #expect(try await Mount.presence(point, owner: bridge) == .replaced)
      #expect(throws: Failure.self) { try Mount.checkOwner(bridge, at: point) }
      bridge.attachment.withLock { $0?.volume = original }
      // A helper that did not start must leave the live volume usable.
      do {
        try await Mount.$commandFault.withValue({ name, completed in
          name == detach && !completed ? ENOMEM : nil
        }) { try await eject() }
        Issue.record("Expected a pre-launch error")
      } catch let fault as Mount.CommandFailure {
        #expect(!fault.started)
        #expect(fault.code == ENOMEM)
      }
      #expect(try MountTable.contains(point))
      do {
        let bytes = try Data(contentsOf: point.appendingPathComponent("Leia-me.txt"))
        #expect(!bytes.isEmpty)
      } catch { Issue.record(error) }

      do {
        try await Mount.$commandFault.withValue({ name, completed in
          if !completed { calls.withLock { $0.append(name) } }
          return name == detach && completed ? EIO : nil
        }) { try await eject() }
        Issue.record("Expected a lost reply")
      } catch let fault as Mount.CommandFailure {
        #expect(fault.started)
        #expect(fault.code == EIO)
      }
      #expect(calls.withLock { $0 } == [attach, detach])
      #expect(try !MountTable.contains(point))
      #expect(try await Mount.presence(point, owner: bridge) == .absent)
      let pending = Mount.Unconfirmed(holding: bridge)
      try #require(await pending.releaseIfDetached())
      #expect(!FileManager.default.fileExists(atPath: point.path))
      print("PASS single attach and eject, allocation failure, lost acknowledgements", attach)
    }
  }
#endif
