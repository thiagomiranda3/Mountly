import Foundation
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PAGE_COST"] != nil))
  func pendingPageCost() async throws {
    try await measurePageCost(.pending)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_HISTORY_COST"] != nil))
  func batchHistoryCost() async throws {
    let reference = ProcessInfo.processInfo.environment["MOUNTLY_HISTORY_REFERENCE"] == "1"
    try await measurePageCost(reference ? .fullList : .history)
  }

  private enum Measurement {
    case pending, history, fullList
    var label: String {
      switch self {
      case .pending: "PAGE_COST"
      case .history: "HISTORY_COST"
      case .fullList: "HISTORY_LIST_COST"
      }
    }

    var limit: Int { self == .pending ? PendingPage.limit : S3BatchRecord.HistoryPage.limit }

    func load(_ id: UUID, _ root: URL, _ index: Int, start: (@Sendable () -> Void)? = nil)
      async throws -> (ids: [URL], total: Int, index: Int)
    {
      switch self {
      case .pending:
        let page = try await PendingPage.$starting.withValue(start) {
          try await PendingPage.load(id: id, profile: nil, index: index, base: root)
        }
        return (page.rows.map(\.id), page.total, page.index)
      case .history:
        let page = try await S3BatchRecord.HistoryPage.$starting.withValue(start) {
          try await S3BatchRecord.history(id, index: index, base: root)
        }
        return (page.records.map(\.id), page.total, page.index)
      case .fullList:
        // Reference algorithm from build 95. Keep it in the test target
        // so both readers can be measured on the same OS and hardware.
        try Task.checkCancellation()
        start?()
        // Simulate separate openings. Without an autorelease boundary
        // Foundation can retain objects across the entire sampling loop.
        return try autoreleasepool {
          let folders = try Journal.pending(id, base: root, includeDates: true)
          var records = [(url: URL, date: Date)]()
          for folder in folders {
            try Task.checkCancellation()
            let date = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate
            records.append((folder, date ?? .distantPast))
          }
          let ordered = records.sorted {
            $0.date == $1.date ? $0.url.path < $1.url.path : $0.date > $1.date
          }
          return (ordered.dropFirst(index * limit).prefix(limit).map(\.url), records.count, index)
        }
      }
    }
  }

  private func measurePageCost(_ mode: Measurement) async throws {
    let key = mode == .pending ? "MOUNTLY_PAGE_COST" : "MOUNTLY_HISTORY_COST"
    let count = try #require(ProcessInfo.processInfo.environment[key].flatMap(Int.init))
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

    let last = (count - 1) / mode.limit
    let order = [0, last / 2, last]
    let before = try ProcessSample()
    var elapsed = [Int: [Double]]()
    var expected = [Int: [URL]]()
    for round in 0..<6 {
      for index in round.isMultiple(of: 2) ? order : order.reversed() {
        let start = DispatchTime.now()
        let page = try await mode.load(id, root, index)
        let time = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        elapsed[index, default: []].append(time)
        try #require(page.total == count && page.index == index)
        try #require(page.ids.count == min(mode.limit, count - index * mode.limit))
        let ids = page.ids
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
        return try await mode.load(id, root, 0, start: { signal.yield() })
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
      "\(mode.label) entries=\(count) first_ms=\(cost[0]) middle_ms=\(cost[1]) last_ms=\(cost[2]) cancel_ms=\(median(cancellations)) cancelled=\(cancellations.count) peak_delta=\(after.peak - before.peak) footprint_delta=\(Int64(after.memory) - Int64(before.memory)) cpu_us=\(after.cpu - before.cpu)"
    )
  }
#endif
