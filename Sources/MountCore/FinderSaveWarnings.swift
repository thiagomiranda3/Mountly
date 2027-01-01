import Foundation

/// Short-lived display state for one connection. The upload journal
/// independently owns all recoverable data. Clearing a notice never
/// changes an upload, an approval or a file.
package struct FinderSaveWarnings: Sendable {
  package enum Operation: Sendable { case save, removalReview, removal, move, visibility }

  package struct Item: Identifiable, Sendable {
    package let operation: Operation
    package let id = UUID()
    package let path: String
    package let issue: String
    package let recovery: FinderRecovery?
    fileprivate let observed: ContinuousClock.Instant
    fileprivate let announced: ContinuousClock.Instant
  }

  package enum Advice: Sendable {
    case keepOriginal, checkPending, exportCopy
    case checkVersion, keepBoth, checkTrash, checkHistory, checkMove, reconnect
  }

  package static let capacity = 32
  private var lastNotification = [Advice: ContinuousClock.Instant]()
  package private(set) var items: [Item] = []
  package private(set) var overflow: UUID?

  package init() {}

  package var issue: String? {
    if let latest = items.first { return latest.issue }
    return overflow == nil ? nil : Self.overflowMessage
  }

  package static var overflowMessage: String {
    L("Há outros avisos de arquivos. Confira o histórico e as pendências.")
  }

  // A Swift String can compare two distinct S3 object names as equal.
  // Only the identical spelling in the same mount can clear a warning.
  private func position(_ path: String, _ operation: Operation) -> Int? {
    items.firstIndex { $0.operation == operation && $0.path.utf8.elementsEqual(path.utf8) }
  }

  /// A group of files failing together needs one system notification
  /// per distinct recovery instruction. The list and history still update.
  package mutating func shouldNotify(
    _ advice: Advice, now: ContinuousClock.Instant = .now
  ) -> Bool {
    if let previous = lastNotification[advice], now - previous < .seconds(2) { return false }
    lastNotification[advice] = now
    return true
  }

  /// Return true when a new notice belongs in the history.
  /// Repeated failures still supersede a previous confirmation or click.
  package mutating func record(
    path: String, issue: String, operation: Operation = .save, recovery: FinderRecovery? = nil,
    now: ContinuousClock.Instant = .now
  ) -> Bool {
    if let index = position(path, operation) {
      let previous = items[index]
      if previous.issue == issue, now >= previous.announced,
        now - previous.announced < .seconds(2)
      {
        items[index] = Item(
          operation: operation, path: path, issue: issue, recovery: recovery, observed: now,
          announced: previous.announced)
        return false
      }
      items.remove(at: index)
    } else if items.count == Self.capacity {
      items.removeLast()
      overflow = UUID()
    }
    items.insert(
      Item(
        operation: operation, path: path, issue: issue, recovery: recovery, observed: now,
        announced: now), at: 0)
    return true
  }

  /// A transfer which was already in flight when this failure was
  /// reported cannot resolve it, even if the two paths match.
  package mutating func confirmed(
    path: String, started: ContinuousClock.Instant
  ) -> Bool {
    guard !path.isEmpty, let index = position(path, .save) else { return false }
    if items[index].observed >= started { return false }
    items.remove(at: index)
    return true
  }

  package mutating func dismiss(_ id: UUID) -> Bool {
    if overflow == id {
      overflow = nil
      return true
    }
    guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
    items.remove(at: index)
    return true
  }
}
