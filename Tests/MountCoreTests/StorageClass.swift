import Foundation
import Testing

@testable import MountCore

@Test func storageClassPolicy() throws {
  var p = Profile()
  p.kind = .s3
  #expect(p.uploadClass(replacing: false) == nil)
  p.s3Class = .standardIA
  #expect(p.uploadClass(replacing: false) == .standardIA)
  #expect(p.uploadClass(replacing: true) == nil)
  p.changeClassOnReplacement = true
  #expect(p.uploadClass(replacing: true) == .standardIA)
  p.kind = .dav
  #expect(p.uploadClass(replacing: false) == nil)
  let tags = Data("<Tagging><TagSet/></Tagging>".utf8)
  let original = try S3Metadata(fields: ["content-type": "text/plain"], tags: tags)
  #expect(original.writeHeaders.contains("x-amz-storage-class: STANDARD"))
  let new = original.selecting(.intelligent)
  #expect(
    new.writeHeaders == ["content-type: text/plain", "x-amz-storage-class: INTELLIGENT_TIERING"])
  #expect(throws: Failure.self) {
    try S3Metadata(fields: ["x-amz-storage-class": "STANDARD\r\ninvalid"], tags: tags)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CLASS_TEST"] == "1"))
func storageClassUploads() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
  var p = Profile()
  p.kind = .s3
  p.name = "S3Classes"
  p.bucket = "mountly-test"
  p.host = "127.0.0.1"
  p.port = try #require(Int(ports[3]))
  p.allowPlain = true
  p.user = "fixture"
  p.readOnly = false
  p.root = "classes"
  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  let unavailable = env["MOUNTLY_CLASS_UNAVAILABLE"] == "1"
  if unavailable {
    p.s3Class = .standardIA
    let store = try Storage(Account(p, secret: "test-only"))
    try Data("keep".utf8).write(to: temp)
    do {
      try await store.apply(.put(temp, nil), to: "rejected")
      Issue.record("Fallback after a refused storage class")
    } catch let failure as Failure {
      #expect(failure.status == 400)
    }
    #expect(try Data(contentsOf: temp) == Data("keep".utf8))
  }
  if env["MOUNTLY_MINIO"] == nil && env["MOUNTLY_S3_SERVER"] == nil {
    p.s3Class = .intelligent
    let automatic = try Storage(Account(p, secret: "test-only"))
    try Data("tiering".utf8).write(to: temp)
    let entry = try #require(try await automatic.apply(.put(temp, nil), to: "tiering"))
    #expect(try await automatic.storageClass("tiering", entry: entry) == "INTELLIGENT_TIERING")
  }
  let initial: S3StorageClass = unavailable ? .standard : .standardIA
  for (name, size) in [("small", 43), ("multipart", (16 << 20) + 5)] {
    p.s3Class = initial
    p.changeClassOnReplacement = nil
    let store = try Storage(Account(p, secret: "test-only"))
    try Data(repeating: 65, count: size).write(to: temp)
    let entry = try #require(try await store.apply(.put(temp, nil), to: name))
    #expect(try await store.storageClass(name, entry: entry) == initial.rawValue)
    p.s3Class = .standard
    let keep = try Storage(Account(p, secret: "test-only"))
    try Data(repeating: 66, count: size).write(to: temp)
    let replaced = try #require(try await keep.apply(.put(temp, entry), to: name))
    #expect(try await keep.storageClass(name, entry: replaced) == initial.rawValue)
    await #expect(throws: Failure.self) { try await keep.storageClass(name, entry: entry) }
    p.changeClassOnReplacement = true
    let change = try Storage(Account(p, secret: "test-only"))
    try Data(repeating: 67, count: size).write(to: temp)
    let updated = try #require(try await change.apply(.put(temp, replaced), to: name))
    #expect(try await change.storageClass(name, entry: updated) == "STANDARD")
    print("PASS storage class create, preserve, stale ETag and override", name)
  }
}
