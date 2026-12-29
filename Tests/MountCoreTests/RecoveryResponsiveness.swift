import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  extension EditSession {
    fileprivate func provideOriginalForRecovery(_ name: String, input: URL, size: Int64) throws {
      try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
      let snapshot = directory.appending(path: "snapshot")
      try FileManager.default.copyItem(at: input, to: snapshot)
      try OriginalIntegrity.install(
        snapshot, as: Self.savedFile(archive, name), size: size, expected: fileDigest(snapshot))
      originalEntries[name] = Entry(name: name, size: size)
    }
  }

  private struct LocalRecoveryFixture: Sendable {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let session: EditSession
    let storage: Storage
    let item: EditSession.RecoveryCopy
    let payload: Data
    var copy: URL { root.appending(path: "export") }
    var source: URL { root.appending(path: "seed") }

    init(bytes: Int = (1 << 20) + 39, attributes: Bool = false) async throws {
      payload = Data(repeating: 33, count: bytes)
      var profile = Profile()
      profile.kind = .dav
      profile.allowPlain = true
      profile.host = "127.0.0.1"
      profile.port = 9999
      profile.user = "fixture"
      profile.name = "Local recovery"
      profile.readOnly = false
      profile.localEdits = true
      profile.recordActivity = false
      storage = try Storage(Account(profile, secret: "fixture-only"))
      session = try EditSession(storage: storage, base: root, journals: root)
      let input = root.appending(path: "seed")
      try payload.write(to: input)
      if attributes { try AttributeFixture.attach(input) }
      try await session.preserve("old.txt", source: input, expected: fileDigest(input))
      let list = try await session.recoveryCopies()
      item = try #require(list.first)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  @Test(arguments: [false, true])
  func recoveryExportLetsSessionAnswerLocalQueries(original: Bool) async throws {
    let f = try await LocalRecoveryFixture()
    defer { f.remove() }
    if original {
      try await f.session.provideOriginalForRecovery(
        f.item.path, input: f.source, size: Int64(f.payload.count))
    }
    let gate = StalledIO()
    let (ready, signal) = AsyncStream<Void>.makeStream()
    let writing = Task {
      defer { signal.finish() }
      try await ExportFile.$intercept.withValue({ point, _ in
        guard point == .writing else { return }
        signal.yield()
        signal.finish()
        guard gate.hold() else { throw Failure("The export blocked a local session query") }
      }) {
        if original {
          try await f.session.exportOriginal(f.item.path, to: f.copy)
        } else {
          try await f.session.exportCopy(f.item, to: f.copy)
        }
      }
    }
    defer { gate.release() }
    var events = ready.makeAsyncIterator()
    try #require(await events.next() != nil)
    let driver = DispatchQueue(label: "Test.recovery.lookup", qos: .userInitiated)
    let elapsed = try await Task(executorPreference: driver) {
      let start = ContinuousClock.now
      gate.request()
      defer { gate.release() }
      let names = try await f.session.originalNames(matching: "old")
      #expect(names == (original ? ["old.txt"] : []))
      let copies = try await f.session.recoveryCopies()
      #expect(copies.map(\.id) == [f.item.id])
      return start.duration(to: .now)
    }.value
    print("Recovery queries with export held", original ? "original" : "recovery", elapsed)
    try await writing.value
    #expect(try Data(contentsOf: f.copy) == f.payload)
    #expect(await f.storage.statistics().requests == 0)
  }

  @Test func recoveryInUseRejectsRemovalAndCancellationReleasesTheReader() async throws {
    let f = try await LocalRecoveryFixture()
    defer { f.remove() }
    // Deliberately *not* an independent copy. Even if the reader check
    // regresses, this fixture must never move anything to the user's Trash.
    try Data("other".utf8).write(to: f.source)
    let root = try await LocalCopyFolder.inspect(f.root)
    let selected = try await EditSession.RetainedCopy.select(f.source, in: root)
    let gate = StalledIO()
    let (events, notify) = AsyncStream<Void>.makeStream()
    let writing = Task {
      defer { notify.finish() }
      try await ExportFile.$intercept.withValue({ point, _ in
        if point == .writing {
          notify.yield()
          notify.finish()
          guard gate.hold() else { throw Failure("Removal waited for the export") }
        }
      }) {
        try await f.session.exportCopy(f.item, to: f.copy, in: root)
      }
    }
    defer { gate.release() }
    var started = events.makeAsyncIterator()
    try #require(await started.next() != nil)
    gate.request()
    do {
      try await f.session.trashCopy(f.item, keeping: selected)
      Issue.record("Removed an active recovery copy")
    } catch let error as Failure { #expect(error.status == 423) }
    writing.cancel()
    gate.release()
    await #expect(throws: CancellationError.self) { try await writing.value }
    #expect(await f.session.recoveryReaders.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: f.copy.path))
    #expect(try Data(contentsOf: f.item.url) == f.payload)
    try await f.session.exportCopy(f.item, to: f.copy, in: root)
    #expect(try await f.session.requireIndependentCopy(f.item, keeping: f.copy).identical)
  }

  @Test(arguments: [32, (1 << 20) + 117])
  func recoveryMustReadTheRetainedFileEvenAcrossAParentExchange(_ count: Int) async throws {
    let f = try await LocalRecoveryFixture(bytes: count)
    defer { f.remove() }
    let directory = f.root.appending(path: "chosen")
    let other = f.root.appending(path: "other")
    let kept = directory.appending(path: "independent")
    let displaced = f.root.appending(path: "simulated-trash")
    let different = Data(repeating: 32, count: count)
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    try different.write(to: kept)
    try f.payload.write(to: other.appending(path: "independent"))
    let folder = try await LocalCopyFolder.inspect(directory)
    let selected = try await EditSession.RetainedCopy.select(kept, in: folder)
    let swaps = Mutex(0)
    // A file browser sees the same two directories before and after the
    // comparison. Only the replacement contains the required bytes.
    await EditSession.InspectedFile.$inspecting.withValue({ path, entering in
      if path == kept {
        swaps.withLock { n in
          #expect(entering == (n == 0))
          n += 1
        }
        guard renamex_np(directory.path, other.path, UInt32(RENAME_SWAP)) == 0 else {
          throw ExportFile.ioError()
        }
      }
    }) {
      await #expect(throws: Failure.self) {
        try await f.session.moveRecovery(f.item, keeping: selected) {
          try FileManager.default.moveItem(at: $0, to: displaced)
        }
      }
    }
    #expect(swaps.withLock { $0 } == 2)
    #expect(!fm.fileExists(atPath: displaced.path))
    #expect(try Data(contentsOf: kept) == different)
    #expect(try Data(contentsOf: f.item.url) == f.payload)
  }

  @Test(arguments: [32, (1 << 20) + 117])
  func recoveryRemovalRequiresAllForksAndCompletesOnlyAfterRetry(_ count: Int) async throws {
    let f = try await LocalRecoveryFixture(bytes: count, attributes: true)
    defer { f.remove() }
    let folder = try await LocalCopyFolder.inspect(f.root)
    let retired = f.root.appending(path: "not-the-real-trash")
    let move: @Sendable (URL) throws -> Void = {
      try FileManager.default.moveItem(at: $0, to: retired)
    }
    try f.payload.write(to: f.copy)
    let plain = try await EditSession.RetainedCopy.select(f.copy, in: folder)
    await #expect(throws: Failure.self) {
      try await f.session.moveRecovery(f.item, keeping: plain, using: move)
    }
    try AttributeFixture.attach(f.copy)
    // The original confirmation expired even though this is now a good copy.
    await #expect(throws: Failure.self) {
      try await f.session.moveRecovery(f.item, keeping: plain, using: move)
    }
    let selected = try await EditSession.RetainedCopy.select(f.copy, in: folder)
    let interrupted = Task {
      try await EditSession.InspectedFile.$inspecting.withValue({ url, entering in
        if !entering, url == f.copy { withUnsafeCurrentTask { $0?.cancel() } }
      }) {
        try await f.session.moveRecovery(f.item, keeping: selected, using: move)
      }
    }
    await #expect(throws: CancellationError.self) { try await interrupted.value }
    #expect(try Data(contentsOf: f.item.url) == f.payload)
    try AttributeFixture.verify(f.item.url)
    #expect(!FileManager.default.fileExists(atPath: retired.path))
    #expect(await f.session.recoveryReaders.isEmpty)
    try await f.session.moveRecovery(f.item, keeping: selected, using: move)
    #expect(try await f.session.recoveryCopies().isEmpty)
    let old = retired.appending(path: f.item.url.lastPathComponent)
    for url in [old, f.copy] {
      #expect(try Data(contentsOf: url) == f.payload)
      try AttributeFixture.verify(url)
    }
  }

  @Test func recoveryRetainedHashDoesNotMoveTheReadCursor() throws {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(repeating: 67, count: 2_054_112).write(to: url)
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    try file.seek(toOffset: 80_243)
    for _ in 0..<2 {
      let result = try fileDigest(descriptor: file.fileDescriptor) { _ in true }
      #expect(result == (try fileDigest(url)))
      #expect(try file.offset() == 80_243)
    }
  }

  @Test(arguments: ["folder", "receipt", "file"])
  func recoverySelectionRejectsReplacementWhileExporting(_ change: String) async throws {
    let f = try await LocalRecoveryFixture()
    defer { f.remove() }
    let fm = FileManager.default
    let receipt = f.item.id.appending(path: "info.plist")
    let kept = f.root.appending(path: "original")
    let original = try Data(contentsOf: receipt)
    let target = change == "receipt" ? receipt : (change == "folder" ? f.item.id : f.item.url)
    await ExportFile.$intercept.withValue({ point, _ in
      guard point == .writing else { return }
      try FileManager.default.moveItem(at: target, to: kept)
      try FileManager.default.copyItem(at: kept, to: target)
    }) {
      await #expect(throws: Failure.self) { try await f.session.exportCopy(f.item, to: f.copy) }
    }
    #expect(!fm.fileExists(atPath: f.copy.path))
    #expect(try Data(contentsOf: receipt) == original)
    #expect(try Data(contentsOf: f.item.url) == f.payload)
    #expect(await f.session.recoveryReaders.isEmpty)
    await #expect(throws: Failure.self) { try await f.session.compareCopy(f.item, with: f.source) }
    let refreshed = try #require(try await f.session.recoveryCopies().first)
    #expect(try await f.session.compareCopy(refreshed, with: f.source).identical)
  }
#endif
