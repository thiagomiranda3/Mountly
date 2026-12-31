import Foundation

extension S3BatchRecord {
  /// Use exactly the same fields as the writer, independent of the profile's
  /// display name, revision or read-only switch. Never store account secrets.
  package struct Destination: Equatable, Sendable {
    private let key: String

    package init?(_ profile: Profile) {
      guard profile.kind == .s3 else { return nil }
      key = profile.recoveryTarget("")
    }
  }

  package static func archive(base: URL = root) async throws -> BatchReceipts.Archive {
    try await BatchReceipts.archive(base: base)
  }
}
