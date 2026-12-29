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

  @concurrent static func readCopy<T: Sendable>(
    on queue: DispatchQueue, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await withTaskExecutorPreference(queue) {
      try Task.checkCancellation()
      return try body()
    }
  }

  @concurrent static func read<T: Sendable>(
    for profile: UUID, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await scans.run(for: profile, on: pages, body)
  }

  @concurrent package static func perform<T: Sendable>(
    for profile: UUID, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await transfers.run(for: profile, on: files, body)
  }
}
