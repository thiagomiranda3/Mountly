import Foundation
import Synchronization
import Testing

@testable import MountCore

extension EjectedDisk {
  fileprivate func saveFolder(
    _ selection: StoredOriginals.Selection, from catalog: StoredOriginals,
    control: DownloadControl = DownloadControl(),
    progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
  ) async throws {
    let parent = try await LocalCopyFolder.inspect(output)
    try await catalog.exportFolder(
      selection, to: destination, in: parent, control: control, progress: progress)
  }
}

@Test private func storedFolderRecoversOnlyFilesInAllMatchingPages() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let group = (0..<31).map { Entry(name: "Project-\($0).txt", size: 0) }
  try disk.writeIndex(extra: group)
  let catalog = try await disk.catalog()
  let first = try await catalog.page(matching: "PROJECT", limit: 6)
  let selection = first.selection
  #expect(first.matches == 32)
  #expect(selection.bytes == disk.data.count)
  #expect(selection.filter == "PROJECT")
  let last = try catalog.page(of: selection, offset: 30, limit: 6)
  #expect(last.items.last?.path == disk.path)
  #expect(last.matches == first.matches)
  let unrelated = try await catalog.page(matching: "zero")
  #expect(unrelated.matches == 1)
  try await disk.saveFolder(selection, from: catalog)
  let visible = try CheckedDirectory(disk.destination).verified()
  #expect(Set(visible) == Set(group.map(\.name) + ["Project"]))
  #expect(try Data(contentsOf: disk.destination.appending(path: disk.path)) == disk.data)
  #expect(try CheckedDirectory(disk.output).verified() == ["Recovered"])
  await #expect(throws: Failure.self) { try await disk.saveFolder(selection, from: catalog) }
}

@Test private func storedFolderRejectsWrongScanAndEmptyResult() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let catalog = try await disk.catalog()
  let unrelated = try await disk.catalog()
  let selection = try await catalog.page(matching: "").selection
  let none = try await catalog.page(matching: "unknown").selection
  #expect(throws: Failure.self) { _ = try unrelated.page(of: selection, offset: 0) }
  await #expect(throws: Failure.self) { try await disk.saveFolder(selection, from: unrelated) }
  await #expect(throws: Failure.self) { try await disk.saveFolder(none, from: catalog) }
  #expect(try CheckedDirectory(disk.output).verified().isEmpty)
  let empty = try await catalog.page(matching: "zero").selection
  try await disk.saveFolder(empty, from: catalog)
  #expect(try CheckedDirectory(disk.destination).verified() == ["zero"])
  #expect(try Data(contentsOf: disk.destination.appending(path: "zero")).isEmpty)
}

@Test private func storedFolderResumesFromFreshCatalogAfterCancellation() async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let catalog = try await disk.catalog()
  let selection = try await catalog.page(matching: "").selection
  let control = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await disk.saveFolder(selection, from: catalog, control: control) { n, _ in
      if n >= OriginalIntegrity.blockSize { control.cancel() }
    }
  }
  #expect(try FolderCopy.info(disk.destination) == nil)
  let stage = FolderCopy.staging(disk.destination).appending(path: "content")
  let prefix = try #require(try FolderCopy.info(stage))
  #expect(prefix.st_size == OriginalIntegrity.blockSize)
  let fresh = try await disk.catalog()
  let onlyOne = try await fresh.page(matching: "Café").selection
  await #expect(throws: Failure.self) { try await disk.saveFolder(onlyOne, from: fresh) }
  #expect(try Data(contentsOf: stage) == disk.data.prefix(OriginalIntegrity.blockSize))
  let all = try await fresh.page(matching: "").selection
  try await disk.saveFolder(all, from: fresh)
  let recovered = disk.destination.appending(path: disk.path)
  let done = try #require(try FolderCopy.info(recovered))
  #expect(CopyNode(done) == CopyNode(prefix))
  #expect(try Data(contentsOf: recovered) == disk.data)
  #expect(Set(try CheckedDirectory(disk.destination).verified()) == ["Project", "zero"])
}

private enum StoredFolderFault: CaseIterable {
  case index, validReplacement, changedBlock, occupied, missing
}

@Test(arguments: StoredFolderFault.allCases)
private func storedFolderRefusesPartialPublication(_ fault: StoredFolderFault) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  try disk.writeIndex(extra: [Entry(name: "First", size: 0)])
  let catalog = try await disk.catalog()
  let selection = try await catalog.page(matching: "").selection
  let changed = Data("other writer".utf8)
  let control = DownloadControl()
  let once = Mutex(false)
  await #expect(throws: Failure.self) {
    try await disk.saveFolder(selection, from: catalog, control: control) { _, _ in
      let initial = once.withLock { used in
        defer { used = true }
        return !used
      }
      guard initial else { return }
      do {
        switch fault {
        case .index:
          try disk.writeIndex()
        case .validReplacement:
          try FileManager.default.moveItem(at: disk.original, to: disk.root.appending(path: "held"))
          try disk.install(Data(repeating: 0x80, count: disk.data.count))
        case .changedBlock:
          let url = disk.original.appendingPathExtension("blocks")
          var bytes = try Data(contentsOf: url)
          bytes[0] ^= 128
          try bytes.write(to: url)
        case .occupied:
          try changed.write(to: disk.destination, options: .withoutOverwriting)
        case .missing:
          try FileManager.default.moveItem(at: disk.original, to: disk.root.appending(path: "held"))
        }
      } catch { Issue.record(error) }
    }
  }
  #expect(once.withLock { $0 })
  if case .occupied = fault {
    #expect(try Data(contentsOf: disk.destination) == changed)
  } else {
    #expect(try FolderCopy.info(disk.destination) == nil)
  }
}

@Test(arguments: [true, false])
private func storedFolderPauseReleasesLeaseAndRejectsRemount(_ cancel: Bool) async throws {
  let disk = try EjectedDisk()
  defer { disk.cleanup() }
  let catalog = try await disk.catalog()
  let selection = try await catalog.page(matching: "").selection
  let control = DownloadControl()
  let paused = Mutex(false)
  let job = Task {
    try await disk.saveFolder(selection, from: catalog, control: control) { done, total in
      if done > 0 && done < total && !paused.withLock({ $0 }) {
        control.pause()
        paused.withLock { $0 = true }
      }
    }
  }
  // The real mount needs an exclusive lock even if the copy is paused.
  let deadline = ContinuousClock.now.advanced(by: .seconds(6))
  var locked: Int32 = -1
  while ContinuousClock.now < deadline {
    if paused.withLock({ $0 }) {
      locked = open(disk.lock.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
      if locked >= 0 { break }
    }
    try? await Task.sleep(for: .milliseconds(4))
  }
  guard locked >= 0 else {
    job.cancel()
    _ = await job.result
    Issue.record("Pause retained the ejected disk")
    return
  }
  defer { close(locked) }
  if cancel {
    job.cancel()
    await #expect(throws: CancellationError.self) { try await job.value }
  } else {
    control.resume()
    await #expect(throws: Failure.self) { try await job.value }
  }
  #expect(try FolderCopy.info(disk.destination) == nil)
  #expect(try Data(contentsOf: disk.original) == disk.data)
}
