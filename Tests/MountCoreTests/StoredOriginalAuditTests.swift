import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test private func storedAuditSplitsTheWholeFilterAndPreservesFailedBytes() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let extra = (0..<29).map { Entry(name: "Team-\($0).txt", size: Int64($0)) }
  try disk.writeIndex(extra: extra)
  var files = [String: Data]()
  var damaged = [String: Data]()
  for (i, entry) in extra.enumerated() {
    let data = Data(repeating: UInt8(i), count: i)
    if i > 0 { try disk.install(data, at: entry.name) }
    if i.isMultiple(of: 3) && i != 0 {
      let changed = Data(repeating: 66, count: i)
      try changed.write(to: EditSession.savedFile(disk.archive, entry.name))
      damaged[entry.name] = changed
    } else {
      files[entry.name] = data
    }
  }
  let listing = try await disk.catalog()
  let input = try await listing.page(matching: "TEAM-", limit: 1).selection
  let samples = Mutex([EditSession.OfflineAudit]())
  let audit = try await listing.audit(input) { value in samples.withLock { $0.append(value) } }
  #expect(audit.verified.filter == input.filter)
  #expect(audit.verified.count == files.count)
  #expect(audit.verified.bytes == files.values.reduce(0) { $0 + $1.count })
  #expect(audit.unconfirmed.count == damaged.count)
  #expect(audit.unconfirmed.bytes + audit.verified.bytes == input.bytes)
  var problems = [String]()
  for offset in stride(from: 0, to: damaged.count, by: 4) {
    problems += try listing.page(of: audit.unconfirmed, offset: offset, limit: 4).items.map(\.path)
  }
  #expect(problems == damaged.keys.sorted())
  let values = samples.withLock { $0 }
  #expect(values.last?.files == input.count)
  #expect(
    zip(values, values.dropFirst()).allSatisfy { $0.files <= $1.files && $0.bytes <= $1.bytes })
  #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  try await disk.saveFolder(audit.verified, from: listing)
  #expect(Set(try CheckedDirectory(disk.destination).verified()) == Set(files.keys))
  for (name, data) in files {
    #expect(try Data(contentsOf: disk.destination.appending(path: name)) == data)
  }
  for (name, data) in damaged {
    #expect(try Data(contentsOf: EditSession.savedFile(disk.archive, name)) == data)
  }
}

@Test private func storedAuditNeverAuthorizesAnUncheckedCopy() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let listing = try await disk.catalog()
  let input = try await listing.page(matching: "Café").selection
  let before = try await listing.audit(input)
  #expect(before.verified.count == 1)
  #expect(before.unconfirmed.count == 0)
  let blocks = disk.original.appendingPathExtension("blocks")
  let data = try Data(contentsOf: blocks)
  try Data(repeating: 99, count: data.count).write(to: blocks)
  let after = try await listing.audit(input)
  #expect(after.verified.count == 0)
  #expect(after.unconfirmed.count == 1)
  await #expect(throws: Failure.self) { try await disk.saveFolder(before.verified, from: listing) }
  #expect(try FolderCopy.info(disk.destination) == nil)
  #expect(try Data(contentsOf: disk.original) == disk.data)
}

@Test private func storedAuditRejectsDifferentCatalogAndEmptyList() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let listing = try await disk.catalog()
  let other = try await disk.catalog()
  let input = try await listing.page(matching: "").selection
  let empty = try await listing.page(matching: "no matches").selection
  await #expect(throws: Failure.self) { _ = try await other.audit(input) }
  await #expect(throws: Failure.self) { _ = try await listing.audit(empty) }
  let zeros = try await listing.page(matching: "zero").selection
  let report = try await listing.audit(zeros)
  #expect(report.verified.count == 1 && report.verified.bytes == 0)
}

@Test(arguments: [true, false])
private func storedAuditDiscardsInterruptedReports(_ cancellation: Bool) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let listing = try await disk.catalog()
  let input = try await listing.page(matching: "").selection
  let invoked = Mutex(false)
  let task = Task {
    try await listing.audit(input) { sample in
      guard sample.bytes > 0,
        invoked.withLock({ flag in
          defer { flag = true }
          return !flag
        })
      else { return }
      if cancellation {
        withUnsafeCurrentTask { $0?.cancel() }
      } else {
        try? disk.writeIndex(extra: [Entry(name: "Another", size: 0)])
      }
    }
  }
  if cancellation {
    await #expect(throws: CancellationError.self) { _ = try await task.value }
  } else {
    await #expect(throws: Failure.self) { _ = try await task.value }
  }
  #expect(invoked.withLock { $0 })
  let lock = open(disk.lock.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
  #expect(lock >= 0)
  if lock >= 0 { close(lock) }
}
