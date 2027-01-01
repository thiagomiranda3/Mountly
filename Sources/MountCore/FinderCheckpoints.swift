import CryptoKit
import Foundation
import Synchronization

/// Some versions of Finder create a temporary AppleDouble for a folder
/// and update the resumable-copy attributes many times. Keep this exact,
/// small control record on this Mac for the duration of the transfer.
/// Never classify a real resource fork, Finder info, tag or unknown
/// attribute as disposable based on the filename alone.
final class FinderCheckpoints: Sendable {
  struct Value: Sendable {
    let original: FinderLocks.File
    let entry: Entry
    let bytes: Data

    let waiting: Journal?
  }
  static let length = 4096
  private let records = Mutex<[String: Value]>([:])
  private struct Created {
    let session: UInt64
    var time: ContinuousClock.Instant
    var progress: ContinuousClock.Instant?
    var extractedAttributes = false
    let save: FinderSaveFolder?
  }
  private let folders = Mutex<[String: Created]>([:])

  // The short-lived positive receipt can authorize one exact retirement.
  // This separate, bounded history can only deny stray cleanup. Neither
  // eviction of a receipt nor a session reset makes a peer's child ours.
  private let cleanupHolds = Mutex(FinderLockHistory())

  private func protect(_ folder: FinderSaveFolder, now: ContinuousClock.Instant) {
    cleanupHolds.withLock {
      $0.retain([folder.path.hashValue: now + .seconds(600)], now: now)
    }
  }

  // A failed directory MOVE can mean that the name already belonged to
  // another writer, or that the server applied it before a disconnect.
  // The OS may try to recursively unlink children it never wrote.
  private let packageHolds = Mutex<FinderLockHistory?>(nil)

  func protectPackage(_ path: String, now: ContinuousClock.Instant = .now) {
    guard let name = path.remoteName, name.lowercased().hasSuffix(".rtfd") else { return }
    let sidecar = parent(path).appendingRemote("._" + name)
    let expiry = now + .seconds(600)
    packageHolds.withLock { history in
      if history == nil { history = FinderLockHistory() }
      history?.retain([path.hashValue: expiry], now: now)
      history?.retain([sidecar.hashValue: expiry], now: now)
    }
  }

  func protectsPackage(_ path: String, now: ContinuousClock.Instant = .now) -> Bool {
    let bytes = path.utf8
    guard bytes.contains(UInt8(ascii: ".")) else { return false }
    return packageHolds.withLock { history in
      guard history != nil else { return false }
      for part in bytes.split(separator: UInt8(ascii: "/")) where part.count > 5 {
        guard String(decoding: part.suffix(5), as: UTF8.self).lowercased() == ".rtfd" else {
          continue
        }
        let folder = String(decoding: bytes[..<part.endIndex], as: UTF8.self)
        if history?.contains(folder.hashValue, at: now) == true { return true }
      }
      return false
    }
  }

  func protectsCleanup(_ path: String, now: ContinuousClock.Instant = .now) -> Bool {
    if protectsPackage(path, now: now) { return true }
    // A scratch-looking name alone can never block a deletion.
    let bytes = path.utf8
    let opening = UInt8(ascii: "(")
    guard bytes.contains(opening) else { return false }
    for part in bytes.split(separator: UInt8(ascii: "/")) where part.first == opening {
      guard FinderSaveFolder.recognizes(String(decoding: part, as: UTF8.self)) else { continue }
      let folder = String(decoding: bytes[..<part.endIndex], as: UTF8.self)
      if cleanupHolds.withLock({ $0.contains(folder.hashValue, at: now) }) { return true }
    }
    return false
  }

  /// Even an exact match of the control bytes must be treated as
  /// ordinary data unless this mount just created its parent item.
  func createdFolder(
    _ path: String, session: UInt64, save: FinderSaveFolder? = nil,
    now: ContinuousClock.Instant = .now
  ) {
    guard let name = path.remoteName else { return }
    let sidecar = parent(path).appendingRemote("._" + name)
    if let save, save.path.utf8.elementsEqual(path.utf8) { protect(save, now: now) }
    folders.withLock { table in
      if table.count >= 128 { table.removeAll(keepingCapacity: true) }
      table[sidecar] = Created(session: session, time: now, save: save)
    }
  }

  func saveFolder(_ path: String, session: UInt64, now: ContinuousClock.Instant = .now)
    -> FinderSaveFolder?
  {
    guard let name = path.remoteName, FinderSaveFolder.recognizes(name) else { return nil }
    let sidecar = parent(path).appendingRemote("._" + name)
    return folders.withLock { table in
      guard let created = table[sidecar], session == created.session, created.time <= now,
        now - created.time < .seconds(60), let save = created.save,
        save.path.utf8.elementsEqual(path.utf8)
      else { return nil }
      return save
    }
  }

  /// Denial and release only. Even an expired claim must let us abort
  /// a failed save without retaining its file handles until the next mount.
  func stagedPackage(at source: String) -> FinderPackageSave? {
    guard let name = source.remoteName, name.lowercased().hasSuffix(".rtfd"),
      let folder = parent(source).remoteName, FinderSaveFolder.recognizes(folder)
    else { return nil }
    let key = parent(parent(source)).appendingRemote("._" + folder)
    return folders.withLock { table in
      guard let stored = table[key] else { return nil }
      return stored.save?.package(at: source, session: stored.session)
    }
  }

  /// The initial claim has to be fresh when the upload starts. Completing
  /// it can take minutes. Only the original in-flight operation, in the
  /// same session and folder instance, may renew the cleanup window.
  func completedSave(
    _ folder: FinderSaveFolder?, session: UInt64, now: ContinuousClock.Instant = .now
  ) {
    guard let folder, let name = folder.path.remoteName else { return }
    // A large transfer may finish after its first hold. A late or stale
    // completion is allowed to veto cleanup, never to grant permission.
    protect(folder, now: now)
    let key = parent(folder.path).appendingRemote("._" + name)
    folders.withLock { table in
      guard let current = table[key], current.save === folder, current.session == session,
        current.time <= now
      else { return }
      table[key]?.time = now
    }
  }

  func recognizesFolder(_ path: String, session: UInt64, now: ContinuousClock.Instant = .now)
    -> Bool
  {
    folders.withLock { table in
      guard let created = table[path], session == created.session, created.time <= now,
        now - created.time < .seconds(60)
      else { return false }
      return true
    }
  }

  /// A mixed selection can take more than ten seconds to reserve. Only
  /// extend a sibling's cleanup refusal while this Finder is still sending
  /// verified, live copy-control records for a folder in that selection.
  func progress(_ path: String, session: UInt64, now: ContinuousClock.Instant = .now) {
    folders.withLock { table in
      guard let item = table[path], item.session == session, item.time <= now,
        now - item.time < .seconds(60)
      else { return }
      table[path]?.progress = now
    }
  }

  func copyingSibling(
    of path: String, session: UInt64, since start: ContinuousClock.Instant,
    now: ContinuousClock.Instant
  ) -> Bool {
    let folder = parent(path)
    return folders.withLock { table in
      table.contains { marker, item in
        guard item.session == session, start <= item.time, let progress = item.progress,
          progress <= now, now - progress < .seconds(10)
        else { return false }
        return parent(marker).utf8.elementsEqual(folder.utf8)
      }
    }
  }

  // Annotate only the exact folder this mount created and then
  // populated with a verified empty archive record. A plain name or
  // a folder created on another Mac is insufficient.
  func archiveFolder(
    _ path: String, session: UInt64, recording: Bool = false,
    now: ContinuousClock.Instant = .now
  ) -> Bool {
    guard let name = path.remoteName else { return false }
    let key = parent(path).appendingRemote("._" + name)
    return folders.withLock { table in
      guard let created = table[key], created.session == session, created.time <= now,
        now - created.time < .seconds(60), created.save == nil
      else { return false }
      if recording { table[key]?.extractedAttributes = true }
      return recording || created.extractedAttributes
    }
  }

  func forgetFolder(_ path: String) {
    guard let name = path.remoteName else { return }
    folders.withLock { $0[parent(path).appendingRemote("._" + name)] = nil }
  }

  func value(_ path: String, session: UInt64) -> Value? {
    guard path.remoteName?.hasPrefix("._") == true else { return nil }
    return records.withLock { table in
      guard let item = table[path], item.original.session == session else { return nil }
      return item
    }
  }

  func children(of path: String, session: UInt64) -> [Entry] {
    records.withLock { table in
      table.compactMap { key, item in
        item.original.session == session && parent(key) == path ? item.entry : nil
      }
    }
  }

  /// Only hold an unpublished, empty AppleDouble for a directory this
  /// bridge just created. The zero-byte journal stays durable until a
  /// recognized control write, actual publication or explicit removal.
  func reserve(
    _ path: String, session: UInt64, journal: Journal, digest: Data,
    storage: Storage
  ) async throws -> FinderLocks.File? {
    guard let name = path.remoteName, name.hasPrefix("._"),
      recognizesFolder(path, session: session)
    else { return nil }
    let snapshot = try journal.files.snapshot(journal.file)
    guard snapshot.size == 0, snapshot.digest == digest else { throw UploadSnapshot.changed }
    let entry = Entry(name: name, modified: Date(), etag: "\"" + UUID().uuidString + "\"")
    let file = FinderLocks.File(
      path: path, entry: entry, digest: digest, session: session, initial: true,
      transient: true)
    try await file.verify(on: storage)
    return try records.withLock { table in
      guard table[path] == nil else { throw Failure(L("Destino modificado."), 412) }
      guard table.count < 128 else { return nil }
      table[path] = Value(original: file, entry: entry, bytes: Data(), waiting: journal)
      return file
    }
  }

  func remove(_ path: String) {
    guard path.remoteName?.hasPrefix("._") == true else { return }
    let old = records.withLock { $0.removeValue(forKey: path) }
    folders.withLock { $0[path] = nil }
    try? old?.waiting?.confirmed()
  }

  func stage(_ file: FinderLocks.File, journal: Journal, digest: Data, storage: Storage)
    async throws -> Bool
  {
    guard file.transient, let previous = value(file.path, session: file.session),
      previous.original.entry == file.entry
    else { return false }
    let snapshot = try journal.files.snapshot(journal.file)
    guard snapshot.size == Self.length, snapshot.digest == digest else {
      throw UploadSnapshot.changed
    }
    let fd = Darwin.open(journal.file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw UploadSnapshot.changed }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    guard let bytes = try handle.read(upToCount: Self.length + 1),
      bytes.count == Self.length, Data(SHA256.hash(data: bytes)) == digest
    else { throw UploadSnapshot.changed }
    guard Self.isCopyProgress(bytes, continuing: previous.waiting == nil) else { return false }
    try await file.verify(on: storage)
    let entry = Entry(
      name: file.entry.name, size: Int64(bytes.count), modified: Date(),
      etag: "\"" + UUID().uuidString + "\"")
    try records.withLock { table in
      guard table[file.path]?.entry == previous.entry else {
        throw Failure(L("Destino modificado."), 412)
      }
      table[file.path] = Value(original: file, entry: entry, bytes: bytes, waiting: nil)
    }
    progress(file.path, session: file.session)
    try? previous.waiting?.confirmed()
    return true
  }

  /// Recognize only the fixed 4 KiB layout observed during native copies.
  /// The two descriptors are a zero FinderInfo plus an ATTR table and the
  /// standard empty resource map. Reject gaps, unknown flags and trailers.
  static func isCopyProgress(_ data: Data, continuing: Bool) -> Bool {
    guard data.count == length else { return false }
    let b = [UInt8](data)
    func int(_ offset: Int) -> Int {
      Int(b[offset]) << 24 | Int(b[offset + 1]) << 16 | Int(b[offset + 2]) << 8 | Int(b[offset + 3])
    }
    guard int(0) == 0x0005_1607, int(4) == 0x0002_0000,
      b[8..<24].elementsEqual("Mac OS X        ".utf8), b[24] == 0, b[25] == 2,
      int(26) == 9, int(30) == 50, int(34) == 3760,
      int(38) == 2, int(42) == 3810, int(46) == 286,
      b[50..<84].allSatisfy({ $0 == 0 }), int(84) == 0x4154_5452,
      int(88) == 0, int(92) == 3810,
      b[104..<118].allSatisfy({ $0 == 0 }), int(116) <= 3,
      b[3810...].elementsEqual(blankResource)
    else { return false }
    let start = int(96)
    let end = start + int(100)
    guard start >= 120, end <= 3810, b[end..<3810].allSatisfy({ $0 == 0 }) else { return false }
    var cursor = 120
    var next = start
    var found = Set<String>()
    for _ in 0..<int(116) {
      guard cursor + 11 <= start, int(cursor) == next,
        b[cursor + 8] == 0, b[cursor + 9] == 0
      else { return false }
      let size = int(cursor + 4)
      let base = cursor + 11
      let limit = base + Int(b[cursor + 10])
      guard limit > base, limit <= start, b[limit - 1] == 0,
        size > 0, size <= end - next,
        let key = String(bytes: b[base..<(limit - 1)], encoding: .ascii),
        found.insert(key).inserted
      else { return false }
      switch key {
      case "com.apple.finder.copy.source":
        // The opaque source varies with the path in 16-byte increments.
        // Only accept the observed range inside a complete control record
        // for a directory created on this mount, never a real resource fork.
        guard (240...1024).contains(size), size.isMultiple(of: 16) else { return false }
      case "com.apple.metadata:kMDItemResumableCopy":
        guard b[next..<(next + size)].elementsEqual(resumable) else { return false }
      case "com.apple.finder.copy.checkpoint#N":
        guard size == 8 else { return false }
      default:
        return false
      }
      next += size
      // Finder does not zero the alignment padding between attribute
      // names. Only skip the 0...3 bytes required by the next header.
      cursor = (limit + 3) & ~3
      guard cursor <= start else { return false }
    }
    return next == end && cursor == start
      && (continuing || found.contains("com.apple.finder.copy.source"))
  }

  // Binary property list containing just the Boolean true.
  private static let resumable: [UInt8] = {
    var bytes = [UInt8](repeating: 0, count: 42)
    bytes.replaceSubrange(0..<8, with: "bplist00".utf8)
    bytes[8] = 9
    bytes[9] = 8
    bytes[16] = 1
    bytes[17] = 1
    bytes[25] = 1
    bytes[41] = 9
    return bytes
  }()

  private static let blankResource: [UInt8] = {
    var map = [UInt8](repeating: 0, count: 286)
    for start in [0, 256] {
      map[start + 2] = 1
      map[start + 6] = 1
      map[start + 15] = 30
    }
    let label = "This resource fork intentionally left blank   ".utf8
    map.replaceSubrange(16..<(16 + label.count), with: label)
    map[281] = 28
    map[283] = 30
    map[284] = 255
    map[285] = 255
    return map
  }()
}
