import Darwin
import Foundation
import Synchronization
import Testing

@testable import MountCore

private struct Release: Equatable, Sendable {
  let address: UInt
  let bytes: Int
  let status: Int32
}

@Test func emptyRangeReleasesFullMapping() throws {
  let capacity = (1 << 20) + 17
  let base = try #require(
    mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0))
  try #require(base != MAP_FAILED)
  let address = UInt(bitPattern: base)
  let releases = Mutex<[Release]>([])
  let reply = Remote.takeResponse(base, count: 0, mappingLength: capacity) { start, bytes in
    let record = Release(
      address: UInt(bitPattern: start), bytes: bytes, status: munmap(start, bytes))
    releases.withLock { $0.append(record) }
  }
  #expect(reply.isEmpty)
  #expect(releases.withLock { $0 } == [Release(address: address, bytes: capacity, status: 0)])
}

@Test(arguments: [1, 4097, (1 << 20) - 37, (2 << 20) + 91])
func rangeBufferReleasesTheFullMappingAfterTheLastSlice(received: Int) async throws {
  let capacity = (2 << 20) + 91
  let base = try #require(
    mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0))
  try #require(base != MAP_FAILED)
  let address = UInt(bitPattern: base)
  let releases = Mutex<[Release]>([])
  func reply() -> Data {
    memset(base, 0x61, received)
    base.storeBytes(of: UInt8(0x42), toByteOffset: received - 1, as: UInt8.self)
    return Remote.takeResponse(base, count: received, mappingLength: capacity) { start, bytes in
      let record = Release(
        address: UInt(bitPattern: start), bytes: bytes, status: munmap(start, bytes))
      releases.withLock { $0.append(record) }
    }
  }
  // Keep a non-zero-based slice after the original goes out of scope.
  // Foundation can also copy a tiny reply inline and release immediately.
  func inspectSlice(_ view: Data) async {
    await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<8 {
        group.addTask {
          view.last == 0x42 && view.dropLast().allSatisfy { $0 == 0x61 }
        }
      }
      for await intact in group { #expect(intact) }
    }
    var changed = view
    changed[changed.startIndex] = 0x12
    #expect(view.first != changed.first)
    #expect(view.last == 0x42)
  }
  let skip = min(29, received - 1)
  await inspectSlice(reply().dropFirst(skip))
  #expect(releases.withLock { $0 } == [Release(address: address, bytes: capacity, status: 0)])
}

@Test func ordinaryAndEmptyResponsesNeverUnmap() throws {
  let small = try #require(malloc(31))
  memset(small, 41, 31)
  let bytes = Remote.takeResponse(small, count: 31, mappingLength: 0) { _, _ in
    Issue.record("Tried to unmap a heap buffer")
  }
  #expect(bytes == Data(repeating: 41, count: 31))
  // A streaming receiver can count bytes without ever allocating a body.
  #expect(Remote.takeResponse(nil, count: 3 << 20, mappingLength: 0).isEmpty)
}

// DispatchData submits its destructor asynchronously. Request the full
// allowance exactly as the next reader would. This cannot succeed with
// even one byte still held, and the test deadline cancels a leaked waiter.
private func verifyImageCapacityReturned(_ pool: ImageTransfers) async throws {
  let limit = pool.usage.limit
  func readAgain() async throws {
    let next = try await pool.reserve(limit)
    withExtendedLifetime(next) {
      #expect(pool.usage.active == limit)
      #expect(pool.usage.waiting == 0)
    }
  }
  try await readAgain()
  #expect(pool.usage.active == 0 && pool.usage.peak == limit)
}

@Test(.timeLimit(.minutes(1)))
func imagePayloadOwnsItsSliceAndReservationThroughDelivery() async throws {
  let pool = ImageTransfers(bytes: 8 << 20)
  let size = 2 << 20
  func inspect() async throws {
    func makePayload() async throws -> DispatchData {
      let ticket = try await pool.reserve(size)
      var bytes = Data(repeating: 0x61, count: size)
      let range = 12345..<(size - 791)
      bytes[range.lowerBound] = 0x63
      bytes[range.upperBound - 1] = 0x78
      let payload = HTTP.imageBody(bytes[range], holding: ticket)
      bytes[range.lowerBound] = 0x41
      return payload
    }
    let body = try await makePayload()
    #expect(pool.usage.active == size)
    autoreleasepool {
      var expected = Data(repeating: 0x61, count: size - 12345 - 791)
      expected[0] = 0x63
      expected[expected.endIndex - 1] = 0x78
      #expect(Data(body) == expected)
      withExtendedLifetime(body) { #expect(pool.usage.active == size) }
    }
  }
  try await inspect()
  try await verifyImageCapacityReturned(pool)
}

@Test(.timeLimit(.minutes(1)))
func imagePayloadSharesTheAllowanceUntilTheLastReaderFinishes() async throws {
  let capacity = 8 << 20
  let pool = ImageTransfers(bytes: capacity)
  let size = 2 << 20

  func payloads() async throws -> [DispatchData] {
    let permit = try await pool.reserve(size)
    var bytes = Data(repeating: 0xA5, count: size)
    bytes[size - 1] = 0x36
    let first = HTTP.imageBody(bytes.prefix(size / 2), holding: permit)
    let second = HTTP.imageBody(bytes.suffix(size / 2), holding: permit)
    return [first, second]
  }

  func receive() async throws {
    var readers = try await payloads()
    #expect(pool.usage.active == size)
    autoreleasepool {
      let part = Data(readers.removeFirst())
      #expect(part == Data(repeating: 0xA5, count: size / 2))
    }
    // A second volume may use the remainder but not the still-visible bytes.
    let other = try await pool.reserve(capacity - size)
    withExtendedLifetime(other) {
      #expect(pool.usage.active == capacity)
      autoreleasepool {
        var expected = Data(repeating: 0xA5, count: size / 2)
        expected[expected.endIndex - 1] = 0x36
        #expect(Data(readers[0]) == expected)
      }
      withExtendedLifetime(readers) { #expect(pool.usage.active == capacity) }
    }
  }
  try await receive()
  try await verifyImageCapacityReturned(pool)
}
