import Foundation

/// A stalled final response must not block another account. Keep each
/// connection serial, including readback, and limit live upload snapshots
/// independently for each provider. No slot is held across user consent.
struct CloudCopyTransfers: Sendable {
  static let googleDrive = Self()
  static let oneDrive = Self()
  static let dropbox = Self()

  private static let work = DispatchQueue(
    label: "Mountly.cloud.copy", qos: .utility, attributes: .concurrent)
  private let turns = RecoveryTurns(limit: 2)

  private init() {}

  func run<T: Sendable>(
    for connection: UUID, _ operation: @Sendable () throws -> T
  ) async throws -> T {
    try await turns.run(for: connection, on: Self.work, operation)
  }
}
