import Foundation

/// Keep a large export from holding up a page of metadata. Both queues are
/// demand-driven. The work remains in its original cancellable Swift task.
package enum RecoveryIO {
  static let pages = DispatchQueue(label: "Mountly.recovery.pages", qos: .userInitiated)
  static let files = DispatchQueue(label: "Mountly.recovery.files", qos: .userInitiated)

  @concurrent static func readCopy<T: Sendable>(
    on queue: DispatchQueue, _ body: @Sendable () throws -> T
  ) async throws -> T {
    try await withTaskExecutorPreference(queue) {
      try Task.checkCancellation()
      return try body()
    }
  }

  @concurrent static func read<T: Sendable>(_ body: @Sendable () throws -> T) async rethrows -> T {
    try await withTaskExecutorPreference(pages) { try body() }
  }

  @concurrent package static func perform<T: Sendable>(_ body: @Sendable () throws -> T)
    async rethrows -> T
  {
    try await withTaskExecutorPreference(files) { try body() }
  }
}
