import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// All authorizations finish before timing the transfers. Each profile
  /// has a distinct synthetic subject, address and one-shot permission.
  private struct ParallelUpload: Sendable {
    let profile: UUID
    let send: @Sendable () async throws -> Bool

    static func prepare(
      _ mode: String, source: CloudCopySource, port: UInt16, root: URL,
      progress: @escaping @Sendable (CloudCopyPhase) -> Void = { _ in }
    )
      async throws -> Self
    {
      let records = root.appendingPathComponent("records", isDirectory: true)
      var profile = Profile()
      profile.name = mode
      let large = mode == "measured" || mode == "cost"
      let subject = large ? "test" : "test_" + mode
      let email = (large ? "teste" : subject) + "@example.invalid"
      if source.service == .dropbox {
        profile.kind = .dropbox
        let draft = Account(profile)
        let identity = CloudIdentity(
          provider: .dropbox, subject: "dbid:Example_" + subject, address: email,
          drive: nil, appKey: "exampleAppKey123")
        let access = DropboxAccess(
          owner: profile.id, identity: identity, refresh: "reader", api: .loopback(port))
        let account = try CloudApproval(draft, dropbox: access).confirming(draft)
        let lab = DropboxCopyLab(account: account, source: source, records: records)
        let permit = try await lab.authorize(mode)
        return Self(profile: profile.id) {
          let result = try await permit.send(
            source, as: "Relatório \(mode) 😀.bin", for: account, recordingAt: records,
            progress: progress)
          return result == .created
        }
      }
      let google = source.service == .googleDrive
      profile.kind = google ? .drive : .onedrive
      let draft = Account(profile)
      let identity = CloudIdentity(
        provider: profile.kind, subject: subject, address: email,
        drive: google ? nil : "Test", homeKind: google ? nil : .business)
      let config = try CloudConfiguration(base: root.appendingPathComponent(mode + ".login"))
      let account = try CloudApproval(draft, identity: identity, configuration: config).confirming(
        draft)
      let name = "Relatório 2026.bin"
      if google {
        let access = try await simulatedDriveCopy(
          account, scenario: mode, port: port, owner: subject)
        let permit = try await GoogleDriveCopyPermit.prepare(
          source, as: name, for: account, using: access)
        return Self(profile: profile.id) {
          try await permit.send(for: account, recordingAt: records, progress: progress) == .created
        }
      }
      let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient)
      let permit = try await login.approve(
        oneDriveReply(login, code: mode), for: account, via: .loopback(port))
      return Self(profile: profile.id) {
        let result = try await permit.send(
          source, as: name, for: account, recordingAt: records, progress: progress)
        return result == .created
      }
    }
  }

  private func parallelFile(_ mode: String, mib: Int, root: URL, service: CloudCopySource.Service)
    async throws -> URL
  {
    let url = root.appendingPathComponent(mode + ".bin")
    if mode == "smallcopy" {
      try Data([77]).write(to: url, options: .withoutOverwriting)
    } else if service == .dropbox {
      try Data().write(to: url, options: .withoutOverwriting)
      let file = try FileHandle(forWritingTo: url)
      if mib > 150 {
        try markDropboxBlocks(file, mib: Int64(mib), second: mode == "together")
      } else {
        let bytes = Data(repeating: mode == "cost" ? 0 : 77, count: 1 << 20)
        for _ in 0..<mib { try file.write(contentsOf: bytes) }
      }
      try file.close()
    } else {
      try await cloudCopyPattern(
        url, mib: mib, service: service, offset: mode == "together" ? 65537 : 0)
    }
    return url
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PARALLEL_PROVIDER"] != nil))
  func cloudCopyParallelLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let provider = try #require(env["MOUNTLY_PARALLEL_PROVIDER"])
    let port = try #require(env["MOUNTLY_PARALLEL_PORT"].flatMap(UInt16.init))
    let mib = try #require(env["MOUNTLY_PARALLEL_MIB"].flatMap(Int.init))
    let seconds = try #require(env["MOUNTLY_PARALLEL_IDLE"].flatMap(Int.init))
    let pair = env["MOUNTLY_PARALLEL_PAIR"] == "1"
    let root = URL(fileURLWithPath: try #require(env["MOUNTLY_PARALLEL_ROOT"]), isDirectory: true)
    let service: CloudCopySource.Service
    switch provider {
    case "drive": service = .googleDrive
    case "onedrive": service = .oneDrive
    case "dropbox": service = .dropbox
    default: throw Failure("Unknown parallel copy fixture")
    }
    try #require(
      (1...1024).contains(mib) && (0...60).contains(seconds))
    let first = service == .dropbox ? "cost" : "measured"
    let next = pair ? "together" : "smallcopy"
    func waitForCommit(_ mode: String) async throws {
      let file = root.appendingPathComponent(mode)
      let limit = ContinuousClock.now + .seconds(mode == "smallcopy" ? 6 : 30)
      while !FileManager.default.fileExists(atPath: file.path) {
        guard .now < limit else { throw Failure("No independent upload for \(mode)") }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    func reply(_ mode: String) throws {
      try Data().write(
        to: root.appendingPathComponent(mode + ".reply"), options: .withoutOverwriting)
    }
    let left = try await parallelFile(first, mib: mib, root: root, service: service)
    let right = try await parallelFile(next, mib: mib, root: root, service: service)
    let before = try ProcessSample()
    let a = try await ParallelUpload.prepare(
      first, source: CloudCopySource.select(left, for: service), port: port, root: root)
    let source = try await CloudCopySource.select(right, for: service)
    let b = try await ParallelUpload.prepare(next, source: source, port: port, root: root)
    let phases = Mutex<[CloudCopyPhase]>([])
    let c = try await ParallelUpload.prepare("queued", source: source, port: port, root: root) {
      phase in
      phases.withLock { $0.append(phase) }
    }
    let begin = ContinuousClock.now
    let slow = Task { try await a.send() }
    defer {
      slow.cancel()
      try? reply(first)
    }
    if !pair { try await waitForCommit(first) }
    let resume = ContinuousClock.now
    let fast = Task { try await b.send() }
    defer {
      fast.cancel()
      try? reply(next)
    }
    try await waitForCommit(next)
    if pair { try await waitForCommit(first) }
    // Hold both final responses. The third permission is already approved.
    // Cancel from outside the queued task, just as the window does.
    let (queued, notification) = AsyncStream<Void>.makeStream()
    let pending = Task {
      defer { notification.finish() }
      return try await RecoveryTurns.$queued.withValue({ notification.yield() }) {
        try await c.send()
      }
    }
    var listener = queued.makeAsyncIterator()
    try #require(await listener.next() != nil)
    let start = ContinuousClock.now
    pending.cancel()
    await #expect(throws: CancellationError.self) { try await pending.value }
    let elapsed = start.duration(to: .now)
    try #require(elapsed < .seconds(2))
    #expect(phases.withLock { $0 } == [.queued])
    try reply(next)
    if pair { try reply(first) }
    try #require(try await fast.value)
    let second = resume.duration(to: .now)
    if !pair { try reply(first) }
    try #require(try await slow.value)
    let total = begin.duration(to: .now)
    let records = root.appendingPathComponent("records", isDirectory: true)
    for profile in [a.profile, b.profile, c.profile] {
      try #require(try await CloudCopyRecord.count(for: profile, base: records) == 0)
    }
    try Data().write(to: root.appendingPathComponent("idle"), options: .withoutOverwriting)
    let after = try ProcessSample()
    // Reject buffering even one full-sized input in this process.
    if pair && mib >= 128 {
      #expect(after.peak - before.peak < Int64(mib) << 20)
    }
    try await Task.sleep(for: .seconds(seconds))
    let idle = try ProcessSample()
    print(
      "CLOUD_PARALLEL", provider, mib, next, "peak_growth", after.peak - before.peak,
      "phys_delta", Int64(after.memory) - Int64(before.memory), "cpu_us", after.cpu - before.cpu,
      "cancel", elapsed, "second", second, "total", total, "idle_seconds", seconds, "idle_us",
      idle.cpu - after.cpu)
  }
#endif
