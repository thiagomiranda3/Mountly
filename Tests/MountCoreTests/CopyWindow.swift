import Foundation
import Testing

@testable import MountCore

@Test func copyWindowRequiresSustainedSpeedAndMemory() {
  var window = CopyWindow()
  #expect(window.block == 128 << 10)
  for _ in 0..<2 { window.observe(.milliseconds(2), available: true) }
  #expect(window.block == 128 << 10)
  window.observe(.milliseconds(10), available: true)
  for _ in 0..<2 { window.observe(.milliseconds(8), available: true) }
  #expect(window.block == 128 << 10)
  window.observe(.milliseconds(8), available: true)
  #expect(window.block == 256 << 10)
  window.observe(.milliseconds(32), available: true)
  #expect(window.block == 256 << 10)
  window.observe(.milliseconds(33), available: true)
  #expect(window.block == 128 << 10)
  for _ in 0...5 { window.observe(.milliseconds(2), available: false) }
  #expect(window.block == 128 << 10)
  for _ in 0..<3 { window.observe(.milliseconds(1), available: true) }
  #expect(window.block == 256 << 10)
  window.observe(.milliseconds(1), available: false)
  #expect(window.block == 128 << 10)
}

@Test func copyBuffersLeaveFinderRangesInPlace() throws {
  let memory = ReadMemory(bytes: 4 << 20)
  let holder = UUID()
  let owner = UUID()
  let sample = Data(repeating: 43, count: 3 << 20)
  let entry = Entry(name: "data", size: Int64(sample.count), etag: "\"entry\"")
  func reserve(_ id: UUID, budget: Int = 4 << 20) -> CopyAllowance? {
    CopyAllowance(memory: memory, owner: id, budget: budget, paired: false)
  }
  #expect(reserve(owner, budget: 1 << 20) == nil)
  memory.put(holder, path: "data", entry: entry, at: 0, bytes: sample)
  #expect(reserve(owner) == nil)
  #expect(reserve(holder) == nil)
  #expect(memory.get(holder, path: "data", entry: entry, at: 0, count: sample.count) == sample)
  memory.remove(holder)
  do {
    let allowance = try #require(reserve(owner))
    #expect(memory.snapshot.bytes == 2 << 20)
    #expect(reserve(owner) == nil)
    memory.adjust(.warning)
    #expect(!allowance.available)
    #expect(reserve(holder) == nil)
    withExtendedLifetime(allowance) {}
  }
  #expect(memory.snapshot.bytes == 0)
  memory.adjust(.normal)
  #expect(memory.reservePair(owner, budget: 2 << 20))
  do {
    let pair = try #require(
      CopyAllowance(memory: memory, owner: owner, budget: 2 << 20, paired: true))
    #expect(pair.available)
    #expect(memory.snapshot.bytes == 2 << 20)
  }
  #expect(memory.snapshot.bytes == 2 << 20)
  memory.releasePair(owner)
  #expect(memory.snapshot.bytes == 0)
}

@Test(arguments: [false, true])
func streamSplitsUnevenCallbacksWithoutPublishingTheLastBlockEarly(_ fail: Bool) async throws {
  let size = (4 << 20) + 713
  var bytes = Data()
  for i in 0..<32 { bytes.append(Data(repeating: UInt8(i), count: 128 << 10)) }
  bytes.append(Data(repeating: 99, count: 713))
  let sample = bytes
  let pipe = ReadPipe(expected: size, version: "\"source\"")
  let consumer = try #require(pipe.subscribe())
  defer { pipe.cancel() }
  let producer = testStreamProducer {
    sample.withUnsafeBytes { source in
      guard let ptr = source.bindMemory(to: UInt8.self).baseAddress else { return false }
      var pos = 0
      for value in [1, 130999, 90100, 3, 735101, 10240, size] {
        let count = min(value, size - pos)
        if !pipe.receive(ptr.advanced(by: pos), count: count) { return false }
        pos += count
      }
      pipe.finish(fail ? Failure("Lost connection", 502) : nil)
      return true
    }
  }
  var offset = 0
  do {
    for try await block in consumer.stream {
      #expect(block.count == min(128 << 10, size - offset))
      #expect(block == sample[offset..<(offset + block.count)])
      offset += block.count
      consumer.acknowledge(block)
    }
    #expect(!fail)
  } catch let issue as Failure { #expect(fail && issue.status == 502) }
  #expect(await producer.value)
  #expect(offset == (fail ? 4 << 20 : size))
}
