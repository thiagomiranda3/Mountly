#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  /// A successful PUT is never evidence that Finder can still resolve
  /// every ancestor, or that the object is still the one we published.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_S3_WRITE_GATE"] != nil))
  func s3WriteReadback() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_S3_WRITE_GATE"].flatMap(Int.init))
    let variants = try #require(env["MOUNTLY_S3_WRITE_CASES"]).split(separator: ",")
    let base = URL.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: base) }

    for scenario in variants.map(String.init) {
      let depth = try #require(Int(scenario.suffix(1)))
      let folders = (0..<depth).map { "Café \($0)" }
      let path = (folders + ["résumé +.bin"]).joined(separator: "/")
      var profile = Profile()
      profile.name = "S3 readback"
      profile.kind = .s3
      profile.host = "127.0.0.1"
      profile.port = port
      profile.allowPlain = true
      profile.user = "fixture"
      profile.bucket = "readback"
      profile.root = "root/" + scenario
      profile.readOnly = false
      let store = try Storage(Account(profile, secret: "fixture-only"))
      let bytes = scenario.hasPrefix("empty") ? Data() : Data("proof bytes".utf8)
      let job = try Journal(
        profile: profile, path: path, size: Int64(bytes.count), version: "", base: base)
      try bytes.write(to: job.file)
      let digest = try fileDigest(job.file)
      try job.beginUpload(digest)
      let start = ContinuousClock.now
      do {
        let result = try await store.apply(
          .put(job.file, nil), to: path, expected: digest, journal: job)
        let elapsed = start.duration(to: .now)
        let stats = store.transportHealth
        guard scenario.hasPrefix("good") || scenario.hasPrefix("emptygood") else {
          Issue.record("Unexpected acknowledgement in \(scenario)")
          continue
        }
        try #require(result?.size == Int64(bytes.count))
        print(
          "S3_READBACK", scenario, "elapsed", elapsed, "lists", stats.operations["LIST", default: 0]
        )
        try job.confirmed()
      } catch let error as Failure {
        guard !scenario.hasPrefix("good") && !scenario.hasPrefix("emptygood") else { throw error }
        // Same failure transition as Finder and the editable disk.
        try job.recordFailure(error)
        let saved = try PendingUpload(folder: job.folder)
        try #require(["conflict", "unconfirmed"].contains(saved.state))
        try #require(try saved.hasVerifiedPayload())
        try #require(try Data(contentsOf: saved.file) == bytes)
        print("S3_REJECTED", scenario, error.status, saved.state)
      }
    }
  }
#endif
