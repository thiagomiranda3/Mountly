// Read kernel counters for a running Mountly without contacting the app,
// opening its menu, inspecting files or installing anything into the process.
import AppKit
import Darwin

private func fail(_ reason: String) -> Never {
  FileHandle.standardError.write(Data((reason + "\n").utf8))
  exit(1)
}

private struct Sample {
  let tick = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
  let usage: rusage_info_v4

  init(_ pid: pid_t) {
    var value = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &value) { ptr in
      ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
      }
    }
    guard status == 0 else { fail("Mountly stopped or the counters are unavailable") }
    usage = value
  }

  func report(from first: Sample, timebase: Double) {
    let old = first.usage
    guard usage.ri_proc_start_abstime == old.ri_proc_start_abstime else {
      fail("Process changed during the sample")
    }
    let seconds = Double(tick - first.tick) / 1e9
    let cpu =
      Double(
        (usage.ri_user_time - old.ri_user_time)
          + (usage.ri_system_time - old.ri_system_time)) * timebase / 1e9
    let percent = seconds > 0 ? cpu * 100 / seconds : 0
    func decimal(_ number: Double) -> String {
      String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), number)
    }
    func mib(_ bytes: UInt64) -> String { decimal(Double(bytes) / 1_048_576) }
    print(
      decimal(seconds), decimal(cpu), decimal(percent),
      mib(usage.ri_phys_footprint), mib(usage.ri_resident_size),
      mib(usage.ri_lifetime_max_phys_footprint),
      usage.ri_interrupt_wkups - old.ri_interrupt_wkups,
      usage.ri_pkg_idle_wkups - old.ri_pkg_idle_wkups,
      usage.ri_diskio_bytesread - old.ri_diskio_bytesread,
      usage.ri_diskio_byteswritten - old.ri_diskio_byteswritten,
      usage.ri_logical_writes - old.ri_logical_writes, usage.ri_pageins - old.ri_pageins)
    fflush(nil)
  }
}

let args = CommandLine.arguments
guard (2...3).contains(args.count), let duration = Int(args[1]),
  let interval = Int(args.count == 3 ? args[2] : args[1]),
  (1...86400).contains(duration), interval > 0, duration.isMultiple(of: interval)
else { fail("Usage: swift scripts/observe_app.swift seconds [interval dividing seconds]") }
let apps = NSRunningApplication.runningApplications(
  withBundleIdentifier: "io.github.thiagomiranda3.Mountly")
guard apps.count == 1, let app = apps.first, !app.isTerminated else {
  fail("Expected exactly one running Mountly")
}
var timebase = mach_timebase_info_data_t()
guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else {
  fail("Clock conversion unavailable")
}
let factor = Double(timebase.numer) / Double(timebase.denom)
print(
  "s cpu_s cpu_pct phys_MiB rss_MiB lifetime_peak_MiB irq pkg read_B written_B logical_B pageins")
private let first = Sample(app.processIdentifier)
first.report(from: first, timebase: factor)
for _ in 0..<(duration / interval) {
  Thread.sleep(forTimeInterval: Double(interval))
  Sample(app.processIdentifier).report(from: first, timebase: factor)
}
