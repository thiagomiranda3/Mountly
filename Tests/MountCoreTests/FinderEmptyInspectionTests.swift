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
#endif
