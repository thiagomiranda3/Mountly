import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private func sample(_ name: String, tag: String = "v1", size: Int64 = 5) -> Entry {
  Entry(name: name, size: size, etag: "\"\(tag)\"")
}

private func proof(_ text: String) -> Data {
  Data(SHA256.hash(data: Data(text.utf8)))
}

private func uploaded(_ entry: Entry, _ text: String = "first") -> EditSession.Revision {
  EditSession.Revision(
    local: .init(bytes: entry.size, time: timespec()), remote: entry,
    content: proof(text))
}

private func scratchArchive() throws -> URL {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  return root
}

@Test func offlineContentUsesReceiptsAndTwoIndependentDAVReads() async throws {
  let archive = try scratchArchive()
  defer { try? FileManager.default.removeItem(at: archive) }
  let originals = [
    "Top": Entry(name: "Top", directory: true),
    "Top/Same": sample("Same"), "Top/Changed": sample("Changed"),
    "Top/Busy": sample("Busy"), "Top/Updated": sample("Updated"),
    "Top/Missing": sample("Missing"), "Top/NotSaved": sample("NotSaved"),
    "Top/Zero": sample("Zero", size: 0), "Top/Larger": sample("Larger"),
    "Outside": sample("Outside"),
  ]
  let listing = [
    sample("Same"), sample("Changed"), sample("Busy"), sample("Updated", tag: "v2"),
    sample("New"), sample("NotSaved"), sample("Zero", size: 0), sample("Larger", size: 6),
  ]
  let receipts = [
    "Top/Same": uploaded(sample("Same"), "fresh"),
    "Top/Changed": uploaded(sample("Changed")),
    "Top/Busy": uploaded(sample("Busy")),
    "Top/Updated": uploaded(sample("Updated")),
  ]
  let calls = Mutex([String: Int]())
  let directories = Mutex([String]())
  let list: @Sendable (String) async throws -> [Entry] = { path in
    directories.withLock { $0.append(path) }
    if path.isEmpty { return [try #require(originals["Top"]), sample("Outside")] }
    try #require(path == "Top")
    return listing
  }
  let metadata = try await OfflineVersionReport.run(
    originals: originals, receipts: receipts, selection: ["Top"], kind: .dav, list: list)
  #expect(metadata.estimatedBytes == 50 && metadata.comparableFiles == 5)
  #expect(metadata.emptyFiles == 1 && metadata.compared == 0)
  #expect(directories.withLock { $0 } == ["", "Top"])
  directories.withLock { $0 = [] }
  let content = OfflineContentCheck(
    archive: archive, sealed: true, estimate: metadata.estimatedBytes,
    read: { path, _, _ in
      let n = calls.withLock {
        $0[path, default: 0] += 1
        return $0[path]!
      }
      switch path {
      case "Top/Same": return proof("fresh")
      case "Top/Busy": return proof(n == 1 ? "first" : "other")
      case "Top/Changed": return proof("other")
      case "Top/Updated": return proof("first")
      default: throw FolderComparison.changed
      }
    }, progress: { _ in })
  var profile = Profile()
  profile.name = "Offline checks"
  profile.kind = .dav
  profile.host = "127.0.0.1"
  let report = try await OfflineVersionReport.run(
    originals: originals, receipts: receipts, selection: ["Top"], kind: .dav,
    contents: content, origin: try Storage(Account(profile)).currentSession, list: list)
  #expect(report.checksContent && report.matching == 2 && report.compared == 4)
  #expect(report.emptyFiles == 1)
  #expect(
    report.counts == [
      .unstable: 1, .notPrepared: 1, .sameBytesNewVersion: 1,
      .added: 1, .unlisted: 1, .differentBytes: 2,
    ])
  #expect(report.rows.first { $0.path == "Top/Changed" }?.finding == .differentBytes)
  #expect(report.rows.first { $0.path == "Top/Changed" }?.serverCopy?.compared == true)
  #expect(report.rows.first { $0.finding == .unstable }?.serverCopy == nil)
  #expect(report.rows.first { $0.finding == .unlisted }?.serverCopy == nil)
  #expect(report.rows.first { $0.finding == .notPrepared }?.serverCopy?.compared == false)
  #expect(
    calls.withLock { $0 } == ["Top/Same": 2, "Top/Updated": 2, "Top/Busy": 2, "Top/Changed": 2])
  #expect(directories.withLock { $0 } == ["", "Top", "Top"])
  #expect(try FileManager.default.contentsOfDirectory(atPath: archive.path).isEmpty)
}

@Test func offlineContentChecksSealedOriginalBeforeFetching() async throws {
  let archive = try scratchArchive()
  defer { try? FileManager.default.removeItem(at: archive) }
  let name = "same.txt"
  let entry = sample(name)
  let file = EditSession.savedFile(archive, name)
  let input = archive.appending(path: "incoming")
  try Data("first".utf8).write(to: input, options: .withoutOverwriting)
  try OriginalIntegrity.install(input, as: file, size: 5, expected: proof("first"))
  let reads = Mutex(0)
  let check = OfflineContentCheck(
    archive: archive, sealed: true, estimate: 5,
    read: { path, _, _ in
      #expect(path == name)
      reads.withLock { $0 += 1 }
      return proof("first")
    }, progress: { _ in })
  let run: @Sendable () async throws -> OfflineVersionReport = {
    try await OfflineVersionReport.run(
      originals: [name: entry], receipts: [:], selection: [name], kind: .s3, contents: check,
      list: { _ in [entry, sample("unrelated")] })
  }
  let report = try await run()
  #expect(report.matching == 1 && report.estimatedBytes == 5)
  #expect(reads.withLock { $0 } == 1)
  let handle = try FileHandle(forWritingTo: file)
  try handle.write(contentsOf: Data("other".utf8))
  try handle.close()
  await #expect(throws: Failure.self) { _ = try await run() }
  #expect(reads.withLock { $0 } == 1)
  #expect(try Data(contentsOf: file) == Data("other".utf8))
}

@Test func offlineContentRejectsUnapprovedTrafficAndLateChanges() async throws {
  let archive = try scratchArchive()
  defer { try? FileManager.default.removeItem(at: archive) }
  let file = sample("one")
  let published = uploaded(file)
  let hits = Mutex(0)
  let listCalls = Mutex(0)
  func check(_ budget: Int64, cancel: Bool = false) -> OfflineContentCheck {
    OfflineContentCheck(
      archive: archive, sealed: true, estimate: budget,
      read: { _, _, _ in
        hits.withLock { $0 += 1 }
        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return proof("first")
      }, progress: { _ in })
  }
  let run: @Sendable (OfflineContentCheck) async throws -> OfflineVersionReport = { content in
    try await OfflineVersionReport.run(
      originals: ["one": file], receipts: ["one": published], selection: ["one"], kind: .dav,
      contents: content,
      list: { _ in
        let index = listCalls.withLock {
          $0 += 1
          return $0
        }
        return [index == 1 ? file : sample("one", tag: "v2")]
      })
  }
  await #expect(throws: Failure.self) { _ = try await run(check(9)) }
  #expect(hits.withLock { $0 } == 0)
  listCalls.withLock { $0 = 0 }
  await #expect(throws: Failure.self) { _ = try await run(check(10)) }
  #expect(hits.withLock { $0 } == 2)
  listCalls.withLock { $0 = 0 }
  let cancelled = check(10, cancel: true)
  await #expect(throws: CancellationError.self) {
    _ = try await Task { try await run(cancelled) }.value
  }
  #expect(hits.withLock { $0 } == 3)
  #expect(listCalls.withLock { $0 } == 1)
  let huge = sample("Huge", size: Int64.max)
  await #expect(throws: Failure.self) {
    _ = try await OfflineVersionReport.run(
      originals: ["Huge": huge], receipts: [:], selection: ["Huge"], kind: .dav,
      list: { _ in [huge] })
  }
}

extension SharedReadServer {
  @Test func offlineContentDoesNotBlockFolderWhileServerPauses() async throws {
    for mode in ["reader", "busy", "limit", "sleep", "preload-cancel", "preload-sleep"] {
      try await blockedOfflineRead(mode: mode)
    }
  }
}

private func blockedOfflineRead(mode: String) async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
  let name = "group-offline-" + mode
  let started = root.appending(path: name + ".started")
  let released = root.appending(path: name)
  var p = Profile()
  p.name = "Offline read"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = try #require(SharedReadServer.port)
  p.allowPlain = true
  p.saveBattery = false
  if mode == "limit" { p.bandwidth = 512 }
  let storage = try Storage(Account(p), memory: ReadMemory(bytes: 8 << 20))
  let item = try await storage.stat(name)
  let session = storage.sessionGeneration
  // S3 history and an offline DAV review share the host:port budget.
  // No S3 request is sent through this synthetic reservation.
  var history = p
  history.kind = .s3
  history.bucket = "mountly-delay"
  func historyLane() -> VersionLane? {
    VersionLane(account: Account(history), health: TransportHealth())
  }
  let held = mode == "busy" ? historyLane() : nil
  if mode == "busy" { try #require(held != nil) }
  defer { withExtendedLifetime(held) {} }
  let reader = storage.offlineReader(session: session)
  if mode == "limit" || held != nil {
    #expect(reader.lane == nil)
  } else {
    try #require(reader.lane != nil)
    #expect(historyLane() == nil)
    #expect(historyLane() == nil, "A refused history reader must not free the offline slot")
  }
  let preload = mode.hasPrefix("preload-")
  let folder = root.appendingPathComponent(name + ".preparing")
  if preload {
    guard storage.permitsOfflineCheck else { return }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  }
  defer { if preload { try? FileManager.default.removeItem(at: folder) } }
  let paused = Task {
    if preload {
      _ = try await reader.stage(.init(path: name, entry: item), in: folder)
    } else {
      _ = try await reader.digest(name, entry: item)
    }
  }
  defer {
    paused.cancel()
    try? Data().write(to: released, options: .withoutOverwriting)
  }
  let deadline = ContinuousClock.now + .seconds(6)
  while !FileManager.default.fileExists(atPath: started.path) {
    try #require(ContinuousClock.now < deadline)
    try await Task.sleep(for: .milliseconds(5))
  }
  // A real barrier, not a race against a quick file on loopback.
  let fallback = Task {
    try await Task.sleep(for: .seconds(2))
    try Data().write(to: released, options: .withoutOverwriting)
  }
  defer { fallback.cancel() }
  let start = ContinuousClock.now
  if mode == "reader" || mode == "busy" {
    let entries = try await storage.offlineReader(session: session).list("")
    #expect(entries.contains { $0.name == "small" })
    #expect(!FileManager.default.fileExists(atPath: released.path))
    print("Independent folder during offline GET", mode, reader.lane == nil ? "shared" : "auxiliary", start.duration(to: .now))
  }
  if preload {
    storage.refresh()
    let entries = try await storage.finderList("")
    try #require(entries.contains { $0.name == "small" })
    try #require(!FileManager.default.fileExists(atPath: released.path))
    print("PASS Finder listing while automatic GET stalled", mode, start.duration(to: .now))
  }
  if mode == "sleep" || mode == "preload-sleep" {
    storage.resetSession()
    await #expect(throws: Failure.self) { _ = try await paused.value }
  } else {
    paused.cancel()
    await #expect(throws: CancellationError.self) { _ = try await paused.value }
  }
  #expect(!FileManager.default.fileExists(atPath: released.path))
  #if DEBUG
    #expect(storage.readWaiters.count == 0)
  #endif
  let latest = try await storage.offlineReader(session: storage.sessionGeneration).list("")
  #expect(latest.contains { $0.name == "small" })
  if preload {
    #expect(!FileManager.default.fileExists(atPath: EditSession.savedFile(folder, name).path))
  }
  let requests = try String(contentsOf: root.appending(path: name + ".ranges"), encoding: .utf8)
  #expect(requests == "0-\(item.size - 1)\n")
}

@Test func offlineContentRecheckOnlyAcceptsEquivalentSelectedListings() throws {
  let a = sample("one")
  let b = sample("two")
  try OfflineVersionReport.requireSameFiles([a, b], [b, a], wanted: nil)
  try OfflineVersionReport.requireSameFiles([a, b], [sample("New"), a], wanted: ["Top/one"])
  for other in [[], [b], [sample("ONE")], [sample("one", tag: "new")]] {
    #expect(throws: Failure.self) {
      try OfflineVersionReport.requireSameFiles([a], other, wanted: ["Top/one"])
    }
  }
  #expect(throws: Failure.self) {
    try OfflineVersionReport.requireSameFiles([a], [a, b], wanted: nil)
  }
}

@Test func offlineContentReaderRespectsResourceLimits() throws {
  var p = Profile()
  p.kind = .dav
  p.name = "Limited"
  p.host = "127.0.0.1"
  p.port = 8107
  p.allowPlain = true
  p.bandwidth = 256
  let limited = try Storage(Account(p))
  #expect(limited.offlineReader(session: limited.sessionGeneration).lane == nil)
  p.bandwidth = 0
  let memory = ReadMemory(bytes: 8 << 20)
  let pressure = try Storage(Account(p), memory: memory)
  memory.adjust(.warning)
  #expect(pressure.offlineReader(session: pressure.sessionGeneration).lane == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
func offlineContentOneSelectionInLargeFolder() async throws {
  let count = 100_000
  let entries = (0..<count).map { sample("Item\($0).txt") }
  let index = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
  var reversed = Array(entries.reversed())
  let selected = entries[count / 2]
  reversed[0] = sample("Later.txt")
  let latest = reversed
  let first = try ProcessSample()
  let reads = Mutex(0)
  let listings = Mutex(0)
  let check = OfflineContentCheck(
    archive: .temporaryDirectory, sealed: true, estimate: 5,
    read: { path, _, _ in
      try #require(path == selected.name)
      reads.withLock { $0 += 1 }
      return proof("first")
    }, progress: { _ in })
  let start = ContinuousClock.now
  let report = try await OfflineVersionReport.run(
    originals: index, receipts: [selected.name: uploaded(selected)], selection: [selected.name],
    kind: .s3, contents: check,
    list: { folder in
      try #require(folder.isEmpty)
      return listings.withLock {
        $0 += 1
        return $0 == 1 ? entries : latest
      }
    })
  let end = try ProcessSample()
  #expect(report.matching == 1 && report.rows.isEmpty && report.compared == 1)
  #expect(listings.withLock { $0 } == 2 && reads.withLock { $0 } == 1)
  print(
    "OFFLINE_SCOPE items", count, "elapsed", start.duration(to: .now),
    "peak_RSS_delta", end.peak - first.peak,
    "physical_delta", Int64(end.memory) - Int64(first.memory), "get", reads.withLock { $0 })
}
