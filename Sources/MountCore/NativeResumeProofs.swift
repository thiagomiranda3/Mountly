import Foundation

/// On reopening a partially cached file, WebDAVFS can send If-Range
/// with a one-second date, even when the server supplied an ETag. A
/// date cannot identify the prefix already held by the kernel. Retain
/// a digest of the entire verified 200 response, never its payload.
/// NativeReadDelivery serializes access with other read bookkeeping.
struct NativeResumeProofs {
  private struct Proof {
    let path: String
    let entry: Entry
    let session: UInt64
    let digest: Data
    let attributes: Bool
    let until: ContinuousClock.Instant

    var identity: UInt64 {
      var key = Hasher()
      key.combine(path)
      key.combine(entry.modified.timeIntervalSince1970.rounded(.down))
      return UInt64(truncatingIfNeeded: key.finalize())
    }
  }

  private static let batch = 64
  private var current = [String: Proof]()
  private var previous = [String: Proof]()
  // A re-used date after eviction or a second version can never
  // authorize a suffix. A hash collision only denies a continuation.
  private var retired = FinderPathHistory()

  mutating func observed(
    _ path: String, entry: Entry, session: UInt64, digest: Data,
    attributes: Bool = false, now: ContinuousClock.Instant = .now
  ) {
    guard !entry.directory, entry.size > 1, digest.count == 32 else { return }
    let next = Proof(
      path: path, entry: entry, session: session, digest: digest, attributes: attributes,
      until: now + .seconds(600))
    if let old = current.removeValue(forKey: path) ?? previous.removeValue(forKey: path),
      old.digest != digest || !old.path.utf8.elementsEqual(path.utf8)
        || old.entry.modified.timeIntervalSince1970.rounded(.down)
          != entry.modified.timeIntervalSince1970.rounded(.down)
    {
      retired.add(old.identity)
    }
    if current.count >= Self.batch {
      for old in previous.values { retired.add(old.identity) }
      swap(&current, &previous)
      current.removeAll(keepingCapacity: true)
    }
    guard !retired.contains(next.identity) else { return }
    current[path] = next
  }

  private func recent(
    _ path: String, session: UInt64, now: ContinuousClock.Instant
  ) -> Proof? {
    guard let proof = current[path] ?? previous[path], proof.until > now,
      proof.path.utf8.elementsEqual(path.utf8), proof.session == session,
      !retired.contains(proof.identity)
    else { return nil }
    return proof
  }

  // Only for routing a read warning. The original date cannot authorize
  // bytes and may still identify a failed read after a peer changed the file.
  func attributeDate(
    _ path: String, session: UInt64, now: ContinuousClock.Instant = .now
  ) -> Date? {
    guard let proof = recent(path, session: session, now: now), proof.attributes else { return nil }
    return proof.entry.modified
  }

  func expected(
    _ path: String, entry: Entry, session: UInt64, now: ContinuousClock.Instant = .now
  ) -> Data? {
    guard let proof = recent(path, session: session, now: now), proof.entry == entry else {
      return nil
    }
    return proof.digest
  }
}
