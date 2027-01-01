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
    if siblings >= 1000 {
      try await verifyPagedWrites(storage, in: folder, local: local, existing: siblings + count)
    }
  }
}

/// Probe the first and last pages of the directories already prepared by
/// the review fixture. Neither server order nor a partial page is enough
/// to acknowledge a write. Python reopens every probe independently.
private func verifyPagedWrites(
  _ storage: Storage, in parent: String, local: URL, existing: Int
) async throws {
  let depth = parent.remoteParts.count
  var count = existing
  let file = local.appending(component: "page-probe")
  defer { try? FileManager.default.removeItem(at: file) }
  for name in ["a-first.bin", "z-last.bin"] {
    var prior: Entry?
    for operation in ["create", "replace"] {
      let body = Data((operation + "/" + name).utf8)
      try body.write(to: file, options: .atomic)
      let key = parent.appendingRemote(name)
      let digest = try fileDigest(file)
      let before = storage.transportHealth.operations
      let oldPages = (count + 999) / 1000
      let written = try await storage.apply(.put(file, prior), to: key, expected: digest)
      let after = storage.transportHealth.operations
      if prior == nil { count += 1 }
      let newPages = (count + 999) / 1000
      let probe = name == "a-first.bin" ? 1 : newPages
      let lists = after["LIST", default: 0] - before["LIST", default: 0]
      let puts = after["PUT", default: 0] - before["PUT", default: 0]
      print(
        "S3_PAGE_WRITE", parent, name, operation, lists, "before", oldPages, "candidate", probe,
        "after", newPages)
      #expect(puts == 1)
      #expect(lists == 2 * depth + oldPages + probe + newPages)
      let acknowledged = try #require(written)
      try #require(acknowledged.size == Int64(body.count) && acknowledged.versioned)
      prior = acknowledged
    }
  }
}
