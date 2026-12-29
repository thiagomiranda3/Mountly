import CryptoKit
import Foundation
import Testing

@testable import MountCore

private func usage() throws -> (cpu: Int, peak: Int) {
  var sample = rusage()
  try #require(getrusage(RUSAGE_SELF, &sample) == 0)
  let cpu =
    (sample.ru_utime.tv_sec + sample.ru_stime.tv_sec) * 1_000_000
    + Int(sample.ru_utime.tv_usec + sample.ru_stime.tv_usec)
  return (cpu, Int(sample.ru_maxrss))
}

/// Measure just the synchronized copy writer. No network or UI in the sample.
/// One bounded input buffer, independent of the selected transfer size.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PARTIAL_MIB"] != nil))
func checkpointWriterResources() throws {
  let env = ProcessInfo.processInfo.environment
  let mib = try #require(env["MOUNTLY_PARTIAL_MIB"].flatMap(Int.init))
  try #require((1...1024).contains(mib))
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  var p = Profile()
  p.name = "Partial speed"
  p.kind = .s3
  p.bucket = "test"
  let count = mib << 20
  let entry = Entry(name: "remote", size: Int64(count), etag: "\"source\"")
  for kib in [16, 128, 1024] {
    let destination = root.appendingPathComponent("copy-\(kib)")
    let bytes = Data(repeating: 91, count: kib << 10)
    let before = try usage()
    let start = ContinuousClock.now
    do {
      let item = try CopyCheckpoint(
        profile: p, path: entry.name, entry: entry, destination: destination)
      for _ in 0..<(count / bytes.count) { try item.append(bytes) }
      try item.save()
      let duration = start.duration(to: .now).components
      let after = try usage()
      let us = duration.seconds * 1_000_000 + duration.attoseconds / 1_000_000_000_000
      print(
        "CHECKPOINT_LOAD mib \(mib) kib \(kib) us \(us) cpu_us \(after.cpu - before.cpu) peak_bytes \(after.peak) peak_delta \(after.peak-before.peak)"
      )
      #expect(item.offset == count)
      #expect(try fileDigest(item.temp) == Data(item.hash.finalize()))
    }
    let restored = try CopyCheckpoint(
      profile: p, path: entry.name, entry: entry, destination: destination)
    #expect(restored.offset == count)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    restored.clean()
    #expect(!FileManager.default.fileExists(atPath: restored.temp.path))
  }
}
