import Foundation
import Synchronization
import Testing

@testable import MountCore

// Interactive, opt-in fixture. The app does not read or write the global
// pasteboard. Only this test process samples per-volume counters.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FINDER_DIRECTORY"] != nil))
func finderCopyTrial() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) } ?? []
  try #require(ports.count == fixtureProviders.count)
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_FINDER_DIRECTORY"]), isDirectory: true)
  let tag = String(UUID().uuidString.prefix(6))
  let fm = FileManager.default
  let marker = root.appendingPathComponent("events")
  let modes = env["MOUNTLY_FINDER_LAB"] == "network" ? ["Network"] : ["Local", "Edit", "Network"]
  var mounted = [(String, Bridge, URL)]()
  let start = ContinuousClock.now
  func record(_ value: String) throws {
    let line = "\(start.duration(to: .now)) \(value)\n"
    let output = try FileHandle(forWritingTo: marker)
    defer { try? output.close() }
    try output.seekToEnd()
    try output.write(contentsOf: Data(line.utf8))
    print(line, terminator: "")
    fflush(nil)
  }
  try Data().write(to: marker, options: .withoutOverwriting)
  do {
    for mode in modes {
      var p = Profile()
      p.name = "Probe-" + tag + "-" + mode
      p.kind = .s3
      p.port = ports[3]
      p.host = "127.0.0.1"
      p.user = "fixture"
      p.allowPlain = true
      p.bucket = "mountly-test"
      p.root = "probe/" + mode
      p.readOnly = mode != "Edit"
      p.localEdits = mode == "Edit"
      p.localDisk = mode != "Network"
      let cache = BlockCache(root: root.appendingPathComponent("cache-" + mode))
      cache.configure(bytes: 16 << 20)
      let storage = try Storage(Account(p, secret: "test-only"), cache: cache)
      let bridge: Bridge
      if mode == "Edit" {
        bridge = try await Bridge.editing(
          storage, base: root.appendingPathComponent("disks"),
          journals: root.appendingPathComponent("journal"))
      } else if mode == "Local" {
        bridge = try await Bridge.local(storage)
      } else {
        bridge = try Bridge(storage)
      }
      let point = try await Mount.attach(bridge)
      mounted.append((mode, bridge, point))
      try record("SOURCE " + point.appendingPathComponent(mode + ".bin").path)
    }
    try record("DESTINATIONS " + root.path + "/{Cold,Warm}")
    let deadline = ContinuousClock.now.advanced(by: .seconds(600))
    var last = [String: String]()
    var finished = Set<String>()
    var completeAt: ContinuousClock.Instant?
    while !fm.fileExists(atPath: root.appendingPathComponent("finish").path) {
      try Task.checkCancellation()
      for (mode, bridge, _) in mounted {
        let stats = await bridge.storage.statistics()
        let values =
          "requests \(stats.requests) bytes \(stats.bytes) hits \(stats.diskHits) memory \(stats.cachedBytes) peak \(stats.peakBytes) ssd \(stats.ssdBytes)"
        if last[mode] != values {
          try record(mode + " " + values)
          last[mode] = values
        }
        for batch in ["Cold", "Warm"] {
          let name = batch + "/" + mode + ".bin"
          guard !finished.contains(name) else { continue }
          let file = root.appendingPathComponent(name)
          if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == 4 << 20
          {
            try record("DESTINATION " + name)
            finished.insert(name)
          }
        }
      }
      if finished.count == modes.count * 2 {
        if let completeAt {
          if completeAt.duration(to: .now) >= .seconds(15) { break }
        } else {
          completeAt = .now
        }
      }
      if ContinuousClock.now >= deadline { break }
      try await Task.sleep(for: .milliseconds(150))
    }
    #expect(finished.count == modes.count * 2)
  } catch { Issue.record(error) }
  for (mode, bridge, point) in mounted.reversed() {
    do {
      if bridge.isLocal {
        try await Mount.ejectImage(point, owner: bridge)
        try await bridge.edits?.sealAfterEjection(point)
      } else {
        try await Mount.detach(point)
      }
      bridge.stop()
      rmdir(point.path)
      try record("EJECT " + mode)
    } catch { Issue.record(error) }
  }
}

/// Interactive opt-in fixture. Only observe the test volume and temporary
/// destinations. The process never sees the contents of the pasteboard.
private func watchFinder(
  _ storage: Storage, source: URL, root: URL, start: ContinuousClock.Instant
) async throws {
  let sourceFile = source.appendingPathComponent("sample.bin")
  let size = try #require(try sourceFile.resourceValues(forKeys: [.fileSizeKey]).fileSize)
  let directories = ["Cold", "Warm"]
  let fm = FileManager.default
  let targets = directories.map { root.appendingPathComponent($0 + "/sample.bin") }
  let end = start + .seconds(1200)
  var peakTemporary: Int64 = 0
  var peakTotal: Int64 = 0
  var lastStep = -1
  var lastDest = [-1, -1]
  var last = start - .seconds(5)
  var first = true
  print("FINDER source", sourceFile.path)
  print("FINDER destinations", root.path, "Cold, Warm")
  fflush(nil)
  repeat {
    try Task.checkCancellation()
    let now = ContinuousClock.now
    let stats = await storage.statistics()
    let step = Int(stats.bytes >> 30)
    var allocated: Int64 = 0
    var temporary: Int64 = 0
    var changed = false
    for i in targets.indices {
      let dir = targets[i].deletingLastPathComponent()
      let entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
      var bytes = 0
      for url in entries {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
        let disk = info.st_blocks * 512
        allocated += disk
        if url.lastPathComponent == "sample.bin" {
          bytes = Int(info.st_size)
        } else {
          temporary += disk
        }
      }
      if bytes != lastDest[i] {
        let previous = lastDest[i]
        changed = changed || previous <= 0 || bytes == size || bytes >> 30 != previous >> 30
        lastDest[i] = bytes
      }
    }
    peakTemporary = max(peakTemporary, temporary)
    peakTotal = max(peakTotal, allocated)
    if (first && stats.bytes > 0) || changed || step != lastStep || now - last >= .seconds(5) {
      if stats.bytes > 0 { first = false }
      print("NATIVE", start.duration(to: now), "bytes", stats.bytes, "requests", stats.requests,
            "cache", stats.cachedBytes, "ssd", stats.ssdBytes, "dest", lastDest, "allocated", allocated)
      fflush(nil)
      lastStep = step
      last = now
    }
    if fm.fileExists(atPath: root.appendingPathComponent("finish").path) {
      try #require(lastDest == [size, size])
      print("NATIVE max destination allocation", peakTotal, "temporary names", peakTemporary)
      return
    }
    try #require(now < end, "Timed out waiting for both Finder copies")
    try await Task.sleep(for: .milliseconds(100))
  } while true
}

private func probeFullDestination(source: URL, root: URL) throws {
  let folder = root.appendingPathComponent("Cold", isDirectory: true)
  let values = try folder.resourceValues(forKeys: [
    .volumeURLKey, .volumeTotalCapacityKey, .isSymbolicLinkKey,
  ])
  let capacity = try #require(values.volumeTotalCapacity)
  try #require(values.isSymbolicLink == false && values.volume?.path == folder.path)
  try #require(capacity > 0 && capacity <= 48 << 20)
  let destination = folder.appendingPathComponent("sample.bin")
  do {
    try FileManager.default.copyItem(at: source, to: destination)
    throw Failure("Copy unexpectedly succeeded on an undersized volume")
  } catch {
    let failure = error as NSError
    let causes = [failure, failure.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
    guard
      causes.contains(where: {
        ($0.domain == NSCocoaErrorDomain && $0.code == NSFileWriteOutOfSpaceError)
          || ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC))
      })
    else {
      throw error
    }
    print("PASS FileManager reported insufficient destination space", failure.code)
  }
  try #require(!FileManager.default.fileExists(atPath: destination.path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LARGE_ROOT"] != nil))
func largeCopyTrial() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_LARGE_ROOT"]), directoryHint: .isDirectory)
  var p = Profile()
  p.kind = .s3
  p.bucket = "large-copy"
  p.name = "Large-" + String(UUID().uuidString.prefix(8))
  p.host = "127.0.0.1"
  p.port = try #require(Int(env["MOUNTLY_LARGE_PORT"] ?? ""))
  p.user = "fixture"
  p.allowPlain = true
  p.readOnly = true
  p.localDisk = true
  p.hideLocalDisk = true
  let ahead = Int(env["MOUNTLY_LARGE_AHEAD"] ?? "512") ?? 512
  let storage = try Storage(
    Account(p, secret: "test-only"), blockKiB: ahead, cache: BlockCache(root: root))
  #if DEBUG || MOUNTLY_BENCH
    let requests = Mutex([[Int64]]())
    let clock = ContinuousClock.now
    if env["MOUNTLY_TRACE_DISK"] == "1" {
      storage.readActivity.observeRequests { interval in
        let elapsed = clock.duration(to: .now).components
        let us = elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000
        requests.withLock { values in
          if values.count < 4096 {
            values.append([us, interval.lowerBound, interval.upperBound])
          }
        }
      }
    }
  #endif
  let target = root.appendingPathComponent("sample.bin")
  let catalog = env["MOUNTLY_LARGE_CATALOG"] == "1"
  if catalog {
    do {
      let invalid = try await Bridge.local(storage)
      invalid.stop()
      Issue.record("Mounted an incomplete directory")
    } catch is Failure {
      #expect(await storage.statistics().bytes == 0)
      print("PASS truncated continuation rejected before mount")
    }
  }
  let start = ContinuousClock.now
  let native = env["MOUNTLY_LARGE_MODE"] == "finder"
  let failureTrial = env["MOUNTLY_LARGE_MODE"] == "negative"
  if env["MOUNTLY_LARGE_MODE"] == "burst" {
    #if DEBUG || MOUNTLY_BENCH
      let parallel = Int(env["MOUNTLY_LARGE_VOLUMES"] ?? "1") ?? 0
      try #require((1...24).contains(parallel))
      let pressure = env["MOUNTLY_LARGE_PRESSURE"] ?? "normal"
      if pressure != "normal" {
        _ = Storage.benchmarkPressure(pressure)
      }
      defer { if pressure != "normal" { _ = Storage.benchmarkPressure("normal") } }
      var bridges = [Bridge]()
      defer { for bridge in bridges { bridge.stop() } }
      var jobs = [[String: Any]]()
      for index in 0..<parallel {
        let client: Storage
        if index == 0 {
          client = storage
        } else {
          var copy = p
          copy.id = UUID()
          client = try Storage(
            Account(copy, secret: "test-only"), blockKiB: ahead, cache: BlockCache(root: root))
        }
        let bridge = try await Bridge.local(client)
        bridges.append(bridge)
        let span = try #require(bridge.image?.singleFileExtent)
        // The mounted catalog must still serve exact S3 keys and validators
        // when all cached listings have been evicted.
        client.refresh()
        let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
        jobs.append([
          "path": url.path, "port": try #require(url.port),
          "offset": span.lowerBound, "length": span.count,
        ])
      }
      let receipt = root.appendingPathComponent("burst.json")
      try JSONSerialization.data(withJSONObject: jobs).write(to: receipt, options: .atomic)
      let deadline = ContinuousClock.now + .seconds(300)
      while !FileManager.default.fileExists(atPath: root.appendingPathComponent("finish").path) {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(100))
      }
      var content: Int64 = 0
      for bridge in bridges {
        let measured = await bridge.storage.statistics()
        content += measured.bytes
        #expect(measured.volumeBytes <= measured.volumeLimit)
      }
      if env["MOUNTLY_LARGE_FAULTS"] == "1" {
        let last = try #require(storage.readActivity.interruption)
        #expect(last.filename == "sample.bin" && last.cause == .unverified)
        print("PASS wrong extent visible as unverified read after successful retry")
      }
      let usage = storage.imageTransfers.usage
      #expect(usage.active == 0 && usage.waiting == 0)
      #expect(usage.peak <= usage.limit)
      print("BURST volumes", parallel, "transfer", content, "pressure", pressure,
            "peak active", usage.peak, "limit", usage.limit)
    #else
      throw Failure("Test-only burst mode")
    #endif
  } else if native || failureTrial || env["MOUNTLY_LARGE_MODE"] == "disk" {
    let bridge = try await Bridge.local(storage)
    let point = try await Mount.attach(bridge, base: root)
    do {
      let attached = ContinuousClock.now
      #expect(await storage.statistics().bytes == 0)
      if catalog {
        let expected = Set((0..<512).map { String(format: "%03d.txt", $0) })
        for part in 0..<24 {
          let directory = point.appendingPathComponent(String(format: "part-%02d", part))
          let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
          try #require(names.count == 512 && Set(names) == expected)
        }
      }
      if failureTrial {
        try #require(root.lastPathComponent.hasPrefix("mountly-finder-"))
        if env["MOUNTLY_LARGE_FAILURE"] == "probe-full" {
          try probeFullDestination(source: point.appendingPathComponent("sample.bin"), root: root)
        }
        let receipt = root.appendingPathComponent("source")
        try Data(point.path.utf8).write(to: receipt, options: .atomic)
        let deadline = ContinuousClock.now + .seconds(600)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("finish").path) {
          try #require(ContinuousClock.now < deadline)
          try await Task.sleep(for: .milliseconds(200))
        }
        let sample = point.appendingPathComponent("sample.bin")
        let info = try sample.resourceValues(forKeys: [
          .volumeIsReadOnlyKey, .isRegularFileKey, .fileSizeKey,
        ])
        try #require(info.volumeIsReadOnly == true && info.isRegularFile == true)
        try #require(
          Int(env["MOUNTLY_LARGE_LENGTH"] ?? "") == info.fileSize && info.fileSize != nil)
        print("PASS original still present on read-only image", info.fileSize ?? -1)
        if env["MOUNTLY_LARGE_FAILURE"] == "changed" {
          let issue = try #require(storage.readActivity.interruption)
          #expect(issue.filename == "sample.bin" && issue.cause == .changed)
          print("PASS mounted read reported changed version")
        } else {
          #expect(storage.readActivity.interruption == nil)
          print("PASS no spurious source read alert")
        }
        let state = await storage.statistics()
        print("FINDER trial", state.bytes, "bytes", state.requests, "requests",
              state.cachedBytes, "cached")
      } else if native {
        try await watchFinder(storage, source: point, root: root, start: start)
      } else {
        let listed = ContinuousClock.now
        let sample = point.appendingPathComponent("sample.bin")
        let file = try FileHandle(forReadingFrom: sample)
        try file.close()
        let opened = ContinuousClock.now
        try FileManager.default.copyItem(at: sample, to: target)
        print("Mount", start.duration(to: attached), "list", attached.duration(to: listed),
              "open", listed.duration(to: opened), "copy", opened.duration(to: .now))
      }
    } catch {
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      rmdir(point.path)
      throw error
    }
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
  } else {
    try await storage.download(
      "sample.bin", to: target, control: DownloadControl(), verifiedCopy: true
    ) { _, _ in }
  }
  #if DEBUG || MOUNTLY_BENCH
    if env["MOUNTLY_TRACE_DISK"] == "1" {
      let trace = requests.withLock { $0 }
      try JSONEncoder().encode(trace).write(
        to: root.appendingPathComponent("ranges.json"), options: .withoutOverwriting)
    }
  #endif
  var usage = rusage()
  try #require(getrusage(RUSAGE_SELF, &usage) == 0)
  let stats = await storage.statistics()
  print("Large trial", start.duration(to: .now), "content", stats.bytes,
        "peak cache", stats.peakBytes, "process max RSS", usage.ru_maxrss)
}
