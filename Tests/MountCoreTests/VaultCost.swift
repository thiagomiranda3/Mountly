import Foundation
import Testing

@testable import MountCore

/// See scripts/vault_cost.py. Only the disposable encrypted folder is
/// served over WebDAV. Every read here goes through Mountly's cloud client.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VAULT_COST"] != nil))
func vaultCostFixture() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_VAULT_COST"]), isDirectory: true)
  let binary = URL(fileURLWithPath: try #require(env["MOUNTLY_RCLONE"]))
  let config = root.appendingPathComponent("configs", isDirectory: true)
  let password = try String(contentsOf: root.appendingPathComponent("secret"), encoding: .utf8)
  let file = root.appendingPathComponent("original")
  let target = root.appendingPathComponent("dav/sealed", isDirectory: true)
  let recovered = root.appendingPathComponent("restored")
  let start = try ProcessSample()
  let source = try await LocalVault.select(file)
  let parent = try await LocalCopyFolder.inspect(target.deletingLastPathComponent())

  func report(_ step: String, since began: ContinuousClock.Instant) throws {
    let now = try ProcessSample()
    var usage = rusage()
    guard getrusage(RUSAGE_CHILDREN, &usage) == 0 else { throw Failure("Child usage unavailable") }
    let d = began.duration(to: .now).components
    let us = d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000
    print(
      "VAULT", step, "bytes", source.bytes, "elapsed_us", us, "cpu_us_total", now.cpu - start.cpu,
      "phys_delta", Int64(now.memory) - Int64(start.memory), "maxrss", now.peak,
      "child_maxrss", usage.ru_maxrss)
  }
  let create = ContinuousClock.now
  do {
    let writer = try LocalVault(password: password, binary: binary, base: config)
    try writer.seal(source, to: target, in: parent) { _ in }
  }
  try report("seal", since: create)
  let restore = ContinuousClock.now
  do {
    let reader = try LocalVault(password: password, binary: binary, base: config)
    let selected = try await LocalCopyFolder.inspect(target)
    let opened = try reader.inspect(target, in: selected)
    let folder = try await LocalCopyFolder.inspect(root)
    try await opened.restore(to: recovered, in: folder) { _ in }
  }
  try report("restore", since: restore)
  try #require(try fileDigest(recovered) == fileDigest(file))
  try #require(try FileManager.default.contentsOfDirectory(atPath: config.path).isEmpty)

  var p = Profile()
  p.name = "Cost"
  p.host = "reader"
  p.kind = .crypt
  let client = try Rclone(
    profile: p, binary: binary, config: root.appendingPathComponent("reader.conf"))
  try client.verify()
  let original = try FileHandle(forReadingFrom: file)
  defer { try? original.close() }
  let count = 8193
  for offset in [0, 65531, source.bytes / 2, source.bytes - Int64(count)] {
    try original.seek(toOffset: UInt64(offset))
    let expected = try original.read(upToCount: count)
    let began = ContinuousClock.now
    let actual = try client.read(source.name, at: offset, count: count)
    try report("read_\(offset)", since: began)
    try #require(actual.count == count && actual == expected)
  }
  print("PASS verified the full restored copy and four independent ranges")
}
