import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func storedRebuildRestoresRandomReadsAndNormalExport() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let catalog = try await disk.catalog()
  let normal = try await disk.first(catalog)
  let table = disk.original.appendingPathExtension("blocks")
  let bytes = try Data(contentsOf: table)
  let stamp = try CopyStamp(at: disk.original.path)
  let index = try CopyStamp(at: disk.index.path)
  try FileManager.default.removeItem(at: table)
  let candidate = try await disk.unconfirmed(from: catalog)
  try #require(candidate.canRecreateTable)
  let second = try await disk.catalog()
  await #expect(throws: Failure.self) { try await second.recreateMissingTable(candidate) }
  await #expect(throws: Failure.self) { try await catalog.recreateMissingTable(normal) }
  #expect(!FileManager.default.fileExists(atPath: table.path))
  let samples = Mutex([Double]())
  try await catalog.recreateMissingTable(candidate) { n in samples.withLock { $0.append(n) } }
  let seen = samples.withLock { $0 }
  #expect(seen.first == 0 && seen.last == 1 && seen.sorted() == seen)
  #expect(try CopyStamp(at: disk.original.path) == stamp)
  #expect(try CopyStamp(at: disk.index.path) == index)
  #expect(try Data(contentsOf: table) == bytes)
  let completed = try CopyStamp(at: table.path)
  await #expect(throws: Failure.self) { try await catalog.recreateMissingTable(candidate) }
  #expect(try CopyStamp(at: table.path) == completed)
  let selection = try await catalog.page(matching: "Café").selection
  let checked = try await catalog.audit(selection)
  #expect(checked.verified.count == 1 && checked.unconfirmed.count == 0)
  let part = try EditSession.original(
    in: disk.archive, path: disk.path, size: Int64(disk.data.count),
    offset: OriginalIntegrity.blockSize - 5, count: 13, sealed: true)
  #expect(part == Data(repeating: 97, count: 13))
  try await disk.save(normal, from: catalog)
  #expect(try Data(contentsOf: disk.destination) == disk.data)
}

private enum Race: CaseIterable, Sendable { case table, original, folder, lock, index }

@Test(arguments: Race.allCases)
private func storedRebuildRejectsLateChanges(_ race: Race) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let table = disk.original.appendingPathExtension("blocks")
  let held = disk.root.appending(path: "Held")
  try FileManager.default.removeItem(at: table)
  let catalog = try await disk.catalog()
  let item = try await disk.unconfirmed(from: catalog)
  let winner = Data(repeating: 99, count: 96)
  let changed = Mutex(false)
  await #expect(throws: Failure.self) {
    try await catalog.recreateMissingTable(item) { fraction in
      guard fraction == 1 else { return }
      do {
        switch race {
        case .table: try winner.write(to: table, options: .withoutOverwriting)
        case .original: try disk.data.write(to: disk.original, options: .atomic)
        case .index: try disk.writeIndex()
        case .folder:
          try FileManager.default.moveItem(at: disk.archive, to: held)
          try FileManager.default.createDirectory(
            at: disk.archive, withIntermediateDirectories: false)
        case .lock: try Data().write(to: disk.lock, options: .atomic)
        }
        changed.withLock { $0 = true }
      } catch { Issue.record(error) }
    }
  }
  #expect(changed.withLock { $0 })
  let archive = race == .folder ? held : disk.archive
  let files = try CheckedDirectory(archive).verified()
  #expect(files.count == (race == .table ? 3 : 2))
  if race == .table {
    #expect(try Data(contentsOf: table) == winner)
  } else {
    #expect(!FileManager.default.fileExists(atPath: table.path))
    #expect(!files.contains(table.lastPathComponent))
  }
}

@Test func storedRebuildHonorsCancellationAndOtherLeases() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let table = disk.original.appendingPathExtension("blocks")
  try FileManager.default.removeItem(at: table)
  let catalog = try await disk.catalog()
  let candidate = try await disk.unconfirmed(from: catalog)
  let names = try CheckedDirectory(disk.archive).verified().sorted()
  for exclusive in [false, true] {
    let other = try StoredOriginalAccess(disk.folder, exclusive: exclusive)
    await #expect(throws: Failure.self) { try await catalog.recreateMissingTable(candidate) }
    try other.validate()
  }
  for early in [true, false] {
    let task = Task {
      try await catalog.recreateMissingTable(candidate) { value in
        if value > 0 && (early || value == 1) { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try CheckedDirectory(disk.archive).verified().sorted() == names)
  }
  try await catalog.recreateMissingTable(candidate)
  #expect(FileManager.default.fileExists(atPath: table.path))
}

#if DEBUG
  @Test func storedRebuildChecksForAnotherMountAfterHashing() async throws {
    let disk = try EjectedDisk()
    defer { disk.cleanup() }
    let table = disk.original.appendingPathExtension("blocks")
    try FileManager.default.removeItem(at: table)
    let catalog = try await disk.catalog()
    let candidate = try await disk.unconfirmed(from: catalog)
    let shadow = disk.folder.appending(path: "writes.shadow")
    try Data([1, 3]).write(to: shadow)
    let mounted = Mutex(false)
    let checks = Mutex(0)
    let inventory: @Sendable () throws -> Data = {
      checks.withLock { $0 += 1 }
      let rows =
        mounted.withLock { $0 } ? [["image-path": "/test.dmg", "shadow-path": shadow.path]] : []
      return try PropertyListSerialization.data(
        fromPropertyList: ["images": rows], format: .binary, options: 0)
    }
    await DiskAttachments.$inventory.withValue(inventory) {
      await #expect(throws: Failure.self) {
        try await catalog.recreateMissingTable(candidate) { value in
          if value == 1 { mounted.withLock { $0 = true } }
        }
      }
    }
    #expect(checks.withLock { $0 } == 2)
    #expect(mounted.withLock { $0 })
    #expect(try Data(contentsOf: shadow) == Data([1, 3]))
    #expect(!FileManager.default.fileExists(atPath: table.path))
    #expect(try CheckedDirectory(disk.archive).verified().count == 2)
  }
#endif
