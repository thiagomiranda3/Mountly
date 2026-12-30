import CryptoKit
import Foundation
import Testing

@testable import MountCore

struct EjectedDisk: Sendable {
  struct Base: Encodable {
    struct Image: Encodable { let directories: [LocalImage.Directory] }
    let target: String
    let sealed: Bool
    let image: Image
  }
  let profile: Profile
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  var disks: URL { root.appending(path: "Disks") }
  var folder: URL { disks.appending(path: profile.id.uuidString) }
  var archive: URL { folder.appending(path: "Originals") }
  var index: URL { folder.appending(path: "base.plist") }
  var lock: URL { folder.appending(path: "session.lock") }
  var output: URL { root.appending(path: "Copies") }
  var destination: URL { output.appending(path: "Recovered") }
  let path = "Project/Café"
  let data = Data(repeating: 97, count: (512 << 10) + 17)
  var original: URL { EditSession.savedFile(archive, path) }

  init() throws {
    var p = Profile()
    p.name = "Ejected disk"
    p.kind = .dav
    p.host = "127.0.0.1"
    p.port = 1
    profile = p
    let fm = FileManager.default
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    do {
      try fm.createDirectory(at: output, withIntermediateDirectories: false)
      try Data().write(to: lock)
      try writeIndex()
      try install(data)
      try Data([4]).write(to: EditSession.savedFile(archive, "damaged"))
    } catch {
      cleanup()
      throw error
    }
  }

  func cleanup() { try? FileManager.default.removeItem(at: root) }

  func install(_ bytes: Data, at name: String? = nil) throws {
    let input = root.appending(path: UUID().uuidString)
    try bytes.write(to: input)
    try OriginalIntegrity.install(
      input, as: EditSession.savedFile(archive, name ?? path), size: Int64(bytes.count),
      expected: Data(SHA256.hash(data: bytes)))
  }

  /// Simulate a different but independently readable source. A stale
  /// table must not be the reason the original selection is rejected.
  func replaceOriginal(with byte: UInt8) throws {
    let held = root.appending(path: "held-set")
    let fm = FileManager.default
    try fm.moveItem(at: original, to: held)
    try fm.moveItem(
      at: original.appendingPathExtension("blocks"), to: held.appendingPathExtension("blocks"))
    let replacement = Data(repeating: byte, count: data.count)
    try install(replacement)
    let current = try EditSession.original(
      in: archive, path: path, size: Int64(data.count), offset: 0, count: data.count, sealed: true)
    try #require(current == replacement)
  }

  func writeIndex(sealed: Bool = true, extra: [Entry] = []) throws {
    let base = Base(
      target: EditSession.diskTarget(profile), sealed: sealed,
      image: .init(directories: [
        .init(path: "/", items: [Entry(name: "Files", directory: true)], bytes: 96),
        .init(
          path: "",
          items: [
            Entry(name: "Project", directory: true), Entry(name: "not downloaded", size: 32),
            Entry(name: "damaged", size: 12), Entry(name: "zero", size: 0),
          ] + extra, bytes: 400),
        .init(path: "Project", items: [Entry(name: "Café", size: Int64(data.count))], bytes: 120),
      ]))
    try DiskState.write(base, to: index)
  }

  func catalog() async throws -> StoredOriginals {
    try await StoredOriginals.read(profile, in: disks)
  }

  func first(_ catalog: StoredOriginals) async throws -> StoredOriginals.Item {
    let page = try await catalog.page(matching: "CAFÉ")
    return try #require(page.items.first)
  }

  func save(_ item: StoredOriginals.Item, from catalog: StoredOriginals) async throws {
    let parent = try await LocalCopyFolder.inspect(output)
    try await catalog.export(item, to: destination, in: parent)
  }
}

@Test private func ejectedOriginalsRecoverAvailableBytesWithoutOpeningDrafts() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let drafts = disk.folder.appending(path: "versions.plist")
  let unrelated = Data("Unreadable drafts".utf8)
  try unrelated.write(to: drafts)
  let catalog = try await disk.catalog()
  #expect(catalog.count == 2)
  #expect(catalog.bytes == disk.data.count)
  #expect(catalog.missing == 1)
  #expect(catalog.incomplete == 1)
  let item = try await disk.first(catalog)
  #expect(item.path == disk.path)
  // The browser is not a lease.
  let lock = open(disk.lock.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
  try #require(lock >= 0)
  close(lock)
  try await disk.save(item, from: catalog)
  #expect(try Data(contentsOf: disk.destination) == disk.data)
  #expect(try Data(contentsOf: drafts) == unrelated)
  let last = try await catalog.page(matching: "", offset: 1, limit: 1)
  #expect(last.matches == 2)
  let empty = try #require(last.items.first)
  #expect(empty.path == "zero")
  await #expect(throws: Failure.self) { try await disk.save(empty, from: catalog) }
  #expect(try Data(contentsOf: disk.destination) == disk.data)
  try FileManager.default.removeItem(at: disk.destination)
  try await disk.save(empty, from: catalog)
  #expect(try Data(contentsOf: disk.destination).isEmpty)
}

private enum ArchiveFault: CaseIterable {
  case lock, busy, index, parent, payload, table, archive, wrongSelection, hiddenDisk
}

@Test(arguments: ArchiveFault.allCases)
private func ejectedOriginalsRejectChangedSourceOrDestination(_ fault: ArchiveFault) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let fm = FileManager.default
  let catalog = try await disk.catalog()
  let parent = try await LocalCopyFolder.inspect(disk.output)
  let item = try await disk.first(catalog)
  var current = catalog
  var locked: Int32 = -1
  defer { if locked >= 0 { close(locked) } }
  let held = disk.root.appending(path: "held")
  switch fault {
  case .busy:
    locked = open(disk.lock.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
    try #require(locked >= 0)
    await #expect(throws: Failure.self) { _ = try await disk.catalog() }
  case .lock:
    try Data().write(to: disk.lock, options: .atomic)
  case .index:
    try disk.writeIndex()
  case .payload:
    try disk.replaceOriginal(with: 5)
  case .table:
    let table = disk.original.appendingPathExtension("blocks")
    var bytes = try Data(contentsOf: table)
    bytes[32] ^= 1
    try bytes.write(to: table)
  case .parent:
    try fm.moveItem(at: disk.output, to: held)
    try fm.createDirectory(at: disk.output, withIntermediateDirectories: false)
  case .archive:
    try fm.moveItem(at: disk.archive, to: held)
    try fm.createSymbolicLink(at: disk.archive, withDestinationURL: held)
  case .wrongSelection:
    current = try await disk.catalog()
  case .hiddenDisk:
    try fm.moveItem(at: disk.folder, to: held)
    try fm.copyItem(at: held, to: disk.folder)
  }
  let active = current
  await #expect(throws: Failure.self) {
    try await active.export(item, to: disk.destination, in: parent)
  }
  #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  if case .parent = fault { #expect(try CheckedDirectory(held).verified().isEmpty) }
}

@Test private func ejectedOriginalsNeverWriteInsideADisk() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let catalog = try await disk.catalog()
  let item = try await disk.first(catalog)
  let folder = try await LocalCopyFolder.inspect(disk.archive)
  let output = disk.archive.appending(path: "not-allowed")
  await #expect(throws: Failure.self) { try await catalog.export(item, to: output, in: folder) }
  #expect(try FolderCopy.info(output) == nil)
}

@Test private func ejectedOriginalsRequireBoundSealedIndex() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  var other = disk.profile
  other.host = "changed.invalid"
  let mismatch = other
  await #expect(throws: Failure.self) {
    _ = try await StoredOriginals.read(mismatch, in: disk.disks)
  }
  try disk.writeIndex(sealed: false)
  await #expect(throws: Failure.self) { _ = try await disk.catalog() }
  try disk.writeIndex(extra: [Entry(name: "../escape", size: 0)])
  await #expect(throws: Failure.self) { _ = try await disk.catalog() }
  try disk.writeIndex()
  let bytes = try Data(contentsOf: disk.index)
  try bytes.write(to: disk.index, options: .atomic)
  await #expect(throws: Failure.self) { _ = try await disk.catalog() }
}

#if DEBUG
  @Test private func ejectedOriginalsBlockActiveAttachmentAndRacingWriter() async throws {
    let disk = try EjectedDisk()
    defer { disk.cleanup() }
    let catalog = try await disk.catalog()
    let item = try await disk.first(catalog)
    let shadow = disk.folder.appending(path: "writes.shadow")
    try Data("unrelated changes".utf8).write(to: shadow)
    let attachment = try PropertyListSerialization.data(
      fromPropertyList: ["images": [["image-path": "/test.dmg", "shadow-path": shadow.path]]],
      format: .binary, options: 0)
    let mounted: @Sendable () throws -> Data = { attachment }
    await DiskAttachments.$inventory.withValue(mounted) {
      await #expect(throws: Failure.self) { _ = try await disk.catalog() }
      await #expect(throws: Failure.self) { try await disk.save(item, from: catalog) }
    }
    try FileManager.default.removeItem(at: shadow)
    let winner = Data("winner".utf8)
    let collide: @Sendable (ExportFile.Point, URL) throws -> Void = { phase, _ in
      if case .publishing = phase {
        try winner.write(to: disk.destination, options: .withoutOverwriting)
      }
    }
    await ExportFile.$intercept.withValue(collide) {
      await #expect(throws: Failure.self) { try await disk.save(item, from: catalog) }
    }
    #expect(try Data(contentsOf: disk.destination) == winner)
    #expect(try CheckedDirectory(disk.output).verified() == ["Recovered"])
  }
#endif

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
private func ejectedOriginalsLargeIndex() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  for sparse in [true, false] {
    try autoreleasepool {
      let rows = (0..<100_000).map { i in
        Entry(name: "Document-\(i).txt", size: sparse && i % 5000 != 0 ? Int64(i + 1) : 0)
      }
      try disk.writeIndex(extra: rows)
    }
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let listing = try await disk.catalog()
    let loaded = ContinuousClock.now
    let held = try ProcessSample()
    let first = try await listing.page(matching: "document-9", limit: 6)
    let searched = ContinuousClock.now
    let after = try ProcessSample()
    var visited = 0
    let pageStart = ContinuousClock.now
    for offset in stride(from: 0, to: first.matches, by: 6) {
      visited += try listing.page(of: first.selection, offset: offset, limit: 6).items.count
    }
    let pageTime = pageStart.duration(to: .now)
    #expect(visited == first.matches)
    let all = try await listing.page(matching: "").selection
    let auditStart = ContinuousClock.now
    let audit = try await listing.audit(all)
    let auditTime = auditStart.duration(to: .now)
    #expect(audit.verified.count == all.count && audit.unconfirmed.count == 0)
    #expect(audit.verified.bytes == listing.bytes)
    #expect(listing.count == (sparse ? 22 : 100_002))
    #expect(first.matches == (sparse ? 2 : 11_111))
    #expect(first.items.count == min(6, first.matches))
    print(
      "EJECTED_SCALE", sparse ? "sparse" : "empty", "index", start.duration(to: loaded),
      "cpu_us", held.cpu - before.cpu, "held", Int64(held.memory) - Int64(before.memory),
      "peak_delta", held.peak - before.peak, "search", loaded.duration(to: searched),
      "search_delta", Int64(after.memory) - Int64(held.memory), "visit", visited, pageTime, "audit",
      auditTime)
  }
}

@Test(arguments: [false, true])
private func ejectedOriginalsSparseNamesRequireCompleteKey(_ fallback: Bool) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let rows = (0..<1024).map { Entry(name: "Remote-\($0).txt", size: 1) }
  try disk.writeIndex(extra: rows)
  let exact = EditSession.savedName(rows[10].name)
  let falseMatch = String(exact.dropLast()) + (exact.last == "1" ? "0" : "1")
  try Data([1]).write(to: disk.archive.appending(path: falseMatch), options: .withoutOverwriting)
  if fallback {
    try Data([3]).write(
      to: disk.archive.appending(path: "Unexpected"), options: .withoutOverwriting)
  }
  let filter = try SparseOriginalNames(archive: disk.archive, entries: 1024)
  if fallback {
    #expect(filter == nil)
  } else {
    #expect(filter?.candidate(rows[10].name) == exact)
  }
  let catalog = try await disk.catalog()
  #expect(catalog.count == 2)
  #expect(catalog.incomplete == 1)
  #expect(catalog.missing == 1025)
  #expect(try await catalog.page(matching: "Remote").matches == 0)
  let file = try await disk.first(catalog)
  try await disk.save(file, from: catalog)
  #expect(try Data(contentsOf: disk.destination) == disk.data)
}

@Test private func ejectedOriginalsKeepTheRightStampAcrossPages() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let names = (0..<40).reversed().map { "Z-\($0)" }
  let entries = names.enumerated().map { i, name in
    Entry(name: name, size: Int64(i % 2 == 0 ? i + 1 : 0))
  }
  try disk.writeIndex(extra: entries)
  for entry in entries where entry.size > 0 {
    let data = Data(repeating: UInt8(entry.size), count: Int(entry.size))
    try disk.install(data, at: entry.name)
  }
  let catalog = try await disk.catalog()
  var seen = [String]()
  for offset in stride(from: 0, to: 40, by: 7) {
    let page = try await catalog.page(matching: "Z-", offset: offset, limit: 7)
    #expect(page.matches == 40)
    for item in page.items {
      let size = try #require(entries.first(where: { $0.name == item.path })?.size)
      #expect(item.size == size)
      try await disk.save(item, from: catalog)
      #expect(
        try Data(contentsOf: disk.destination) == Data(repeating: UInt8(size), count: Int(size)))
      try FileManager.default.removeItem(at: disk.destination)
      seen.append(item.path)
    }
  }
  #expect(seen == names.sorted())
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_STORED_REPEAT"] == "1"))
private func ejectedOriginalsReopen() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  try autoreleasepool {
    try disk.writeIndex(extra: (0..<100_000).map { Entry(name: "Service-\($0)", size: 0) })
  }

  func allocated() -> Int {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return stats.size_in_use
  }

  func cycle() async throws -> Int {
    let listing = try await disk.catalog()
    let last = try await listing.page(matching: "Service-", offset: 99_994, limit: 6)
    try #require(last.items.count == 6 && last.matches == 100_000)
    return withExtendedLifetime(listing) { allocated() }
  }

  // The allocator can reuse physical pages after Swift releases the
  // catalog. Track outstanding allocations and footprint separately.
  let initial = allocated()
  let footprint = Int64(try ProcessSample().memory)
  for iteration in 1...12 {
    let start = ContinuousClock.now
    let open = try await cycle()
    let closed = allocated()
    print(
      "EJECTED_REPEAT", iteration, start.duration(to: .now),
      "active_difference", open - closed, "after_close", closed - initial,
      "physical_delta", Int64(try ProcessSample().memory) - footprint)
    #expect(open - closed < 12 << 20)
    #expect(closed - initial < 8 << 20)
  }
}
