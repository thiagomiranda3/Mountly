import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private func storageForLease() throws -> Storage {
    var p = Profile()
    p.name = "Fixture"
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.kind = .dav
    p.port = 9999
    p.allowPlain = true
    p.readOnly = false
    p.localEdits = true
    return try Storage(Account(p, secret: "fixture-only"))
  }

  @Test(arguments: [true, false])
  func sharedEditReadReleasesRetainedDescriptor(onFailure: Bool) throws {
    let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let original = Data("kept".utf8)
    try original.write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    func claim() -> ExclusiveLease? {
      let fd = Darwin.open(path.path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
      return fd < 0 ? nil : ExclusiveLease(fd)
    }
    var retained: Int32 = -1
    defer { if retained >= 0 { Darwin.close(retained) } }
    do {
      let data = try withSharedReadLock(at: path.path) { fd -> Data in
        let flags = fcntl(fd, F_GETFD)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)
        retained = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        try #require(retained >= 0)
        #expect(claim() == nil)
        #expect(withSharedReadLock(at: path.path) { _ in true } == true)
        if onFailure { throw CancellationError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try #require(try handle.read(upToCount: 1024))
      }
      #expect(!onFailure && data == original)
    } catch is CancellationError {
      #expect(onFailure)
    }
    let exclusive = try #require(claim())
    #expect(withSharedReadLock(at: path.path) { _ in true } == nil)
    exclusive.finish()
    #expect(try Data(contentsOf: path) == original)
  }

  @Test func sessionReopensWithoutWaitingForDuplicatedDescriptors() throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = try storageForLease()
    func openSession() throws -> EditSession {
      try EditSession(storage: storage, base: root, journals: root)
    }
    for _ in 0..<32 {
      let incidental: Int32
      do {
        let session = try openSession()
        incidental = session.duplicateSessionLock()
        try #require(incidental >= 0)
        #expect(throws: Failure.self) { try openSession() }
        withExtendedLifetime(session) {}
      }
      defer { close(incidental) }
      let reopened = try openSession()
      #expect(throws: Failure.self) { try openSession() }
      withExtendedLifetime(reopened) {}
    }
  }

  @Test func multipartReopensWithoutWaitingForDuplicatedDescriptors() throws {
    let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([1, 2, 3]).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    let lease = try #require(MultipartRecord.lock(path))
    let incidental = lease.duplicateForTest()
    try #require(incidental >= 0)
    defer { close(incidental) }
    #expect(MultipartRecord.lock(path) == nil)
    lease.finish()
    let next = try #require(MultipartRecord.lock(path))
    #expect(MultipartRecord.lock(path) == nil)
    withExtendedLifetime(next) {}
    #expect(try Data(contentsOf: path) == Data([1, 2, 3]))
  }

  func observeIndependentEditLocks(in root: URL, checkpoint: (String) async throws -> Void)
    async throws
  {
    let storage = try storageForLease()
    func openSession() throws -> EditSession {
      try EditSession(storage: storage, base: root, journals: root)
    }
    let retained: Int32
    do {
      let session = try openSession()
      retained = session.duplicateSessionLock()
      try #require(retained >= 0)
      try await checkpoint("editing")
      withExtendedLifetime(session) {}
    }
    defer { close(retained) }
    try await checkpoint("editReleased")
    #expect(throws: Failure.self) { try openSession() }
    try await checkpoint("editBlocked")
    let reopened = try openSession()
    let file = root.appendingPathComponent("upload.data")
    try Data([2, 3]).write(to: file)
    let active = try #require(MultipartRecord.lock(file))
    let reference = active.duplicateForTest()
    try #require(reference >= 0)
    defer { close(reference) }
    try await checkpoint("uploading")
    active.finish()
    try await checkpoint("uploadReleased")
    active.finish()
    #expect(MultipartRecord.lock(file) == nil)
    try await checkpoint("uploadBlocked")
    let last = try #require(MultipartRecord.lock(file))
    withExtendedLifetime((reopened, last)) {}
    print("PASS independent edit session and multipart guards with retained descriptors")
  }
#endif
