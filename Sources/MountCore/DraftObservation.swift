import Foundation

extension EditSession {
  /// Volatile evidence only. A restart loses the observation and must not
  /// turn an old queue entry into permission to upload.
  package struct DraftObservation: Sendable {
    package let event: UUID
    let session: UUID
    let visible: String
    let stamp: Stamp?
    let inode: ino_t?
    let digest: Data?
  }

  func automaticMismatch(_ path: String) -> Failure {
    Failure(
      L("O arquivo mudou entre o salvamento e o envio automático. Revise antes de enviar.") + " "
        + path, 412)
  }

  func editPath(_ visible: String) -> String? {
    guard let container else { return visible }
    let prefix = container + "/"
    guard visible.utf8.starts(with: prefix.utf8) else { return nil }
    return String(decoding: visible.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
  }

  /// Start at the file event, before the quiet period. Reading an open file
  /// on the utility task never holds the actor or the FSEvents delivery queue.
  package func observeDraft(_ visible: String, event: UUID) async throws -> DraftObservation {
    guard storage.profile.autoUpload == true, DiskEvents.eligible(visible),
      !drafts.needsReview, drafts.paths[visible] == event,
      let device, let path = editPath(visible)
    else { throw changed }
    let url = try file(path)
    var s = stat()
    let empty = DraftObservation(
      event: event, session: identity, visible: visible,
      stamp: nil, inode: nil, digest: nil)
    if lstat(url.path, &s) != 0 {
      if errno == ENOENT || errno == ENOTDIR { return empty }
      throw invalid
    }
    guard s.st_dev == device else { throw invalid }
    guard s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else { return empty }
    let stamp = Stamp(s)
    let inode = s.st_ino
    let digest = try await Self.observeBytes(url, expected: stamp, inode: inode, device: device)
    try Task.checkCancellation()
    guard drafts.paths[visible] == event, !drafts.needsReview else { throw changed }
    try checkShadow()
    let after = try info(url)
    guard Stamp(after) == stamp, after.st_ino == inode else { throw automaticMismatch(path) }
    return DraftObservation(
      event: event, session: identity, visible: visible,
      stamp: stamp, inode: inode, digest: digest)
  }

  @concurrent private static func observeBytes(
    _ url: URL, expected: Stamp, inode: ino_t,
    device: dev_t
  ) async throws -> Data {
    try Task.checkCancellation()
    return try fileDigest(
      url,
      accepting: { info in
        info.st_dev == device && info.st_ino == inode && Stamp(info) == expected
      })
  }

  func validate(_ evidence: DraftObservation, visible: String) throws {
    guard evidence.session == identity, evidence.visible.utf8.elementsEqual(visible.utf8),
      drafts.paths[visible] == evidence.event, !drafts.needsReview
    else { throw changed }
  }
}
