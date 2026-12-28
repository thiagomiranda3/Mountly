import Foundation
import Testing

@testable import MountCore

private func pairOfBuckets() -> (Profile, Profile) {
  var input = Profile()
  input.name = "Origin"
  input.host = "127.0.0.1"
  input.kind = .s3
  input.allowPlain = true
  input.port = 9000
  input.user = "fixture"
  input.bucket = "mountly-test"
  input.root = "outgoing"
  var output = input
  output.name = "Copies"
  output.id = UUID()
  output.bucket = "mountly-copies"
  output.root = "inbox"
  output.readOnly = false
  return (input, output)
}

@Test func bucketCopyOnlyWithinOneIdentityAndService() throws {
  let (input, target) = pairOfBuckets()
  #expect(input.canCopyOnService(to: target))
  for key in 0..<11 {
    var copy = target
    switch key {
    case 0: copy.kind = .dav
    case 1: copy.host = "localhost"
    case 2: copy.user = "different user"
    case 3: copy.port += 1
    case 4: copy.region = "eu-west-1"
    case 5: copy.allowPlain = false
    case 6: copy.readOnly = true
    case 7: copy.bucket = input.bucket
    case 8: copy.awsProfile = "different"
    case 9: copy.localEdits = true
    default: copy.id = input.id
    }
    #expect(!input.canCopyOnService(to: copy))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BUCKET_COPY_TEST"] == "1"))
func serviceCopyPreservesSourceAndConcurrentDestination() async throws {
  var (p, q) = pairOfBuckets()
  let ports = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  p.port = try #require(Int(ports[3]))
  q.port = p.port
  let a = Account(p, secret: "test-only")
  let b = Account(q, secret: "test-only")
  let from = try Storage(a)
  let to = try Storage(b)
  let name = "origem + #.bin"
  let entry = try await from.stat(name)
  let path = "Folder/cópia + #.bin"
  let copy = try BucketCopy(from: from, path: name, entry: entry, to: to, target: path)
  let initial = await from.statistics()
  let initialOut = await to.statistics()
  let output = try await copy.run()
  let final = await from.statistics()
  let finalOut = await to.statistics()
  #expect(final.bytes - initial.bytes == entry.size)
  #expect(finalOut.bytes - initialOut.bytes == entry.size)
  #expect(copy.verificationBytes == 2 * entry.size)
  #expect(to.transportHealth.operations["COPY"] == 1)
  #expect(try await from.stat(name) == entry)
  #expect(try await to.stat(path) == output)
  for bad in ["../bad", "/outside", "missing/sub/file", "Folder/existing", path] {
    await #expect(throws: Failure.self) {
      try await BucketCopy(from: from, path: name, entry: entry, to: to, target: bad).run()
    }
  }
  let empty = try await from.stat("empty")
  let zero = try BucketCopy(from: from, path: "empty", entry: empty, to: to, target: "empty")
  #expect(try await zero.run().size == 0)
  let stale = try BucketCopy(from: from, path: name, entry: entry, to: to, target: "stale")
  from.resetSession()
  await #expect(throws: Failure.self) { try await stale.run() }
  #if DEBUG
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let other = Data("other writer".utf8)
    try other.write(to: file)
    try await to.interceptPublication { destination in
      let writer = Remote(destination == "Folder/late" ? b : a)
      let key = destination == "Folder/late" ? destination : "changing"
      try writer.call(writer.p.url(key), upload: file)
    }
    let late = try BucketCopy(from: from, path: name, entry: entry, to: to, target: "Folder/late")
    await #expect(throws: Failure.self) { try await late.run() }
    let competing = try await to.stat("Folder/late")
    #expect(try await to.read("Folder/late", entry: competing, at: 0, count: 64) == other)
    let changing = try await from.stat("changing")
    let changed = try BucketCopy(
      from: from, path: "changing", entry: changing, to: to, target: "changed")
    await #expect(throws: Failure.self) { try await changed.run() }
    await #expect(throws: Failure.self) { try await to.stat("changed") }
  #endif
  #expect(try await from.stat(name) == entry)
  print(
    "PASS direct S3 bucket copy conditional publication, verified traffic", copy.verificationBytes)
}
