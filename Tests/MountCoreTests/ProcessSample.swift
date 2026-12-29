import Foundation

@testable import MountCore

struct ProcessSample {
  let cpu: Int64
  let peak: Int64
  let memory: UInt64

  init() throws {
    var info = rusage_info_v4()
    var usage = rusage()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
      }
    }
    guard result == 0, getrusage(RUSAGE_SELF, &usage) == 0 else {
      throw Failure("Process resource sampling failed")
    }
    cpu =
      Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
      + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    peak = Int64(usage.ru_maxrss)
    memory = info.ri_phys_footprint
  }
}
