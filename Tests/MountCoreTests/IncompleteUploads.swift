import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PARTS_TEST"] == "1"))
func abandonedParts() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
  var p = Profile()
  p.name = "Pending"
  p.kind = .s3
  p.user = "fixture"
  p.bucket = "mountly-test"
  p.root = "pending"
  p.host = "127.0.0.1"
  p.port = try #require(Int(ports[3]))
  p.readOnly = false
  p.allowPlain = true
  #if DEBUG
    p.id = try #require(env["MOUNTLY_PARTS_PROFILE"].flatMap(UUID.init(uuidString:)))
    let work = URL(fileURLWithPath: try #require(env["MOUNTLY_PARTS_DIR"]))
    let signal = work.appendingPathComponent("crashed")
    let size = (16 << 20) + 7
    if env["MOUNTLY_PARTS_CRASH"] == "1" {
      let storage = try Storage(Account(p, secret: "test-only"))
      let record = try Journal(
        profile: p, path: "real.bin", size: Int64(size), version: "", base: work)
      try Data(repeating: 83, count: size).write(to: record.file)
      try record.beginUpload(fileDigest(record.file))
      try await storage.interceptPublication { name in
        guard name == "real.bin" else { throw IncompleteUpload.invalid }
        try Data(record.folder.lastPathComponent.utf8).write(to: signal, options: .atomic)
        Darwin._exit(73)
      }
      try await storage.apply(.put(record.file, nil), to: "real.bin")
      Issue.record("Crash did not happen")
      return
    }
    let remote = Remote(Account(p, secret: "test-only"))
    let folder = work.appendingPathComponent(p.id.uuidString).appendingPathComponent(
      try String(contentsOf: signal, encoding: .utf8))
    let crash = try #require(try remote.incomplete(nil, filter: "real.bin").uploads.first)
    let storage = try Storage(Account(p, secret: "test-only"))
    let afterExit = try await storage.reviewUpload(crash, base: work)
    try #require(
      afterExit.origin == .pending && afterExit.parts.count == 3 && afterExit.bytes == Int64(size))
    let replacement = try Storage(Account(p, secret: "test-only"))
    try #require(storage.sessionGeneration == replacement.sessionGeneration)
    await #expect(throws: Failure.self) { try await replacement.abortReviewed(afterExit) }
    #expect(await replacement.statistics().requests == 0)
    try #require(try remote.incomplete(nil, filter: "real.bin").uploads == [crash])
    storage.resetSession()
    let before = await storage.statistics().requests
    await #expect(throws: Failure.self) { try await storage.abortReviewed(afterExit) }
    #expect(await storage.statistics().requests == before)
    let refreshed = try await storage.reviewUpload(crash, base: work)
    try #require(refreshed.parts == afterExit.parts)
    try await storage.abortReviewed(refreshed)
    #expect(try PendingUpload(folder: folder).hasVerifiedPayload())
    print("PASS real process exit before multipart completion, three parts and intact journal")
  #else
    let remote = Remote(Account(p, secret: "test-only"))
  #endif
  let initial = try remote.incomplete(nil)
  #expect(initial.uploads.count == Int(env["MOUNTLY_PARTS_COUNT"] ?? "-1"))
  let page = try remote.incomplete(nil, filter: "café.txt")
  try #require(page.uploads.count == 2 && page.next == nil)
  let local = try #require(page.uploads.first { $0.id == env["MOUNTLY_PENDING_ID"] })
  let other = try #require(page.uploads.first { $0.id != local.id })
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let journal = try Journal(profile: p, path: local.path, size: 5, version: "old", base: base)
  let payload = Data("local".utf8)
  try payload.write(to: journal.file)
  try journal.beginUpload(fileDigest(journal.file))
  let handle = try #require(
    try MultipartRecord.attach(p, path: local.path, file: journal.file, upload: local.id))
  let client = try Storage(Account(p, secret: "test-only"))
  func review(_ item: IncompleteUpload) async throws -> UploadReview {
    try await client.reviewUpload(item, base: base)
  }
  let active = try await review(local)
  #expect(active.origin == .active)
  await #expect(throws: Failure.self) { try await client.abortReviewed(active) }
  handle.finish()
  let unknown = try await review(other)
  #expect(unknown.origin == .unknown && unknown.bytes == 7)
  await #expect(throws: Failure.self) { try await client.abortReviewed(unknown) }
  let plan = try await review(local)
  #expect(plan.origin == .pending && plan.bytes == 5)
  let changed = UploadReview(
    upload: local, parts: [], origin: .pending, journal: journal.folder, session: plan.session)
  await #expect(throws: Failure.self) { try await client.abortReviewed(changed) }
  try Data("other".utf8).write(to: journal.file)
  await #expect(throws: Failure.self) { try await client.abortReviewed(plan) }
  try payload.write(to: journal.file)
  let lease = try #require(MultipartRecord.lock(journal.file))
  await #expect(throws: Failure.self) { try await client.abortReviewed(plan) }
  lease.finish()
  try await client.abortReviewed(plan)
  #expect(try PendingUpload(folder: journal.folder).hasVerifiedPayload())
  print(
    "PASS guarded multipart abort, active lease, changed parts, damaged payload and same-key peer")
}
