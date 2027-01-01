import Foundation

extension Account {
  var cloudCopyService: CloudCopySource.Service? {
    let service: CloudCopySource.Service
    switch profile.kind {
    case .drive: service = .googleDrive
    case .onedrive: service = .oneDrive
    case .dropbox: service = .dropbox
    default: return nil
    }
    return (try? copyIdentity(for: service)) == nil ? nil : service
  }

  func copyIdentity(for service: CloudCopySource.Service) throws -> CloudIdentity {
    switch service {
    case .googleDrive: try googleDriveCopyIdentity()
    case .oneDrive: try oneDriveCopyIdentity()
    case .dropbox: try dropboxCopyIdentity()
    }
  }
}

/// A reviewed local file. Retain an open descriptor while the user is at
/// the browser, not an additional copy of the file or a writable token.
package struct CloudCopySource: Sendable {
  package enum Service: Sendable { case dropbox, oneDrive, googleDrive }
  static let dropboxDirectLimit: Int64 = 150 << 20
  static let dropboxLimit = chunkedLimit
  static let chunkedLimit: Int64 = 1 << 30
  let service: Service
  private let local: EditSession.RetainedCopy
  private let entry: Entry
  private let resolved: URL
  let fingerprint: Data
  let dropboxHash: Data?
  let dropboxBlocks: Data?
  private let isDriveClient: Bool
  private var promises: PromisedSelection?

  func allowsGoogleDriveUpload(using registration: Data) -> Bool {
    service == .googleDrive && !isDriveClient && fingerprint != registration
  }

  package var name: String { entry.name }
  package var size: Int64 { entry.size }
  package let metadata: MacMetadata

  package static func select(
    _ url: URL, for service: Service, excluding mounts: [URL] = [],
    promises: PromisedSelection? = nil,
    isolation: isolated (any Actor)? = #isolation
  )
    async throws -> Self
  {
    try await RecoveryIO.readCopy(on: RecoveryIO.files, isolation: isolation) {
      try promises?.validate([url])
      return try OfflineDocument.read(url, excluding: mounts) { _, original in
        let folder = try LocalCopyFolder.openOnFileQueue(url.deletingLastPathComponent())
        try OfflineDocument.requireUnmanaged(folder.volumePath, excluding: mounts)
        let file = try EditSession.RetainedCopy.openOnFileQueue(url, in: folder)
        var result = try review(url, file: file, original: original, for: service)
        try promises?.validate([url])
        result.promises = promises
        return result
      }
    }
  }

  // Recheck against the live mount list after a long hash or account lookup.
  // The UI can perform these two string checks without touching the disk.
  package func requireLocal(excluding mounts: [URL]) throws {
    try OfflineDocument.requireUnmanaged(resolved.path, excluding: mounts)
    try OfflineDocument.requireUnmanaged(local.volumePath, excluding: mounts)
  }

  private static func review(
    _ url: URL, file: EditSession.RetainedCopy, original: CopyStamp,
    for service: Service
  ) throws -> Self {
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
    guard stamp == original else { throw changed }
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
    var digest =
      service == .dropbox ? DropboxDigest(recordBlocks: file.bytes > dropboxDirectLimit) : nil
    // A registration rejected as a document must stay rejected if
    // another client is chosen. Inspect only small Drive selections in
    // the same pass as the hash, without reopening the path.
    var candidate: Data? =
      service == .googleDrive && file.bytes <= GoogleDriveClient.registrationLimit ? Data() : nil
    let fingerprint = try fileDigest(
      descriptor: handle.fileDescriptor,
      observing: { bytes in
        digest?.append(bytes)
        if let count = candidate?.count {
          if bytes.count <= GoogleDriveClient.registrationLimit - count {
            candidate?.append(contentsOf: bytes)
          } else {
            candidate = nil
          }
        }
      },
      accepting: { try CopyStamp($0) == stamp })
    try file.validate()
    let hash = digest?.finishBytes()
    return Self(
      service: service, local: file, entry: review, resolved: resolved, fingerprint: fingerprint,
      dropboxHash: hash, dropboxBlocks: digest?.recordedBlocks,
      isDriveClient: candidate.flatMap { try? GoogleDriveClient($0) } != nil,
      metadata: metadata)
  }

  /// Freeze only after approval. Compare the anonymous file with the
  /// selection, even if another writer preserved the length and date.
  func snapshot() throws -> UploadSnapshot {
    try check()
    let copy = try UploadSnapshot(resolved, reviewed: entry)
    try check()
    guard copy.digest == fingerprint, copy.size == size else { throw Self.changed }
    return copy
  }

  func check() throws {
    try promises?.validate([resolved])
    try local.validate()
  }

  // A manual comparison may follow an arbitrarily long pause on the
  // selection page. Recheck both the original descriptor and its bytes.
  func confirmSelection() throws {
    let handle = try local.independentReader()
    let stamp = try CopyStamp(handle.fileDescriptor)
    let actual = try fileDigest(descriptor: handle.fileDescriptor) {
      try CopyStamp($0) == stamp
    }
    try check()
    guard actual == fingerprint else { throw Self.changed }
  }

  static var changed: Failure {
    Failure(L("O arquivo local mudou. Escolha o arquivo novamente antes de enviar."), 412)
  }

  static var tooLarge: Failure {
    Failure(L("Escolha um arquivo de até 1 GiB para enviar ao Dropbox."), 413)
  }
}
