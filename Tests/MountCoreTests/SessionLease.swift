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
