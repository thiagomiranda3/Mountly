import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func finderAtomicCompanionRejectsMissingOrAmbiguousDescriptors() throws {
  let original = checkpointSample(key: "org.mountly.example", payload: Data([1, 2, 3]))
  let size = Int64(original.count)
  #expect(FinderAtomicCompanion.recognizes(original, size: size))
  #expect(FinderAtomicCompanion.recognizes(original.prefix(50), size: size))
  for index in [0, 4, 8, 24, 25, 26, 30, 34, 38, 42, 46] {
    var wrong = original
    wrong[index] ^= 1
    #expect(!FinderAtomicCompanion.recognizes(wrong, size: size))
  }
  #expect(!FinderAtomicCompanion.recognizes(original.prefix(49), size: size))
  #expect(!FinderAtomicCompanion.recognizes(original, size: size - 1))
  #expect(!FinderAtomicCompanion.recognizes(original, size: size + 1))
  #expect(FinderAtomicCompanion.main("Parent/._Document") == "Parent/Document")
  for invalid in ["Parent/._", "Parent/._.", "Parent/._..", "Parent/._._file", "Document"] {
    #expect(FinderAtomicCompanion.main(invalid) == nil)
  }
}

@Test func finderAtomicCompanionIsBoundToOneExactSaveAndOneSession() async throws {
  let doc = "Work/Notes"
  let name = "Work/._Notes"
  let archive = "Work/Mountly-backup-" + UUID().uuidString
  let data = Data("New".utf8)
  let original = Data(SHA256.hash(data: Data("Old".utf8)))
  let published = Data(SHA256.hash(data: data))
  let attachment = checkpointSample()
  let hash = Data(SHA256.hash(data: attachment))
  let proof = FinderAtomicCompanion.Witness(
    entry: Entry(name: "._Notes", size: Int64(attachment.count)), digest: hash)
  for kind in ["missing", "refused", "complete", "closed", "superseded", "reopened", "new"] {
    let claim = try #require(
      FinderAtomicCompanion(
        document: doc, backup: archive, original: original, published: published,
        witness: kind == "missing" ? nil : proof))
    let locks = FinderLocks()
    let open = try await locks.acquire(doc, nil, native: true)
    let file = FinderLocks.File(
      path: doc, entry: Entry(name: "Notes", size: Int64(data.count)), digest: published,
      session: 3,
      initial: false, origin: .written, retirement: kind == "new" ? .blocked : .pending(claim))
    try await locks.pin(doc, token: open.token, original: file)
    await #expect(throws: Failure.self) { try await locks.beginCompanion(name, session: 4) }
    #expect(try await locks.beginCompanion("Other/._Notes", session: 3) == nil)
    await #expect(throws: Failure.self) {
      try await locks.beginCompanion(name, session: 3, unconditional: false)
    }
    await #expect(throws: Failure.self) {
      try await locks.beginCompanion(name, session: 3, now: .now + .seconds(601))
    }
    if kind == "closed" || kind == "reopened" {
      try await locks.release(doc, open.token)
      if kind == "reopened" {
        let second = try await locks.acquire(doc, nil, native: true)
        await #expect(throws: Failure.self) { try await locks.beginCompanion(name, session: 3) }
        try await locks.release(doc, second.token)
      }
      await #expect(throws: Failure.self) { try await locks.beginCompanion(name, session: 3) }
      #expect(try await locks.beginCompanion(name, session: 3, now: .now + .seconds(601)) == nil)
      continue
    }
    if kind == "superseded" {
      let previous = FinderLocks.File(
        path: name, entry: proof.entry, digest: original, session: 3, initial: false)
      try await locks.closedAfterWrite(name, file: previous)
    }
    if kind == "missing" || kind == "superseded" || kind == "new" {
      await #expect(throws: Failure.self) { try await locks.beginCompanion(name, session: 3) }
    } else {
      let start = try await locks.beginCompanion(name, session: 3)
      let transfer = try #require(start)
      #expect(transfer.file?.digest == hash && transfer.companion === claim)
      #expect(transfer.target == FinderAtomicCompanion.sidecar(archive))
      for held in [doc, name, transfer.target] {
        await #expect(throws: Failure.self) { try await locks.mutation(held, open.token) }
      }
      if kind == "complete" {
        let entry = Entry(name: try #require(transfer.target.remoteName), size: proof.entry.size)
        try transfer.confirm(transfer.target, entry: entry)
        try await locks.finishMove(transfer)
        #expect(try await locks.mutation(transfer.target, nil)?.digest == hash)
      } else {
        await locks.cancelMove(transfer, failed: true)
      }
      await #expect(throws: Failure.self) { try await locks.mutation(name, nil) }
      await #expect(throws: Failure.self) { try await locks.beginCompanion(name, session: 3) }
    }
    try await locks.release(doc, open.token)
    #expect(try await locks.mutation(doc, nil)?.digest == published)
  }
}
