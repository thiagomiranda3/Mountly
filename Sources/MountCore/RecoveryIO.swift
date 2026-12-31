import Foundation

/// Limit simultaneous disk work independently of the number of profiles.
/// The queues are demand-driven and the caller keeps its Swift task.
package enum RecoveryIO {
  private static let pages = DispatchQueue(
    label: "Mountly.recovery.pages", qos: .userInitiated, attributes: .concurrent)
  static let files = DispatchQueue(
    label: "Mountly.recovery.files", qos: .utility, attributes: .concurrent)
  private static let scans = RecoveryTurns(limit: 4)
  private static let transfers = RecoveryTurns(limit: 3)

  /// Install the preference on the caller's actor. A hop to the default
  /// cooperative executor first would queue local work behind unrelated tasks.
  static func readCopy<T: Sendable>(
    on queue: DispatchQueue = .global(qos: .utility), isolation: isolated (any Actor)? = #isolation,
    _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await withTaskExecutorPreference(queue, isolation: isolation) {
      try await readOnFileQueue(body)
    }
  }

  @concurrent private static func readOnFileQueue<T: Sendable>(
    _ body: @Sendable () throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    return try body()
  }

  @concurrent static func read<T: Sendable>(
    for profile: UUID, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await scans.run(for: profile, on: pages, body)
  }

  /// An export can briefly return to its session for a final identity
  /// check without relinquishing the per-disk reservation.
  @concurrent static func transfer<T: Sendable>(
    for profile: UUID, _ body: @Sendable () async throws -> T
  ) async throws -> T {
    try await transfers.withSlot(for: profile) {
      try await withTaskExecutorPreference(files) {
        try Task.checkCancellation()
        return try await body()
      }
    }
  }

  @concurrent package static func perform<T: Sendable>(
    for profile: UUID, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await transfers.run(for: profile, on: files, body)
  }
}
