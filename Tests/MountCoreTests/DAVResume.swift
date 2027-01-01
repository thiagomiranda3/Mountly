import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private let enabled = ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil
private let oldByte: UInt8 = 0x35
private let newByte: UInt8 = 0x46

private func davTestProfile() throws -> Profile {
  var p = Profile()
  p.kind = .dav
  p.name = "Reused ETag"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  return p
}

private func cachePrefix(
  _ profile: Profile, _ name: String, _ entry: Entry,
  _ destination: URL, _ size: Int
) async throws {
  let saved = try await CopyCheckpoint(
    profile: profile, path: name, entry: entry, destination: destination)
  try saved.append(Data(repeating: oldByte, count: size))
  try saved.save()
}

@Test(.enabled(if: enabled))
func davCheckpointWithReusedTagNeverPublishesMixedBytes() async throws {
  let profile = try davTestProfile()
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let path = "saved-switch"
  let entry = try await Storage(Account(profile)).stat(path)
  let original = Data(repeating: oldByte, count: Int(entry.size))
  let occupied = root.appending(path: "keep")
  let marker = Data("independent destination".utf8)
  try marker.write(to: occupied, options: .withoutOverwriting)
  for pos in [1, (512 << 10) + 73, Int(entry.size) - 1, Int(entry.size)] {
    let dest = root.appending(path: "resume-\(pos)")
    try await cachePrefix(profile, path, entry, dest, pos)
    let checkpoint = CopyCheckpoint.folder(for: dest).appending(path: "content")
    let store = try Storage(Account(profile))
    let selection = CopyApproval(
      dest, in: try await LocalCopyFolder.inspect(root), from: store,
      generation: store.sessionGeneration)
    guard
      case .partial(let approval, let bytes, let total, let tail) =
        try await selection.reviewCheckpoint(for: path),
      bytes == pos, total == entry.size, tail == 0
    else { throw Failure("No WebDAV checkpoint") }
    #expect(await store.statistics().requests == 0)
    let control = DownloadControl()
    let events = Mutex([CopyPhase]())
    control.observePhases { phase in events.withLock { $0.append(phase) } }
    do {
      try await store.download(
        path, to: dest, control: control, verifiedCopy: true, approval: approval
      ) {
        _, _ in
      }
      Issue.record("Published changed DAV content from checkpoint at \(pos)")
    } catch let error as Failure {
      #expect(error.status == 412)
      #expect(
        error.message
          == L(
            "A parte salva difere do arquivo no servidor. Confira a origem e escolha outro nome para salvar a nova versão."
          ))
    }
    #expect(events.withLock { $0.first } == .checkingLocal(checked: 0, saved: Int64(pos)))
    #expect(events.withLock { $0.contains(.checkingPrefix(checked: 0, saved: Int64(pos))) })
    #expect(events.withLock { $0.last } == .transferring)
    #expect(!fm.fileExists(atPath: dest.path))
    if fm.fileExists(atPath: checkpoint.path) {
      #expect(try Data(contentsOf: checkpoint) == original.prefix(pos))
    } else {
      Issue.record("Lost the only user checkpoint at \(pos)")
    }
    #expect(try Data(contentsOf: occupied) == marker)
  }
  try await cachePrefix(profile, path, entry, occupied, 913)
  let storage = try Storage(Account(profile))
  await #expect(throws: Failure.self) {
    try await storage.download(path, to: occupied, control: DownloadControl(), verifiedCopy: true) {
      _, _ in
    }
  }
  #expect(try Data(contentsOf: occupied) == marker)
  let newFile = root.appending(path: "new")
  try await storage.download(path, to: newFile, control: DownloadControl(), verifiedCopy: true) {
    _, _ in
  }
  #expect(try Data(contentsOf: newFile) == Data(repeating: newByte, count: Int(entry.size)))
}

@Test(.enabled(if: enabled))
func davPausedCopyMustCompareTheAlreadySavedBytes() async throws {
  let profile = try davTestProfile()
  let storage = try Storage(Account(profile))
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let marker = URL(
    filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"])
  )
  .appending(path: "pause-switch")
  let name = "pause-switch"
  let dest = root.appending(path: "saved")
  let control = DownloadControl()
  let wait = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  let job = Task {
    defer { wait.continuation.finish() }
    try await storage.download(name, to: dest, control: control, verifiedCopy: true) { done, size in
      if done > 0 && done < size && control.pauseSequence == 0 {
        control.pause()
        wait.continuation.yield(())
      }
    }
  }
  defer {
    control.cancel()
    job.cancel()
  }
  var signal = wait.stream.makeAsyncIterator()
  try #require(await signal.next() != nil)
  for _ in 0..<200 {
    if !(await storage.statistics().streaming) { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  try #require(!(await storage.statistics().streaming))
  try Data().write(to: marker, options: .withoutOverwriting)
  defer { try? fm.removeItem(at: marker) }
  let prefix = CopyCheckpoint.folder(for: dest).appending(path: "content")
  let bytes = try Data(contentsOf: prefix)
  try #require(!bytes.isEmpty && bytes.count < 4 << 20)
  try #require(bytes == Data(repeating: oldByte, count: bytes.count))
  control.resume()
  do {
    try await job.value
    Issue.record("Published a mixed file after a pause")
  } catch let error as Failure { #expect(error.status == 412) }
  #expect(!fm.fileExists(atPath: dest.path))
  #expect(try Data(contentsOf: prefix) == bytes)
}

@Test(.enabled(if: enabled))
func davMixedRangesCannotBecomeOneSavedFile() async throws {
  let p = try davTestProfile()
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  for name in ["short-switch", "cache-switch"] {
    let cache = BlockCache(root: root.appending(path: "cache"))
    if name == "cache-switch" {
      cache.configure(bytes: 8 << 20, reserveBytes: 0)
    }
    let storage = try Storage(Account(p), cache: cache)
    let dest = root.appending(path: name)
    let entry = try await storage.stat(name)
    let before = await storage.statistics()
    try await storage.download(name, to: dest, control: DownloadControl(), verifiedCopy: true) {
      _, _ in
    }
    let data = try Data(contentsOf: dest)
    try #require(data.count == entry.size)
    let observed = Set(data)
    #expect(observed == [oldByte] || observed == [newByte])
    let result = await storage.statistics()
    #expect(result.requests == before.requests + 3)
    #expect(result.bytes == before.bytes + entry.size)
  }
}

#if DEBUG
  private func waitForCondition(line: Int = #line, _ matches: () async -> Bool) async throws {
    let start = ContinuousClock.now
    var previous = start
    var longest = Duration.zero
    while !(await matches()) {
      let now = ContinuousClock.now
      longest = max(longest, now - previous)
      try #require(
        now - start < .seconds(6),
        "DAV check at line \(line) took \(now - start), longest gap \(longest)")
      previous = now
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test(.enabled(if: enabled))
  func davBusyVerificationCannotAttestToMixedBytes() async throws {
    for exact in [false, true] {
      let storage = try Storage(Account(try davTestProfile()))
      let name = "verification-switch"
      let entry = try await storage.stat(name)
      let source = "saved-switch"
      let other = try await storage.stat(source)
      let session = storage.sessionGeneration
      let held = try #require(
        try await storage.openStream(
          source, entry: other, range: 0..<other.size, session: session, independent: true))
      defer { held.cancel() }
      try await waitForCondition { held.pipe.published > 0 }
      let digest = Task {
        if exact {
          return try await storage.comparisonDigest(name, entry: entry, session: session)
        }
        return try await Data(storage.verifyUpload(name, entry: entry, session: session))
      }
      defer { digest.cancel() }
      try await waitForCondition { storage.waitingDAVReaders == 1 }
      #expect(try await storage.list("").contains { $0.name == name })
      held.cancel()
      let actual = try await digest.value
      #expect(actual == Data(SHA256.hash(data: Data(repeating: oldByte, count: Int(entry.size)))))
      // Counters advance at completion, including the cancelled download.
      #expect(storage.transportHealth.operations["GET"] == 2)
      #expect(storage.waitingDAVReaders == 0)
    }
  }

  @Test(.enabled(if: enabled))
  func davBusyVerificationCanRetireBeforeTheSourceResponds() async throws {
    let storage = try Storage(Account(try davTestProfile()))
    let entry = try await storage.stat("verification-switch")
    let other = try await storage.stat("saved-switch")
    let token = storage.sessionGeneration
    let held = try #require(
      try await storage.openStream(
        other.name, entry: other, range: 0..<other.size, session: token, independent: true))
    defer { held.cancel() }
    try await waitForCondition { held.pipe.published > 0 }
    let cancelled = Task {
      try await storage.verifyUpload(entry.name, entry: entry, session: token)
    }
    defer { cancelled.cancel() }
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    #expect(storage.waitingDAVReaders == 0)
    let reset = Task {
      try await storage.comparisonDigest(entry.name, entry: entry, session: token)
    }
    defer { reset.cancel() }
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    storage.resetSession()
    await #expect(throws: Failure.self) { _ = try await reset.value }
    #expect(storage.waitingDAVReaders == 0)
    try await waitForCondition { storage.bulkAvailable }
    #expect(storage.transportHealth.operations["GET"] == 1)
  }

  @Test(.enabled(if: enabled))
  func davCheckpointProgressDoesNotCountTheSameBytesTwice() async throws {
    let profile = try davTestProfile()
    let storage = try Storage(Account(profile))
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let path = "cache-switch"
    let item = try await storage.stat(path)
    let file = root.appending(path: "copy")
    let offset: Int64 = (2 << 20) + 13
    try await cachePrefix(profile, path, item, file, Int(offset))
    let selection = CopyApproval(
      file, in: try await LocalCopyFolder.inspect(root), from: storage,
      generation: storage.sessionGeneration)
    guard
      case .partial(let approval, let saved, _, _) = try await selection.reviewCheckpoint(for: path),
      saved == offset
    else { throw Failure("No WebDAV checkpoint") }
    let other = try await storage.stat("saved-switch")
    let held = try #require(
      try await storage.openStream(
        other.name, entry: other, range: 0..<other.size, session: storage.sessionGeneration,
        independent: true))
    defer { held.cancel() }
    try await waitForCondition { held.pipe.published > 0 }
    let events = Mutex([CopyPhase]())
    let values = Mutex([Int64]())
    let control = DownloadControl()
    control.observePhases { phase in events.withLock { $0.append(phase) } }
    let task = Task {
      try await storage.download(
        path, to: file, control: control, verifiedCopy: true, approval: approval
      ) { done, _ in
        values.withLock { $0.append(done) }
      }
    }
    defer { control.cancel(); task.cancel() }
    try await waitForCondition { events.withLock { $0.last == .waitingForReader } }
    #expect(values.withLock { $0 } == [offset])
    held.cancel()
    try await task.value
    let samples = events.withLock { $0 }
    let initial = CopyPhase.checkingPrefix(checked: 0, saved: offset)
    #expect(samples.first == .checkingLocal(checked: 0, saved: offset))
    let network = try #require(samples.firstIndex(of: initial))
    #expect(Array(samples[network...].prefix(3)) == [initial, .waitingForReader, initial])
    #expect(samples.last == .transferring)
    #expect(
      samples.contains {
        if case .checkingPrefix(let done, let total) = $0 {
          return done > 0 && done < total && total == offset
        }
        return false
      })
    let positions = values.withLock { $0 }
    #expect(positions.first == offset && positions.last == item.size)
    #expect(positions == positions.sorted() && positions.allSatisfy { $0 <= item.size })
    #expect(try Data(contentsOf: file) == Data(repeating: oldByte, count: Int(item.size)))
    print("PASS separate prefix and waiting phases, verified saved bytes counted once")
  }

  @Test(.enabled(if: enabled))
  func davWaitingReadLeavesTheFolderAvailableAndCanBeRetired() async throws {
    let profile = try davTestProfile()
    let storage = try Storage(Account(profile))
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let source = "saved-switch"
    let entry = try await storage.stat(source)
    let held = try #require(
      try await storage.openStream(
        source, entry: entry, range: 0..<entry.size, session: storage.sessionGeneration,
        independent: true))
    defer { held.cancel() }
    // The first connection cannot complete without acknowledgements.
    // A different large file parks, but a listing and a short read stay live.
    try await waitForCondition { held.pipe.published > 0 }
    func start(_ control: DownloadControl, _ name: String) -> Task<Void, Error> {
      Task {
        try await storage.download(
          "short-switch", to: root.appending(path: name),
          control: control, verifiedCopy: true
        ) { _, _ in }
      }
    }
    // Pause from the phase callback, after the busy slot is observed but
    // before registerRead can install its cancellation callback.
    let early = DownloadControl()
    early.observePhases { [weak early] phase in
      if phase == .waitingForReader, early?.pauseSequence == 0 { early?.pause() }
    }
    let first = start(early, "early")
    defer {
      early.cancel()
      first.cancel()
    }
    try await waitForCondition { early.parkedCount == 1 }
    #expect(storage.waitingDAVReaders == 0 && early.monitoredReadCount == 0)
    #expect(try await storage.list("").contains { $0.name == "small" })
    early.resume()
    try await waitForCondition { storage.waitingDAVReaders == 1 && early.monitoredReadCount == 1 }
    early.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(early.parkedCount == 0 && early.monitoredReadCount == 0)
    #expect(storage.waitingDAVReaders == 0)
    let control = DownloadControl()
    let paused = start(control, "paused")
    defer {
      control.cancel()
      paused.cancel()
    }
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    let small = try await storage.stat("small")
    let stage = try await NativeReadStage(
      storage, path: "small", entry: small,
      range: 0..<small.size, session: storage.sessionGeneration)
    let actual = try stage.read(at: 0, through: small.size)
    #expect(actual == Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }))
    control.pause()
    try await waitForCondition { storage.waitingDAVReaders == 0 && control.parkedCount == 1 }
    control.resume()
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    control.cancel()
    await #expect(throws: CancellationError.self) { try await paused.value }
    #expect(storage.waitingDAVReaders == 0)
    let stopped = start(DownloadControl(), "stopped")
    defer { stopped.cancel() }
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    stopped.cancel()
    await #expect(throws: CancellationError.self) { try await stopped.value }
    #expect(storage.waitingDAVReaders == 0)
    let stale = start(DownloadControl(), "old-session")
    defer { stale.cancel() }
    try await waitForCondition { storage.waitingDAVReaders == 1 }
    storage.resetSession()
    await #expect(throws: Failure.self) { try await stale.value }
    #expect(storage.waitingDAVReaders == 0)
    #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
    try await start(DownloadControl(), "new-session").value
    #expect(
      try Data(contentsOf: root.appending(path: "new-session"))
        == Data(repeating: oldByte, count: (1 << 20) + 113))
  }
#endif

#if DEBUG
  @Test(arguments: ["cancel", "pause", "fast"])
  func independentCopiesCanRetireASilentReader(_ action: String) async throws {
    var p = Profile()
    p.name = "Paired readers"
    p.kind = .demo
    let store = try Storage(Account(p))
    let payload = Data((0..<256).map { UInt8($0) })
    let item = Entry(name: "file", size: Int64(payload.count), etag: "\"pinned\"")
    let pipe = ReadPipe(expected: payload.count, version: item.etag, paired: true)
    defer { pipe.cancel() }
    let first = try #require(pipe.subscribe())
    let second = try #require(pipe.subscribe())
    let control = DownloadControl()
    let other = DownloadControl()
    let stopped = Task {
      try await store.consume(
        item.name, entry: item, range: 0..<item.size, prepared: first, copyControl: control
      ) { _ in Issue.record("Retired reader consumed data") }
    }
    let survivor = Task {
      var received = Data()
      try await store.consume(
        item.name, entry: item, range: 0..<item.size, prepared: second, copyControl: other
      ) { received.append($0) }
      return received
    }
    defer { stopped.cancel(); survivor.cancel() }
    try await waitForCondition { control.monitoredReadCount == 1 && other.monitoredReadCount == 1 }
    if action == "cancel" { control.cancel() } else { control.pause() }
    if action == "fast" { control.resume() }
    try await waitForCondition { control.monitoredReadCount == 0 }
    do {
      try await stopped.value
      Issue.record("Inactive copy completed")
    } catch {
      #expect((error is CancellationError) == (action == "cancel"))
    }
    #expect(pipe.active && other.monitoredReadCount == 1)
    try #require(
      payload.withUnsafeBytes {
        pipe.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
      })
    pipe.finish()
    #expect(try await survivor.value == payload)
    #expect(other.monitoredReadCount == 0)
  }

  @Test(.enabled(if: enabled), arguments: ["cancel", "pause", "fast"], ["stream", "buffer"])
  func davCopyCanStopWhileTheOriginIsSilent(_ action: String, _ mode: String) async throws {
    let storage = try Storage(Account(try davTestProfile()))
    let base = URL(
      filePath: try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]))
    let path = "group-copy-" + (mode == "stream" ? "" : mode + "-") + action
    let release = base.appending(path: path)
    let started = base.appending(path: path + ".started")
    let destination = base.appending(path: "result-" + path)
    let control = DownloadControl()
    let ended = Mutex(false)
    let task = Task {
      defer { ended.withLock { $0 = true } }
      try await storage.download(path, to: destination, control: control, verifiedCopy: true) {
        _, _ in
      }
    }
    defer {
      try? Data().write(to: release, options: .withoutOverwriting)
      control.cancel()
      task.cancel()
    }
    try await waitForCondition { FileManager.default.fileExists(atPath: started.path) }
    let before = ContinuousClock.now
    if action == "cancel" {
      control.cancel()
    } else {
      control.pause()
      if action == "fast" { control.resume() }
    }
    if action != "fast" {
      let limit = before + .seconds(2)
      while !ended.withLock({ $0 }) && control.parkedCount == 0 && ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(5))
      }
      print("SILENT_COPY", mode, action, before.duration(to: .now))
      try #require(action == "cancel" ? ended.withLock({ $0 }) : control.parkedCount == 1)
      #expect(!FileManager.default.fileExists(atPath: destination.path))
      try await waitForCondition { !(await storage.statistics()).streaming }
      print("SILENT_FREE", mode, action, before.duration(to: .now))
      #expect((try await storage.stat("small")).size == 4096)
    }
    try Data().write(to: release, options: .withoutOverwriting)
    if action == "cancel" {
      await #expect(throws: CancellationError.self) { try await task.value }
      #expect(!FileManager.default.fileExists(atPath: destination.path))
    } else {
      control.resume()
      try await task.value
      let data = try Data(contentsOf: destination)
      #expect(data.count == (mode == "stream" ? 4 << 20 : (128 << 10) + 7))
      #expect(
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
          for index in buffer.indices where buffer[index] != UInt8(truncatingIfNeeded: index) {
            return false
          }
          return true
        })
    }
  }

  @Test(.enabled(if: enabled), arguments: ["buffer", "stream"], ["pause", "cancel", "changed"])
  func silentDownloadVerification(_ mode: String, _ action: String) async throws {
    let storage = try Storage(Account(try davTestProfile()))
    let name = "group-verify-" + mode + "-" + action
    let root = URL(
      filePath: try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]))
    let started = root.appending(path: name + ".started")
    let release = root.appending(path: name)
    let output = root.appending(path: name + ".out", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    let target = output.appending(path: "copy")
    let entry = try await storage.stat(name)
    try #require(!entry.versioned)
    let control = DownloadControl()
    let done = Mutex(false)
    let task = Task {
      defer { done.withLock { $0 = true } }
      try await storage.download(name, to: target, control: control, verifiedCopy: true) { _, _ in }
    }
    defer {
      try? Data().write(to: release, options: .withoutOverwriting)
      control.cancel()
      task.cancel()
    }
    try await waitForCondition {
      FileManager.default.fileExists(atPath: started.path) || done.withLock { $0 }
    }
    guard FileManager.default.fileExists(atPath: started.path) else {
      try await task.value  // Surface a transport failure before the selected response.
      throw Failure("Download completed before the server held the verification")
    }
    let before = ContinuousClock.now
    if action == "cancel" { control.cancel() } else { control.pause() }
    while !done.withLock({ $0 }) && control.parkedCount == 0
      && ContinuousClock.now - before < .seconds(2)
    {
      try await Task.sleep(for: .milliseconds(5))
    }
    print("SILENT_VERIFICATION", mode, action, before.duration(to: .now))
    try #require(action == "cancel" ? done.withLock({ $0 }) : control.parkedCount == 1)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    try await waitForCondition { !(await storage.statistics()).streaming }
    #expect((try await storage.stat("small")).size == 4096)
    try Data().write(to: release, options: .withoutOverwriting)
    if action == "cancel" {
      await #expect(throws: CancellationError.self) { try await task.value }
    } else {
      control.resume()
      if action == "changed" {
        do {
          try await task.value
          Issue.record("Published a stale staged file after a pause")
        } catch let problem as Failure {
          #expect(problem.status == 412)
        }
      } else {
        try await task.value
        let bytes = try Data(contentsOf: target)
        #expect(bytes.count == entry.size)
        #expect(
          bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            for i in buffer.indices where buffer[i] != UInt8(truncatingIfNeeded: i) { return false }
            return true
          })
      }
    }
    if action != "pause" {
      #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }
    let requests = try String(contentsOf: root.appending(path: name + ".ranges"), encoding: .utf8)
    #expect(requests.split(separator: "\n").count == (action == "cancel" ? 2 : 3))
  }

  @Test(.enabled(if: enabled), arguments: ["archive", "folder", "folder-pause"])
  func silentBatchVerification(_ mode: String) async throws {
    var profile = try davTestProfile()
    let offline = mode == "archive"
    if offline {
      profile.readOnly = false
      profile.localEdits = true
      profile.root = "verify-archive"
    }
    let storage = try Storage(Account(profile))
    let name = "group-verify-" + mode
    let root = URL(
      filePath: try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]))
    let started = root.appending(path: name + ".started")
    let release = root.appending(path: name)
    let work = root.appending(path: name + ".test", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
    let journal = work.appending(path: "Journal", directoryHint: .isDirectory)
    let folder = work.appending(path: "copy", directoryHint: .isDirectory)
    let archive = work.appending(path: profile.id.uuidString).appending(path: "Originals")
    let target = offline ? EditSession.savedFile(archive, name) : folder.appending(path: name)
    let done = Mutex(false)
    let stop = DownloadControl()
    @Sendable func receive(_ control: DownloadControl) async throws {
      if offline {
        let bridge = try await Bridge.editing(storage, base: work, journals: journal)
        bridge.stop()
      } else {
        try await storage.downloadFolder(
          "", to: folder, control: control, selection: [name: false]
        ) { _, _ in }
      }
    }
    let task = Task {
      defer { done.withLock { $0 = true } }
      try await receive(stop)
    }
    defer {
      try? Data().write(to: release, options: .withoutOverwriting)
      task.cancel()
      stop.cancel()
    }
    try await waitForCondition { FileManager.default.fileExists(atPath: started.path) }
    let before = ContinuousClock.now
    let paused = mode == "folder-pause"
    if offline { task.cancel() } else if paused { stop.pause() } else { stop.cancel() }
    while !done.withLock({ $0 }) && stop.parkedCount == 0
      && ContinuousClock.now - before < .seconds(2)
    {
      try await Task.sleep(for: .milliseconds(5))
    }
    print("SILENT_BATCH", mode, before.duration(to: .now))
    try #require(paused ? stop.parkedCount == 1 : done.withLock({ $0 }))
    if !paused { await #expect(throws: CancellationError.self) { try await task.value } }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    try Data().write(to: release, options: .withoutOverwriting)
    if paused {
      stop.resume()
      try await task.value
    } else {
      try await receive(DownloadControl())
    }
    #expect(
      try Data(contentsOf: target) == Data((0..<131_079).map { UInt8(truncatingIfNeeded: $0) }))
    let ranges = try String(contentsOf: root.appending(path: name + ".ranges"), encoding: .utf8)
    #expect(ranges.split(separator: "\n").count == (offline ? 4 : 3))
  }

  @Test(.enabled(if: enabled))
  func bufferedCopyWithdrawalKeepsAJoinedRangeAlive() async throws {
    let storage = try Storage(Account(try davTestProfile()))
    let name = "group-copy-buffer-shared"
    let base = URL(
      filePath: try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]))
    let started = base.appending(path: name + ".started")
    let release = base.appending(path: name)
    let entry = try await storage.stat(name)
    let control = DownloadControl()
    let copy = Task {
      try await storage.consume(
        name, entry: entry, range: 0..<entry.size, copyControl: control
      ) { _ in Issue.record("A cancelled copy received a block") }
    }
    defer {
      try? Data().write(to: release, options: .withoutOverwriting)
      control.cancel()
      copy.cancel()
    }
    try await waitForCondition { FileManager.default.fileExists(atPath: started.path) }
    let other = Task {
      try await storage.networkRead(name, entry: entry, at: 37, count: 113)
    }
    defer { other.cancel() }
    try await waitForCondition { await storage.networkReads.waiting == 2 }
    control.cancel()
    await #expect(throws: CancellationError.self) { try await copy.value }
    try #require(await storage.networkReads.waiting == 1)
    try Data().write(to: release, options: .withoutOverwriting)
    #expect(try await other.value == Data(37..<150))
    #expect(await storage.networkReads.waiting == 0)
    let ranges = try String(contentsOf: base.appending(path: name + ".ranges"), encoding: .utf8)
    #expect(ranges == "0-\(entry.size - 1)\n")
  }

  @Test(.enabled(if: enabled), arguments: [true, false])
  func davNativeCloseCancelsAnUncommittedRequest(singleSocket: Bool) async throws {
    let storage = try Storage(Account(try davTestProfile()))
    let mount = try await NetworkVolume(storage)
    defer { mount.stop() }
    let directory = URL(
      filePath: try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]))
    let name = singleSocket ? "group-native-socket" : "group-native-cancel"
    let release = directory.appending(path: name)
    defer { try? Data().write(to: release, options: .withoutOverwriting) }
    let started = directory.appending(path: name + ".started")
    func requirePending() async throws {
      try await waitForCondition { FileManager.default.fileExists(atPath: started.path) }
      try #require((await storage.statistics()).streaming)
      let pending = try #require(storage.readActivity.preparations.first)
      #expect(mount.bridge.connections.statistics.requests == 2)
      #expect(pending.path == name && pending.phase == .loading(0))
      #expect(storage.readActivity.snapshot() == nil)
    }
    if singleSocket {
      try await mount.closePendingRead(name, when: requirePending)
    } else {
      let metadata = try await mount.call("HEAD", name, ["User-Agent": "WebDAVFS/3.0.0"])
      try #require(metadata.status == 200 && metadata["Connection"] == "keep-alive")
      let active = Task {
        try await mount.call("GET", name, ["User-Agent": "WebDAVFS/3.0.0"])
      }
      defer { active.cancel() }
      try await requirePending()
      active.cancel()
      do {
        _ = try await active.value
        Issue.record("Native request completed after cancellation")
      } catch is CancellationError {
      } catch let error as URLError {
        #expect(error.code == .cancelled)
      }
    }
    try await waitForCondition { !(await storage.statistics()).streaming }
    try await waitForCondition { storage.readActivity.preparations.isEmpty }
    #expect(storage.readActivity.interruption == nil)
    #expect(storage.readActivity.snapshot() == nil)
    #expect(storage.waitingDAVReaders == 0)
    let next = try await mount.call("GET", "small", ["User-Agent": "WebDAVFS/3.0.0"])
    #expect(next.status == 200 && next.data.count == 4096)
    try await waitForCondition { storage.readActivity.snapshot()?.total.bytes == 4096 }
    let large = try await mount.call(
      "GET", "cache-switch",
      [
        "User-Agent": "WebDAVFS/3.0.0", "Range": "bytes=101-400105",
      ])
    #expect(large.status == 206 && large.data.count == 400005)
    try await waitForCondition { storage.readActivity.snapshot()?.total.bytes == 404101 }
    let files = storage.readActivity.snapshot()?.items
    #expect(files?.map(\.bytes) == [400005, 4096])
    #expect(storage.readActivity.preparations.isEmpty)
    print("PASS paused native source, cancellation, exact delivered small and partial responses")
  }
#endif

@Test(.enabled(if: enabled))
func offlineServerExportRejectsReusedTagsAndRetiredApprovals() async throws {
  let storage = try Storage(Account(try davTestProfile()))
  let peer = try Storage(Account(try davTestProfile()))
  let directory = URL.temporaryDirectory.appending(
    path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: directory, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: directory) }
  let folder = try await LocalCopyFolder.inspect(directory)
  let destination = directory.appending(path: "Version.bin")
  func save(
    _ copy: OfflineServerCopy, using source: Storage, control: DownloadControl = DownloadControl()
  ) async throws {
    let approval = CopyApproval(
      destination, in: folder, from: source, generation: source.sessionGeneration)
    try await copy.save(from: source, to: destination, approval: approval, control: control) {
      _, _ in
    }
  }
  let path = "saved-switch"
  let entry = try await storage.stat(path)
  let old = Data(SHA256.hash(data: Data(repeating: oldByte, count: Int(entry.size))))
  let reviewed = try #require(
    OfflineServerCopy(
      path: path, entry: entry, digest: old, origin: storage.currentSession))
  let another = try await storage.stat("export-switch")
  let listed = try #require(
    OfflineServerCopy(
      path: another.name, entry: another, digest: nil, origin: storage.currentSession))
  for copy in [reviewed, listed] {
    let before = await storage.statistics()
    do {
      try await save(copy, using: storage)
      Issue.record("Exported a different version")
    } catch let failure as Failure {
      #expect(failure.status == 412 && failure.message == OfflineServerCopy.changed.message)
    }
    #expect(await storage.statistics().bytes - before.bytes == copy.estimatedBytes)
    #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
  }
  await #expect(throws: Failure.self) { try await save(reviewed, using: peer) }
  #expect(await peer.statistics().requests == 0)
  let current = Data(repeating: newByte, count: Int(entry.size))
  let snapshot = try #require(
    OfflineServerCopy(
      path: path, entry: entry, digest: Data(SHA256.hash(data: current)),
      origin: storage.currentSession))
  #expect(
    OfflineServerCopy(path: "other", entry: entry, digest: nil, origin: storage.currentSession)
      == nil)
  #expect(
    OfflineServerCopy(path: path, entry: entry, digest: Data([1]), origin: storage.currentSession)
      == nil)
  let cancelled = DownloadControl()
  cancelled.cancel()
  await #expect(throws: CancellationError.self) {
    try await save(snapshot, using: storage, control: cancelled)
  }
  try await save(snapshot, using: storage)
  #expect(try Data(contentsOf: destination) == current)
  #expect(try fm.contentsOfDirectory(atPath: directory.path) == ["Version.bin"])
  print(
    "PASS offline server export, two inconsistent bodies, pinned bytes, wrong session, exact budget"
  )
}

#if DEBUG
  @Test(.enabled(if: enabled), .serialized, arguments: ["cancel", "quick", "after", "reset"])
  func davFinalDigestFollowsTheLastPause(_ mode: String) async throws {
    let profile = try davTestProfile()
    let storage = try Storage(Account(profile))
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let dest = root.appending(path: "file.bin")
    let start = Mutex(0)
    let stop = Mutex(false)
    let control = DownloadControl()
    control.observePhases { [weak control] phase in
      guard case .checkingLocal(let checked, _) = phase else { return }
      if checked == 0 { start.withLock { $0 += 1 } }
      guard checked == 1 << 20,
        stop.withLock({ used in
          defer { used = true }
          return !used
        })
      else { return }
      switch mode {
      case "cancel": control?.cancel()
      case "quick":
        control?.pause()
        control?.resume()
      case "reset": storage.resetSession()
      default: break
      }
    }
    if mode == "after" { control.suspendAfterVerificationForTesting() }
    let copy = Task {
      try await storage.download("cache-switch", to: dest, control: control, verifiedCopy: true) {
        _, _ in
      }
    }
    defer {
      control.cancel()
      copy.cancel()
    }
    if mode == "after" {
      try await waitForCondition { control.parkedCount == 1 }
      #expect(!fm.fileExists(atPath: dest.path))
      #expect(control.monitoredReadCount == 0)
      control.resume()
    }
    let bytes = Data(repeating: oldByte, count: 4 << 20)
    if mode == "cancel" || mode == "reset" {
      if mode == "cancel" {
        await #expect(throws: CancellationError.self) { try await copy.value }
      } else {
        await #expect(throws: Failure.self) { try await copy.value }
      }
      #expect(!fm.fileExists(atPath: dest.path))
      let content = CopyCheckpoint.folder(for: dest).appending(path: "content")
      #expect((try? Data(contentsOf: content)) == bytes)
      #expect(start.withLock { $0 } == 1)
    } else {
      try await copy.value
      #expect(try Data(contentsOf: dest) == bytes)
      #expect(start.withLock { $0 } == 2)
    }
    #expect(stop.withLock { $0 })
    let confirmsAfterPause = mode == "quick" || mode == "after"
    #expect(storage.transportHealth.operations["GET"] == (confirmsAfterPause ? 2 : 1))
  }
#endif
