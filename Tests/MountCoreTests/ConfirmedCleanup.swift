import Foundation
import Testing

@testable import MountCore

private struct ConfirmationFixture {
  let root: URL
  let journal: Journal
  let bytes = Data("approved".utf8)
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var profile = Profile()
    profile.kind = .s3
    journal = try Journal(
      profile: profile, path: "file", size: Int64(bytes.count), version: "", base: root)
    try bytes.write(to: journal.file)
    try journal.beginUpload(fileDigest(journal.file))
  }
  func finish() { try? FileManager.default.removeItem(at: root) }
}

@Test func confirmationPreservesLocalChanges() throws {
  for atomic in [false, true] {
    let f = try ConfirmationFixture()
    defer { f.finish() }
    let staged = f.journal.file
    #expect(try f.journal.files.verifiedDigest(staged) == fileDigest(staged))
    let before = try staged.resourceValues(forKeys: [.contentModificationDateKey])
    let later = Data("revision".utf8)
    if atomic {
      try later.write(to: staged, options: .atomic)
    } else {
      let writer = try FileHandle(forWritingTo: staged)
      try writer.write(contentsOf: later)
      try writer.close()
    }
    try FileManager.default.setAttributes(
      [.modificationDate: try #require(before.contentModificationDate)], ofItemAtPath: staged.path)
    try f.journal.confirmed()
    #expect((try? Data(contentsOf: staged)) == later)
    #expect((try? PendingUpload(folder: f.journal.folder).state) == "confirmed")
  }
}

@Test func confirmationPreservesUnrelatedFiles() throws {
  let extra = Data("unrelated".utf8)
  for name in [
    "other.txt", ".hidden", "previous.plist", "writer.lock", "multipart.plist", "locations.plist",
  ] {
    let f = try ConfirmationFixture()
    defer { f.finish() }
    let file = f.journal.folder.appendingPathComponent(name)
    try extra.write(to: file, options: .withoutOverwriting)
    try f.journal.confirmed()
    #expect((try? Data(contentsOf: file)) == extra)
    #expect((try? Data(contentsOf: f.journal.file)) == f.bytes)
    #expect((try? PendingUpload(folder: f.journal.folder).state) == "confirmed")
  }
}

@Test func confirmationPreservesNewAttributes() throws {
  let f = try ConfirmationFixture()
  defer { f.finish() }
  let file = f.journal.file
  _ = try f.journal.files.verifiedDigest(file)
  let attr = "io.github.thiagomiranda3.Mountly.fixture"
  let data = Data("added during transfer".utf8)
  let result = data.withUnsafeBytes {
    setxattr(file.path, attr, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
  }
  try #require(result == 0)
  try f.journal.confirmed()
  #expect(try PendingUpload(folder: f.journal.folder).state == "confirmed")
  #expect(try Data(contentsOf: file) == f.bytes)
  var observed = Data(count: data.count)
  let count = observed.withUnsafeMutableBytes {
    getxattr(file.path, attr, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
  }
  #expect(count == data.count && observed == data)
}

@Test func confirmationRemovesOnlyItsOwnJournal() throws {
  let f = try ConfirmationFixture()
  defer { f.finish() }
  try f.journal.confirmed()
  #expect(!FileManager.default.fileExists(atPath: f.journal.folder.path))
}

@Test func confirmationPreservesSwappedWorkspace() throws {
  let f = try ConfirmationFixture()
  defer { f.finish() }
  let fm = FileManager.default
  let folder = f.journal.folder
  let relocated = f.root.appendingPathComponent("old")
  try fm.moveItem(at: folder, to: relocated)
  try fm.copyItem(at: relocated, to: folder)
  let database = folder.appendingPathComponent("journal.sqlite")
  let bytes = try Data(contentsOf: database)
  #expect(throws: Failure.self) { try f.journal.confirmed() }
  #expect(try PendingUpload(folder: folder).state == "uploading")
  #expect(try Data(contentsOf: database) == bytes)
  #expect(try Data(contentsOf: f.journal.file) == f.bytes)
  #expect(try Data(contentsOf: relocated.appendingPathComponent("upload.data")) == f.bytes)
}

@Test func confirmationPreservesChangedReceiptsAndSharedFiles() throws {
  for mode in 0..<5 {
    let f = try ConfirmationFixture()
    defer { f.finish() }
    let fm = FileManager.default
    let receipt = f.journal.folder.appendingPathComponent("payload.plist")
    let extra = f.root.appendingPathComponent("work")
    let important = Data("retained".utf8)
    try important.write(to: extra)
    let verified = try f.journal.files.verifiedDigest(f.journal.file)
    #expect(try verified == fileDigest(f.journal.file))
    switch mode {
    case 0: try important.write(to: receipt, options: .atomic)
    case 1: try fm.linkItem(at: f.journal.file, to: f.root.appendingPathComponent("link"))
    case 2:
      try fm.removeItem(at: f.journal.file)
      try fm.createSymbolicLink(at: f.journal.file, withDestinationURL: extra)
    case 3:
      try fm.removeItem(at: receipt)
      try fm.createSymbolicLink(at: receipt, withDestinationURL: extra)
    default:
      let added = f.journal.folder.appendingPathComponent("subfolder")
      try fm.createDirectory(at: added, withIntermediateDirectories: false)
      try important.write(to: added.appendingPathComponent("content"))
    }
    try f.journal.confirmed()
    #expect(try PendingUpload(folder: f.journal.folder).state == "confirmed")
    #expect(try Data(contentsOf: extra) == important)
    if mode == 0 { #expect(try Data(contentsOf: receipt) == important) }
    if mode == 4 {
      #expect(
        try Data(contentsOf: f.journal.folder.appendingPathComponent("subfolder/content"))
          == important)
    }
  }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
  func integrityLateLocalEditAfterPublication() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    for (kind, port) in zip(fixtureProviders, ports) {
      var p = Profile()
      p.kind = kind
      p.name = "Late edits"
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.root = "External-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      } else {
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        try Remote(Account(p, secret: "test-only")).mkdir("LateEdits")
      }
      p.root = p.root.appendingRemote("LateEdits")
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let account = Account(p, secret: "test-only")
      let storage = try Storage(account)
      let independent = try Storage(account)
      let path = "work"
      let job = try Journal(profile: p, path: path, size: 8, version: "", base: root)
      let sent = Data("approved".utf8)
      let later = Data("revision".utf8)
      try sent.write(to: job.file)
      let digest = try fileDigest(job.file)
      try job.beginUpload(digest)
      try await storage.observeWriteStages { stage in
        if stage == "verifying" { try? later.write(to: job.file) }
      }
      let result = try await storage.apply(
        .put(job.file, nil), to: path, expected: digest, journal: job)
      try #require(result != nil)
      let operations = await storage.statistics().requests
      try job.confirmed()
      #expect(await storage.statistics().requests == operations)
      let remote = try await independent.stat(path)
      #expect(try await independent.read(path, entry: remote, at: 0, count: sent.count) == sent)
      let pending = try PendingUpload(folder: job.folder)
      #expect(pending.state == "confirmed" && !pending.canRecover)
      #expect(try Data(contentsOf: job.file) == later)
      let dest = root.appendingPathComponent("export-" + kind.rawValue)
      #expect(try !pending.export(to: dest))
      #expect(try Data(contentsOf: dest) == later)
      print("PASS late local edit retained separately after remote confirmation", kind)
    }
  }
#endif
