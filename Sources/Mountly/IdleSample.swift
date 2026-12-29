#if DEBUG || MOUNTLY_BENCH
  import Darwin
  import MountCore
  import Foundation

  /// Two snapshots only. Polling the process during sleep would bias the result.
  struct IdleSample {
    let instant = ContinuousClock.now
    let tick = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    let microseconds: Int64
    let footprint, rss, interrupts, idleWakeups: UInt64
    let diskRead, diskWrite, logicalWrites, peak: UInt64
    let connected, cached: Int
    let requests: Int
    let bytes: Int64

    @MainActor init(_ model: Manager) async throws {
      var requests = 0
      var bytes: Int64 = 0
      var connected = 0, cached = 0
      for bridge in model.bridges.values {
        let value = await bridge.storage.statistics()
        requests += value.requests
        bytes += value.bytes
        if value.connected { connected += 1 }
        cached += value.volumeBytes
      }
      self.connected = connected
      self.cached = cached
      self.requests = requests
      self.bytes = bytes
      var info = rusage_info_v4()
      var usage = rusage()
      let result = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
          proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
      }
      guard result == 0, getrusage(RUSAGE_SELF, &usage) == 0 else {
        throw Failure("Sampling failed")
      }
      microseconds =
        Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
        + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
      footprint = info.ri_phys_footprint
      rss = info.ri_resident_size
      interrupts = info.ri_interrupt_wkups
      idleWakeups = info.ri_pkg_idle_wkups
      diskRead = info.ri_diskio_bytesread
      diskWrite = info.ri_diskio_byteswritten
      logicalWrites = info.ri_logical_writes
      peak = info.ri_lifetime_max_phys_footprint
    }

    func report(since start: IdleSample) {
      let elapsed = (instant - start.instant).components
      let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
      let cpu = Double(microseconds - start.microseconds) / 10_000 / seconds
      print(
        "IDLE", seconds, "s, CPU %", cpu, "footprint", start.footprint, footprint,
        "RSS", start.rss, rss, "interrupt wakeups", interrupts &- start.interrupts,
        "package idle wakeups", idleWakeups &- start.idleWakeups,
        "io", diskRead - start.diskRead, diskWrite - start.diskWrite,
        logicalWrites - start.logicalWrites,
        "connected", start.connected, connected, "cache", start.cached, cached,
        "peak", peak, "window", start.tick, tick,
        "remote requests", requests - start.requests, "remote bytes", bytes - start.bytes)
    }

    // Read through the mounted file in a separate process. Its buffers and
    // CPU time must not inflate the app's own footprint or process time.
    @concurrent static func readFixture(at file: URL, digest: String) async throws {
      guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else {
        throw Failure("Invalid benchmark digest")
      }
      let process = Process()
      let output = Pipe()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
      process.arguments = ["-a", "256", file.path]
      process.standardOutput = output
      let status = try await withCheckedThrowingContinuation {
        (done: CheckedContinuation<Int32, Error>) in
        process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
        do { try process.run() } catch { done.resume(throwing: error) }
      }
      guard status == 0, let result = try output.fileHandleForReading.readToEnd(),
        String(decoding: result, as: UTF8.self).hasPrefix(digest + " ")
      else { throw Failure("Mounted copy did not match the fixture") }
    }
  }
#endif
