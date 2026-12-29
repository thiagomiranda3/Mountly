import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  private struct PendingPair: Sendable {
    let root: URL
    let profile: Profile
    let otherProfile: Profile
    let first: RecoveryPayload
    let second: RecoveryPayload
    let other: RecoveryPayload
    var saved: URL { root.appending(path: "saved") }
    var later: URL { root.appending(path: "later") }
    var alternate: URL { root.appending(path: "other") }
    init() throws {
      let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
      root = base
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
      var p = Profile()
      p.kind = .s3
      p.readOnly = false
      var q = p
      q.id = UUID()
      profile = p
      otherProfile = q
      func staged(_ profile: Profile, name: String) throws -> RecoveryPayload {
        let data = Data(name.utf8)
        let journal = try Journal(
          profile: profile, path: name, size: Int64(data.count), version: "", base: base)
        try data.write(to: journal.file)
        try journal.beginUpload(fileDigest(journal.file))
        return try RecoveryPayload(folder: journal.folder, profile: profile.id)
      }
      first = try staged(p, name: "first")
      second = try staged(p, name: "later")
      other = try staged(q, name: "other")
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  @Test func independentPendingExportWhileOneConnectionIsStalled() async throws {
    let f = try PendingPair()
    defer { f.remove() }
    let gate = StalledIO()
    defer { gate.release() }
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { signal.finish() }
      return try await ExportFile.$intercept.withValue({ point, _ in
        if point == .writing {
          signal.yield()
          signal.finish()
          guard gate.hold() else { throw Failure("A different profile waited for the held export") }
        }
      }) { try await f.first.save(to: f.saved) }
    }
    var events = entered.makeAsyncIterator()
    try #require(await events.next() != nil)
    let driver = DispatchQueue(label: "Test.pending.independent", qos: .userInitiated)
    try await Task(executorPreference: driver) {
      let start = ContinuousClock.now
      gate.request()
      defer { gate.release() }
      let verified = try await f.other.save(to: f.alternate)
      let duration = start.duration(to: .now)
      print("Second profile with held pending export", duration)
      #expect(verified)
    }.value
    #expect(try await first.value)
    #expect(try Data(contentsOf: f.saved) == Data("first".utf8))
    #expect(try Data(contentsOf: f.alternate) == Data("other".utf8))
  }

  @Test func pendingMetadataScanDoesNotDelayASeparateConnection() async throws {
    let f = try PendingPair()
    defer { f.remove() }
    let gate = StalledIO()
    defer { gate.release() }
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let held = Task {
      defer { signal.finish() }
      return try await PendingPage.$starting.withValue({
        signal.yield()
        signal.finish()
        #expect(gate.hold())
      }) {
        try await PendingPage.load(id: f.profile.id, profile: f.profile, index: 0, base: f.root)
      }
    }
    var events = entered.makeAsyncIterator()
    try #require(await events.next() != nil)
    let queue = DispatchQueue(label: "Test.pending.metadata", qos: .userInitiated)
    let other = try await Task(executorPreference: queue) {
      gate.request()
      defer { gate.release() }
      return try await PendingPage.load(
        id: f.otherProfile.id, profile: f.otherProfile, index: 0, base: f.root)
    }.value
    #expect(try await held.value.total == 2 && other.total == 1)
    #expect(other.rows.first?.record?.path == "other")
  }

  @Test func pendingExportWaiterCancelsBeforeTheActiveWriteFinishes() async throws {
    let f = try PendingPair()
    defer { f.remove() }
    let gate = StalledIO()
    defer { gate.release() }
    let (active, began) = AsyncStream<Void>.makeStream()
    let (queued, signal) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { began.finish() }
      return try await ExportFile.$intercept.withValue({ point, _ in
        guard point == .writing else { return }
        began.yield()
        began.finish()
        guard gate.hold() else { throw Failure("Cancelled waiter held the profile") }
      }) { try await f.first.save(to: f.saved) }
    }
    var writing = active.makeAsyncIterator()
    try #require(await writing.next() != nil)
    let waiting = Task {
      defer { signal.finish() }
      return try await RecoveryTurns.$queued.withValue({
        signal.yield()
        signal.finish()
      }) { try await f.second.save(to: f.later) }
    }
    var events = queued.makeAsyncIterator()
    try #require(await events.next() != nil)
    let driver = DispatchQueue(label: "Test.pending.withdraw", qos: .userInitiated)
    await Task(executorPreference: driver) {
      gate.request()
      defer { gate.release() }
      waiting.cancel()
      await #expect(throws: CancellationError.self) { try await waiting.value }
      #expect(!FileManager.default.fileExists(atPath: f.later.path))
    }.value
    #expect(try await first.value)
    #expect(try Data(contentsOf: f.saved) == Data("first".utf8))
    #expect(try await f.second.save(to: f.later))
    #expect(try Data(contentsOf: f.later) == Data("later".utf8))
  }

  @Test func recoveryTurnsKeepOrderAndSkipWithdrawnProfiles() async throws {
    let turns = RecoveryTurns(limit: 2)
    let queue = DispatchQueue(label: "Test.pending.concurrent", attributes: .concurrent)
    let id = UUID()
    let gate = StalledIO()
    defer { gate.release() }
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { signal.finish() }
      return try await turns.run(for: id, on: queue) {
        signal.yield()
        signal.finish()
        return gate.hold()
      }
    }
    var ready = entered.makeAsyncIterator()
    try #require(await ready.next() != nil)
    let log = Mutex([Int]())
    var tasks = [Task<Void, any Error>]()
    for i in 0..<48 {
      let (queued, pending) = AsyncStream<Void>.makeStream()
      let task = Task {
        defer { pending.finish() }
        try await RecoveryTurns.$queued.withValue({
          pending.yield()
          pending.finish()
        }) {
          try await turns.run(for: id, on: queue) {
            log.withLock { $0.append(i) }
          }
        }
      }
      var events = queued.makeAsyncIterator()
      try #require(await events.next() != nil)
      tasks.append(task)
    }
    let initial = await turns.counts
    #expect(initial.active == 1 && initial.waiting == 48)
    gate.request()
    for (i, task) in tasks.enumerated() where i.isMultiple(of: 3) { task.cancel() }
    for (i, task) in tasks.enumerated() where i.isMultiple(of: 3) {
      await #expect(throws: CancellationError.self) { try await task.value }
    }
    let independent = try await turns.run(for: UUID(), on: queue) { "independent" }
    #expect(independent == "independent")
    let state = await turns.counts
    #expect(state.active == 1 && state.waiting == 32)
    #expect(log.withLock { $0.isEmpty })
    gate.release()
    #expect(try await first.value)
    for (i, task) in tasks.enumerated() where !i.isMultiple(of: 3) { try await task.value }
    #expect(log.withLock { $0 } == (0..<48).filter { !$0.isMultiple(of: 3) })
    let final = await turns.counts
    #expect(final.active == 0 && final.waiting == 0)
  }

  @Test func recoveryTurnsNeverExceedTheirBudgetOrOverlapTheSameProfile() async throws {
    let turns = RecoveryTurns(limit: 3)
    let queue = DispatchQueue(label: "Test.pending.mixed", attributes: .concurrent)
    let profiles = (0..<17).map { _ in UUID() }
    let running = Mutex(Set<UUID>())
    let peak = Mutex(0)
    let overlap = Mutex(false)
    let tasks = (0..<512).map { i in
      let profile = profiles[i % profiles.count]
      return Task {
        try await turns.run(for: profile, on: queue) {
          let n = running.withLock { current in
            if !current.insert(profile).inserted { overlap.withLock { $0 = true } }
            return current.count
          }
          defer { running.withLock { _ = $0.remove(profile) } }
          peak.withLock { $0 = max($0, n) }
          if i.isMultiple(of: 11) { throw Failure("synthetic failure") }
          return i
        }
      }
    }
    for (i, task) in tasks.enumerated() where i.isMultiple(of: 4) { task.cancel() }
    var completed = 0
    for (i, task) in tasks.enumerated() {
      do {
        let value = try await task.value
        #expect(value == i && !i.isMultiple(of: 11))
        completed += 1
      } catch is CancellationError { #expect(i.isMultiple(of: 4)) } catch is Failure {
        #expect(i.isMultiple(of: 11))
      }
    }
    let expected = (0..<512).filter { !$0.isMultiple(of: 11) && !$0.isMultiple(of: 4) }
    #expect(completed >= expected.count)
    #expect(!overlap.withLock { $0 })
    #expect(peak.withLock { $0 } <= 3)
    #expect(running.withLock { $0.isEmpty })
    let final = await turns.counts
    #expect(final.active == 0 && final.waiting == 0)
  }
#endif
