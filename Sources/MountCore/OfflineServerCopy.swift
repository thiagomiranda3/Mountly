import CryptoKit
import Foundation

/// An explicit export is separate from the writable disk. Keep only the
/// selected version, never the local draft or the mounted storage itself.
package final class OfflineServerCopy: Sendable {
  package let path: String
  private let entry: Entry
  private let origin: Storage.Session
  private let reviewedDigest: Data?
  package let estimatedBytes: Int64
  package var compared: Bool { reviewedDigest != nil }
  package var size: Int64 { entry.size }

  init?(path: String, entry: Entry, digest: Data?, origin: Storage.Session) {
    guard !entry.directory, entry.size >= 0, entry.etag != "unsupported",
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true,
      digest == nil || digest?.count == 32
    else { return nil }
    let (bytes, overflow) = entry.size.multipliedReportingOverflow(by: digest == nil ? 2 : 1)
    guard !overflow else { return nil }
    self.path = path
    self.entry = entry
    self.origin = origin
    self.reviewedDigest = digest
    estimatedBytes = bytes
  }

  package func validate(_ storage: Storage) throws {
    try storage.checkSession(origin)
  }

  static var changed: Failure {
    Failure(L("O arquivo no servidor mudou desde a consulta. Confira as versões novamente."), 412)
  }

  @concurrent package func save(
    from storage: Storage, to destination: URL, approval: CopyApproval, control: DownloadControl,
    progress: @escaping @Sendable (Int64, Int64) async -> Void
  ) async throws {
    guard storage.profile.kind.web || storage.profile.kind.usesRename,
      try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8)
    else { throw Self.changed }
    try await control.checkpoint()
    try storage.checkSession(origin)
    try approval.validate(storage, destination)
    guard !FileManager.default.fileExists(atPath: destination.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    try Storage.requireLocalSpace(in: destination.deletingLastPathComponent(), bytes: size)
    let digest: Data
    if let reviewedDigest {
      digest = reviewedDigest
    } else if size == 0 {
      digest = Data(SHA256.hash(data: Data()))
    } else {
      await progress(0, size)
      digest = try await inspect(storage, control: control)
    }
    let proof = DownloadProof(path: path, size: size, digest: digest, reviewed: entry) {
      try storage.checkSession(self.origin)
    }
    try await storage.download(
      path, to: destination, control: control, batchEntry: nil, verifiedCopy: true,
      required: proof, approval: approval, session: origin.generation, progress: progress)
  }

  /// Listing-only results do not identify the bytes. Get a reference
  /// without writing anything, then require it for the separate download.
  private func inspect(_ storage: Storage, control: DownloadControl) async throws -> Data {
    defer { control.setPhase(.transferring) }
    while true {
      try await control.checkpoint()
      try storage.checkSession(origin)
      control.setPhase(.checkingServer(checked: 0, size: size))
      try await storage.checkCopySource(path, entry: entry, session: origin.generation)
      do {
        let ticket = try await storage.independentStream(
          path, entry: entry, range: 0..<size, browsing: false, session: origin.generation,
          control: control)
        var hash = SHA256()
        var count: Int64 = 0
        var last = ContinuousClock.now
        try await storage.consume(
          path, entry: entry, range: 0..<size, prepared: ticket, allowCachedFallback: false,
          copyControl: control, session: origin.generation
        ) { block in
          hash.update(data: block)
          count += Int64(block.count)
          if last.duration(to: .now) >= .milliseconds(200) {
            control.setPhase(.checkingServer(checked: count, size: size))
            last = .now
          }
        }
        try control.checkReading()
        guard count == size else { throw Self.changed }
        return Data(hash.finalize())
      } catch is DownloadPaused {
        // A paused verification never combines two independent replies.
        continue
      }
    }
  }
}
