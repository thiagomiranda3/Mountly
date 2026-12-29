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
  let named = try await S3Delivery.review(
    source, path: "Batch/nested/cafe\u{301}", folder: false, to: destination, target: "unicode",
    base: base)
  try await named.run(control: DownloadControl()) { _, _ in }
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
    try await destination.interceptPublication { _ in }
    for name in ["unexpected-receipt", "unexpected-file"] {
      let delivery = try await plan(name)
      let root = FolderCopy.staging(S3Delivery.location(destination, name, base: base))
      let unexpected = root.appendingPathComponent(
        name == "unexpected-receipt" ? "publication.plist" : "contents/0")
      let inserted = Data("first".utf8)
      let before = destination.transportHealth.operations["PUT", default: 0]
      await #expect(throws: Failure.self) {
        try await delivery.run(control: DownloadControl()) { done, _ in
          guard done == 0 else { return }
          do { try inserted.write(to: unexpected, options: .withoutOverwriting) } catch {
            Issue.record(error)
          }
        }
      }
      #expect((try? Data(contentsOf: unexpected)) == inserted)
      #expect(destination.transportHealth.operations["PUT", default: 0] == before)
    }
    for name in ["replaced-receipt", "replaced-file"] {
      let delivery = try await plan(name)
      let root = FolderCopy.staging(S3Delivery.location(destination, name, base: base))
      let marker = root.appendingPathComponent("publication.plist")
      let item = root.appendingPathComponent("contents/0")
      let replaced = name == "replaced-file" ? item : marker
      let kept = base.appendingPathComponent(name)
      try await destination.observeWriteStages { stage in
        guard stage == "published" else { return }
        do {
          let fm = FileManager.default
          try fm.moveItem(at: replaced, to: kept)
          try fm.copyItem(at: kept, to: replaced)
        } catch { Issue.record(error) }
      }
      await #expect(throws: Failure.self) {
        try await delivery.run(control: DownloadControl()) { _, _ in }
      }
      try await destination.observeWriteStages { _ in }
      let before = destination.transportHealth.operations["PUT", default: 0]
      let original = try Data(contentsOf: kept)
      #expect((try? Data(contentsOf: replaced)) == original)
      #expect(fm.fileExists(atPath: marker.path))
      #expect(fm.fileExists(atPath: item.path))
      do {
        let again = try await plan(name)
        #expect(again.resuming)
        try await again.run(control: DownloadControl()) { _, _ in }
        Issue.record("Accepted a replaced file on retry")
      } catch is Failure {}
      #expect((try? Data(contentsOf: replaced)) == original)
      #expect((try? Data(contentsOf: kept)) == original)
      #expect(destination.transportHealth.operations["PUT", default: 0] == before)
    }
    // Intent persisted, but the server never received the bytes.
    let lost = "before-send"
    let unsent = try await plan(lost)
    let intent = FolderCopy.staging(S3Delivery.location(destination, lost, base: base))
      .appendingPathComponent("publication.plist")
    try await destination.interceptPublication { _ in throw Failure("No request sent", 502) }
    await #expect(throws: Failure.self) {
      try await unsent.run(control: DownloadControl()) { _, _ in }
    }
    let stamp = try CopyStamp(at: intent.path)
    let retryUnsent = try await plan(lost)
    #expect(retryUnsent.resuming)
    let count = destination.transportHealth.operations["PUT", default: 0]
    try await destination.interceptPublication { _ in
      let current = try CopyStamp(at: intent.path)
      #expect(current == stamp)
    }
    try await retryUnsent.run(control: DownloadControl()) { _, _ in }
    #expect(destination.transportHealth.operations["PUT", default: 0] == count + 1)
    #expect(!fm.fileExists(atPath: intent.path))

    if account.profile.kind == .sftp {
      // Same bytes and same ETag, but the previously confirmed object
      // was replaced while the process was down.
      try await destination.interceptPublication { _ in }
      let initial = try await plan("peer", folder: true)
      await #expect(throws: Failure.self) {
        try await initial.run(control: DownloadControl()) { done, _ in
          if done == 5 { source.resetSession() }
        }
      }
      let prior = try await destination.stat("peer/file")
      try await Task.sleep(for: .milliseconds(1100))
      let writer = Remote(receiver)
      try writer.call(receiver.profile.url("peer/file"), upload: staged)
      destination.refresh()
      let changed = try await destination.stat("peer/file")
      try #require(changed.etag == prior.etag && changed.modified != prior.modified)
      let attempt = try await plan("peer", folder: true)
      let before = destination.transportHealth.operations["PUT", default: 0]
      await #expect(throws: Failure.self) {
        try await attempt.run(control: DownloadControl()) { _, _ in }
      }
      #expect(destination.transportHealth.operations["PUT", default: 0] == before)
    }
    print("PASS delivery receipts and payloads preserved", account.profile.kind)
  #endif
  print("PASS cross-protocol delivery", account.profile.kind)
}
