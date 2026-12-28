import Foundation

extension Profile {
  /// An endpoint match alone does not identify an account. Require the same
  /// access-key identity, or the same AWS profile and expected account owner.
  package func canCopyOnService(to output: Profile) -> Bool {
    kind == .s3 && output.kind == .s3 && id != output.id && !writableDisk
      && output.canWrite && !output.usesLocalDisk
      && !bucket.isEmpty && !output.bucket.isEmpty
      && bucket.caseInsensitiveCompare(output.bucket) != .orderedSame
      && endpoint.lowercased() == output.endpoint.lowercased() && port == output.port
      && region.utf8.elementsEqual(output.region.utf8) && allowPlain == output.allowPlain
      && !user.isEmpty && user.utf8.elementsEqual(output.user.utf8)
      && awsProfile == output.awsProfile
  }
}

/// A plan is tied to both live sessions. Only the object body moves inside
/// the service. Local verification reads the source and destination once.
package struct BucketCopy: Sendable {
  let source: Storage
  let output: Storage
  let sourceToken: UInt64
  let targetToken: UInt64
  let entry: Entry
  let path: String
  let target: String
  package var verificationBytes: Int64 { entry.size * 2 }

  package init(from source: Storage, path: String, entry: Entry, to output: Storage, target: String)
    throws
  {
    guard source.profile.canCopyOnService(to: output.profile), !entry.directory, entry.versioned,
      entry.size >= 0, entry.size <= Int64.max / 2, !path.isEmpty, !target.isEmpty,
      try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8),
      try pathParts(target).joined(separator: "/").utf8.elementsEqual(target.utf8),
      S3Trash.original(path) == nil, S3Trash.original(target) == nil,
      let leaf = path.split(separator: "/").last, leaf.utf8.elementsEqual(entry.name.utf8)
    else { throw Failure(L("Conexões S3 incompatíveis.")) }
    self.source = source
    self.output = output
    self.sourceToken = source.sessionGeneration
    self.targetToken = output.sessionGeneration
    self.entry = entry
    self.path = path
    self.target = target
  }

  func check() throws {
    try Task.checkCancellation()
    try source.checkReadSession(sourceToken)
    try output.checkSession(targetToken)
  }
  @discardableResult @concurrent package func run() async throws -> Entry {
    try check()
    let read = try MutationGuard.shared.reserve(source.profile, [path])
    defer { MutationGuard.shared.release(read) }
    let write = try MutationGuard.shared.reserve(output.profile, [target])
    defer { MutationGuard.shared.release(write) }
    defer {
      source.refresh()
      output.refresh()
    }
    do {
      let result = try await output.executeBucketCopy(self)
      try check()
      source.fileHistory.record(.copy, .confirmed, path: path)
      output.fileHistory.record(.copy, .confirmed, path: target)
      return result
    } catch {
      source.fileHistory.record(.copy, .needsReview, path: path)
      output.fileHistory.record(.copy, .needsReview, path: target)
      throw error
    }
  }
}
