import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LOCAL_ORIGINAL_FILES"] != nil))
func offlineOriginalManyFiles() async throws {
  let count = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_LOCAL_ORIGINAL_FILES"].flatMap(Int.init))
  try #require((1...50_000).contains(count))
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let archive = base.appending(path: "Archive")
  let output = base.appending(path: "Export")
  try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: base) }
  var files = [String: Entry](minimumCapacity: count)
  var profile = Profile()
  profile.name = "Many originals"
  profile.kind = .dav
  profile.host = "127.0.0.1"
  profile.port = 1
  let storage = try Storage(Account(profile))
  let parent = try await LocalCopyFolder.inspect(base)
  let approval = CopyApproval(
    output, in: parent, from: storage, generation: storage.sessionGeneration)
  func payload(_ i: Int) -> Data {
    var data = Data(repeating: UInt8(i % 239), count: 4096)
    withUnsafeBytes(of: UInt64(i).littleEndian) { data.replaceSubrange(0..<8, with: $0) }
    return data
  }
  let installing = ContinuousClock.now
  let pending = try ProcessSample()
  var installer: OriginalIntegrity.Installer?
  for index in 0..<count {
    try autoreleasepool {
      let name = "Café-\(index).txt"
      let raw = base.appending(path: "raw")
      let data = payload(index)
      try data.write(to: raw, options: .withoutOverwriting)
      files[name] = Entry(name: name, size: Int64(data.count))
      if index.isMultiple(of: 64) {
        installer = try OriginalIntegrity.Installer(from: base, to: archive)
      }
      guard let installer else { throw Failure("Missing installer") }
      try installer.install(
        raw.lastPathComponent, as: EditSession.savedName(name), size: Int64(data.count),
        expected: Data(SHA256.hash(data: data)))
      if FileManager.default.fileExists(atPath: raw.path) {
        try FileManager.default.removeItem(at: raw)
      }
    }
  }
  installer = nil
  let installed = try ProcessSample()
  print(
    "ORIGINALS_INSTALLED", count, "time", installing.duration(to: .now), "cpu_us",
    installed.cpu - pending.cpu, "memory_delta", Int64(installed.memory) - Int64(pending.memory))
  let inventory = OfflineInventory(
    originals: files, directories: nil, revisions: [:], archive: archive)
  let plan = try inventory.estimate(selection: nil)
  let job = OfflineOriginalExport(
    inventory: inventory, source: "Bulk", selection: nil, approved: plan)
  let start = ContinuousClock.now
  let before = try ProcessSample()
  let peak = Mutex<Int64>(0)
  try await job.save(
    from: storage, to: output, approval: approval, control: DownloadControl(), validate: {},
    progress: { done, total in
      if done == total || done.isMultiple(of: 256 * 4096), let sample = try? ProcessSample() {
        peak.withLock { $0 = max($0, Int64(sample.memory) - Int64(before.memory)) }
      }
    })
  let after = try ProcessSample()
  print(
    "LOCAL_MANY", count, "time", start.duration(to: .now), "cpu_us", after.cpu - before.cpu,
    "memory_delta", Int64(after.memory) - Int64(before.memory), "rss_delta",
    after.peak - before.peak, "peak_sample", peak.withLock { $0 })
  if count == 2048 {
    // Identical 4 KiB payload sizes. This workload previously retained more
    // than 12 MiB of transient objects across the stage and both reviews.
    #expect(peak.withLock { $0 } < 8 << 20)
    #expect(Int64(after.memory) - Int64(before.memory) < 8 << 20)
  }
  #expect(try CheckedDirectory(output).verified().count == count)
  for index in 0..<count {
    try autoreleasepool {
      let file = output.appending(path: "Café-\(index).txt")
      guard try Data(contentsOf: file) == payload(index) else { throw Failure("Content mismatch") }
    }
  }
}
