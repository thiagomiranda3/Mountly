import Foundation
import Testing

@testable import MountCore

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_GROW_EDIT"] != nil))
  func pasteLargeFolderOnEmptyEditableDisk() async throws {
    let env = ProcessInfo.processInfo.environment
    let count = try #require(env["MOUNTLY_GROW_EDIT"].flatMap(Int.init))
    try #require((1024...32768).contains(count))
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath()
      .appending(path: "mountly-finder-\(UUID().uuidString)")
    let folder = "Catálogo"
    let input = root.appending(path: folder)
    let output = root.appending(path: "Retorno")
    try fm.createDirectory(at: input, withIntermediateDirectories: true)
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    let mounts = root.appending(path: "Volumes")
    let empty = try LocalImage.directoryTestImage([], editing: true)
    try #require(empty.isHFS && empty.container == nil)
    let disk = try ScratchEdit.create(
      empty, in: root.appending(path: "Edit"), journal: root.appending(path: "Journal"))
    let items = (0..<count).map { String(format: "Item-%06d.txt", $0) }
    let expected = Set(items)
    for name in items {
      try Data(name.utf8).write(to: input.appending(path: name), options: .withoutOverwriting)
    }
    let native = await FinderCommands.enabled
    func copy(_ source: URL, to destination: URL) async throws {
      if native {
        try await FinderCommands.copy([source], to: destination, under: root)
      } else {
        try fm.copyItem(at: source, to: destination.appending(path: folder))
      }
    }
    let check: @Sendable (URL) throws -> Void = { whereSaved in
      let names = try FileManager.default.contentsOfDirectory(atPath: whereSaved.path)
        .filter { $0 != ".DS_Store" && !$0.hasPrefix("._") }
      guard names.count == count, Set(names) == expected else {
        throw Failure(
          "Directory mismatch: \(names.count) names, \(Set(names).count) distinct, \(expected.subtracting(names).count) missing"
        )
      }
    }
    let active = try await ScratchEdit.attach(disk, .newMap, in: mounts)
    do {
      let point = active.point
      let saved = point.appending(path: folder)
      let start = ContinuousClock.now
      try await copy(input, to: point)
      let copied = ContinuousClock.now
      for _ in 1...8 {
        try await withThrowingTaskGroup(of: Void.self) { group in
          for _ in 0..<6 { group.addTask { try check(saved) } }
          try await group.waitForAll()
        }
      }
      let changes = try await disk.previewChanges()
      try #require(
        changes.count == count && Set(changes.map(\.path)) == Set(items.map { folder + "/" + $0 }))
      print(
        "PASS grew", empty.fileSystem, "native", native, count, "in", copied - start,
        "48 exact directory reads, full review")
    } catch {
      try await active.close()
      throw error
    }
    try await active.close()
    let reloaded = try await ScratchEdit.attach(disk, .verification, in: mounts)
    do {
      let saved = reloaded.point.appending(path: folder)
      try check(saved)
      try await copy(saved, to: output)
      let local = output.appending(path: folder)
      try check(local)
      for name in items {
        guard try Data(contentsOf: local.appending(path: name)) == Data(name.utf8) else {
          throw Failure("Invalid bytes for \(name)")
        }
      }
      let stats = await reloaded.bridge.storage.statistics()
      try #require(stats.requests == 0 && stats.bytes == 0)
      print("PASS grew, reopened, copied out and verified all", count, "files without network")
    } catch {
      try await reloaded.close()
      throw error
    }
    try await reloaded.close()
    try fm.removeItem(at: root)
  }
#endif
