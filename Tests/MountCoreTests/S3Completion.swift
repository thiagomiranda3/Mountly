#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  /// The service is disposable. A second client writes when the final
  /// CompleteMultipartUpload request is already on the wire.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COMPLETION_PORT"] != nil))
  func s3CompletionLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let prefix = try #require(env["MOUNTLY_COMPLETION_PREFIX"])
    let cases = try #require(env["MOUNTLY_COMPLETION_CASES"]).split(separator: ",").map(String.init)
    let base = URL(
      filePath: try #require(env["MOUNTLY_COMPLETION_ROOT"]), directoryHint: .isDirectory)
    try #require(
      base.lastPathComponent.hasPrefix("mountly-completion-") && UUID(uuidString: prefix) != nil)
    var p = Profile()
    p.name = "S3 Completion Lab"
    p.kind = .s3
    p.port = try #require(env["MOUNTLY_COMPLETION_PORT"].flatMap(Int.init))
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.allowPlain = true
    p.bucket = "mountly-test"
    p.root = prefix
    p.readOnly = false
    p.localDisk = false
    let store = try Storage(Account(p, secret: "test-only"))
    let logs = base.appending(path: "journal", directoryHint: .isDirectory)
    let volume = try await NetworkVolume(store, logs: logs)
    defer { volume.stop() }
    let payload = Data(repeating: 77, count: (16 << 20) + 37)
    var retained = Set<String>()
    for name in cases {
      let path = name + ".dat"
      let previous = name.hasPrefix("edit-") ? try await store.stat(path) : nil
      let headers = previous.map { ["If-Match": $0.etag] } ?? ["If-None-Match": "*"]
      let answer = try await volume.call("PUT", path, headers, data: payload)
      print("COMPLETION", name, answer.status, store.transportHealth.operations["POST", default: 0])
      let ok = name.hasSuffix("-clean")
      if ok {
        #expect(answer.status == (previous == nil ? 201 : 204))
      } else {
        #expect(answer.status >= 400)
        retained.insert(path)
      }
    }
    store.resetSession()
    #expect(await store.statistics().connected == false)
    let page = try await PendingPage.load(id: p.id, profile: p, index: 0, base: logs)
    #expect(page.total == retained.count)
    for row in page.rows {
      let saved = try #require(row.record)
      #expect(retained.remove(saved.path) != nil)
      #expect(try saved.hasVerifiedPayload())
      let target = base.appending(path: saved.path)
      #expect(try saved.export(to: target))
    }
    #expect(retained.isEmpty)
  }
#endif
