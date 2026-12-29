import Foundation
import Synchronization
import Testing

@testable import MountCore

private struct ExportFixture: Sendable {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  var selected: URL { root.appending(path: "seleção", directoryHint: .isDirectory) }
  var moved: URL { root.appending(path: "moved", directoryHint: .isDirectory) }
  var alternate: URL { root.appending(path: "other", directoryHint: .isDirectory) }
  var source: URL { root.appending(path: "original") }
  var url: URL { selected.appending(path: "cópia 🐙.bin") }
  let bytes = Data(repeating: 42, count: (1 << 20) + 123)
  let outside = Data("other writer".utf8)

  init() throws {
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: false)
    try bytes.write(to: source)
  }

  func replace(link: Bool) throws {
    let fm = FileManager.default
    try fm.moveItem(at: selected, to: moved)
    if link {
      try fm.createSymbolicLink(at: selected, withDestinationURL: alternate)
    } else {
      try fm.createDirectory(at: selected, withIntermediateDirectories: false)
    }
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [0, 1, 65536, 65537, 1_048_683])
func exportedConnectionListChecksEveryByteAndOriginalLocation(_ size: Int) async throws {
  let f = try ExportFixture()
  defer { f.remove() }
  let bytes = Data(repeating: 0x41, count: size)
  let folder = try await LocalCopyFolder.inspect(f.selected)
  let saved = try await ConnectionRecord.ExportedOriginal.save(bytes, to: f.url, in: folder)
  var state = stat()
  try #require(lstat(f.url.path, &state) == 0)
  #expect(state.st_mode & 0o077 == 0 && state.st_uid == getuid())
  #expect(try Data(contentsOf: f.url) == bytes)
  try await saved.verify(bytes)
  try saved.validate()
  var other = bytes
  if other.isEmpty { other.append(1) } else { other[other.count - 1] = 0 }
  await #expect(throws: Failure.self) { try await saved.verify(other) }
  await #expect(throws: Failure.self) {
    try await ConnectionRecord.ExportedOriginal.save(other, to: f.url, in: folder)
  }
  try f.replace(link: size.isMultiple(of: 2))
  try bytes.write(to: f.url, options: .withoutOverwriting)
  #expect(throws: Failure.self) { try saved.validate() }
  await #expect(throws: Failure.self) { try await saved.verify(bytes) }
  #expect(try Data(contentsOf: f.moved.appending(path: f.url.lastPathComponent)) == bytes)
  #expect(try Data(contentsOf: f.url) == bytes)
}

@Test(arguments: ["permissions", "link", "replace", "truncate", "symlink"])
func connectionRestoreRequiresTheSamePrivateOriginal(_ change: String) async throws {
  let f = try ExportFixture()
  defer { f.remove() }
  let folder = try await LocalCopyFolder.inspect(f.selected)
  let fm = FileManager.default
  let kept = f.root.appending(path: "kept")
  let bytes = Data("not necessarily JSON".utf8)
  let saved = try await ConnectionRecord.ExportedOriginal.save(bytes, to: f.url, in: folder)
  switch change {
  case "permissions": try #require(chmod(f.url.path, 0o644) == 0)
  case "link": try fm.linkItem(at: f.url, to: kept)
  case "truncate": try Data().write(to: f.url)
  default:
    try fm.moveItem(at: f.url, to: kept)
    if change == "replace" {
      try bytes.write(to: f.url, options: .withoutOverwriting)
      try #require(chmod(f.url.path, 0o600) == 0)
    } else {
      try fm.createSymbolicLink(at: f.url, withDestinationURL: kept)
    }
  }
  #expect(throws: Failure.self) { try saved.validate() }
  await #expect(throws: Failure.self) { try await saved.verify(bytes) }
}

#if DEBUG
  @Test func connectionOriginalRequiresPrivacyBeforeWriting() async throws {
    let f = try ExportFixture()
    defer { f.remove() }
    let folder = try await LocalCopyFolder.inspect(f.selected)
    await ExportFile.$intercept.withValue({ at, url in
      guard at == .writing else { return }
      #expect(!Thread.isMainThread)
      try #require(chmod(url.path, 0o644) == 0)
    }) {
      await #expect(throws: Failure.self) {
        try await ConnectionRecord.ExportedOriginal.save(f.bytes, to: f.url, in: folder)
      }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.selected.path).isEmpty)
  }

  @Test func connectionExportCancellationDoesNotPublish() async throws {
    let f = try ExportFixture()
    defer { f.remove() }
    let folder = try await LocalCopyFolder.inspect(f.selected)
    let job = Task {
      try await ExportFile.$intercept.withValue({ at, _ in
        if at == .publishing { withUnsafeCurrentTask { $0?.cancel() } }
      }) {
        try await ConnectionRecord.ExportedOriginal.save(f.bytes, to: f.url, in: folder)
      }
    }
    await #expect(throws: CancellationError.self) { try await job.value }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.selected.path).isEmpty)
  }

  @Test func exportRejectsExchangedParentsAtEveryBoundary() async throws {
    for point in [ExportFile.Point.creating, .writing, .publishing, .published] {
      for link in [true, false] {
        let f = try ExportFixture()
        defer { f.remove() }
        let folder = try await LocalCopyFolder.inspect(f.selected)
        let destination = try ExportFile(f.url, in: folder)
        let digest = try fileDigest(f.source)
        ExportFile.$intercept.withValue({ at, item in
          guard point == at else { return }
          try f.replace(link: link)
          try f.outside.write(to: item, options: .withoutOverwriting)
        }) {
          #expect(throws: Failure.self) {
            try destination.copy(from: f.source, digest: digest)
          }
        }
        let fm = FileManager.default
        let others = try fm.contentsOfDirectory(atPath: f.selected.path)
        try #require(others.count == 1)
        #expect(try Data(contentsOf: f.selected.appending(path: others[0])) == f.outside)
        let before = try fm.contentsOfDirectory(atPath: f.moved.path)
        if point == .published {
          #expect(before == [f.url.lastPathComponent])
          #expect(try Data(contentsOf: f.moved.appending(path: f.url.lastPathComponent)) == f.bytes)
        } else {
          #expect(before.isEmpty)
        }
        #expect(try Data(contentsOf: f.source) == f.bytes)
      }
    }
  }

  @Test func exportNeverUnlinksSomeoneElsesFile() throws {
    for mode in ["collision", "replace", "cancellation", "mutation", "symlink"] {
      let f = try ExportFixture()
      defer { f.remove() }
      let digest = try fileDigest(f.source)
      let destination = try ExportFile(f.url)
      let escaped = f.alternate.appending(path: "original-temp")
      ExportFile.$intercept.withValue({ point, item in
        guard point == .publishing else { return }
        switch mode {
        case "cancellation": throw CancellationError()
        case "collision": try f.outside.write(to: f.url, options: .withoutOverwriting)
        case "replace":
          try FileManager.default.moveItem(at: item, to: escaped)
          try f.outside.write(to: item, options: .withoutOverwriting)
        case "symlink":
          try FileManager.default.moveItem(at: item, to: escaped)
          try FileManager.default.createSymbolicLink(at: item, withDestinationURL: f.source)
        default:
          let writer = try FileHandle(forWritingTo: item)
          try writer.write(contentsOf: f.outside)
          try writer.close()
        }
      }) {
        #expect(throws: (any Error).self) {
          try destination.copy(from: f.source, digest: digest)
        }
      }
      let fm = FileManager.default
      let remaining = try fm.contentsOfDirectory(atPath: f.selected.path)
      if mode == "collision" {
        #expect(remaining == [f.url.lastPathComponent])
        #expect(try Data(contentsOf: f.url) == f.outside)
      } else if mode == "replace" || mode == "symlink" {
        try #require(remaining.count == 1 && remaining[0].hasSuffix(".partial"))
        let kept = f.selected.appending(path: remaining[0])
        #expect(try Data(contentsOf: kept) == (mode == "symlink" ? f.bytes : f.outside))
        #expect(try Data(contentsOf: escaped) == f.bytes)
      } else {
        #expect(remaining.isEmpty)
      }
      #expect(try Data(contentsOf: f.source) == f.bytes)
    }
  }

  @Test func exportRequiresTheSameFileAndTheOriginalAttributes() async throws {
    let f = try ExportFixture()
    defer { f.remove() }
    try AttributeFixture.attach(f.source)
    let first = try EditSession.InspectedFile(f.source, metadata: true)
    let dest = try ExportFile(f.url)
    let fm = FileManager.default
    let other = f.root.appending(path: "same-data")
    try fm.copyItem(at: f.source, to: other)
    #expect(throws: Failure.self) {
      try dest.copy(from: other, digest: first.digest, metadata: true, inspected: first)
    }
    #expect(!fm.fileExists(atPath: f.url.path))
    let left = try FileHandle(forReadingFrom: f.source)
    defer { try? left.close() }
    let right = try FileHandle(forReadingFrom: other)
    defer { try? right.close() }
    for file in [f.source, other] {
      try #require(removexattr(file.path, "org.mountly.example", XATTR_NOFOLLOW) == 0)
    }
    try MacMetadata.verifyCopy(from: left.fileDescriptor, to: right.fileDescriptor)
    #expect(throws: Failure.self) {
      try MacMetadata.verifyCopy(
        from: left.fileDescriptor, to: right.fileDescriptor, expected: first.attributes)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.selected.path).isEmpty)
  }

  @Test(arguments: [true, false])
  func cancelStreamedExportBeforeTheLastBlock(_ metadata: Bool) async throws {
    let f = try ExportFixture()
    defer { f.remove() }
    let size = (16 << 20) + 487
    try Data(repeating: 0x7e, count: size).write(to: f.source)
    if metadata { try AttributeFixture.attach(f.source) }
    let digest = try fileDigest(f.source)
    let folder = try await LocalCopyFolder.inspect(f.selected)
    let bytes = Mutex(Int64(0))
    let writing = Task {
      try ExportFile.$disableClone.withValue(true) {
        try ExportFile.$copied.withValue({ count in
          bytes.withLock { $0 = max($0, count) }
          if count > 0 { withUnsafeCurrentTask { $0?.cancel() } }
        }) {
          try ExportFile(f.url, in: folder).copy(
            from: f.source, digest: digest, metadata: metadata)
        }
      }
    }
    await #expect(throws: CancellationError.self) { try await writing.value }
    let stopped = bytes.withLock { $0 }
    print("Cancelled export after", stopped, "of", size, "bytes, metadata", metadata)
    #expect(stopped > 0 && stopped < size)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.selected.path).isEmpty)
    #expect(try fileDigest(f.source) == digest)
    try ExportFile.$disableClone.withValue(true) {
      try ExportFile(f.url, in: folder).copy(from: f.source, digest: digest, metadata: metadata)
    }
    #expect(try fileDigest(f.url) == digest)
    if metadata { try AttributeFixture.verify(f.url) }
  }

  @Test func exportPreservesTagsAndForksOnCloneAndStreamedCopy() async throws {
    let f = try ExportFixture()
    defer { f.remove() }
    try AttributeFixture.attach(f.source)
    let digest = try fileDigest(f.source)
    let folder = try await LocalCopyFolder.inspect(f.selected)
    for fallback in [true, false] {
      let url = f.selected.appending(path: fallback ? "streamed" : "automatic")
      try ExportFile.$disableClone.withValue(fallback) {
        try ExportFile(url, in: folder).copy(from: f.source, digest: digest, metadata: true)
      }
      #expect(try fileDigest(url) == digest)
      try AttributeFixture.verify(url)
    }
    try ExportFile(f.url, in: folder).copy(from: f.source, digest: digest)
    #expect(try fileDigest(f.url) == digest)
    #expect(try MacMetadata.inspect(f.url).isEmpty)
  }
#endif

@Test func exportApprovalSurvivesThePanelButNeverAdoptsAReplacement() async throws {
  let f = try ExportFixture()
  defer { f.remove() }
  var profile = Profile()
  profile.kind = .s3
  profile.readOnly = false
  let journal = try Journal(
    profile: profile, path: "a/b", size: Int64(f.bytes.count), version: "", base: f.root)
  try f.bytes.write(to: journal.file)
  try journal.beginUpload(fileDigest(journal.file))
  let record = try PendingUpload(folder: journal.folder)
  let payload = try RecoveryPayload(folder: journal.folder, profile: profile.id)
  let archive = try await MacArchive.prepare(f.source)
  let backup = try SettingsArchive(connections: [], performance: SettingsArchive.defaults)
  let settings = try await ExportFile.inspect(f.url)
  let folder = try await LocalCopyFolder.inspect(f.selected)
  try f.replace(link: true)
  #expect(throws: Failure.self) { try record.export(to: f.url, in: folder) }
  await #expect(throws: Failure.self) { try await payload.save(to: f.url, in: folder) }
  await #expect(throws: Failure.self) { try await archive.save(to: f.url, in: folder) }
  #expect(throws: Failure.self) { try backup.save(settings) }
  #expect(try FileManager.default.contentsOfDirectory(atPath: f.moved.path).isEmpty)
  #expect(try FileManager.default.contentsOfDirectory(atPath: f.alternate.path).isEmpty)
  #expect(try Data(contentsOf: journal.file) == f.bytes)
  #expect(try PendingUpload(folder: journal.folder) == record)
}

@Test func exportHoldingACopyRejectsAChangedConfirmation() async throws {
  for replaced in ["parent", "file", "bytes"] {
    let f = try ExportFixture()
    defer { f.remove() }
    try f.bytes.write(to: f.url)
    let folder = try await LocalCopyFolder.inspect(f.selected)
    let chosen = try await EditSession.RetainedCopy.select(f.url, in: folder)
    try chosen.validate()
    switch replaced {
    case "parent":
      try f.replace(link: false)
      try FileManager.default.linkItem(
        at: f.moved.appending(path: f.url.lastPathComponent), to: f.url)
    case "file": try f.bytes.write(to: f.url, options: .atomic)
    default:
      let writer = try FileHandle(forWritingTo: f.url)
      try writer.write(contentsOf: f.outside)
      try writer.close()
    }
    #expect(throws: Failure.self) { try chosen.validate() }
  }
}

@Test func exportHasOneWinnerWhenTwoWritersPickTheSameName() async throws {
  let f = try ExportFixture()
  defer { f.remove() }
  let folder = try await LocalCopyFolder.inspect(f.selected)
  let left = try ExportFile(f.url, in: folder)
  let right = try ExportFile(f.url, in: folder)
  let other = f.alternate.appending(path: "source")
  try f.outside.write(to: other)
  let winners = await withTaskGroup(of: Data?.self, returning: [Data].self) { group in
    for (target, source, expected) in [(left, f.source, f.bytes), (right, other, f.outside)] {
      group.addTask {
        do {
          try target.copy(from: source, digest: fileDigest(source))
          return expected
        } catch {
          return nil
        }
      }
    }
    var saved = [Data]()
    for await result in group { if let result { saved.append(result) } }
    return saved
  }
  try #require(winners.count == 1)
  #expect(try Data(contentsOf: f.url) == winners[0])
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: f.selected.path) == [
      f.url.lastPathComponent
    ])
}
