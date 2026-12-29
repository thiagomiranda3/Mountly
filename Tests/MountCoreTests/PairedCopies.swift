import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func twoExplicitDestinations() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let ports = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  try #require(ports.count == fixtureProviders.count)
  var expected = Data()
  let block = Data((0...255).map { UInt8($0) })
  for _ in 0..<(16 << 10) { expected.append(block) }
  for kind in [Provider.s3, .dav] {
    var p = Profile()
    p.kind = kind
    p.host = "127.0.0.1"
    p.name = "Check"
    p.allowPlain = true
    p.port =
      kind == .s3
      ? try #require(Int(ports[3]))
      : try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    p.user = "fixture"
    if kind == .s3 {
      p.bucket = "mountly-test"
      p.root = "prefix"
    }
    // The one-GET assertion measures two ready destinations with a known
    // allowance. Pressure and the bounded serial fallback are checked below.
    let storage = try Storage(Account(p, secret: "test-only"), memory: ReadMemory(bytes: 8 << 20))
    let path = kind == .s3 ? "stream.bin" : "share"
    let entry = try await storage.stat(path)
    try #require(entry.size == Int64(expected.count) && entry.versioned)
    let selected = try await LocalCopyFolder.inspect(root)
    func destination(for owner: Storage = storage) -> CopyDestination {
      let file = root.appendingPathComponent(UUID().uuidString)
      let approved = CopyApproval(
        file, in: selected, from: owner, generation: owner.sessionGeneration)
      return CopyDestination(file, approval: approved)
    }
    let first = destination()
    let second = destination()
    let before = storage.transportHealth.operations["GET", default: 0]
    let saved = try await storage.downloadPair(
      path, entry: entry, first: first, second: second
    ) { index, count, _ in
      // Model a slightly slower checkpoint on one of the volumes.
      if index == 0 && count == 0 { try? await Task.sleep(for: .milliseconds(60)) }
    }
    #expect(saved == [.saved, .saved])
    let readCount = storage.transportHealth.operations["GET", default: 0] - before
    #expect(readCount == 1)
    #expect(try Data(contentsOf: first.url) == expected)
    #expect(try Data(contentsOf: second.url) == expected)
    let tiny = Data("new user content".utf8)
    try tiny.write(to: first.url)
    #expect(try Data(contentsOf: second.url) == expected)
    let cancel = destination()
    let finish = destination()
    let split = try await storage.downloadPair(
      path, entry: entry, first: cancel, second: finish
    ) { index, count, _ in
      if index == 0 && count == 0 { cancel.control.cancel() }
    }
    #expect(split == [.cancelled, .saved])
    #expect(!fm.fileExists(atPath: cancel.url.path))
    #expect(try Data(contentsOf: finish.url) == expected)
    let occupied = destination()
    let available = destination()
    let race = try await storage.downloadPair(
      path, entry: entry, first: occupied, second: available
    ) { index, count, _ in
      if index == 0 && count == 0 {
        try? tiny.write(to: occupied.url, options: .withoutOverwriting)
      }
    }
    if case .failed = race[0] {} else { Issue.record("Unexpected outcome of destination race") }
    #expect(race[1] == .saved)
    #expect(try Data(contentsOf: occupied.url) == tiny)
    #expect(try Data(contentsOf: available.url) == expected)
    let delayed = destination()
    let fast = destination()
    let slow = try await storage.downloadPair(path, entry: entry, first: delayed, second: fast) {
      index, count, _ in
      if index == 0 && count == 0 { try? await Task.sleep(for: .milliseconds(400)) }
    }
    #expect(slow == [.saved, .saved])
    #expect(try Data(contentsOf: delayed.url) == expected)
    #expect(try Data(contentsOf: fast.url) == expected)
    var restricted = p
    restricted.id = UUID()
    restricted.volumeMemory = .quarter
    let constrained = try Storage(Account(restricted, secret: "test-only"))
    let left = destination(for: constrained)
    let right = destination(for: constrained)
    let serial = try await constrained.downloadPair(path, entry: entry, first: left, second: right)
    {
      _, _, _ in
    }
    #expect(serial == [.saved, .saved])
    #expect(try Data(contentsOf: left.url) == expected && Data(contentsOf: right.url) == expected)
    #expect(await constrained.statistics().volumeBytes <= 256 << 10)
    var changed = entry
    changed.etag = "\"other-version\""
    let forbidden = destination()
    let stale = changed
    await #expect(throws: Failure.self) {
      _ = try await storage.downloadPair(path, entry: stale, first: forbidden, second: cancel) {
        _, _, _ in
      }
    }
    #expect(!fm.fileExists(atPath: forbidden.url.path))
    #expect(!fm.fileExists(atPath: cancel.url.path))
    await #expect(throws: Failure.self) {
      _ = try await storage.downloadPair(path, entry: entry, first: forbidden, second: forbidden) {
        _, _, _ in
      }
    }
    print(
      "PASS paired copies", kind, "GETs for two copies", readCount,
      "cancel, name race, late reader, stale entry")
  }
}

private actor ChangeDuringPair {
  var mutation: Task<Bool, Never>?
  func change(storage: Storage, file: URL, original: Entry) async -> Bool {
    if let mutation { return await mutation.value }
    let work = Task {
      do {
        _ = try await storage.apply(.put(file, original), to: "changing.bin")
        return true
      } catch { return false }
    }
    mutation = work
    return await work.value
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func pairedMutationAfterOpenRefusesBothDestinations() async throws {
  let ports = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  var p = Profile()
  p.name = "Change during pair"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.user = "fixture"
  p.allowPlain = true
  p.port = try #require(Int(ports[3]))
  p.bucket = "mountly-test"
  p.root = "pairs"
  let source = try Storage(Account(p, secret: "test-only"))
  p.id = UUID()
  p.readOnly = false
  let peer = try Storage(Account(p, secret: "test-only"))
  let original = try await source.stat("changing.bin")
  try #require(original.size == 4 << 20)
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let file = root.appendingPathComponent("peer")
  try Data(repeating: 11, count: Int(original.size)).write(to: file)
  let gate = ChangeDuringPair()
  let a = CopyDestination(root.appendingPathComponent("a"))
  let b = CopyDestination(root.appendingPathComponent("b"))
  let outcomes = try await source.downloadPair("changing.bin", entry: original, first: a, second: b)
  {
    _, done, _ in
    if done == 0 {
      #expect(await gate.change(storage: peer, file: file, original: original))
    }
  }
  for result in outcomes {
    if case .failed = result {} else { Issue.record("Published changed pair") }
  }
  #expect(!FileManager.default.fileExists(atPath: a.url.path))
  #expect(!FileManager.default.fileExists(atPath: b.url.path))
  #expect(try await peer.stat("changing.bin").etag != original.etag)
  print("PASS external replacement after paired preflight blocked both final names")
}
