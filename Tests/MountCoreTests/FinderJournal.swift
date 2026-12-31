import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_JOURNAL_PRESSURE"] != nil))
func finderJournalSpace() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_JOURNAL_ROOT"]))
  let size = try #require(env["MOUNTLY_JOURNAL_MIB"].flatMap(Int.init))
  try #require([8, 96, 512].contains(size))
  let volume = root.appendingPathComponent("disk", isDirectory: true)
  var host = stat()
  var target = stat()
  try #require(lstat(root.path, &host) == 0 && lstat(volume.path, &target) == 0)
  try #require(host.st_dev != target.st_dev && target.st_mode & S_IFMT == S_IFDIR)
  let logs = volume.appendingPathComponent("pending")
  let fm = FileManager.default
  var p = Profile()
  p.kind = .dav
  p.name = "Pressure " + String(p.id.uuidString.prefix(6))
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_JOURNAL_PRESSURE"].flatMap(Int.init))
  p.user = "fixture"
  p.allowPlain = true
  p.readOnly = false
  p.hideLocalDisk = true
  let storage = try Storage(Account(p, secret: "test-only"))
  let events = Mutex([UploadEvent]())
  let bridge = try Bridge(storage, journalRoot: logs) { event in
    events.withLock { $0.append(event) }
  }
  defer { bridge.stop() }
  let mounted = try await Mount.attach(bridge, base: root.appendingPathComponent("volumes"))
  do {
    let original = mounted.appendingPathComponent("Original.bin")
    try #require(try Data(contentsOf: original) == Data(repeating: 81, count: 128 << 10))
    let handle = try FileHandle(forUpdating: original)
    var reportedError = false
    do {
      let part = Data(repeating: 90, count: 1 << 20)
      for _ in 0..<size { try handle.write(contentsOf: part) }
      try handle.synchronize()
      try handle.close()
    } catch {
      reportedError = true
      print("Finder write returned", error)
      try? handle.close()
    }
    let received = events.withLock { $0 }
    print("Finder events", received.map { $0.stage }, "error", reportedError)
    #expect(reportedError)
    #expect(received.allSatisfy { $0.path == "Original.bin" })
    #expect(
      received.contains {
        if case .refused = $0.stage { return true }
        return false
      })
    #expect(
      !received.contains {
        if case .confirmed = $0.stage { return true }
        return false
      })
    let directory = logs.appendingPathComponent(p.id.uuidString)
    if fm.fileExists(atPath: directory.path) {
      for path in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
        let pending = try PendingUpload(folder: path)
        #expect(pending.state == "receiving")
        let backup = root.appendingPathComponent(UUID().uuidString)
        #expect(try !pending.export(to: backup))
        let bytes = try Data(contentsOf: backup)
        print("Finder exported incomplete bytes", bytes.count)
        #expect(bytes.allSatisfy { $0 == 90 })
      }
    }
  } catch {
    Issue.record(error)
  }
  // A failed flush can cause the native client to disconnect itself.
  func disconnected() -> Bool {
    var point = stat()
    return lstat(mounted.path, &point) == 0 && point.st_dev == host.st_dev
  }
  if !disconnected() {
    do { try await Mount.detach(mounted) } catch {
      guard disconnected() else { throw error }
    }
  } else {
    print("Finder client detached after refusing the write")
  }
  try #require(disconnected())
  rmdir(mounted.path)
}
