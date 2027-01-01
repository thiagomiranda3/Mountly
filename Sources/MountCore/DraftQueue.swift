import Foundation
import Synchronization

/// Persistent review hints, never a source of automatic upload authority.
/// A later event must survive confirmation of an older transfer.
package final class DraftQueue: @unchecked Sendable {
  private struct State: Codable {
    var paths = [String: UUID]()
    var gap = false
    var burst: Bool?

    func snapshot(_ revision: UUID) -> Review {
      Review(revision: revision, paths: paths, needsReview: gap, massChanges: burst == true)
    }
  }
  private var state: State
  private var revision: UUID
  package struct Review: Sendable {
    fileprivate let revision: UUID
    package let paths: [String: UUID]
    package let needsReview: Bool
    package let massChanges: Bool
  }

  // Never hold this lock across file I/O. A display read can see the
  // previous revision while a write is underway. The writer and all
  // decisions about a file still use the authoritative lock below.
  private let displayed: Mutex<Review>
  package var review: Review { displayed.withLock { $0 } }

  // An ejection cannot use a stale display or wait on a writer on the
  // main thread. If a write is underway the decision must be retried.
  package func isCurrent(_ snapshot: Review) -> Bool {
    guard lock.try() else { return false }
    defer { lock.unlock() }
    return revision == snapshot.revision
  }

  private func refreshDisplay() {
    revision = UUID()
    let snapshot = state.snapshot(revision)
    displayed.withLock { $0 = snapshot }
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
    revision = UUID()
    displayed = Mutex(state.snapshot(revision))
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

  static let pathLimit = 512

  // Merge without changing the identity of any existing draft. These
  // hints never authorize a send, even if all changes fit in the queue.
  func registerForReview(_ paths: Set<String>) throws {
    guard !paths.isEmpty else { return }
    try lock.withLock {
      let added = paths.subtracting(state.paths.keys)
      try store(
        added, burst: state.paths.count + added.count > Self.pathLimit, requireReview: true)
    }
  }

  package func register(_ paths: Set<String>?) throws {
    try lock.withLock { try store(paths) }
  }

  #if DEBUG
    @TaskLocal static var beforePersist: (@Sendable () throws -> Void)?
  #endif

  private func persist(_ value: State) throws {
    #if DEBUG
      try Self.beforePersist?()
    #endif
    try DiskState.write(value, to: file)
  }

  private func store(
    _ paths: Set<String>?, burst: Bool = false, requireReview: Bool = false
  ) throws {
    defer { refreshDisplay() }
    var next = state
    if requireReview { next.gap = true }
    if burst {
      next.burst = true
      next.gap = true
    }
    if let paths {
      for path in paths {
        if next.paths.count >= Self.pathLimit && next.paths[path] == nil {
          next.gap = true
          break
        }
        next.paths[path] = UUID()
      }
    } else {
      next.gap = true
    }
    // If persistence fails, prevent any further automatic sends in memory.
    do { try persist(next) } catch {
      state.gap = true
      throw error
    }
    state = next
  }
  package func confirmed(_ path: String, event: UUID?) throws {
    try lock.withLock { try remove(path, event: event) }
  }

  private func remove(_ path: String, event: UUID?) throws {
    guard let event, state.paths[path] == event else { return }
    var next = state
    next.paths[path] = nil
    try persist(next)
    state = next
    refreshDisplay()
  }

  @concurrent package func confirmUnchanged(_ path: String, event: UUID) async throws {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try lock.withLock {
        try Task.checkCancellation()
        guard !state.gap else { return }
        try remove(path, event: event)
      }
    }
  }

  @concurrent package func markReviewed(_ snapshot: Review) async throws -> Bool {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try clearReviewed(snapshot)
    }
  }

  @discardableResult
  package func clearReviewed(_ snapshot: Review) throws -> Bool {
    try lock.withLock {
      try Task.checkCancellation()
      guard revision == snapshot.revision, state.paths == snapshot.paths else { return false }
      try persist(State())
      state = State()
      recent.removeAll()
      refreshDisplay()
      return true
    }
  }
}
