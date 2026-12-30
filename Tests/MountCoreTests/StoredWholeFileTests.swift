import Foundation
import Synchronization
import Testing

@testable import MountCore

extension EjectedDisk {
  fileprivate func whole(
    _ item: StoredOriginals.Item, from catalog: StoredOriginals,
    progress: @escaping @Sendable (StoredOriginals.FileProgress) -> Void = { _ in }
  ) async throws {
    let parent = try await LocalCopyFolder.inspect(output)
    try await catalog.recoverWholeFile(item, to: destination, in: parent, progress: progress)
  }

  func unconfirmed(
    from catalog: StoredOriginals
  ) async throws -> StoredOriginals.Item {
    let selection = try await catalog.page(matching: "Café").selection
    let report = try await catalog.audit(selection)
    #expect(report.verified.count == 0 && report.unconfirmed.count == 1)
    let page = try catalog.page(of: report.unconfirmed, offset: 0)
    let failed = try #require(page.items.first)
    #expect(failed.canTryWholeFile)
    return failed
  }
}

private enum TableFault: CaseIterable, Sendable { case missing, shortened, changed, symlink }

@Test(arguments: TableFault.allCases)
private func storedWholeFileWithoutWorkingTable(_ fault: TableFault) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let listing = try await disk.catalog()
  let normal = try await disk.first(listing)
  #expect(!normal.canTryWholeFile && !normal.canRecreateTable)
  let table = disk.original.appendingPathExtension("blocks")
  let bytes = try Data(contentsOf: table)
  let other = disk.root.appending(path: "Other")
  try bytes.write(to: other)
  switch fault {
  case .missing:
    try FileManager.default.removeItem(at: table)
  case .shortened:
    try bytes.dropLast().write(to: table)
  case .changed:
    var altered = bytes
    altered[bytes.count - 1] ^= 0x40
    try altered.write(to: table)
  case .symlink:
    try FileManager.default.removeItem(at: table)
    try FileManager.default.createSymbolicLink(at: table, withDestinationURL: other)
  }
  let failed = try await disk.unconfirmed(from: listing)
  #expect(failed.canRecreateTable == (fault == .missing))
  if fault != .missing {
    await #expect(throws: Failure.self) { try await listing.recreateMissingTable(failed) }
  }
  await #expect(throws: Failure.self) { try await disk.save(failed, from: listing) }
  await #expect(throws: Failure.self) { try await disk.whole(normal, from: listing) }
  #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  let stages = Mutex([StoredOriginals.FileProgress]())
  try await disk.whole(failed, from: listing) { step in stages.withLock { $0.append(step) } }
  let samples = stages.withLock { $0 }
  #expect(samples.first == .checkingOriginal(0))
  #expect(samples.contains(.checkingOriginal(1)))
  #expect(samples.contains(.copying(1)))
  #expect(samples.contains(.checkingCopy(0)))
  #expect(try Data(contentsOf: disk.destination) == disk.data)
  #expect(try Data(contentsOf: other) == bytes)
  #expect(try Data(contentsOf: disk.original) == disk.data)
  let again = try await disk.catalog()
  _ = try await disk.unconfirmed(from: again)
  await #expect(throws: Failure.self) { try await disk.whole(failed, from: listing) }
  #expect(try Data(contentsOf: disk.destination) == disk.data)
}

private enum WholeFileFault: CaseIterable, Sendable {
  case payload, missingMarker, differentName, replaced
}

@Test(arguments: WholeFileFault.allCases)
private func storedWholeFileRequiresTheSealAndOriginalIdentity(_ fault: WholeFileFault) async throws
{
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let table = disk.original.appendingPathExtension("blocks")
  try FileManager.default.removeItem(at: table)
  switch fault {
  case .payload:
    let f = try FileHandle(forWritingTo: disk.original)
    try f.seek(toOffset: UInt64(disk.data.count - 1))
    try f.write(contentsOf: Data([99]))
    try f.close()
  case .missingMarker:
    try FileManager.default.removeItem(at: disk.original)
    try disk.data.write(to: disk.original)
  case .differentName:
    try disk.install(disk.data, at: "Another")
    try FileManager.default.removeItem(at: disk.original)
    try FileManager.default.moveItem(
      at: EditSession.savedFile(disk.archive, "Another"), to: disk.original)
  case .replaced: break
  }
  let listing = try await disk.catalog()
  let candidate = try await disk.unconfirmed(from: listing)
  if fault == .replaced {
    try FileManager.default.removeItem(at: disk.original)
    try disk.install(disk.data)
  }
  let contents = try CheckedDirectory(disk.archive).verified().sorted()
  await #expect(throws: Failure.self) { try await listing.recreateMissingTable(candidate) }
  #expect(try CheckedDirectory(disk.archive).verified().sorted() == contents)
  let touched = Mutex(false)
  await #expect(throws: Failure.self) {
    try await disk.whole(candidate, from: listing) { update in
      if case .copying = update { touched.withLock { $0 = true } }
    }
  }
  #expect(!touched.withLock { $0 })
  #expect(try CheckedDirectory(disk.output).verified().isEmpty)
}

@Test private func storedWholeFileHonorsCancellationAtEveryPhase() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let listing = try await disk.catalog()
  try FileManager.default.removeItem(at: disk.original.appendingPathExtension("blocks"))
  let candidate = try await disk.unconfirmed(from: listing)
  let other = try await disk.catalog()
  await #expect(throws: Failure.self) { try await disk.whole(candidate, from: other) }
  for phase in [StoredOriginals.FileProgress.checkingOriginal(0), .copying(0), .checkingCopy(0)] {
    let task = Task {
      try await disk.whole(candidate, from: listing) { step in
        if step == phase { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  }
  #expect(try Data(contentsOf: disk.original) == disk.data)
}

#if DEBUG
  @Test private func storedWholeFileRejectsSwapBetweenVerificationAndCopy() async throws {
    let disk = try EjectedDisk()
    defer { disk.cleanup() }
    try FileManager.default.removeItem(at: disk.original.appendingPathExtension("blocks"))
    let listing = try await disk.catalog()
    let candidate = try await disk.unconfirmed(from: listing)
    let changed = Data(repeating: 21, count: disk.data.count)
    await ExportFile.$intercept.withValue({ stage, _ in
      if stage == .creating {
        try FileManager.default.removeItem(at: disk.original)
        try disk.install(changed)
      }
    }) {
      await #expect(throws: Failure.self) { try await disk.whole(candidate, from: listing) }
    }
    #expect(try Data(contentsOf: disk.original) == changed)
    #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  }
#endif
