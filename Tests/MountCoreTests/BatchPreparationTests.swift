#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  private struct PreparationLab: Sendable {
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    var destination: URL { base.appending(path: "Export") }
    var staging: URL { FolderCopy.staging(destination) }
    let plan: FolderSnapshot

    init() throws {
      var plan = FolderSnapshot()
      plan.directories = ["", "one", "one/sub", "two", "three"]
      plan.identity = Data(repeating: 7, count: 32)
      self.plan = plan
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    }

    func open(selected: LocalCopyFolder? = nil) throws -> FolderCopy {
      try FolderCopy(destination, plan: plan, selected: selected)
    }
    func cleanup() { try? FileManager.default.removeItem(at: base) }
  }

  @Test(arguments: [BatchPreparation.Step.created(""), .created("one/sub"), .ready])
  private func folderPreparationCanBeCancelledAndRetried(_ step: BatchPreparation.Step) async throws
  {
    let lab = try PreparationLab()
    defer { lab.cleanup() }
    let parent = try await LocalCopyFolder.inspect(lab.base)
    let cancel: @Sendable (URL, BatchPreparation.Step) throws -> Void = { temporary, current in
      guard current == step else { return }
      #expect(temporary != lab.staging)
      #expect(try FolderCopy.info(lab.staging) == nil)
      throw CancellationError()
    }
    #expect(throws: CancellationError.self) {
      _ = try BatchPreparation.$inspect.withValue(cancel) { try lab.open(selected: parent) }
    }
    #expect(try CheckedDirectory(lab.base).verified().isEmpty)
    let snapshot = try lab.open(selected: parent).identity
    #expect(try lab.open(selected: parent).identity == snapshot)
    #expect(try CheckedDirectory(lab.base).verified() == [lab.staging.lastPathComponent])
  }

  @Test private func folderPreparationKeepsTheOtherWritersJournal() throws {
    let lab = try PreparationLab()
    defer { lab.cleanup() }
    let compete: @Sendable (URL, BatchPreparation.Step) throws -> Void = { _, step in
      guard step == .ready else { return }
      // Interleave a second complete preparation just before the first
      // activation. The second writer wins and releases its lock.
      let other = try BatchPreparation.$inspect.withValue(nil) { try lab.open() }
      try Data("winner".utf8).write(to: other.tree.appending(path: "one/kept"))
    }
    #expect(throws: Failure.self) {
      _ = try BatchPreparation.$inspect.withValue(compete) { try lab.open() }
    }
    #expect(try CheckedDirectory(lab.base).verified() == [lab.staging.lastPathComponent])
    let winner = try lab.open()
    #expect(try Data(contentsOf: winner.tree.appending(path: "one/kept")) == Data("winner".utf8))
    #expect(throws: Failure.self) { _ = try lab.open() }
    try winner.validate()
  }

  @Test(arguments: ["child", "link", "receipt", "identity"])
  private func folderPreparationLeavesUnrecognizedEntriesAlone(_ change: String) throws {
    let lab = try PreparationLab()
    defer { lab.cleanup() }
    let marker = Data("other writer".utf8)
    let touch: @Sendable (URL, BatchPreparation.Step) throws -> Void = { folder, step in
      guard step == .ready else { return }
      let manager = FileManager.default
      let directory = folder.appending(path: "contents/one/sub")
      let outside = folder.appending(path: "untouched")
      switch change {
      case "child":
        try marker.write(to: directory.appending(path: "mine"))
      case "link":
        try manager.moveItem(at: directory, to: outside)
        try manager.createSymbolicLink(at: directory, withDestinationURL: outside)
      case "receipt":
        try marker.write(to: folder.appending(path: "progress"), options: .atomic)
      default:
        try manager.moveItem(at: directory, to: outside)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
      }
      throw CancellationError()
    }
    #expect(throws: CancellationError.self) {
      _ = try BatchPreparation.$inspect.withValue(touch) { try lab.open() }
    }
    #expect(try FolderCopy.info(lab.staging) == nil)
    let remaining = try CheckedDirectory(lab.base).verified()
    try #require(remaining.count == 1)
    let root = lab.base.appending(path: remaining[0])
    let sub = root.appending(path: "contents/one/sub")
    switch change {
    case "child":
      #expect(try Data(contentsOf: sub.appending(path: "mine")) == marker)
    case "link":
      #expect(try FolderCopy.info(sub)!.st_mode & S_IFMT == S_IFLNK)
      #expect(try FolderCopy.info(root.appending(path: "untouched")) != nil)
    case "receipt":
      #expect(try Data(contentsOf: root.appending(path: "progress")) == marker)
    default:
      #expect(try FolderCopy.info(sub) != nil)
      #expect(try FolderCopy.info(root.appending(path: "untouched")) != nil)
    }
    try lab.open().validate()
  }
#endif
