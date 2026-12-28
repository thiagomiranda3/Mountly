import Foundation
import Testing

@testable import MountCore

func verifyServerCopy(_ client: Storage, account: Account) async throws {
  let source = try await client.stat("simple")
  let unversioned = try await client.objectInfo("simple", entry: source)
  if unversioned.version == nil {
    let sibling = try #require(S3Trash.destination("simple"))
    await #expect(throws: Failure.self) {
      try await client.apply(.recycleS3(sibling, unversioned), to: "simple")
    }
    #expect(try await client.stat("simple") == source)
    #expect(try await client.list("").allSatisfy { $0.name != sibling })
    print("PASS unversioned bucket refused without deletion")
  }
  let initial = await client.statistics()
  try await client.apply(.copyS3("Folder/copy", source), to: "simple")
  let finished = await client.statistics()
  #expect(finished.bytes - initial.bytes == 2 * source.size)
  #expect(try await client.stat("simple") == source)
  let copies = client.transportHealth.operations["COPY"]
  for invalid in ["Folder/existing", "absent/copy", "Folder/copy", "simple", "../outside", "/root"]
  {
    await #expect(throws: Failure.self) {
      try await client.apply(.copyS3(invalid, source), to: "simple")
    }
  }
  var stale = source
  stale.etag = "\"older\""
  await #expect(throws: Failure.self) {
    try await client.apply(.copyS3("Folder/stale", stale), to: "simple")
  }
  #expect(client.transportHealth.operations["COPY"] == copies)
  #if DEBUG
    let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: staged) }
    let other = Data("the other client".utf8)
    try other.write(to: staged)
    try await client.interceptPublication { target in
      guard target == "Folder/late" || target == "Folder/late-move" else { return }
      let writer = Remote(account)
      try writer.call(account.profile.url(target), headers: ["If-None-Match: *"], upload: staged)
    }
    for (name, change) in [
      ("Folder/late", Storage.Change.copyS3("Folder/late", source)),
      ("Folder/late-move", Storage.Change.move("Folder/late-move")),
    ] {
      await #expect(throws: Failure.self) { try await client.apply(change, to: "simple") }
      client.refresh()
      let kept = try await client.stat(name)
      #expect(try await client.read(name, entry: kept, at: 0, count: 100) == other)
      #expect(try await client.stat("simple") == source)
    }
    print("PASS simultaneous S3 create during copy and move, original and competing bytes intact")
  #endif
}
