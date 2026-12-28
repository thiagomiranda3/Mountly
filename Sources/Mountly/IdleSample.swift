#if DEBUG || MOUNTLY_BENCH
  import Darwin
  import MountCore
  import Foundation

  /// Two snapshots only. Polling the process during sleep would bias the result.
  struct IdleSample {
    let instant = ContinuousClock.now
    let microseconds: Int64
    let footprint, rss, interrupts, idleWakeups: UInt64
    let requests: Int
    let bytes: Int64

    @MainActor init(_ model: Manager) async throws {
      var requests = 0
      var bytes: Int64 = 0
      for bridge in model.bridges.values {
        let value = await bridge.storage.statistics()
        requests += value.requests
        bytes += value.bytes
      }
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
    }

    func report(since start: IdleSample) {
      let elapsed = (instant - start.instant).components
      let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
      let cpu = Double(microseconds - start.microseconds) / 10_000 / seconds
      print(
        "IDLE", seconds, "s, CPU %", cpu, "footprint", start.footprint, footprint,
        "RSS", start.rss, rss, "interrupt wakeups", interrupts &- start.interrupts,
        "package idle wakeups", idleWakeups &- start.idleWakeups,
        "remote requests", requests - start.requests, "remote bytes", bytes - start.bytes)
    }
  }
#endif
