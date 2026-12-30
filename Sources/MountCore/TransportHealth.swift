import Foundation
import Synchronization

/// A bounded snapshot of completed transport calls shared by the control
/// and streaming connections. No profile fields, file names or error bodies.
package struct VolumeHealth: Sendable, Equatable {
  package let since = Date()
  package fileprivate(set) var lastSuccess: Date?
  package fileprivate(set) var lastFailure: Date?
  package fileprivate(set) var firstByteUS: Int64?
  package fileprivate(set) var failures = 0
  package fileprivate(set) var consecutiveFailures = 0
  package fileprivate(set) var downloaded: Int64 = 0
  package fileprivate(set) var uploaded: Int64 = 0
  /// Explicit two-destination copies whose slower consumer needed
  /// independent, version-checked reads. This is not a failed transfer.
  package fileprivate(set) var pairedReadFallbacks = 0
  package fileprivate(set) var operations: [String: Int] = [:]
  package struct Latency: Sendable, Equatable {
    package private(set) var count = 0
    package private(set) var totalUS: Int64 = 0
    package private(set) var slowestUS: Int64 = 0
    package var meanUS: Int64 { count == 0 ? 0 : totalUS / Int64(count) }

    fileprivate mutating func add(_ duration: Duration) {
      guard duration >= .zero else { return }
      let parts = duration.components
      let fraction = parts.attoseconds / 1_000_000_000_000
      guard parts.seconds <= (Int64.max - totalUS - fraction) / 1_000_000 else { return }
      let elapsed = parts.seconds * 1_000_000 + fraction
      guard elapsed <= Int64.max - totalUS else { return }
      totalUS += elapsed
      count += 1
      slowestUS = max(slowestUS, elapsed)
    }
  }
  package fileprivate(set) var latency: [String: Latency] = [:]
  package enum ReadPhase: String, CaseIterable, Sendable {
    case lookup, connection, negotiation, response, cache
  }
  package fileprivate(set) var reads: [ReadPhase: Latency] = [:]
  package fileprivate(set) var bodyBytes: Int64 = 0
  package fileprivate(set) var bodyTime = Latency()
  package enum WritePhase: String, CaseIterable, Sendable {
    case staging, preflight, publication, verification
  }
  package fileprivate(set) var writes: [WritePhase: Latency] = [:]
  package var requests: Int { operations.values.reduce(0, +) }
}

final class TransportHealth: Sendable {
  private let state = Mutex(VolumeHealth())
  var snapshot: VolumeHealth { state.withLock { $0 } }

  struct Timing: Sendable {
    let lookup: Int64, connected: Int64, ready: Int64, fresh: Bool
  }

  func recordPairedReadFallback() {
    state.withLock { $0.pairedReadFallbacks += 1 }
  }

  func recordCacheHit(_ elapsed: Duration) {
    state.withLock { $0.reads[.cache, default: .init()].add(elapsed) }
  }

  func recordPhase(_ phase: VolumeHealth.WritePhase, _ elapsed: Duration) {
    state.withLock { $0.writes[phase, default: .init()].add(elapsed) }
  }

  enum Outcome { case success, failure, cancelled }
  enum Operation: String {
    case list = "LIST"
    case get = "GET"
    case put = "PUT"
    case post = "POST"
    case head = "HEAD"
    case delete = "DELETE"
    case copy = "COPY"
    case rename = "MOVE"
    case mkdir = "MKCOL"
    case other = "OTHER"
    init(method: String, upload: Bool, listing: Bool, copy: Bool, command: String? = nil) {
      if let command {
        // Never retain command arguments, which can include full paths.
        switch command.prefix(while: { $0 != " " }).uppercased() {
        case "RENAME", "RNFR": self = .rename
        case "MKDIR", "MKD": self = .mkdir
        case "RM", "RMDIR", "DELE", "RMD": self = .delete
        default: self = .other
        }
      } else if listing || method == "PROPFIND" {
        self = .list
      } else if copy {
        self = .copy
      } else if upload && method == "GET" {
        self = .put
      } else {
        self = Operation(rawValue: method) ?? .other
      }
    }
  }

  func record(
    _ operation: Operation, _ outcome: Outcome, firstByte: Int64 = 0,
    received: Int64 = 0, sent: Int64 = 0, duration: Duration? = nil, timing: Timing? = nil
  ) {
    state.withLock { value in
      value.operations[operation.rawValue, default: 0] += 1
      if let duration { value.latency[operation.rawValue, default: .init()].add(duration) }
      value.downloaded += max(0, received)
      value.uploaded += max(0, sent)
      switch outcome {
      case .success:
        value.lastSuccess = Date()
        value.firstByteUS = firstByte > 0 ? firstByte : nil
        value.consecutiveFailures = 0
        // Curl times are cumulative. Only compare successful reads with
        // monotonic milestones. Response includes RTT, not server CPU alone.
        if let timing, operation == .get || operation == .head || operation == .list,
          timing.ready > 0, firstByte >= timing.ready
        {
          if timing.fresh, timing.lookup >= 0, timing.connected >= timing.lookup,
            timing.ready >= timing.connected
          {
            value.reads[.lookup, default: .init()].add(.microseconds(timing.lookup))
            value.reads[.connection, default: .init()].add(
              .microseconds(timing.connected - timing.lookup))
            value.reads[.negotiation, default: .init()].add(
              .microseconds(timing.ready - timing.connected))
          }
          value.reads[.response, default: .init()].add(.microseconds(firstByte - timing.ready))
          if operation == .get, received >= 256 << 10, let duration,
            duration > .microseconds(firstByte), received <= Int64.max - value.bodyBytes
          {
            value.bodyTime.add(duration - .microseconds(firstByte))
            value.bodyBytes += received
          }
        }
      case .failure:
        value.lastFailure = Date()
        value.failures += 1
        value.consecutiveFailures += 1
      case .cancelled: break
      }
    }
  }
}

extension VolumeHealth {
  // Deliberately accept only enum and numeric values for the clipboard report.
  package func report(_ kind: Provider, reservations: Int, pending: Int?, freeBytes: Int64?)
    -> String
  {
    var lines = [
      "Mountly / " + kind.rawValue, "since=" + since.ISO8601Format(),
      "last_success=" + (lastSuccess?.ISO8601Format() ?? "-"),
      "last_failure=" + (lastFailure?.ISO8601Format() ?? "-"),
      "first_byte_us=" + (firstByteUS.map(String.init) ?? "-"),
      "failures=\(failures)", "consecutive_failures=\(consecutiveFailures)",
      "paired_read_fallbacks=\(pairedReadFallbacks)",
      "received_bytes=\(downloaded)", "sent_bytes=\(uploaded)",
      "local_reservations=\(reservations)", "pending=" + (pending.map(String.init) ?? "-"),
      "free_local_bytes=" + (freeBytes.map(String.init) ?? "-"),
    ]
    for (name, count) in operations.sorted(by: { $0.key < $1.key }) {
      lines.append(name + "=" + String(count))
      if let timing = latency[name] {
        lines.append("\(name)_mean_us=\(timing.meanUS)")
        lines.append("\(name)_max_us=\(timing.slowestUS)")
      }
    }
    for phase in ReadPhase.allCases {
      guard let sample = reads[phase] else { continue }
      let name = "read_" + phase.rawValue
      lines.append("\(name)_count=\(sample.count)")
      lines.append("\(name)_mean_us=\(sample.meanUS)")
      lines.append("\(name)_max_us=\(sample.slowestUS)")
    }
    if bodyTime.count > 0 {
      lines.append("large_read_bytes=\(bodyBytes)")
      lines.append("large_read_us=\(bodyTime.totalUS)")
    }
    for phase in WritePhase.allCases {
      guard let sample = writes[phase] else { continue }
      let name = "write_" + phase.rawValue
      lines.append("\(name)_count=\(sample.count)")
      lines.append("\(name)_mean_us=\(sample.meanUS)")
      lines.append("\(name)_max_us=\(sample.slowestUS)")
    }
    return lines.joined(separator: "\n")
  }
}
