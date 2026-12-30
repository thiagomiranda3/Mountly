import Foundation

package enum ConnectionResult: Equatable, Sendable {
  case available, emptyBucket, emptyPrefix, nativeAddress
  case verifiedSSH(String)
}

extension Account {
  /// Always create a private read session for the test. Cancellation must
  /// never interrupt a transfer on a mounted volume with the same profile.
  @concurrent package func testConnection() async throws -> ConnectionResult {
    try Task.checkCancellation()
    var draft = self
    if draft.profile.name.isEmpty { draft.profile.name = "Mountly" }
    if draft.profile.kind.native {
      _ = try draft.profile.shareURL()
      return .nativeAddress
    }
    let storage = try Storage(draft)
    let session = storage.sessionGeneration
    do {
      return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        if storage.profile.kind == .s3 {
          return try await storage.checkS3Connection(session: session)
        }
        if storage.profile.kind == .sftp {
          return try await storage.checkSSHConnection(session: session)
        }
        _ = try await storage.list("", session: session)
        try Task.checkCancellation()
        return .available
      } onCancel: {
        storage.resetSession()
      }
    } catch {
      try Task.checkCancellation()
      throw error
    }
  }
}
