import Foundation

/// Persistent review hints, never a source of automatic upload authority.
/// A later event must survive confirmation of an older transfer.
package final class DraftQueue: @unchecked Sendable {
  private struct State: Codable {
    var paths = [String: UUID]()
    var gap = false
    var burst: Bool?
  }
  private var state: State
  private var revision = UUID()
  package struct Review: Sendable {
    fileprivate let revision: UUID
    package let paths: [String: UUID]
  }
  package var review: Review {
    lock.withLock { Review(revision: revision, paths: state.paths) }
  }
  private var recent = [String: ContinuousClock.Instant]()
  private let file: URL
  private let lock = NSLock()
  init(_ folder: URL) throws {
    file = folder.appendingPathComponent("drafts.plist")
    if FileManager.default.fileExists(atPath: file.path) {
      state = try DiskState.read(State.self, from: file)
    } else {
      state = State()
    }
  }
  package var paths: [String: UUID] { lock.withLock { state.paths } }
  package var needsReview: Bool { lock.withLock { state.gap } }
  package var massChanges: Bool { lock.withLock { state.burst == true } }

  // Prune only when an event arrives. Repeated saves of the same path count
  // once, even when they are spread across many FSEvents callbacks.
  @discardableResult
  package func registerEvents(_ batch: DiskEvents.Batch?, at now: ContinuousClock.Instant = .now)
    throws -> [String: UUID]?
  {
    try lock.withLock {
      guard let batch else {
        try store(nil)
        return nil
      }
      recent = recent.filter { now - $0.value < .seconds(10) }
      for name in batch.touched { recent[name] = now }
      if recent.count >= 32 || state.burst == true {
        let affected = Set(recent.keys)
        recent.removeAll()
        try store(affected, burst: true)
      } else {
        // A deletion or directory move never nominates an upload. If the
        // path had already been queued, invalidate its old event so that
        // a replacement cannot be published on its behalf.
        let invalidated = batch.touched.filter { state.paths[$0] != nil }
        let changed = batch.writes.union(invalidated)
        if !changed.isEmpty { try store(changed) }
      }
      // Capture only the direct write tokens produced by this batch. A
      // later deletion may already be durable before the UI receives them.
      guard !state.gap else { return nil }
      var nominations = [String: UUID]()
      for path in batch.writes { nominations[path] = state.paths[path] }
      return nominations
    }
  }

  package func register(_ paths: Set<String>?) throws {
    try lock.withLock { try store(paths) }
  }

  private func store(_ paths: Set<String>?, burst: Bool = false) throws {
    revision = UUID()
    var next = state
    if burst {
      next.burst = true
      next.gap = true
    }
    if let paths {
      for path in paths {
        if next.paths.count >= 512 && next.paths[path] == nil {
          next.gap = true
          break
        }
        next.paths[path] = UUID()
      }
    } else {
      next.gap = true
    }
    // If persistence fails, prevent any further automatic sends in memory.
    do { try DiskState.write(next, to: file) } catch {
      state.gap = true
      throw error
    }
    state = next
  }
  package func confirmed(_ path: String, event: UUID?) throws {
    try lock.withLock {
      guard let event, state.paths[path] == event else { return }
      var next = state
      next.paths[path] = nil
      try DiskState.write(next, to: file)
      state = next
    }
  }
  package func clearReviewed(_ snapshot: Review) throws {
    try lock.withLock {
      guard revision == snapshot.revision, state.paths == snapshot.paths else { return }
      try DiskState.write(State(), to: file)
      state = State()
      revision = UUID()
      recent.removeAll()
    }
  }
}
