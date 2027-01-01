import CMount
import Foundation
import Testing

@testable import MountCore

@Test func sftpReadInterruptionRequiresAnIncompleteDownload() {
  let sshError: Int32 = 79
  #expect(channel_short_sftp_stream(sshError, 1, 2) != 0)
  #expect(channel_short_sftp_stream(sshError, 8_010_000, 8_355_842) != 0)
  #expect(channel_interrupted(sshError) == 0)
  for received: Int64 in [-1, 0, 2, 3] {
    #expect(channel_short_sftp_stream(sshError, received, 2) == 0)
  }
  for code: Int32 in [0, 23, 42, 60, 67, 78] {
    #expect(channel_short_sftp_stream(code, 1, 2) == 0)
  }
}

/// Use the same disk reader, budget, libcurl and SSH path as a local disk.
/// Hold one unrelated request so the readers arrive before the next open.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SFTP_RANGES"] != nil))
func sftpBatchFailures() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_SFTP_RANGES"]))
  var profile = Profile()
  profile.name = "SFTP ranges"
  profile.kind = .sftp
  profile.host = "127.0.0.1"
  profile.user = "fixture"
  profile.port = try #require(env["MOUNTLY_SFTP_RANGE_PORT"].flatMap(Int.init))
  profile.known = root.appendingPathComponent("known").path
  profile.localDisk = true
  let unit = 1 << 20
  let memory = ReadMemory(bytes: 8 * unit)
  let pool = memory.transfers
  let storage = try Storage(
    Account(profile, secret: "fixture-only"), blockKiB: 0,
    cache: BlockCache(root: root.appendingPathComponent("cache")), memory: memory)
  try #require(storage.imageReadLimit == 2 * unit && storage.readBatchLimit == 8 * unit)
  let warmup = try await storage.stat("other.bin")
  let small = try await storage.stat("small.bin")
  let sizes = try #require(env["MOUNTLY_SFTP_RANGE_LENGTHS"])
    .split(separator: ",", omittingEmptySubsequences: false)
  try #require((1...32).contains(sizes.count))
  let lengths = try sizes.map { size in
    let value = try #require(Int(size))
    try #require((1...131072).contains(value))
    return value
  }
  for (index, count) in lengths.enumerated() {
    let start = index == lengths.count - 1 ? unit - count : 127 + index * 43
    let actual = try await storage.readMounted(
      "small.bin", entry: small, at: Int64(start), count: count, image: true)
    let expected = Data(
      (start..<(start + count)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8) ^ ($0 >> 16)) })
    try #require(actual == expected)
  }
  print("PASS SFTP small ranges, odd offsets, suffix and large-to-small transition")

  func waitFor(_ condition: () async -> Bool) async throws {
    for _ in 0..<1500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(2))
    }
    throw Failure("Timed out waiting for SFTP range test")
  }

  func batch(_ reads: DiskReads, _ path: String, _ entry: Entry, _ starts: [Int]) async throws
    -> [Task<Data, Error>]
  {
    var holding: ImageTransfers.Reservation? = try await pool.reserve(8 * unit)
    let first = Task {
      try await reads.get(storage, path: "other.bin", entry: warmup, offset: 0, count: unit)
    }
    try await waitFor { pool.usage.waiting == 1 }
    var jobs = [Task<Data, Error>]()
    for start in starts {
      jobs.append(
        Task {
          try await reads.get(
            storage, path: path, entry: entry, offset: start * unit, count: 2 * unit)
        })
      let expected = jobs.count + 1
      try await waitFor { await reads.waiting == expected }
    }
    withExtendedLifetime(holding) {}
    holding = nil
    try #require(try await first.value == Data(repeating: 254, count: unit))
    return jobs
  }
  func check(_ data: Data, _ start: Int) throws {
    var expected = Data(repeating: UInt8(start), count: unit)
    expected.append(Data(repeating: UInt8(start + 1), count: unit))
    try #require(data == expected)
  }

  let dense = try await storage.stat("dense.bin")
  let reader = DiskReads(forImage: true)
  let order = [6, 8, 10, 4, 0, 2, 12, 14]
  let burst = try await batch(reader, "dense.bin", dense, order)
  for (job, start) in zip(burst, order) {
    try check(try await job.value, start)
  }
  try await waitFor { pool.usage.active == 0 && pool.usage.waiting == 0 }
  try #require(await reader.waiting == 0)
  print("PASS SFTP out-of-order burst, 16 MiB from eight pending reads")

  for scenario in ["empty", "short", "last", "drop", "fragment", "reset", "cancel"] {
    let path = scenario + ".bin"
    let entry = try await storage.stat(path)
    try #require(!entry.versioned && entry.size == 8 * unit)
    let reads = DiskReads(forImage: true)
    let starts = [4, 0, 6, 2]
    let events = root.appendingPathComponent(scenario)
    let failures = storage.transportHealth.failures
    let jobs = try await batch(reads, path, entry, starts)
    if scenario == "reset" || scenario == "cancel" {
      try await waitFor {
        FileManager.default.fileExists(atPath: events.appendingPathExtension("held").path)
      }
      if scenario == "reset" {
        storage.resetSession()
      } else {
        jobs[0].cancel()
        await #expect(throws: CancellationError.self) { try await jobs[0].value }
        try #require(await reads.waiting == 3)
      }
      try Data().write(to: events.appendingPathExtension("release"))
    }
    var fragments = 0
    for (index, job) in jobs.enumerated() {
      if scenario == "cancel" {
        if index > 0 { try check(try await job.value, starts[index]) }
      } else if scenario == "fragment" {
        // SSH backends can reject an intermediate short DATA reply or
        // fill in the gap. Never accept even one shifted or partial slice.
        switch await job.result {
        case .success(let bytes):
          try check(bytes, starts[index])
          fragments += 1
        case .failure(let error):
          try #require(error is Failure)
        }
      } else {
        await #expect(throws: Failure.self) { try await job.value }
      }
    }
    if scenario == "fragment" {
      try #require(fragments == 0 || fragments == starts.count)
      print("SFTP intermediate short reply, complete readers", fragments)
    }
    try await waitFor { pool.usage.active == 0 && pool.usage.waiting == 0 }
    try #require(await reads.waiting == 0)
    let rejected =
      ["empty", "short", "last", "drop"].contains(scenario)
      || (scenario == "fragment" && fragments == 0)
    let status = storage.transportHealth
    let counters = await storage.statistics()
    print(
      "SFTP range", scenario, "failures", status.failures - failures,
      "consecutive", status.consecutiveFailures, "connected", counters.connected)
    #expect(status.failures == failures + (rejected ? 1 : 0))
    #expect(status.consecutiveFailures == (rejected ? 1 : 0))
    if rejected {
      #expect(!counters.connected)
    }
    try Data().write(to: events.appendingPathExtension("fresh"))
    let again = try await batch(reads, path, entry, starts)
    for (job, start) in zip(again, starts) {
      try check(try await job.value, start)
    }
    try await waitFor { pool.usage.active == 0 && pool.usage.waiting == 0 }
    #expect(await reads.waiting == 0)
    #expect(storage.transportHealth.consecutiveFailures == 0)
    print("PASS SFTP batch", scenario, "independent recovery", pool.usage.peak)
  }
}
