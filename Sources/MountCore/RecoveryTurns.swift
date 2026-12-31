import Foundation

/// Admit independent recovery work without blocking a Dispatch thread for
/// each waiter. File transfers and metadata have separate budgets. A queued
/// cancellation removes its ticket even if the active device stops responding.
actor RecoveryTurns {
  private struct Ticket {
    let profile: UUID
    let id: UUID
    let ready: CheckedContinuation<Void, any Error>
  }
  private let limit: Int
  private var active = Set<UUID>()
  private var waiting = [Ticket]()

  init(limit: Int) {
    precondition(limit > 0)
    self.limit = limit
  }

  #if DEBUG
    @TaskLocal static var queued: (@Sendable () -> Void)?
    var counts: (active: Int, waiting: Int) { (active.count, waiting.count) }
  #endif

  private func admit(_ profile: UUID, onWait: @Sendable () -> Void) async throws {
    try Task.checkCancellation()
    if active.count < limit, active.insert(profile).inserted { return }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          ready.resume(throwing: CancellationError())
        } else {
          waiting.append(Ticket(profile: profile, id: id, ready: ready))
          onWait()
          #if DEBUG
            Self.queued?()
          #endif
        }
      }
    } onCancel: {
      Task { await self.withdraw(id) }
    }
  }

  private func withdraw(_ id: UUID) {
    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
    waiting.remove(at: index).ready.resume(throwing: CancellationError())
  }

  private func release(_ profile: UUID) {
    active.remove(profile)
    // Keep FIFO order within each profile. A blocked connection must not
    // prevent an eligible one further down the queue from using a free slot.
    guard let index = waiting.firstIndex(where: { !active.contains($0.profile) }) else { return }
    let ticket = waiting.remove(at: index)
    active.insert(ticket.profile)
    ticket.ready.resume()
  }

  func run<T: Sendable>(
    for profile: UUID, on queue: DispatchQueue, onWait: @Sendable () -> Void = {},
    _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await withSlot(for: profile, onWait: onWait) {
      try await RecoveryIO.readCopy(on: queue, body)
    }
  }

  func withSlot<T: Sendable>(
    for profile: UUID, onWait: @Sendable () -> Void = {}, _ body: @Sendable () async throws -> T
  ) async throws -> T {
    try await admit(profile, onWait: onWait)
    defer { release(profile) }
    // Admission may have won a race with cancellation. In that case the
    // caller owns the slot and must return it without touching the file.
    try Task.checkCancellation()
    return try await body()
  }
}
