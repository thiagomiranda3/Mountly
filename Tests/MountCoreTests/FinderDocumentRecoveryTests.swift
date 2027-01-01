#if DEBUG
  import CryptoKit
  import Foundation
  import Testing

  @testable import MountCore

  private let wrapper = "W/(A Document Being Saved By Tests)"
  private struct Drafts {
    let profile: Profile
    let text: Journal
    let attributes: Journal

    init(
      _ root: URL, profile: Profile = Profile(), sibling: Profile? = nil, name: String = "A.txt",
      metadataName: String? = nil, revision: String = "edited", body: Data? = nil
    ) throws {
      self.profile = profile
      func log(_ p: Profile, _ name: String, _ data: Data) throws -> Journal {
        let journal = try Journal(
          profile: p, path: wrapper + "/" + name, size: Int64(data.count), version: "",
          base: root.appending(path: "Pending"))
        let out = try JournalWriter(journal)
        try out.write(contentsOf: data)
        try out.finish()
        let digest = try journal.files.verifiedDigest(journal.file)
        try journal.beginUpload(digest)
        try journal.awaitDocument("W/" + name, digest: digest)
        return journal
      }
      text = try log(profile, name, Data(revision.utf8))
      attributes = try log(
        sibling ?? profile, metadataName ?? "._" + name,
        body ?? checkpointSample(key: "org.mountly.revision", payload: Data(revision.utf8)))
    }

    func records() throws -> (PendingUpload, PendingUpload) {
      try text.pairDocument(with: attributes, for: profile)
      return (try PendingUpload(folder: text.folder), try PendingUpload(folder: attributes.folder))
    }
  }

  private func sandbox() throws -> URL {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  @Test func finderDocumentRecoveryBindsTwoAttemptsAndTheirVisibleAttributes() async throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = Profile()
    let folder = try await LocalCopyFolder.inspect(root)
    let attempts = try ["first", "second"].map { value in
      try Drafts(root, profile: p, revision: value).records()
    }
    for (index, (item, metadata)) in attempts.enumerated() {
      #expect(item.pairedDocument == "W/A.txt" && item.attributesOfDocument == nil)
      #expect(metadata.pairedDocument == nil && metadata.attributesOfDocument == "W/A.txt")
      #expect(metadata.attributesCopyName == "A.txt.appledouble")
      #expect(!item.canRecover && !metadata.canRecover)
      #expect(item.description != metadata.description)
      let target = root.appending(path: "Recovered \(index)")
      #expect(throws: Failure.self) { try metadata.exportDocument(to: target, in: folder) }
      try item.exportDocument(to: target, in: folder)
      let expected = Data((index == 0 ? "first" : "second").utf8)
      let content = target.appending(path: "A.txt")
      let attributes = target.appending(path: "A.txt.appledouble")
      #expect(try Data(contentsOf: content) == expected)
      #expect(try Data(contentsOf: attributes) == Data(contentsOf: metadata.file))
      #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).count == 2)
      #expect(throws: Failure.self) { try item.exportDocument(to: target, in: folder) }
      #expect(try Data(contentsOf: content) == expected)
      #expect(try PendingUpload(folder: item.id) == item)
      #expect(try PendingUpload(folder: metadata.id) == metadata)
    }
    #expect(throws: Failure.self) {
      try FinderDocumentReceipt(document: attempts[0].0, attributes: attempts[1].1)
    }
  }

  @Test func finderDocumentRecoveryPreservesIndividualExportsWhenOneMemberChanges() async throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try await LocalCopyFolder.inspect(root)
    let (item, metadata) = try Drafts(root).records()
    let target = root.appending(path: "Together")
    for member in [item, metadata] {
      let held = try Journal.lease(member.id)
      _ = withExtendedLifetime(held) {
        #expect(throws: Failure.self) { try item.exportDocument(to: target, in: folder) }
      }
      #expect(!FileManager.default.fileExists(atPath: target.path))
    }
    for name in [".invisible", "Package.app", "Wrong.rtfd"] {
      let path = root.appending(path: name)
      #expect(throws: Failure.self) { try item.exportDocument(to: path, in: folder) }
      #expect(!FileManager.default.fileExists(atPath: path.path))
    }
    let pending = root.appending(path: "Pending")
    let inside = try await LocalCopyFolder.inspect(pending)
    #expect(throws: Failure.self) {
      try item.exportDocument(to: pending.appending(path: "Here"), in: inside)
    }
    let peer = Data("occupied".utf8)
    try peer.write(to: target, options: .withoutOverwriting)
    #expect(throws: Failure.self) { try item.exportDocument(to: target, in: folder) }
    #expect(try Data(contentsOf: target) == peer)
    try FileManager.default.removeItem(at: target)
    let before = try Data(contentsOf: metadata.file)
    var tampered = before
    tampered[512] ^= 1
    try tampered.write(to: metadata.file)
    #expect(throws: Failure.self) { try item.exportDocument(to: target, in: folder) }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    try FileManager.default.removeItem(at: metadata.id)
    #expect(throws: Failure.self) { try item.exportDocument(to: target, in: folder) }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    let single = root.appending(path: "Just text")
    try #require(try item.export(to: single))
    #expect(try Data(contentsOf: single) == Data("edited".utf8))
  }

  @Test func finderDocumentRecoveryRejectsMixedFoldersProfilesSpellingAndFormat() throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    let profile = Profile()
    var changed = profile
    changed.root = "Another"
    for drafts in try [
      Drafts(root, profile: profile, sibling: Profile()),
      Drafts(root, profile: profile, sibling: changed),
      Drafts(root, name: "café.txt", metadataName: "._cafe\u{301}.txt"),
      Drafts(root, metadataName: "._B.txt"),
      Drafts(root, body: Data(repeating: 0, count: 4096)),
      Drafts(root, body: checkpointSample().dropLast()),
    ] {
      #expect(throws: Failure.self) { try drafts.records() }
      for log in [drafts.text, drafts.attributes] {
        let item = try PendingUpload(folder: log.folder)
        #expect(item.pairedDocument == nil && item.attributesOfDocument == nil)
        #expect(item.documentDestination != nil && !item.canRecover)
      }
    }
    let first = try Drafts(root, profile: profile)
    let second = try Drafts(root.appending(path: "Elsewhere"), profile: profile)
    #expect(throws: Failure.self) {
      try first.text.pairDocument(with: second.attributes, for: profile)
    }
  }

  @Test func finderDocumentRecoveryAvoidsHiddenAndOverlongNames() async throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try await LocalCopyFolder.inspect(root)
    for name in [
      ".env", String(repeating: "m", count: 249), "." + String(repeating: "x", count: 252),
    ] {
      let (item, attributes) = try Drafts(root, name: name).records()
      let target = root.appending(path: "Recovered \(name.utf8.count)")
      try item.exportDocument(to: target, in: folder)
      let outputs = try FileManager.default.contentsOfDirectory(atPath: target.path)
      #expect(outputs.count == 2 && outputs.allSatisfy { !$0.hasPrefix(".") && validComponent($0) })
      let metadata = try #require(attributes.attributesCopyName)
      #expect(outputs.contains(metadata) && metadata.hasSuffix(".appledouble"))
      #expect(
        try Data(contentsOf: target.appending(path: metadata)) == Data(contentsOf: attributes.file))
    }
  }

  @Test func finderDocumentRecoveryWithdrawsOnlyTheClosedSiblingOfOneSave() async throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    for mode in ["open", "failed", "session", "attempt", "unknown", "reopened", "changed", "ok"] {
      let drafts = try Drafts(root)
      let proof = try #require(FinderSaveFolder(wrapper))
      let folder = try #require(FinderSaveFolder(wrapper))
      let path = wrapper + "/._A.txt"
      let locks = FinderLocks()
      let target = "W/A.txt"
      var main = FinderLocks.File(
        path: wrapper + "/A.txt", entry: Entry(name: "A.txt", size: 6),
        digest: try drafts.text.files.verifiedDigest(drafts.text.file),
        session: 1, initial: false, origin: .created)
      main.document = FinderDocumentSave.Stage(drafts.text, proposed: target, folder: proof)
      let session: UInt64 = mode == "session" ? 2 : 1
      let empty = FinderLocks.File(
        path: path, entry: Entry(name: "._A.txt"), digest: Data(SHA256.hash(data: Data())),
        session: session, initial: true)
      try await locks.remember(path, creation: empty)
      let lock = try await locks.acquire(path, nil, native: true)
      let update = try await locks.begin(path, lock.token, native: true, request: UUID())
      var attributes = FinderLocks.File(
        path: path, entry: Entry(name: "._A.txt", size: 4096),
        digest: try drafts.attributes.files.verifiedDigest(drafts.attributes.file),
        session: session, initial: false)
      let stage = FinderDocumentSave.Stage(
        drafts.attributes, proposed: "W/._A.txt",
        folder: mode == "unknown" ? nil : (mode == "attempt" ? folder : proof))
      attributes.document = stage
      try await locks.confirm(path, update: #require(update), result: attributes)
      if mode != "open" { try await locks.release(path, lock.token, failed: mode == "failed") }
      if mode == "reopened" { _ = try await locks.acquire(path, nil, native: true) }
      let result = await locks.failedDocumentAttributes(
        main, target: mode == "changed" ? "W/B.txt" : target)
      if mode == "ok" {
        #expect(result?.folder == drafts.attributes.folder)
        #expect(stage.take() == nil)
        #expect(await locks.failedDocumentAttributes(main, target: target) == nil)
        await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
      } else {
        #expect(result == nil, "Took a live or unrelated journal in \(mode)")
        #expect(stage.take()?.folder == drafts.attributes.folder)
      }
    }
  }
#endif
