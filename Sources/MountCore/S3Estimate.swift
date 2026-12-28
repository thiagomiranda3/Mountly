import Foundation
import Synchronization

package struct S3Usage: Sendable {
  package enum Unit: String, CaseIterable, Sendable {
    case reads, writes, lists, deletes, received, sent, other
    var divisor: Int64 {
      switch self {
      case .received, .sent: 1_000_000_000
      default: 1000
      }
    }
  }
  package let since: Date
  package let until = Date()
  package let custom: Bool
  package let counts: [Unit: Int64]
  init(_ sample: VolumeHealth, start: (Date, VolumeHealth)? = nil) {
    let previous = start?.1
    since = start?.0 ?? sample.since
    custom = start != nil
    var counts = [Unit: Int64]()
    for (name, count) in sample.operations {
      let unit: Unit =
        switch name {
        case "GET", "HEAD": .reads
        case "PUT", "POST", "COPY": .writes
        case "LIST": .lists
        case "DELETE": .deletes
        default: .other
        }
      counts[unit, default: 0] += Int64(count - (previous?.operations[name] ?? 0))
    }
    counts[.received] = sample.downloaded - (previous?.downloaded ?? 0)
    counts[.sent] = sample.uploaded - (previous?.uploaded ?? 0)
    self.counts = counts
  }

  package static func price(_ text: String) -> Decimal? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.utf8.count <= 22, value.wholeMatch(of: /[0-9]{1,10}([.,][0-9]{1,10})?/) != nil
    else {
      return nil
    }
    return Decimal(
      string: value.replacingOccurrences(of: ",", with: "."),
      locale: Locale(identifier: "en_US_POSIX"))
  }

  package struct Estimate: Sendable {
    package fileprivate(set) var subtotal: Decimal?
    package fileprivate(set) var missing = Set<Unit>()
    package fileprivate(set) var invalid = Set<Unit>()
  }
  package func estimate(_ rates: [String: String]) -> Estimate {
    var result = Estimate()
    for unit in Unit.allCases {
      let count = counts[unit] ?? 0
      let text = (rates[unit.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard let price = Self.price(text) else {
        if !text.isEmpty { result.invalid.insert(unit) }
        if count > 0 { result.missing.insert(unit) }
        continue
      }
      if count > 0 {
        result.subtotal = (result.subtotal ?? 0) + Decimal(count) * price / Decimal(unit.divisor)
      }
    }
    return result
  }
}

extension Profile {
  package var priceKey: String { "s3-rates-" + recoveryTarget("") }
}

extension Storage {
  package var usage: S3Usage {
    billingStart.withLock { S3Usage(transportHealth, start: $0) }
  }
  package func setBillingStart(now: Bool) {
    billingStart.withLock { $0 = now ? (Date(), transportHealth) : nil }
  }
}
