import Foundation
import Testing

@testable import MountCore

@Test func copies() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let dest = root.appendingPathComponent("copy")
  var p = Profile()
  p.name = "Copy"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let control = DownloadControl()
  control.pause()
  let job = Task {
    try await storage.download("Leia-me.txt", to: dest, control: control) { _, _ in }
  }
  try await Task.sleep(for: .milliseconds(30))
  #expect(!fm.fileExists(atPath: dest.path))
  #expect(try await storage.list("").count == 2)
  control.resume()
  try await job.value
  let expected = try await storage.stat("Leia-me.txt")
  #expect(try Data(contentsOf: dest) == storageBytes(expected))
  await #expect(throws: Failure.self) {
    try await storage.download("Leia-me.txt", to: dest, control: control) { _, _ in }
  }
  try fm.removeItem(at: dest)
  // Exercise cancellation independently of the host's available disk space.
  // The 100 GiB preflight is covered on the disposable tiny volume.
  for cancelAfterWrite in [false, true] {
    let cancellation = DownloadControl()
    await #expect(throws: CancellationError.self) {
      try await storage.download(
        "Leia-me.txt", to: dest, control: cancellation, verifiedCopy: true
      ) { done, total in
        if !cancelAfterWrite || (done > 0 && done == total) { cancellation.cancel() }
      }
    }
    #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
  }
}
private func storageBytes(_ entry: Entry) throws -> Data {
  try Demo.read(entry.name, at: 0, count: Int(entry.size))
}

#if DEBUG
  @Test func downloadPauseReleasesAllReaders() async throws {
    for scenario in 0...2 {
      let control = DownloadControl()
      control.pause()
      let readers = (0..<32).map { _ in
        Task {
          do {
            try await control.checkpoint()
            return true
          } catch is CancellationError { return false }
        }
      }
      defer { control.cancel() }
      let end = ContinuousClock.now.advanced(by: .seconds(10))
      while control.parkedCount < readers.count && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(5))
      }
      try #require(control.parkedCount == readers.count)
      switch scenario {
      case 0: control.resume()
      case 1: control.cancel()
      default: readers[0].cancel()
      }
      for reader in readers { #expect(try await reader.value == (scenario == 0)) }
      #expect(control.parkedCount == 0)
      if scenario != 0 {
        control.resume()
        await #expect(throws: CancellationError.self) { try await control.checkpoint() }
      }
    }
  }

  @Test func checkpointReleasesDuplicatedLock() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var profile = Profile()
    profile.kind = .s3
    let entry = Entry(name: "source", size: 5, etag: "\"v1\"")
    let destination = root.appendingPathComponent("dest")
    func openCopy() async throws -> CopyCheckpoint {
      try await CopyCheckpoint(
        profile: profile, path: "source", entry: entry, destination: destination)
    }
    let inherited: Int32
    do {
      let checkpoint = try await openCopy()
      inherited = checkpoint.duplicateLockForTest()
      try #require(inherited >= 0)
      try checkpoint.append(Data("123".utf8))
      try checkpoint.save()
      await #expect(throws: Failure.self) { _ = try await openCopy() }
      withExtendedLifetime(checkpoint) {}
    }
    defer { close(inherited) }
    #expect(try await openCopy().offset == 3)
  }
#endif

@Test func checkpointOnlyResumesVerifiedBytes() async throws {
  let times =
    ProcessInfo.processInfo.environment["MOUNTLY_CHECKPOINT_REPEATS"].flatMap(Int.init) ?? 1
  for _ in 0..<times { try await exerciseCheckpoint() }
}
private func exerciseCheckpoint() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  var profile = Profile()
  profile.kind = .s3
  profile.bucket = "test"
  let entry = Entry(name: "remote", size: 10, etag: "\"v1\"")
  let dest = root.appendingPathComponent("copy")
  func reopen(_ version: Entry, path: String = "remote") async throws -> CopyCheckpoint {
    try await CopyCheckpoint(profile: profile, path: path, entry: version, destination: dest)
  }
  do {
    let first = try await reopen(entry)
    try first.append(Data("1234".utf8))
    try first.save()
    try first.append(Data("56".utf8))
    await #expect(throws: Failure.self) { _ = try await reopen(entry) }
    withExtendedLifetime(first) {}
  }
  var other = entry
  other.etag = "\"v2\""
  await #expect(throws: Failure.self) { _ = try await reopen(other) }
  await #expect(throws: Failure.self) { _ = try await reopen(entry, path: "different") }
  let temp = CopyCheckpoint.folder(for: dest).appendingPathComponent("content")
  #expect(try Data(contentsOf: temp) == Data("123456".utf8))
  do {
    let second = try await reopen(entry)
    #expect(second.offset == 4)
    try second.append(Data("abcd".utf8))
    try second.save()
    #expect(try Data(contentsOf: second.temp) == Data("1234abcd".utf8))
  }
  for bad in ["1244abcd", "123"] {
    try Data(bad.utf8).write(to: temp)
    await #expect(throws: Failure.self) { _ = try await reopen(entry) }
    #expect(try Data(contentsOf: temp) == Data(bad.utf8))
  }
  try FileManager.default.removeItem(at: temp)
  try Data("independent".utf8).write(to: dest)
  try FileManager.default.createSymbolicLink(at: temp, withDestinationURL: dest)
  await #expect(throws: Failure.self) { _ = try await reopen(entry) }
  #expect(try Data(contentsOf: dest) == Data("independent".utf8))
}

@Test func verifiedCopyNeverReplacesNewDestination() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  var profile = Profile()
  profile.kind = .demo
  profile.name = "Test"
  let storage = try Storage(Account(profile))
  let dest = root.appendingPathComponent("copy")
  await #expect(throws: Failure.self) {
    try await storage.download(
      "Leia-me.txt", to: dest, control: DownloadControl(), verifiedCopy: true
    ) { done, _ in
      if done == 0 { try? Data("in use".utf8).write(to: dest, options: .withoutOverwriting) }
    }
  }
  #expect(try Data(contentsOf: dest) == Data("in use".utf8))
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["copy"])
}

@Test func progressExcludesPriorDownloads() throws {
  let start = ContinuousClock.now
  var rate = TransferRate()
  rate.observe(10 << 20, at: start)
  #expect(rate.bytesPerSecond == nil)
  rate.observe(11 << 20, at: start + .seconds(1))
  #expect(rate.bytesPerSecond == Double(1 << 20))
  #expect(rate.remaining(2 << 20) == .seconds(2))
  rate.observe(12 << 20, at: start + .seconds(2))
  #expect(rate.remaining(0) == nil)
  rate.observe(0, at: start + .seconds(3))
  #expect(rate.bytesPerSecond == nil)
  rate.observe(0, at: start + .seconds(6))
  #expect(rate.remaining(100) == nil)
}

@Test func simultaneousVolumeProgress() {
  let now = ContinuousClock.now
  var first = TransferRate(), second = TransferRate()
  first.observe(500, at: now - .seconds(1))
  first.observe(1500, at: now)
  second.observe(0, at: now - .seconds(1))
  second.observe(100, at: now)
  var volume = VolumeProgress()
  volume.include(first, done: 1500, size: 2500, at: now)
  volume.include(second, done: 100, size: 700, at: now)
  #expect(volume.count == 2 && volume.completed == 1600 && volume.total == 3200)
  #expect(volume.bytesPerSecond == 1100)
  #expect(volume.remaining == .seconds(6))
  volume.include(first, done: 1500, size: 2500, active: false, at: now)
  #expect(volume.remaining == nil && volume.bytesPerSecond == 1100)
  volume.include(second, done: 100, size: 700, at: now + .seconds(4))
  volume.include(first, done: 1500, size: 1500, at: now)
  #expect(volume.bytesPerSecond == 1100)
  volume.include(first, done: 0, size: 0, at: now)
  #expect(volume.total == nil)
  volume.include(first, done: .max, size: .max, at: now)
  #expect(volume.completed == nil)
}
