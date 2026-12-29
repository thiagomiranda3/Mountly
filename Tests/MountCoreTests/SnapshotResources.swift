import Foundation
import Synchronization
import Testing

@testable import MountCore

private struct Sample {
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
      throw Failure("Snapshot resource sampling failed")
    }
    cpu =
      Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
      + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    peak = Int64(usage.ru_maxrss)
    memory = info.ri_phys_footprint
  }
}

private struct HeldFile {
  let fd: Int32
  let device: dev_t
  let inode: ino_t
  init(_ fd: Int32) throws {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_nlink == 0 else { throw Failure("Expected unlinked file") }
    self.fd = fd
    device = info.st_dev
    inode = info.st_ino
  }
  var released: Bool {
    var info = stat()
    if fstat(fd, &info) < 0 { return errno == EBADF }
    return info.st_ino != inode || info.st_dev != device
  }
}

private func attribute(_ kind: Int32, fd: Int32) -> UInt64? {
  var request = attrlist()
  request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
  request.forkattr = UInt32(kind)
  // Darwin returns a packed length field followed by the 64-bit attribute.
  var buffer = [UInt8](repeating: 0, count: 12)
  return buffer.withUnsafeMutableBytes { bytes in
    guard
      fgetattrlist(fd, &request, bytes.baseAddress!, bytes.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        == 0,
      bytes.loadUnaligned(as: UInt32.self) == bytes.count
    else { return nil }
    return bytes.loadUnaligned(fromByteOffset: 4, as: UInt64.self)
  }
}

private func microseconds(_ elapsed: Duration) -> Int64 {
  elapsed.components.seconds * 1_000_000 + elapsed.components.attoseconds / 1_000_000_000_000
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SNAPSHOT_MIB"] != nil))
func snapshotResources() async throws {
  let env = ProcessInfo.processInfo.environment
  let mib = try #require(env["MOUNTLY_SNAPSHOT_MIB"].flatMap(Int.init))
  try #require((1...1024).contains(mib))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let room = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
  try #require((room.volumeAvailableCapacity ?? 0) > (mib * 6 + 1024) << 20)
  let source = root.appendingPathComponent("source")
  try Data().write(to: source, options: .withoutOverwriting)
  let writer = try FileHandle(forWritingTo: source)
  for i in 0..<mib {
    try writer.write(contentsOf: Data(repeating: UInt8(truncatingIfNeeded: i), count: 1 << 20))
  }
  try writer.synchronize()
  try writer.close()
  let input = try FileHandle(forReadingFrom: source)
  defer { try? input.close() }
  let start = ContinuousClock.now
  let digest = try fileDigest(source)
  print("STAGE base mib=\(mib) digest_us=\(microseconds(start.duration(to:.now)))")
  for n in [1, 4] {
    for clone in [true, false] {
      let calls = Mutex(0)
      let before = try Sample()
      let started = ContinuousClock.now
      var jobs = try await withThrowingTaskGroup(of: UploadSnapshot.self) { group in
        for _ in 0..<n {
          group.addTask {
            let reporter = UploadReporter { _ in calls.withLock { $0 += 1 } }
            return try UploadSnapshot(
              source, directory: root, allowClone: clone, progress: reporter)
          }
        }
        var live = [UploadSnapshot]()
        for try await snapshot in group { live.append(snapshot) }
        return live
      }
      let wall = microseconds(started.duration(to: .now))
      let events = calls.withLock { $0 }
      #expect(events <= n * Int(wall / 250_000))
      let after = try Sample()
      #expect(jobs.count == n)
      #expect(jobs.allSatisfy { $0.size == Int64(mib) << 20 && $0.digest == digest })
      let saved = try jobs.map { try HeldFile($0.descriptor) }
      let id = attribute(ATTR_CMNEXT_CLONEID, fd: input.fileDescriptor)
      let matched = jobs.filter {
        (id ?? 0) != 0 && attribute(ATTR_CMNEXT_CLONEID, fd: $0.descriptor) == id
      }.count
      let sizes = jobs.compactMap { attribute(ATTR_CMNEXT_PRIVATESIZE, fd: $0.descriptor) }
      let space = sizes.count == n ? String(sizes.reduce(0, +)) : "unavailable"
      let clones = jobs.filter(\.cloned).count
      jobs.removeAll()
      #expect(saved.allSatisfy { $0.released })
      #expect(try fm.contentsOfDirectory(atPath: root.path) == ["source"])
      if !clone { #expect(clones == 0) }
      if id != nil && matched > 0 { #expect(matched == clones) }
      print(
        "STAGE files=\(n) cloned=\(clones) shared=\(matched) private=\(space) wall_us=\(wall) callbacks=\(events) cpu_us=\(after.cpu-before.cpu) footprint=\(before.memory)...\(after.memory) rss_peak=\(before.peak)...\(after.peak) closed=\(saved.filter(\.released).count)"
      )
    }
  }
  #expect(try fileDigest(source) == digest)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SNAPSHOT_MIB"] != nil))
func uploadReporterCost() throws {
  let events = Mutex(0)
  let stream = UploadReporter { _ in events.withLock { $0 += 1 } }.step(.receiving)
  let before = try Sample()
  let start = ContinuousClock.now
  for i: Int64 in 1...1_000_000 { stream.update(i << 17, of: nil) }
  let elapsed = microseconds(start.duration(to: .now))
  let after = try Sample()
  let count = events.withLock { $0 }
  print(
    "REPORT ticks=1000000 cpu_us=\(after.cpu-before.cpu) elapsed_us=\(elapsed) callbacks=\(count)")
  #expect(count <= Int(elapsed / 250000) + 1)
}
