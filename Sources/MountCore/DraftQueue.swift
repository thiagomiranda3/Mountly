import Foundation

/// Persistent review hints, never a source of automatic upload authority.
/// A later event must survive confirmation of an older transfer.
package final class DraftQueue: @unchecked Sendable {
  private struct State: Codable {
    var paths = [String: UUID]()
    var gap = false
  }
  private var state: State
  private let file: URL
  private let lock = NSLock()
  init(_ folder: URL) throws {
    file = folder.appendingPathComponent("drafts.plist")
    if FileManager.default.fileExists(atPath: file.path) {
      state = try PropertyListDecoder().decode(State.self, from: Data(contentsOf: file))
    } else {
      state = State()
    }
  }
  package var paths: [String: UUID] { lock.withLock { state.paths } }
  package var needsReview: Bool { lock.withLock { state.gap } }
  package func register(_ paths: Set<String>?) throws {
    try lock.withLock {
      var next = state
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
      try writeState(next, to: file)
      state = next
    }
  }
  package func confirmed(_ path: String, event: UUID?) throws {
    try lock.withLock {
      guard let event, state.paths[path] == event else { return }
      var next = state
      next.paths[path] = nil
      try writeState(next, to: file)
      state = next
    }
  }
  package func clearReviewed(_ snapshot: [String: UUID]) throws {
    try lock.withLock {
      guard state.paths == snapshot else { return }
      try writeState(State(), to: file)
      state = State()
    }
  }
}
