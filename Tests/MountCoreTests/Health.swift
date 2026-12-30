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
  #expect(report.contains("paired_read_fallbacks=0"))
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

@Test func findingsRequireEvidenceAndIgnoreCancelledTransfers() {
  let sample = TransportHealth()
  let fast = TransportHealth.Timing(lookup: 80, connected: 150, ready: 200, fresh: true)
  func report() -> [VolumeHealth.Finding] {
    sample.snapshot.findings(free: nil, pressure: false, bandwidth: 0)
  }
  for _ in 0..<8 {
    sample.record(.get, .cancelled, firstByte: 900_000, timing: fast)
  }
  #expect(report() == [.insufficient])
  sample.record(.get, .success, firstByte: 5_000_000, timing: fast)
  for _ in 0..<2 { sample.record(.get, .success, firstByte: 800, timing: fast) }
  #expect(report() == [.noPersistentDelay])
  for _ in 0..<3 {
    sample.recordCacheHit(.milliseconds(80))
    sample.recordPhase(.staging, .milliseconds(800))
  }
  #expect(
    report() == [
      .write(.staging, samples: 3, meanUS: 800000),
      .read(.cache, samples: 3, meanUS: 80000),
    ])
  #expect(sample.snapshot.operations == ["GET": 11])
  #expect(
    sample.snapshot.findings(free: 1024, pressure: true, bandwidth: 0).prefix(2) == [
      .lowSpace(1024), .memoryPressure,
    ])
}

@Test func findingsDistinguishSetupResponseAndData() throws {
  let monitor = TransportHealth()
  for _ in 0..<4 {
    monitor.record(
      .get, .success, firstByte: 1_000_000, received: 1 << 20, duration: .seconds(3),
      timing: .init(lookup: 100_000, connected: 300_000, ready: 600_000, fresh: true))
  }
  let sample = monitor.snapshot
  let findings = sample.findings(free: nil, pressure: false, bandwidth: 512)
  #expect(
    findings == [
      .read(.response, samples: 4, meanUS: 400000),
      .read(.negotiation, samples: 4, meanUS: 300000),
      .read(.connection, samples: 4, meanUS: 200000),
      .read(.lookup, samples: 4, meanUS: 100000),
      .throughput(samples: 4, bytesPerSecond: 524288, limited: true),
    ])
  let report = sample.report(.s3, reservations: 0, pending: 0, freeBytes: nil)
  #expect(report.contains("read_response_count=4"))
  #expect(report.contains("read_connection_mean_us=200000"))
  #expect(report.contains("large_read_bytes=4194304"))
  monitor.record(.get, .failure)
  monitor.record(.get, .failure)
  #expect(monitor.snapshot.findings(free: nil, pressure: false, bandwidth: 0).first == .failures(2))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func measuredWebDAVDelay() async throws {
  var profile = Profile()
  profile.kind = .dav
  profile.host = "127.0.0.1"
  profile.name = "Health"
  profile.allowPlain = true
  profile.volumeMemory = .disabled
  let ports = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  try #require(ports.count == fixtureProviders.count)
  profile.port = try #require(Int(ports[2]))
  let storage = try Storage(Account(profile))
  let path = "Measurement.bin"
  let entry = try await storage.stat(path)
  for n in 0..<6 {
    let block = try await storage.read(path, entry: entry, at: Int64(n) << 19, count: 256 << 10)
    #expect(block.count == 256 << 10)
    #expect(block.first == 0 && block.last == 255)
  }
  let snapshot = storage.transportHealth
  let hints = snapshot.findings(free: nil, pressure: false, bandwidth: 0)
  #expect(
    hints.contains { hint in
      if case .read(.response, let count, let mean) = hint { return count >= 6 && mean >= 250_000 }
      return false
    })
  #expect(!snapshot.report(.dav, reservations: 0, pending: 0, freeBytes: nil).contains(path))
  #expect(storage.transportHealth == snapshot)
  print(
    "PASS WebDAV delay, actual response mean in us", snapshot.reads[.response]?.meanUS ?? 0,
    "requests", snapshot.requests)
}
