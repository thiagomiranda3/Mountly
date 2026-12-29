import Foundation
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PAGE_COST"] != nil))
  func pendingPageCost() async throws {
    let count = try #require(
      ProcessInfo.processInfo.environment["MOUNTLY_PAGE_COST"].flatMap(Int.init))
    try #require((100...50_000).contains(count))
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let id = UUID()
    try Journal.prepareDirectory(for: id, base: root)
    let directory = root.appendingPathComponent(id.uuidString)
    for _ in 0..<count {
      guard mkdir(directory.appendingPathComponent(UUID().uuidString).path, 0o700) == 0 else {
        throw Failure("Could not prepare test directory")
      }
    }

    let last = (count - 1) / PendingPage.limit
    let order = [0, last / 2, last]
    let before = try ProcessSample()
    var elapsed = [Int: [Double]]()
    var expected = [Int: [URL]]()
    for round in 0..<6 {
      for index in round.isMultiple(of: 2) ? order : order.reversed() {
        let start = DispatchTime.now()
        let page = try await PendingPage.load(id: id, profile: nil, index: index, base: root)
        let time = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        elapsed[index, default: []].append(time)
        try #require(page.total == count && page.index == index)
        try #require(page.rows.count == min(PendingPage.limit, count - index * PendingPage.limit))
        let ids = page.rows.map(\.id)
        if let old = expected[index] { #expect(ids == old) }
        expected[index] = ids
      }
    }
    let after = try ProcessSample()

    var cancellations = [Double]()
    for _ in 0..<6 {
      let (began, signal) = AsyncStream<Void>.makeStream()
      let task = Task {
        defer { signal.finish() }
        return try await PendingPage.$starting.withValue({ signal.yield() }) {
          try await PendingPage.load(id: id, profile: nil, index: 0, base: root)
        }
      }
      for await _ in began { break }
      try await Task.sleep(for: .milliseconds(1))
      let start = DispatchTime.now()
      task.cancel()
      do { _ = try await task.value } catch is CancellationError {
        cancellations.append(
          Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
      }
    }
    func median(_ times: [Double]) -> Double {
      let sorted = times.sorted()
      guard !sorted.isEmpty else { return -1 }
      return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
    let cost = order.map { median(elapsed[$0] ?? []) }
    print(
      "PAGE_COST entries=\(count) first_ms=\(cost[0]) middle_ms=\(cost[1]) last_ms=\(cost[2]) cancel_ms=\(median(cancellations)) cancelled=\(cancellations.count) peak_delta=\(after.peak - before.peak) footprint_delta=\(Int64(after.memory) - Int64(before.memory)) cpu_us=\(after.cpu - before.cpu)"
    )
  }
#endif
