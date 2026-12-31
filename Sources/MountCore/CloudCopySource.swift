import Foundation

/// A reviewed local file. Retain an open descriptor while the user is at
/// the browser, not an additional copy of the file or a writable token.
package struct CloudCopySource: Sendable {
  package enum Service: Sendable { case dropbox, oneDrive, googleDrive }
  static let dropboxLimit: Int64 = 150 << 20
  static let chunkedLimit: Int64 = 1 << 30
  let service: Service
  private let local: EditSession.RetainedCopy
  private let entry: Entry
  private let resolved: URL
  let fingerprint: Data
  let dropboxHash: String?
  package var name: String { entry.name }
  package var size: Int64 { entry.size }
  package let metadata: MacMetadata

  package static func select(_ url: URL, for service: Service) async throws -> Self {
    let folder = try await LocalCopyFolder.inspect(url.deletingLastPathComponent())
    let file = try await EditSession.RetainedCopy.select(url, in: folder)
    return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try file.validate()
      switch service {
      case .dropbox:
        guard (0...dropboxLimit).contains(file.bytes) else { throw tooLarge }
      case .oneDrive, .googleDrive:
        guard (1...chunkedLimit).contains(file.bytes) else {
          if service == .googleDrive {
            throw Failure(
              L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao Google Drive."), 413)
          }
          throw Failure(L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao OneDrive."), 413)
        }
      }
      try MacMetadata.checkDocument(url, folder: false)
      let metadata = try MacMetadata.inspect(url)
      guard !metadata.contains(.resourceFork) else {
        throw Failure(
          L("Este arquivo contém recursos do Mac. Comprima-o no Finder e selecione o arquivo ZIP."))
      }
      let handle = try file.independentReader()
      let stamp = try CopyStamp(handle.fileDescriptor)
      // A panel may return /var instead of /private/var. Resolve the
      // parent once while retaining the selected descriptor. The snapshot
      // then refuses any replacement link in that canonical path.
      let parent = url.deletingLastPathComponent()
      guard let raw = realpath(parent.path, nil) else { throw changed }
      defer { free(raw) }
      let exact = URL(fileURLWithFileSystemRepresentation: raw, isDirectory: true, relativeTo: nil)
      let resolved = exact.appendingPathComponent(url.lastPathComponent, isDirectory: false)
      guard try CopyStamp(at: resolved.path) == stamp else { throw changed }
      let review = try ComparisonFolder.localEntry(resolved)
      guard !review.directory, review.size == file.bytes else { throw changed }
      var digest = service == .dropbox ? DropboxDigest() : nil
      let fingerprint = try fileDigest(
        descriptor: handle.fileDescriptor, observing: { digest?.append($0) }
      ) {
        try CopyStamp($0) == stamp
      }
      try file.validate()
      return Self(
        service: service, local: file, entry: review, resolved: resolved, fingerprint: fingerprint,
        dropboxHash: digest?.finish(),
        metadata: metadata)
    }
  }

  /// Freeze only after approval. Compare the anonymous file with the
  /// selection, even if another writer preserved the length and date.
  func snapshot() throws -> UploadSnapshot {
    try local.validate()
    let copy = try UploadSnapshot(resolved, reviewed: entry)
    try local.validate()
    guard copy.digest == fingerprint, copy.size == size else { throw Self.changed }
    return copy
  }

  func check() throws { try local.validate() }

  // A manual comparison may follow an arbitrarily long pause on the
  // selection page. Recheck both the original descriptor and its bytes.
  func confirmSelection() throws {
    let handle = try local.independentReader()
    let stamp = try CopyStamp(handle.fileDescriptor)
    let actual = try fileDigest(descriptor: handle.fileDescriptor) {
      try CopyStamp($0) == stamp
    }
    try local.validate()
    guard actual == fingerprint else { throw Self.changed }
  }

  static var changed: Failure {
    Failure(L("O arquivo local mudou. Escolha o arquivo novamente antes de enviar."), 412)
  }

  static var tooLarge: Failure {
    Failure(L("Escolha um arquivo de até 150 MiB para enviar ao Dropbox."), 413)
  }
}
