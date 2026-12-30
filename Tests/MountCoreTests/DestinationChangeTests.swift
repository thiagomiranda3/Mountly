import Foundation
import Testing

@testable import MountCore

@Test func destinationChangePreservesPendingFilesAndExactSpelling() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  let disks = base.appendingPathComponent("Disks")
  let uploads = base.appendingPathComponent("Pending")
  var p = Profile()
  p.kind = .s3
  p.name = "Draft"
  p.port = 443
  p.root = "Café/Relatórios"
  p.user = "key"
  p.bucket = "reports"
  func validate(_ candidate: Profile) throws {
    try candidate.validate()
    try candidate.checkDestinationChange(from: p, disks: disks, uploads: uploads)
  }
  var equivalent = p
  equivalent.root = p.root.decomposedStringWithCanonicalMapping
  #expect(equivalent.root == p.root)
  #expect(!equivalent.root.utf8.elementsEqual(p.root.utf8))
  try validate(equivalent)
  let changes: [(inout Profile) -> Void] = [
    { $0 = equivalent }, { $0.region = "sa-east-1" }, { $0.root = "elsewhere" },
    { $0.bucket = "archive" }, { $0.host = "another.example" }, { $0.port = 9443 },
    { $0.user = "another" }, { $0.allowPlain = true },
    {
      $0.user = "123456789012"
      $0.awsProfile = "prod"
    },
  ]
  let original = Data("Original".utf8)
  for target in [disks, uploads] {
    let folder = target.appendingPathComponent(p.id.uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let local = folder.appendingPathComponent(target == disks ? "writes.shadow" : "new")
    try original.write(to: local)
    for change in changes {
      var candidate = p
      change(&candidate)
      try candidate.validate()
      #expect(throws: Failure.self) { try validate(candidate) }
    }
    var renamed = p
    renamed.name = "Other name"
    renamed.readOnly = false
    renamed.catalogRevision = UUID()
    renamed.auto = true
    try validate(renamed)
    #expect(try Data(contentsOf: local) == original)
    try fm.removeItem(at: local)
    try validate(equivalent)
  }
}

@Test func destinationChangeProtectsOrphanedEditsAndBusyOrRedirectedFolders() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  let id = UUID()
  let disk = base.appendingPathComponent(id.uuidString)
  func occupied() throws -> Bool { try EditSession.hasStoredFiles(id, base: base) }
  let lock = disk.appendingPathComponent("session.lock")
  let originals = disk.appendingPathComponent("Originals")
  try fm.createDirectory(at: originals, withIntermediateDirectories: true)
  try Data().write(to: lock)
  try Data().write(to: disk.appendingPathComponent(".DS_Store"))
  #expect(try !occupied())
  do {
    let fd = Darwin.open(lock.path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    try #require(fd >= 0)
    let lease = ExclusiveLease(fd)
    // Simulate a worker retaining the descriptor past the end of the edit session.
    let retained = fcntl(fd, F_DUPFD_CLOEXEC, 0)
    try #require(retained >= 0)
    defer { Darwin.close(retained) }
    #expect(try occupied())
    lease.finish()
    #expect(try !occupied())
  }
  #expect(try !occupied())
  for name in [
    "base.plist", "versions.plist", "drafts.plist", "writes.shadow", "Originals/bytes", "unknown",
  ] {
    let file = disk.appendingPathComponent(name)
    try Data("keep".utf8).write(to: file)
    #expect(try occupied())
    try fm.removeItem(at: file)
    #expect(try !occupied())
  }
  try fm.removeItem(at: originals)
  try fm.createSymbolicLink(at: originals, withDestinationURL: disk)
  #expect(throws: Failure.self) { try occupied() }
  try fm.removeItem(at: originals)
  try fm.removeItem(at: lock)
  try fm.createSymbolicLink(at: lock, withDestinationURL: disk)
  #expect(try occupied())
  let moved = base.appendingPathComponent("retained")
  try fm.moveItem(at: disk, to: moved)
  try fm.createSymbolicLink(at: disk, withDestinationURL: moved)
  #expect(throws: Failure.self) { try occupied() }
}
