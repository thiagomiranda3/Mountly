import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_REVIEW_COST"] != nil))
func reviewedS3Cost() async throws {
  let env = ProcessInfo.processInfo.environment
  let count = try #require(env["MOUNTLY_REVIEW_COST"].flatMap(Int.init))
  let siblings = Int(env["MOUNTLY_REVIEW_SIBLINGS"] ?? "8") ?? 0
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  let index = try #require(fixtureProviders.firstIndex(of: .s3))
  try #require(ports.count == fixtureProviders.count && (1...500).contains(count))

  let fm = FileManager.default
  let local = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: local, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: local) }
  let records = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? fm.removeItem(at: records) }
  var bytes: Int64 = 0
  for i in 0..<count {
    let name = String(format: "new-%04d", i)
    let payload = Data("payload-\(name)".utf8)
    try payload.write(to: local.appendingPathComponent(name), options: .withoutOverwriting)
    bytes += Int64(payload.count)
  }

  for folder in ["Flat", "Catalog/Year/Deep"] {
    var profile = Profile()
    profile.name = "Reviewed S3 cost"
    profile.kind = .s3
    profile.host = "127.0.0.1"
    profile.port = ports[index]
    profile.user = "fixture"
    profile.allowPlain = true
    profile.bucket = "mountly-test"
    profile.root = "review-cost"
    profile.readOnly = false
    let storage = try Storage(Account(profile, secret: "test-only"))
    let clock = ContinuousClock()
    var baseline = storage.transportHealth
    var initial = try ProcessSample()
    var start = clock.now
    func measure(_ phase: String) throws {
      let end = clock.now
      let sample = try ProcessSample()
      let health = storage.transportHealth
      let operations = ["LIST", "HEAD", "PUT", "GET", "DELETE", "POST", "COPY"]
      let calls = operations.map {
        health.operations[$0, default: 0] - baseline.operations[$0, default: 0]
      }
      print(
        "REVIEW_COST \(folder) \(phase) files=\(count) "
          + zip(operations, calls).map { "\($0)=\($1)" }.joined(separator: " ")
          + " received=\(health.downloaded - baseline.downloaded) sent=\(health.uploaded - baseline.uploaded)"
          + " cpu_us=\(sample.cpu - initial.cpu) peak=\(sample.peak) elapsed=\(start.duration(to: end))"
      )
      #expect(health.failures == 0)
      // Account for two complete traversals per addition, the exact
      // object and live-parent probes, and both whole-batch checks.
      let depth = folder.remoteParts.count
      let pages = (siblings + count + 999) / 1000
      let maximum =
        phase == "send"
        ? 2 * (count + 1) * (depth + pages) + 2 * count
        : 3 * (depth + pages) + 1
      #expect(
        health.operations["LIST", default: 0] - baseline.operations["LIST", default: 0] <= maximum)
      for operation in operations.dropFirst() {
        let expected = phase == "send" && ["PUT", "GET"].contains(operation) ? count : 0
        #expect(
          health.operations[operation, default: 0] - baseline.operations[operation, default: 0]
            == expected)
      }
      #expect(health.uploaded - baseline.uploaded == (phase == "send" ? bytes : 0))
      baseline = health
      initial = sample
      start = clock.now
    }
    let preview = try await TransferPreview.load(from: .local(local), to: .remote(storage, folder))
    let prepared = try await preview.selectS3Additions().prepare()
    try measure("prepare")
    try await prepared.send(control: DownloadControl(), recordingAt: records)
    try measure("send")
  }
}
