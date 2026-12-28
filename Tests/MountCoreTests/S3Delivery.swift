import Foundation
import Testing

@testable import MountCore

func verifyDelivery(_ account: Account, port: Int) async throws {
  var p = Profile()
  p.name = "Deliver"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.user = "fixture"
  p.allowPlain = true
  p.bucket = "mountly-test"
  p.root = "delivery/" + account.profile.kind.rawValue
  p.readOnly = false
  p.port = port
  let receiver = Account(p, secret: "test-only")
  let source = try Storage(account)
  let destination = try Storage(receiver)
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  func plan(_ name: String, folder: Bool = false) async throws -> S3Delivery {
    try await S3Delivery.review(
      source, path: folder ? "Batch" : "Batch/file", folder: folder, to: destination, target: name,
      base: base)
  }
  let first = try await plan("copy", folder: true)
  #expect(first.count == 3 && first.bytes == 11 && first.largest == 6 && !first.resuming)
  #expect(await source.statistics().bytes == 0)
  #expect(await destination.statistics().bytes == 0)
  await #expect(throws: Failure.self) {
    try await first.run(control: DownloadControl()) { done, _ in
      if done == 5 { source.resetSession() }
    }
  }
  let resume = try await plan("copy", folder: true)
  #expect(resume.resuming)
  let after = try await destination.stat("copy/file")
  #expect(after.size == 5)
  let calls = destination.transportHealth.operations["PUT", default: 0]
  try await resume.run(control: DownloadControl()) { _, _ in }
  #expect(destination.transportHealth.operations["PUT", default: 0] == calls + 2)
  #expect(try fm.contentsOfDirectory(atPath: base.path).isEmpty)
  await #expect(throws: Failure.self) { try await plan("copy", folder: true) }
  let changed = try await plan("changed")
  destination.resetSession()
  await #expect(throws: Failure.self) {
    try await changed.run(control: DownloadControl()) { _, _ in }
  }

  #if DEBUG
    let staged = base.appendingPathComponent("delivery")
    let competitor = base.appendingPathComponent("other")
    try Data("first".utf8).write(to: staged)
    try Data("other".utf8).write(to: competitor)
    if account.profile.kind == .sftp {
      let replacement = try await plan("midway", folder: true)
      await #expect(throws: Failure.self) {
        try await replacement.run(control: DownloadControl()) { done, total in
          if done == total {
            do {
              let writer = Remote(receiver)
              try writer.call(receiver.profile.url("midway/file"), upload: competitor)
            } catch { Issue.record(error) }
          }
        }
      }
      let afterEdit = try await plan("midway", folder: true)
      await #expect(throws: Failure.self) {
        try await afterEdit.run(control: DownloadControl()) { _, _ in }
      }
    }
    try await destination.interceptPublication { key in
      let upload = key == "late" ? competitor : staged
      let server = Remote(receiver)
      try server.call(receiver.profile.url(key), headers: ["If-None-Match: *"], upload: upload)
      if key == "uncertain" { throw Failure("Lost response", 502) }
    }
    for key in ["uncertain", "late"] {
      let delivery = try await plan(key)
      await #expect(throws: Failure.self) {
        try await delivery.run(control: DownloadControl()) { _, _ in }
      }
    }
    try await destination.interceptPublication { _ in throw Failure("Unexpected replay") }
    let retry = try await plan("uncertain")
    #expect(retry.resuming)
    try await retry.run(control: DownloadControl()) { _, _ in }
    let race = try await plan("late")
    await #expect(throws: Failure.self) {
      try await race.run(control: DownloadControl()) { _, _ in }
    }
    let other = try await destination.stat("late")
    #expect(try await destination.read("late", entry: other, at: 0, count: 5) == Data("other".utf8))
  #endif
  print("PASS cross-protocol delivery", account.profile.kind)
}
