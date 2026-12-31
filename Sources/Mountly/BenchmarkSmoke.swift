#if DEBUG || MOUNTLY_BENCH
  import Foundation
  import MountCore

  @MainActor func exerciseMountBenchmark(_ model: Manager, ids: inout [UUID], delay: Int)
    async throws
  {
    let env = ProcessInfo.processInfo.environment
    let counts =
      env["MOUNTLY_BENCH_COUNTS"]?.split(separator: ",").compactMap { Int($0) } ?? [1, 5, 10]
    guard !counts.isEmpty, counts.allSatisfy({ (1...32).contains($0) }) else {
      throw Failure("Invalid benchmark size")
    }
    let sequence =
      env["MOUNTLY_BENCH_PRESSURE"]?.split(separator: ",").map(String.init)
      ?? Array(repeating: "system", count: counts.count)
    guard sequence.count == counts.count,
      sequence.allSatisfy({ ["normal", "warning", "critical", "system"].contains($0) })
    else { throw Failure("Invalid pressure sequence") }
    let windows = env["MOUNTLY_BENCH_WINDOWS"]?.components(separatedBy: ",")
    if let windows {
      guard windows.count == counts.count, env["MOUNTLY_BENCH_CYCLES"] == "1",
        env["MOUNTLY_BENCH_DIGEST"] != nil, windows.allSatisfy({ $0 == "0" || $0 == "512" })
      else { throw Failure("Expected an automatic or fixed read window per cycle") }
    }
    func clearTrial() async throws {
      for id in ids {
        await model.eject(id)
        guard model.mounts[id] == nil else { throw Failure("Volume busy") }
        if env["MOUNTLY_BENCH_EDIT"] == "1" {
          try FileManager.default.removeItem(at: EditSession.directory(id))
        }
        try model.remove(id)
      }
      ids.removeAll()
      guard model.mounts.isEmpty else { throw Failure("Volume busy") }
    }
    for (index, count) in counts.enumerated() {
      if let windows {
        Manager.defaults.set(windows[index] == "0" ? 0 : 512, forKey: "cache")
      }
      while ids.count < count {
        var p = Profile()
        p.kind = .demo
        p.name = "Bench " + String(p.id.uuidString.prefix(8))
        p.localDisk = env["MOUNTLY_BENCH_LOCAL"] == "1"
        p.hideLocalDisk = env["MOUNTLY_BENCH_HIDDEN"] == "1"
        p.hideNetworkVolume = env["MOUNTLY_BENCH_HIDDEN"] == "1"
        if let port = env["MOUNTLY_BENCH_S3_PORT"].flatMap(Int.init) {
          p.kind = .s3
          p.bucket = "large-copy"
          p.host = "127.0.0.1"
          p.port = port
          p.user = "fixture"
          p.allowPlain = true
        } else if let port = env["MOUNTLY_BENCH_SFTP"].flatMap(Int.init),
          let known = env["MOUNTLY_TEST_HOSTS"]
        {
          p.kind = .sftp
          p.host = "127.0.0.1"
          p.port = port
          p.known = known
          p.user = "fixture"
          if env["MOUNTLY_BENCH_EDIT"] == "1" {
            p.localEdits = true
            p.autoUpload =
              env["MOUNTLY_BENCH_AUTO"] == "1"
              || (env["MOUNTLY_BENCH_AUTO"] == "mixed" && ids.count % 2 == 0)
            p.readOnly = false
          }
        }
        ids.append(p.id)
        try model.save(Account(p, secret: "fixture-only"))
        model.mount(Summary(p))
        if ids.count % 4 == 0 {
          for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
          guard model.mounts.count == ids.count else { throw Failure("Mount batch failed") }
        }
      }
      for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard model.mounts.count == count else { throw Failure("Mount failed") }
      try await Task.sleep(for: .seconds(2))
      if env["MOUNTLY_BENCH_LOCAL"] == "1" {
        for point in model.mounts.values {
          guard try point.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
          else { throw Failure("Expected local volume") }
        }
      }
      if env["MOUNTLY_BENCH_EDIT"] == "1" {
        for id in ids {
          guard model.bridges[id]?.edits != nil, let point = model.mounts[id] else {
            throw Failure("Expected editable disk")
          }
          if env["MOUNTLY_BENCH_OFFLINE"] == "1", let session = model.bridges[id]?.edits {
            try await session.prepareOffline(control: DownloadControl()) { _, _ in }
            guard try await session.offlinePlan().ready else {
              throw Failure("Not available offline")
            }
          }
          let draft = point.appendingPathComponent("Draft.txt")
          if model.bridges[id]?.storage.profile.autoUpload == true {
            guard model.automaticStatus[id] == .watching(0) else {
              throw Failure("Observer unavailable")
            }
            continue
          }
          if !FileManager.default.fileExists(atPath: draft.path) {
            try Data("unpublished".utf8).write(to: draft)
          }
        }
        try await Task.sleep(for: .seconds(2))
      }
      let level = sequence[index]
      let pool = Storage.benchmarkPressure(level)
      if let digest = env["MOUNTLY_BENCH_DIGEST"] {
        guard let id = ids.first, let point = model.mounts[id], count == 1,
          let profile = model.bridges[id]?.storage.profile, profile.readOnly,
          profile.kind == .sftp || profile.kind == .s3
        else { throw Failure("Expected one read-only SFTP or S3 disk") }
        let file = point.appendingPathComponent(
          profile.kind == .s3 ? "sample.bin" : "Fixture.bin", isDirectory: false)
        if env["MOUNTLY_BENCH_OFFLINE_CHECK"] == "1" {
          let before = try await IdleSample(model)
          try await CloudCopyRecord.expectOfflineExclusion(file, mounts: Array(model.mounts.values))
          let after = try await IdleSample(model)
          guard after.requests == before.requests, after.bytes == before.bytes else {
            throw Failure("Offline comparison fetched bytes from a mounted disk")
          }
          print("PASS offline check refused mounted file with zero requests and bytes", profile.kind)
        }
        let initial = try await IdleSample(model)
        try await IdleSample.readFixture(at: file, digest: digest)
        let loaded = try await IdleSample(model)
        let delay = loaded.instant - initial.instant
        guard loaded.bytes > initial.bytes else { throw Failure("Expected a remote read") }
        print(
          "LOAD", delay, "footprint", initial.footprint, loaded.footprint, "peak", loaded.peak,
          "cache", loaded.cached, "requests", loaded.requests - initial.requests,
          "bytes", loaded.bytes - initial.bytes, "cpu_us",
          loaded.microseconds - initial.microseconds,
          "window_KiB", Manager.defaults.integer(forKey: "cache"))
      }
      if level == "warning" || level == "critical" {
        for bridge in model.bridges.values { bridge.storage.refresh() }
      }
      let warmup = env["MOUNTLY_BENCH_WARMUP"].flatMap(Int.init) ?? 0
      if warmup > 0 { try await Task.sleep(for: .seconds(warmup)) }
      let lastDelay = env["MOUNTLY_BENCH_LAST_SECONDS"].flatMap(Int.init) ?? delay
      let seconds = index == counts.count - 1 ? max(delay, lastDelay) : delay
      print(
        "START", count, "automatic", model.automatic.count, "cycle", index + 1,
        "pressure", level, "pool", pool, "duration", seconds)
      fflush(nil)
      let before = try await IdleSample(model)
      try await Task.sleep(for: .seconds(seconds))
      let after = try await IdleSample(model)
      guard model.mounts.count == count, !model.busy else {
        throw Failure("Lost volume or unexpected activity")
      }
      after.report(since: before)
      print("END", count)
      fflush(nil)
      // Keep the state stable until the sampler has read the final RSS/CPU values.
      try await Task.sleep(for: .seconds(3))
      if env["MOUNTLY_BENCH_CYCLES"] == "1" {
        try await clearTrial()
        try await Task.sleep(for: .seconds(4))
        let sample = try await IdleSample(model)
        print("DETACHED", index + 1, "footprint", sample.footprint, "rss", sample.rss)
        fflush(nil)
        try await Task.sleep(for: .seconds(2))
      }
    }
    try await clearTrial()
  }
#endif
