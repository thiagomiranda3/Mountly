import Foundation
import Testing

@testable import MountCore

private struct SparseSample {
  let archive = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let files: [String: Entry]
  let total: Int64
  static func name(_ i: Int) -> String { "Notas/Café-\(i).txt" }
  init(_ count: Int, uniform: Bool = false) throws {
    var rows = [String: Entry](minimumCapacity: count)
    var total: Int64 = 0
    for index in 0..<count {
      let name = Self.name(index)
      let size: Int64 = uniform ? 32 : Int64(index % 4096 + 1)
      rows[name] = Entry(name: "Café-\(index).txt", size: size)
      total += size
    }
    files = rows
    self.total = total
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
  }
  func clean() { try? FileManager.default.removeItem(at: archive) }
  func file(_ i: Int) -> URL { EditSession.savedFile(archive, Self.name(i)) }
  func inventory(_ revisions: [String: EditSession.Revision] = [:]) -> OfflineInventory {
    OfflineInventory(originals: files, directories: nil, revisions: revisions, archive: archive)
  }
  @discardableResult func save(_ i: Int) throws -> Int64 {
    let size = try #require(files[Self.name(i)]?.size)
    try Data(count: Int(size)).write(to: file(i))
    return size
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
func offlineSparseEstimateAtScale() throws {
  for uniform in [false, true] {
    let n = 100_000
    let f = try SparseSample(n, uniform: uniform)
    defer { f.clean() }
    let inventory = f.inventory()
    var sum: Int64 = 0
    for i in 0..<16 { sum += try f.save(17 + i * 5931) }
    let start = ContinuousClock.now
    let before = try ProcessSample()
    let result = try inventory.estimate(selection: nil)
    let after = try ProcessSample()
    print(
      "LOCAL_SPARSE", "uniform", uniform, "files", n, "available", result.storedCount, "elapsed",
      start.duration(to: .now), "cpu_us", after.cpu - before.cpu, "footprint_delta",
      Int64(after.memory) - Int64(before.memory))
    #expect(result.storedCount == 16 && result.storedBytes == sum)
    #expect(result.count == n - 16 && result.bytes == f.total - sum)
  }
}

@Test func offlineSparseTotalsMatchExactSelectionAndMissingPaths() throws {
  for uniform in [false, true] {
    let f = try SparseSample(2048, uniform: uniform)
    defer { f.clean() }
    let included = [1, 70, 501, 2010]
    let originals = Set(included.map(SparseSample.name))
    var expected: Int64 = 0
    for i in included {
      expected += try f.save(i)
      try Data([5]).write(to: f.file(i).appendingPathExtension("blocks"))
    }
    let receipt = SparseSample.name(70).decomposedStringWithCanonicalMapping
    let item = try #require(f.files[receipt])
    let inventory = f.inventory([
      receipt: .init(
        local: .init(bytes: item.size, time: timespec()), remote: item,
        content: Data(repeating: 1, count: 32))
    ])
    let partial = try #require(try inventory.sparseTotals())
    let plan = try inventory.estimate(selection: nil)
    let reference = try inventory.estimate(selection: Set(f.files.keys))
    #expect(partial.storedCount == included.count && partial.storedBytes == expected)
    #expect(partial.count == f.files.count - originals.count && partial.bytes == f.total - expected)
    #expect(plan.storedCount == reference.storedCount && plan.storedBytes == reference.storedBytes)
    #expect(plan.count == reference.count && plan.bytes == reference.bytes)
    #expect(Set(try inventory.missing()) == Set(f.files.keys).subtracting(originals))
    let selected = try inventory.estimate(selection: [receipt])
    #expect(selected.ready && selected.storedCount == 1 && selected.storedBytes == item.size)
    // Estimating presence never grants permission to use a damaged block table.
    #expect(throws: Failure.self) {
      try inventory.audit(selection: [receipt], plan: selected) { _ in }
    }
    try FileManager.default.removeItem(at: f.file(70))
    #expect(try inventory.sparseTotals() == nil)
    #expect(throws: Failure.self) { try inventory.estimate(selection: nil) }
  }
}

@Test func offlineSparseTotalsNeverConcludeReadyEvenWithOnlyOneOriginal() throws {
  let f = try SparseSample(1)
  defer { f.clean() }
  var rows = f.files
  for i in 0..<1024 {
    rows["Folder\(i)"] = Entry(name: "Folder\(i)", directory: true)
    rows["Empty\(i)"] = Entry(name: "Empty\(i)", size: 0)
  }
  let inventory = OfflineInventory(
    originals: rows, directories: nil, revisions: [:], archive: f.archive)
  let empty = try #require(try inventory.sparseTotals())
  #expect(empty.count == 1 && empty.bytes == 1 && empty.storedCount == 0)
  try f.save(0)
  #expect(try inventory.sparseTotals() == nil)
  let plan = try inventory.estimate(selection: nil)
  #expect(plan.ready && plan.storedCount == 1 && plan.storedBytes == 1)
}

@Test func offlineSparseTotalsRejectIncorrectSizesAndLinks() throws {
  let f = try SparseSample(1024)
  defer { f.clean() }
  let inventory = f.inventory()
  try f.save(7)
  for size in [0, 2, 8, 4096] {
    try Data(count: size).write(to: f.file(9))
    #expect(try inventory.sparseTotals() == nil)
    #expect(throws: Failure.self) { try inventory.estimate(selection: nil) }
  }
  try FileManager.default.removeItem(at: f.file(9))
  try FileManager.default.createSymbolicLink(at: f.file(9), withDestinationURL: f.file(7))
  #expect(try inventory.sparseTotals() == nil)
  #expect(throws: Failure.self) { try inventory.estimate(selection: nil) }
  #expect(try Data(contentsOf: f.file(7)) == Data(count: 8))
}

@Test func offlineSparseTotalsFallBackForUnrelatedEntriesAndLargeArchives() throws {
  let f = try SparseSample(512)
  defer { f.clean() }
  let inventory = f.inventory()
  try f.save(3)
  let name = f.file(3).lastPathComponent
  let sibling = String(name.dropLast()) + (name.last == "0" ? "1" : "0")
  for bad in ["incoming", sibling, "X" + name.dropFirst(), String(repeating: "a", count: 63)] {
    let extra = f.archive.appending(path: bad)
    try Data(count: 4).write(to: extra, options: .withoutOverwriting)
    #expect(try inventory.sparseTotals() == nil)
    let plan = try inventory.estimate(selection: nil)
    #expect(plan.storedCount == 1 && plan.storedBytes == 4 && plan.count == 511)
    try FileManager.default.removeItem(at: extra)
  }
  for i in 4...18 { try f.save(i) }
  #expect(try inventory.sparseTotals()?.storedCount == 16)
  try f.save(19)
  #expect(try inventory.sparseTotals() == nil)
  #expect(try inventory.estimate(selection: nil).storedCount == 17)
}

@Test func offlineSparseTotalsRejectInvalidSizesAndCancellation() async throws {
  let f = try SparseSample(1024)
  defer { f.clean() }
  try f.save(0)
  for bytes in [Int64(-1), Int64.max] {
    var files = f.files
    files["unexpected"] = Entry(name: "unexpected", size: bytes)
    let inventory = OfflineInventory(
      originals: files, directories: nil, revisions: [:], archive: f.archive)
    #expect(throws: Failure.self) { try inventory.estimate(selection: nil) }
  }
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try f.inventory().estimate(selection: nil)
  }
  await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func offlineSparseTotalsCheckPinnedDirectoryAtReturn() throws {
  let f = try SparseSample(512)
  defer { f.clean() }
  try f.save(4)
  var initial = stat()
  try #require(lstat(f.archive.path, &initial) == 0)
  var visited = false
  #expect(throws: Failure.self) {
    try CheckedDirectory.withDirectory(f.archive, initial: initial) { _ in
      let partial = try #require(try f.inventory().sparseTotals())
      #expect(partial.storedCount == 1 && partial.storedBytes == 5)
      try f.save(3)
      visited = true
    }
  }
  #expect(visited)
  #expect(try f.inventory().sparseTotals()?.storedCount == 2)
}
