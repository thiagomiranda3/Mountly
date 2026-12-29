import Foundation

/// Only independent destination trees may be queued. An explicit start
/// authorizes exactly the rows then visible in the queue. No polling,
/// recovery after relaunch or implicit start on network/session changes.
package struct CopyQueue: Sendable {
  package private(set) var waiting = [QueuedAdditions]()
  package private(set) var active: QueuedAdditions?
  private var scheduled = Set<UUID>()
  package init() {}

  package var running: Bool { !scheduled.isEmpty }
  package var isEmpty: Bool { waiting.isEmpty && active == nil }
  package var bytes: Int64 { waiting.reduce(0) { $0 + $1.bytes } }
  package var next: QueuedAdditions? {
    guard active == nil else { return nil }
    return waiting.first { scheduled.contains($0.id) }
  }
  package func scheduled(_ id: UUID) -> Bool { scheduled.contains(id) }

  package mutating func append(_ item: QueuedAdditions) throws {
    let existing = waiting + [active].compactMap { $0 }
    guard existing.count < 32, item.bytes <= Int64.max - bytes,
      existing.reduce(item.payloadSize, { $0 + $1.payloadSize }) <= 8 << 20
    else { throw Failure(L("Fila cheia. Conclua ou remova algumas cópias."), 413) }
    for other in existing where other.folder.device == item.folder.device {
      let a = other.target.pathComponents.map(Self.fold)
      let b = item.target.pathComponents.map(Self.fold)
      guard other.folder != item.folder, !a.starts(with: b), !b.starts(with: a) else {
        throw Failure(
          L("A fila já usa esta pasta, uma pasta superior ou uma subpasta. Escolha outro destino."),
          409)
      }
    }
    waiting.append(item)
  }

  private static func fold(_ component: String) -> String {
    component.folding(options: .caseInsensitive, locale: nil)
      .precomposedStringWithCanonicalMapping
  }

  package mutating func move(_ id: UUID, earlier: Bool) {
    guard let position = waiting.firstIndex(where: { $0.id == id }) else { return }
    let to = earlier ? position - 1 : position + 1
    guard waiting.indices.contains(to),
      scheduled.contains(id) == scheduled.contains(waiting[to].id)
    else { return }
    waiting.swapAt(position, to)
  }

  package mutating func remove(_ id: UUID) {
    scheduled.remove(id)
    waiting.removeAll { $0.id == id }
  }

  /// Pause affects only the start of the next transfer. In-flight data
  /// uses the same independent pause and cancellation as an immediate copy.
  package mutating func pause() { scheduled.removeAll() }
  package mutating func start() { scheduled = Set(waiting.map(\.id)) }

  package mutating func claim(_ id: UUID) -> Bool {
    guard next?.id == id, let index = waiting.firstIndex(where: { $0.id == id }) else {
      return false
    }
    scheduled.remove(id)
    active = waiting.remove(at: index)
    return true
  }

  package mutating func finish(_ id: UUID, completed: Bool) {
    guard active?.id == id else { return }
    active = nil
    if !completed { pause() }
  }

  /// Invalidate leases from a detached volume before a new mount can
  /// reuse the same profile ID. The active transfer still owns its slot.
  @discardableResult package mutating func invalidate(_ volume: UUID? = nil) -> Int {
    let before = waiting.count
    waiting.removeAll { volume == nil || $0.volume == volume }
    if before != waiting.count || volume == nil || active?.volume == volume { pause() }
    return before - waiting.count
  }
}
