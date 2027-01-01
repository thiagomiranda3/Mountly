#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  @Test(arguments: [
    "after", "before", "future", "changed", "other-session", "other-spelling",
    "first-close", "open", "closed-again", "copy-sibling", "rotated",
  ])
  func finderEmptyReservationInspectedAfterClose(_ scenario: String) async throws {
    let locks = FinderLocks()
    let progress = FinderCheckpoints()
    let start = ContinuousClock.now
    let name = "Área/Teste.bin"
    let entry = Entry(name: "Teste.bin")
    let file = FinderLocks.File(
      path: name, entry: entry, digest: Data(repeating: 0, count: 32), session: 17,
      initial: true)
    try await locks.remember(name, creation: file, now: start)
    let token = try await locks.acquire(name, nil, native: true, now: start).token
    try await locks.release(name, token, now: start)
    let second = start + .seconds(2)
    if scenario == "first-close" {
      await locks.inspectedEmpty(name, entry: entry, session: 17, since: start, now: second)
    }
    let opened = try await locks.acquire(name, nil, native: true, now: second).token
    if scenario != "open" { try await locks.release(name, opened, now: second) }
    if scenario == "rotated" {
      for index in 0..<300 {
        let item = "file-\(index)"
        let value = FinderLocks.File(
          path: item, entry: Entry(name: item), digest: file.digest, session: 17, initial: true)
        try await locks.remember(item, creation: value, now: second)
      }
    }
    let at = start + .seconds(3)
    if scenario != "first-close" {
      await locks.inspectedEmpty(
        scenario == "other-spelling" ? name.decomposedStringWithCanonicalMapping : name,
        entry: scenario == "changed" ? Entry(name: entry.name, size: 4) : entry,
        session: scenario == "other-session" ? 16 : 17,
        since: scenario == "before" ? start : scenario == "future" ? at + .seconds(1) : at,
        now: at)
    }
    if scenario == "open" { try await locks.release(name, opened, now: at) }
    if scenario == "closed-again" {
      let next = try await locks.acquire(name, nil, native: true, now: at).token
      try await locks.release(name, next, now: at)
    }
    if scenario == "copy-sibling" {
      progress.createdFolder("Área/Docs", session: 17, now: second)
      progress.progress("Área/._Docs", session: 17, now: at)
    }
    let current = try #require(try await locks.mutation(name, nil, now: at))
    let continued = await locks.resumeAfterRefusal(
      name, file: current, checkpoints: progress, now: at)
    #expect(continued == (scenario != "after" && scenario != "rotated"))
  }

  // In a visible Finder window, a single paste can inspect the new
  // destination between opens *and* after the second close before DELETE.
  @Test(arguments: [
    "paste", "twice", "rotated", "after-only", "early", "stale", "different-session",
    "different-entry", "different-spelling", "foreign-lock", "too-late", "third-open",
  ])
  func finderReopensInspectedCreationOnlyForTheNextNativeLock(_ scenario: String) async throws {
    let locks = FinderLocks()
    let start = ContinuousClock.now
    let key = "Árvore/Cópia.bin"
    let entry = Entry(name: "Cópia.bin")
    let file = FinderLocks.File(
      path: key, entry: entry, digest: Data(repeating: 5, count: 32), session: 8, initial: true)
    try await locks.remember(key, creation: file, now: start)
    let first = try await locks.acquire(key, nil, native: true, now: start)
    let closed = start + .milliseconds(12)
    if scenario == "early" {
      await locks.inspectedEmpty(key, entry: entry, session: 8, since: start, now: closed)
    }
    try await locks.release(key, first.token, now: closed)
    if scenario != "after-only" && scenario != "early" {
      for _ in 0..<(scenario == "twice" ? 2 : 1) {
        await locks.inspectedEmpty(
          scenario == "different-spelling" ? key.decomposedStringWithCanonicalMapping : key,
          entry: scenario == "different-entry" ? Entry(name: entry.name, size: 1) : entry,
          session: scenario == "different-session" ? 7 : 8,
          since: scenario == "stale" ? start : closed, now: closed + .milliseconds(1))
      }
    }
    if scenario == "rotated" {
      for i in 0..<260 {
        let other = "other-\(i)"
        try await locks.remember(
          other,
          creation: .init(
            path: other, entry: Entry(name: other), digest: file.digest, session: 8, initial: true),
          now: closed)
      }
    }
    let reopened = closed + .milliseconds(4)
    for _ in 0..<(scenario == "third-open" ? 2 : 1) {
      let lock = try await locks.acquire(
        key, nil, native: scenario != "foreign-lock", now: reopened)
      try await locks.release(key, lock.token, now: reopened)
    }
    let end = start + .milliseconds(scenario == "too-late" ? 2000 : 50)
    await locks.inspectedEmpty(key, entry: entry, session: 8, since: reopened, now: end)
    let current = try #require(try await locks.mutation(key, nil, now: end))
    let resumed = await locks.resumeAfterRefusal(key, file: current, now: end)
    let paste = ["paste", "twice", "rotated"].contains(scenario)
    #expect(resumed == paste)
    let result = try await locks.acquire(key, nil, native: true, now: end)
    #expect(result.expected?.entry == file.entry)
    #expect(result.expected?.digest == file.digest)
    #expect(result.expected?.initial == paste)
  }
#endif
