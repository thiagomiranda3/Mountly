import Foundation
import Testing

@testable import MountCore

@Test func pendingTotalAgreesWithRecoveryAndIncludesUnrecognizedItems() throws {
  let fm = FileManager.default
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  let id = UUID()
  #expect(try Journal.displayCount(id, base: base) == 0)
  try Journal.prepareDirectory(for: id, base: base)
  let folder = base.appendingPathComponent(id.uuidString)
  let finder = folder.appendingPathComponent(".DS_Store")
  try Data().write(to: finder, options: .withoutOverwriting)
  #expect(try Journal.displayCount(id, base: base) == 0)
  for name in [".hidden", "Dossier", "foto 👋", "Cafe\u{301}"] {
    try fm.createDirectory(
      at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
  }
  try Data("pending".utf8).write(to: folder.appendingPathComponent("legacy"))
  #expect(try Journal.displayCount(id, base: base) == 5)
  try fm.removeItem(at: finder)
  try fm.createSymbolicLink(at: finder, withDestinationURL: folder.appendingPathComponent("legacy"))
  #expect(try Journal.displayCount(id, base: base) == 6)
  #expect(try Journal.displayCount(id, base: base) == Journal.pending(id, base: base).count)
  let moved = base.appendingPathComponent("preserved")
  try fm.moveItem(at: folder, to: moved)
  try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
  #expect(throws: Failure.self) { try Journal.displayCount(id, base: base) }
  #expect(try fm.contentsOfDirectory(atPath: moved.path).count == 6)
}

@Test func pendingTotalRejectsAMidScanChange() throws {
  let fm = FileManager.default
  let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: folder) }
  try Data().write(to: folder.appendingPathComponent("original"))
  var initial = stat()
  try #require(lstat(folder.path, &initial) == 0)
  #expect(throws: Failure.self) {
    try CheckedDirectory.count(folder, initial: initial) { name in
      if name == "original" {
        #expect(mkdir(folder.appendingPathComponent("arrived").path, 0o700) == 0)
      }
      return true
    }
  }
}

@MainActor private final class PendingScanProbe {
  let active = UUID(), removed = UUID(), other = UUID()
  var reads: [Set<UUID>] = []
  var updates: [[PendingCounts.Total]] = []
  weak var scanner: PendingCounts?

  func inspect(_ ids: Set<UUID>) async -> [PendingCounts.Total] {
    reads.append(ids)
    if reads.count == 1 {
      // This dispatch is allowed to run while the first result is pending.
      await Task { @MainActor in
        for _ in 0..<64 { scanner?.request([active]) }
        scanner?.retain([active, other])
      }.value
      return [.init(active, 1), .init(removed, 99), .init(other, 3)]
    }
    return [.init(active, nil)]
  }
}

@MainActor @Test func coalescedPendingCountsDiscardObsoleteResults() async {
  let probe = PendingScanProbe()
  let scan = PendingCounts(load: { await probe.inspect($0) }, update: { probe.updates.append($0) })
  probe.scanner = scan
  let initial: Set<UUID> = [probe.active, probe.removed, probe.other]
  for _ in 0..<64 { scan.request(initial) }
  #expect(scan.isLoading(probe.active))
  await scan.wait()
  #expect(probe.reads == [initial, [probe.active]])
  #expect(probe.updates == [[.init(probe.other, 3)], [.init(probe.active, nil)]])
  #expect(!initial.contains(where: scan.isLoading))
  scan.request([probe.removed])
  scan.retain([probe.active, probe.other])
  await scan.wait()
  #expect(probe.reads.count == 2)
  #expect(probe.updates.count == 2)
}
