import Foundation

/// A stalled final response must not block another account. Keep each
/// connection serial, including readback, and limit live upload snapshots
/// independently for each provider. No slot is held across user consent.
struct CloudCopyTransfers: Sendable {
  static let googleDrive = Self("googleDrive.copy")
  static let oneDrive = Self("onedrive.copy")
  static let dropbox = Self("dropbox.copy")
  static let oneDriveConsent = Self("onedrive.consent", qos: .userInitiated)
  static let dropboxConsent = Self("dropbox.consent", qos: .userInitiated)

  private let work: DispatchQueue
  private let turns = RecoveryTurns(limit: 2)

  private init(_ name: String, qos: DispatchQoS = .utility) {
    work = DispatchQueue(label: "Mountly." + name, qos: qos, attributes: .concurrent)
  }

  func run<T: Sendable>(
    for connection: UUID, progress: @Sendable (CloudCopyPhase) -> Void = { _ in },
    _ operation: @Sendable (DownloadControl) throws -> T
  ) async throws -> T {
    let control = DownloadControl()
    return try await withTaskCancellationHandler {
      try await turns.run(for: connection, on: work, onWait: { progress(.queued) }) {
        try control.checkCancelled()
        return try operation(control)
      }
    } onCancel: {
      // Wake only this operation's active channel. A cancelled final
      // request still returns its uncertain receipt to the caller.
      control.cancel()
    }
  }
}
