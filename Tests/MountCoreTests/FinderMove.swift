import Foundation
import Synchronization
import Testing

@testable import MountCore

/// The test operator drives Finder. The local HTTP fixture inspects the
/// source after the client has detached, independently of Mountly.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DRAG_PORT"] != nil))
func finderMoveTrial() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_DRAG_ROOT"]), directoryHint: .isDirectory)
  try #require(root.lastPathComponent.hasPrefix("mountly-finder-"))
  let fm = FileManager.default
  var profile = Profile()
  profile.kind = .dav
  profile.name = "Review-" + String(UUID().uuidString.prefix(8))
  profile.user = "fixture"
  profile.allowPlain = true
  profile.host = "127.0.0.1"
  profile.port = try #require(Int(env["MOUNTLY_DRAG_PORT"] ?? ""))
  profile.protectFinderDeletes = true
  profile.readOnly = false
  profile.localDisk = false
  let checkMetadata = env["MOUNTLY_DRAG_SIDECAR"] == "1"
  if checkMetadata { profile.ttl = 1 }
  let store = try Storage(
    Account(profile, secret: "test-only"), idleSeconds: checkMetadata ? 1 : 30)
  #if DEBUG
    let expected = env["MOUNTLY_DRAG_METER"].flatMap(Int64.init)
    let delivered = Mutex<Int64>(0)
    if expected != nil {
      store.readActivity.observeRanges { path, _, count in
        if path == "sample.bin" { delivered.withLock { $0 += Int64(count) } }
      }
    }
    defer { store.readActivity.observeRanges(nil) }
  #endif
  let events = Mutex([String]())
  let bridge = try Bridge(
    store,
    events: { event in
      guard event.path == "sample.bin" else { return }
      switch event.stage {
      case .retaining: events.withLock { $0.append("intent") }
      case .retained(let path):
        events.withLock {
          $0.append(S3Trash.original(path) == event.path ? "retained" : "unexpected")
        }
      case .retentionReview, .retentionFailed: events.withLock { $0.append("review") }
      default: break
      }
    })
  let point = try await Mount.attach(bridge, base: root)
  do {
    let info = try point.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
    try #require(info.volumeIsLocal == false && info.volumeIsReadOnly == false)
    try #require(try fm.contentsOfDirectory(atPath: point.path).contains("sample.bin"))
    let sample = try ProcessSample()
    try Data(point.path.utf8).write(
      to: root.appending(path: "source"), options: .withoutOverwriting)
    let deadline = ContinuousClock.now + .seconds(600)
    while !fm.fileExists(atPath: root.appending(path: "finish").path) {
      try #require(ContinuousClock.now < deadline)
      try await Task.sleep(for: .milliseconds(200))
    }
    #if DEBUG
      if let expected {
        let bytes = delivered.withLock { $0 }
        print("Native delivered", bytes, "expected", expected)
        // A seek or a second reader can legitimately request data again.
        // A failed preparation must never expose any of its partial body.
        #expect(expected == 0 ? bytes == 0 : bytes >= expected)
        #expect(store.readActivity.preparations.isEmpty)
      }
    #endif
    let after = try ProcessSample()
    print(
      "Native process peak RSS delta", after.peak - sample.peak,
      "physical footprint change", Int64(after.memory) - Int64(sample.memory),
      "CPU us", after.cpu - sample.cpu)
    if let seconds = env["MOUNTLY_DRAG_QUIET"].flatMap(Int.init), seconds > 0 {
      try #require(seconds <= 300)
      let before = await store.statistics()
      try #require(!before.streaming)
      #if DEBUG
        try #require(store.waitingDAVReaders == 0)
      #endif
      if checkMetadata {
        let metadata = point.appending(path: "._.", directoryHint: .notDirectory).path
        for _ in 0..<seconds {
          try await Task.sleep(for: .seconds(1))
          var st = stat()
          let result = lstat(metadata, &st)
          let reason = errno
          try #require(result == -1 && reason == ENOENT)
        }
      } else {
        try await Task.sleep(for: .seconds(seconds))
      }
      let later = await store.statistics()
      let idle = try ProcessSample()
      if checkMetadata {
        #expect(later.entries == 0 && !later.connected)
        print("Mounted root metadata lookups", seconds, "after cache expiry")
      }
      print(
        "Native idle", seconds, "seconds, remote requests", later.requests - before.requests,
        "bytes", later.bytes - before.bytes, "CPU us", idle.cpu - after.cpu,
        "physical footprint", idle.memory)
      #expect(later.requests == before.requests && later.bytes == before.bytes && !later.streaming)
    }
  } catch {
    try await Mount.detach(point)
    bridge.stop()
    throw error
  }
  try await Mount.detach(point)
  bridge.stop()
  rmdir(point.path)
  let actual = events.withLock { $0 }
  print("Finder source events", actual)
  try Data(actual.joined(separator: ",").utf8).write(
    to: root.appending(path: "events"), options: .withoutOverwriting)
}
