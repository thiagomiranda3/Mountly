import Foundation

extension VolumeHealth {
  package enum Finding: Sendable, Equatable {
    case lowSpace(Int64)
    case memoryPressure
    case failures(Int)
    case read(ReadPhase, samples: Int, meanUS: Int64)
    case write(WritePhase, samples: Int, meanUS: Int64)
    case throughput(samples: Int, bytesPerSecond: Int64, limited: Bool)
    case insufficient, noPersistentDelay
  }

  /// Hints, not causes. Require several successful observations of the same
  /// phase. Never infer network quality from cancelled or failed requests.
  package func findings(free: Int64?, pressure: Bool, bandwidth: Int) -> [Finding] {
    var list = [Finding]()
    if let free, free >= 0, free < 256 << 20 { list.append(.lowSpace(free)) }
    if pressure { list.append(.memoryPressure) }
    if consecutiveFailures >= 2 { list.append(.failures(consecutiveFailures)) }
    var enough = false
    var delays = [(Int64, Finding)]()
    for phase in ReadPhase.allCases {
      guard let time = reads[phase], time.count >= 3 else { continue }
      enough = true
      let threshold: Int64
      switch phase {
      case .cache: threshold = 50_000
      case .lookup: threshold = 100_000
      case .connection: threshold = 150_000
      case .negotiation, .response: threshold = 250_000
      }
      // Discard the slowest observation before classifying a persistent
      // delay. A single cold handshake must not dominate an entire session.
      if (time.totalUS - time.slowestUS) / Int64(time.count - 1) >= threshold {
        delays.append((time.meanUS, .read(phase, samples: time.count, meanUS: time.meanUS)))
      }
    }
    for phase in WritePhase.allCases {
      guard let time = writes[phase], time.count >= 3 else { continue }
      enough = true
      if (time.totalUS - time.slowestUS) / Int64(time.count - 1) >= 500_000 {
        delays.append((time.meanUS, .write(phase, samples: time.count, meanUS: time.meanUS)))
      }
    }
    list += delays.sorted { $0.0 > $1.0 }.map { $0.1 }
    if bodyTime.count >= 3 && bodyTime.totalUS >= 1_000_000 && bodyBytes >= 4 << 20 {
      enough = true
      let rate = Int64(Double(bodyBytes) / (Double(bodyTime.totalUS) / 1_000_000))
      if rate < 1 << 20 {
        list.append(
          .throughput(samples: bodyTime.count, bytesPerSecond: rate, limited: bandwidth > 0))
      }
    }
    if list.isEmpty { return [enough ? .noPersistentDelay : .insufficient] }
    return list
  }
}
