import CryptoKit
import Foundation

/// Volatile approval for the current mount, never persisted or replayed
/// automatically at launch. Do not retain a live transport or a full listing.
package struct QueuedAdditions: Sendable, Identifiable {
  package let id = UUID()
  package let volume: UUID
  package let name: String
  package let source: String
  package let target: URL
  package let files: Int
  package let folders: Int
  package let bytes: Int64
  private weak var owner: Storage?
  private let generation: UInt64
  private let fingerprint: Data
  private let indices: [Int]?
  private let digests: Data
  let folder: CopyNode
  var payloadSize: Int {
    (indices?.count ?? 0) * MemoryLayout<Int>.stride + digests.count + fingerprint.count
  }

  fileprivate init(_ review: ReviewedAdditions) throws {
    let selected = review.selection
    let plan = selected.plan
    try plan.checkSessions()
    guard let directory = plan.targets[""] else { throw FolderComparison.changed }
    folder = directory
    owner = selected.storage
    volume = selected.storage.profile.id
    name = selected.storage.profile.name
    generation = plan.sourceGeneration
    source = selected.source
    target = selected.target
    files = selected.files
    folders = selected.folders
    bytes = selected.bytes
    fingerprint = try plan.queueFingerprint()
    indices = selected.count == plan.creations ? nil : selected.indices
    var data = Data(capacity: review.weak.count * 32)
    if !review.weak.isEmpty {
      for index in selected.indices {
        try Task.checkCancellation()
        if let digest = review.weak[index] {
          guard digest.count == 32 else { throw FolderComparison.changed }
          data.append(digest)
        }
      }
    }
    guard data.count == review.weak.count * 32 else { throw FolderComparison.changed }
    digests = data
    try plan.checkSessions()
  }

  package func matches(_ storage: Storage) -> Bool {
    storage === owner && storage.profile.id == volume && storage.sessionGeneration == generation
  }

  /// Load a fresh manifest and bind the selection to it before reading a
  /// single payload. A replacement mount must never inherit the approval.
  @concurrent package func restore(using storage: Storage) async throws -> ReviewedAdditions {
    try Task.checkCancellation()
    guard matches(storage) else { throw FolderComparison.changed }
    let plan = try await TransferPreview.load(
      from: .remote(storage, source), to: .local(target))
    guard matches(storage), try plan.queueFingerprint() == fingerprint else {
      throw FolderComparison.changed
    }
    let selected = try await plan.selectAdditions(indices)
    guard indices == nil || selected.indices == indices,
      selected.files == files, selected.folders == folders, selected.bytes == bytes
    else { throw FolderComparison.changed }
    var weak = [Int: Data]()
    var cursor = 0
    for index in selected.indices {
      try Task.checkCancellation()
      guard let entry = plan.items[index].source else { throw FolderComparison.changed }
      if entry.directory || entry.versioned || storage.profile.kind == .demo { continue }
      guard cursor + 32 <= digests.count else { throw FolderComparison.changed }
      weak[index] = digests.subdata(in: cursor..<(cursor + 32))
      cursor += 32
    }
    guard cursor == digests.count, matches(storage) else { throw FolderComparison.changed }
    return ReviewedAdditions(selection: selected, weak: weak)
  }
}

extension ReviewedAdditions {
  @concurrent package func queued() async throws -> QueuedAdditions {
    try QueuedAdditions(self)
  }
}

extension TransferPreview {
  /// The directory order is stable and byte sorted. Include kept names and
  /// exact spellings, directory identities and validators on both sides.
  fileprivate func queueFingerprint() throws -> Data {
    guard case .remote(_, let path) = source, case .local(let root) = destination,
      let node = targets[""]
    else { throw FolderComparison.changed }
    var stamp = QueueFingerprint()
    stamp.include(path)
    stamp.include(root.path)
    stamp.include(node)
    stamp.include(UInt64(items.count))
    for (i, item) in items.enumerated() {
      if i.isMultiple(of: 128) { try Task.checkCancellation() }
      stamp.include(item.id)
      stamp.include(item.source)
      stamp.include(item.destination)
      stamp.include(item.action == .create ? UInt8(1) : UInt8(0))
      if item.directory {
        if let node = targets[item.id] {
          stamp.include(UInt8(1))
          stamp.include(node)
        } else {
          stamp.include(UInt8(0))
        }
      }
    }
    return stamp.finish()
  }
}

private struct QueueFingerprint {
  private var hash = SHA256()
  private var buffer = Data(capacity: 32 * 1024)
  mutating func include<T: FixedWidthInteger>(_ value: T) {
    withUnsafeBytes(of: value.littleEndian) { buffer.append(contentsOf: $0) }
  }
  mutating func include(_ value: String) {
    include(UInt64(value.utf8.count))
    buffer.append(contentsOf: value.utf8)
    if buffer.count >= 16 * 1024 {
      hash.update(data: buffer)
      buffer.removeAll(keepingCapacity: true)
    }
  }
  mutating func include(_ node: CopyNode) {
    include(node.device)
    include(node.inode)
    include(node.birth)
    include(node.nanos)
  }
  mutating func include(_ entry: Entry?) {
    guard let entry else {
      include(UInt8(0))
      return
    }
    include(entry.directory ? UInt8(1) : UInt8(2))
    include(entry.name)
    include(entry.size)
    include(entry.etag)
    include(entry.modified.timeIntervalSinceReferenceDate.bitPattern)
  }
  mutating func finish() -> Data {
    hash.update(data: buffer)
    return Data(hash.finalize())
  }
}
