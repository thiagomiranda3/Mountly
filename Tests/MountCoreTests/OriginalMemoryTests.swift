import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

/// Run alone: physical footprint and peak RSS belong to the whole process.
/// An outer autorelease pool models one synchronous pass over a file. The
/// check must not depend on returning to the run loop between every read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ORIGINAL_MIB"] != nil))
func boundedOriginalMemory() async throws {
  let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  let raw = folder.appending(path: "raw")
  let saved = EditSession.savedFile(folder, "movie.bin")
  let mib = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_ORIGINAL_MIB"].flatMap(Int.init))
  try #require((64...1024).contains(mib))
  let size = Int64(mib << 20) + 131
  let hash = try autoreleasepool {
    try Data().write(to: raw)
    let file = try FileHandle(forWritingTo: raw)
    defer { try? file.close() }
    var block = Data(repeating: 0xd7, count: 1 << 20)
    var hash = SHA256()
    for index in 0..<mib {
      // An omitted or duplicated extent must change the independent digest.
      withUnsafeBytes(of: UInt64(index).littleEndian) { block.replaceSubrange(0..<8, with: $0) }
      try file.write(contentsOf: block)
      hash.update(data: block)
    }
    try file.write(contentsOf: block.prefix(131))
    hash.update(data: block.prefix(131))
    return Data(hash.finalize())
  }
  func report(_ name: String, _ start: ContinuousClock.Instant, _ before: ProcessSample) throws {
    let after = try ProcessSample()
    let footprint = Int64(after.memory) - Int64(before.memory)
    let peak = after.peak - before.peak
    print(
      "ORIGINAL_MEMORY", name, "size", size, "elapsed", start.duration(to: .now), "cpu_us",
      after.cpu - before.cpu, "footprint_delta", footprint, "peak_rss_delta", peak)
    #expect(footprint < 32 << 20)
    #expect(peak < 32 << 20)
  }
  func measure(_ name: String, _ read: () throws -> Void) throws {
    try autoreleasepool {
      let start = ContinuousClock.now
      let before = try ProcessSample()
      try read()
      try report(name, start, before)
    }
  }
  try measure("install") {
    try OriginalIntegrity.install(raw, as: saved, size: size, expected: hash)
  }
  try measure("digest") {
    let actual = try OriginalIntegrity.digest(saved, size: size, sealed: true)
    #expect(actual == hash)
  }
  let inventory = OfflineInventory(
    originals: ["movie.bin": Entry(name: "movie.bin", size: size)], directories: nil,
    revisions: [:], archive: folder)
  let plan = try inventory.estimate(selection: nil)
  try measure("audit") {
    let start = try ProcessSample().memory
    var maximum = start
    var last: Int64 = 0
    var steps = 0
    let audited = try inventory.audit(selection: nil, plan: plan) { progress in
      let delta = progress.bytes - last
      guard delta > 0 && delta <= OriginalIntegrity.blockSize else {
        throw Failure("Unbounded audit step")
      }
      last = progress.bytes
      if steps.isMultiple(of: 16) { maximum = max(maximum, try ProcessSample().memory) }
      steps += 1
    }
    #expect(audited.bytes == size && audited.files == 1 && last == size)
    #expect(steps == 4 * mib + 1)
    #expect(maximum - start < 32 << 20)
    print("LOCAL_AUDIT", size, "samples", steps, "footprint_delta", maximum - start)
  }
  var profile = Profile()
  profile.kind = .s3
  let journal = try Journal(
    profile: profile, path: "movie.bin", size: size, version: "",
    base: folder.appending(path: "journals"))
  try measure("journal") {
    let input = try FileHandle(forReadingFrom: saved)
    defer { try? input.close() }
    let writer = try JournalWriter(journal)
    while let part = try input.readChunk(upToCount: 1 << 20), !part.isEmpty {
      try writer.write(contentsOf: part)
    }
    try writer.finish()
    #expect(try fileDigest(journal.file) == hash)
  }
  try measure("sectors") {
    let input = try FileHandle(forReadingFrom: saved)
    defer { try? input.close() }
    var digest = SHA256()
    var offset = 0
    while offset < size {
      let count = min(1 << 20, Int(size) - offset)
      let data = try OriginalIntegrity.read(
        input, url: saved, size: size, offset: offset, count: count, sealed: true)
      guard data.count == count else { throw Failure("Incomplete read") }
      digest.update(data: data)
      offset += count
    }
    #expect(Data(digest.finalize()) == hash)
  }

  let output = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: output) }
  let destination = output.appending(path: "Verified")
  var account = Profile()
  account.kind = .dav
  account.name = "Original export"
  account.host = "127.0.0.1"
  account.port = 1
  let storage = try Storage(Account(account))
  let approval = CopyApproval(
    destination, in: try await LocalCopyFolder.inspect(output),
    from: storage, generation: storage.sessionGeneration)
  let export = OfflineOriginalExport(
    inventory: inventory, source: "test", selection: nil, approved: plan)
  let start = ContinuousClock.now
  let before = try ProcessSample()
  let high = Mutex(before.memory)
  try await export.save(
    from: storage, to: destination, approval: approval, control: DownloadControl(),
    validate: {},
    progress: { bytes, _ in
      if bytes.isMultiple(of: 4 << 20), let sample = try? ProcessSample() {
        high.withLock { $0 = max($0, sample.memory) }
      }
    })
  try report("export", start, before)
  #expect(high.withLock { $0 } - before.memory < 32 << 20)
  #expect(try fileDigest(destination.appending(path: "movie.bin")) == hash)

  // Move only the original. Its block table is deliberately unavailable.
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  try disk.writeIndex(extra: [Entry(name: "movie.bin", size: size)])
  let movie = EditSession.savedFile(disk.archive, "movie.bin")
  try FileManager.default.moveItem(at: saved, to: movie)
  let catalog = try await disk.catalog()
  let selection = try await catalog.page(matching: "movie.bin").selection
  let review = try await catalog.audit(selection)
  let item = try #require(try catalog.page(of: review.unconfirmed, offset: 0).items.first)
  let local = try await LocalCopyFolder.inspect(disk.output)
  let recoveryStart = ContinuousClock.now
  let recoveryBefore = try ProcessSample()
  let samples = Mutex((steps: 0, peak: recoveryBefore.memory))
  try await catalog.recoverWholeFile(item, to: disk.destination, in: local) { _ in
    samples.withLock { state in
      if state.steps.isMultiple(of: 16), let sample = try? ProcessSample() {
        state.peak = max(state.peak, sample.memory)
      }
      state.steps += 1
    }
  }
  try report("wholeRecovery", recoveryStart, recoveryBefore)
  #expect(samples.withLock { $0.peak } - recoveryBefore.memory < 32 << 20)
  #expect(try fileDigest(disk.destination) == hash)
  #expect(try fileDigest(movie) == hash)

  let expectedTable = try fileDigest(saved.appendingPathExtension("blocks"))
  let original = try CopyStamp(at: movie.path)
  try #require(item.canRecreateTable)
  let repairStart = ContinuousClock.now
  let repairBefore = try ProcessSample()
  let rebuilding = Mutex((steps: 0, peak: repairBefore.memory))
  try await catalog.recreateMissingTable(item) { _ in
    rebuilding.withLock { state in
      if state.steps.isMultiple(of: 16), let sample = try? ProcessSample() {
        state.peak = max(state.peak, sample.memory)
      }
      state.steps += 1
    }
  }
  try report("rebuildTable", repairStart, repairBefore)
  #expect(rebuilding.withLock { $0.peak } - repairBefore.memory < 32 << 20)
  #expect(rebuilding.withLock { $0.steps } == 4 * mib + 2)
  #expect(try CopyStamp(at: movie.path) == original)
  #expect(try fileDigest(movie.appendingPathExtension("blocks")) == expectedTable)
  let checked = try await catalog.audit(selection)
  #expect(checked.verified.count == 1 && checked.verified.bytes == size)
}
