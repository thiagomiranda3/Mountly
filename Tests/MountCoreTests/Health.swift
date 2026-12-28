import Foundation
import Testing

@testable import MountCore

@Test func healthDoesNotConnect() async throws {
  var profile = Profile()
  profile.kind = .s3
  profile.name = "private-name"
  profile.bucket = "private-bucket"
  profile.host = "private-host.example"
  profile.user = "private-user"
  profile.root = "private-folder"
  let storage = try Storage(Account(profile, secret: "private-secret"))
  let first = storage.transportHealth
  #expect(first.lastSuccess == nil && first.requests == 0)
  #expect(storage.activeReservations == 0)
  let reservation = try MutationGuard.shared.reserve(profile, ["private-file"])
  defer { MutationGuard.shared.release(reservation) }
  #expect(storage.activeReservations == 1)
  let report = storage.transportHealth.report(
    profile.kind, reservations: storage.activeReservations, pending: 2, freeBytes: nil)
  #expect(!report.contains("private"))
  #expect(report.contains("local_reservations=1"))
  #expect(report.contains("pending=2"))
  #expect(storage.transportHealth == first)
  let status = await storage.statistics()
  #expect(status.requests == 0 && !status.connected)
}

@Test func volumeHealthBounds() async throws {
  let monitor = TransportHealth()
  await withTaskGroup(of: Void.self) { group in
    for _ in 0..<20 {
      group.addTask {
        for _ in 0..<100 {
          monitor.record(.list, .success, firstByte: 1200, received: 128, sent: 10)
        }
      }
    }
  }
  let before = monitor.snapshot
  #expect(before.operations == ["LIST": 2000])
  #expect(before.downloaded == 256000 && before.uploaded == 20000)
  #expect(before.firstByteUS == 1200)
  monitor.record(.get, .failure, received: 128)
  monitor.record(.get, .cancelled, received: 16)
  let interrupted = monitor.snapshot
  #expect(interrupted.failures == 1 && interrupted.consecutiveFailures == 1)
  #expect(interrupted.lastFailure != nil && interrupted.lastSuccess == before.lastSuccess)
  #expect(interrupted.downloaded == 256144)
  monitor.record(.put, .success, sent: 12)
  let recovered = monitor.snapshot
  #expect(recovered.consecutiveFailures == 0 && recovered.failures == 1)
  #expect(recovered.requests == 2003)
  #expect(recovered.operations.count == 3)
}

@Test func s3EstimateInputs() throws {
  #expect(S3Usage.price(" 0,1234 ") == S3Usage.price("0.1234"))
  #expect(S3Usage.price("0") == 0)
  for value in ["", ".", "-1", "+1", "1,234.5", "1.2 USD", "1e4", "NaN", "1.00000000001"] {
    #expect(S3Usage.price(value) == nil)
  }
  let health = TransportHealth()
  health.record(.get, .success, received: 1_000_000_000)
  let start = (Date(), health.snapshot)
  health.record(.get, .failure, received: 100_000_000)
  health.record(.get, .success, received: 400_000_000)
  health.record(.list, .success)
  health.record(.post, .success, sent: 500_000_000)
  health.record(.put, .success, sent: 500_000_000)
  health.record(.copy, .success)
  health.record(.delete, .success)
  let usage = S3Usage(health.snapshot, start: start)
  #expect(usage.counts[.reads] == 2)
  #expect(usage.counts[.writes] == 3)
  #expect(usage.counts[.received] == 500_000_000)
  #expect(usage.counts[.sent] == 1_000_000_000)
  #expect(usage.estimate([:]).subtotal == nil)
  let partial = usage.estimate(["reads": "1", "sent": "-1"])
  #expect(partial.invalid == [.sent])
  #expect(partial.missing == [.received, .sent, .writes, .lists, .deletes])
  #expect(partial.subtotal == Decimal(string: "0.002"))
  let rates = [
    "reads": "1", "writes": "2", "deletes": "0", "lists": "3", "received": "0,1", "sent": "0.02",
  ]
  let combined = usage.estimate(rates)
  #expect(combined.subtotal == Decimal(string: "0.081"))
  #expect(combined.missing.isEmpty && combined.invalid.isEmpty)
  #expect(S3Usage(health.snapshot).estimate(rates).subtotal == Decimal(string: "0.182"))
  var profile = Profile()
  profile.kind = .s3
  let key = profile.priceKey
  profile.bucket = "different"
  #expect(key != profile.priceKey)
}

@Test func boundedOperationTiming() {
  let monitor = TransportHealth()
  for (command, name) in [
    ("RNFR /private-name", "MOVE"), ("rename private-name", "MOVE"),
    ("MKD /private-name", "MKCOL"), ("rm private-name", "DELETE"),
    ("private-name", "OTHER"),
  ] {
    let operation = TransportHealth.Operation(
      method: "HEAD", upload: false, listing: false, copy: false, command: command)
    #expect(operation.rawValue == name)
    monitor.record(operation, .success, duration: .microseconds(500))
    monitor.record(operation, .failure, duration: .milliseconds(2))
    #expect(monitor.snapshot.latency[name]?.meanUS == 1250)
    #expect(monitor.snapshot.latency[name]?.slowestUS == 2000)
  }
  let report = monitor.snapshot.report(.ftp, reservations: 0, pending: 0, freeBytes: nil)
  #expect(!report.contains("private-name"))
  #expect(report.contains("MOVE_mean_us=1250"))
  #expect(report.contains("MOVE_max_us=2000"))
  #expect(monitor.snapshot.latency.count == 4)
}

@Test func phaseDiagnosticsDoNotCountAsTransport() {
  let health = TransportHealth()
  for stage in VolumeHealth.WritePhase.allCases {
    health.recordPhase(stage, .milliseconds(2))
    health.recordPhase(stage, .milliseconds(4))
  }
  let snapshot = health.snapshot
  #expect(snapshot.requests == 0 && snapshot.lastSuccess == nil)
  #expect(snapshot.writes.count == 4)
  let report = snapshot.report(.s3, reservations: 0, pending: 0, freeBytes: nil)
  for stage in VolumeHealth.WritePhase.allCases {
    #expect(snapshot.writes[stage]?.count == 2)
    #expect(report.contains("write_" + stage.rawValue + "_mean_us=3000"))
    #expect(report.contains("write_" + stage.rawValue + "_max_us=4000"))
  }
}
