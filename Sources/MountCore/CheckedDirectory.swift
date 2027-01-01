import Foundation

/// Capture directory membership twice, using two independent streams. On a
/// cold exFAT directory the first high-level enumeration may silently omit a
/// contiguous range of names. A partial scan must not prove that a file is gone.
struct CheckedDirectory {
  struct Identity: Equatable, Sendable {
    let node: CopyNode
    let size: off_t
    let modified: time_t
    let modifiedNanos: Int
    let changed: time_t
    let changedNanos: Int

    func sameDirectory(_ other: Identity) -> Bool {
      node == other.node
    }

    init(_ value: stat) throws {
      guard value.st_mode & S_IFMT == S_IFDIR else { throw CheckedDirectory.incomplete }
      node = CopyNode(value)
      size = value.st_size
      modified = value.st_mtimespec.tv_sec
      modifiedNanos = value.st_mtimespec.tv_nsec
      changed = value.st_ctimespec.tv_sec
      changedNanos = value.st_ctimespec.tv_nsec
    }
  }

  static var incomplete: Failure {
    Failure(
      L("A pasta mudou ou a leitura ficou incompleta. Confira os arquivos e tente novamente."), 412)
  }
  private let url: URL
  private let identity: Identity
  var node: CopyNode { identity.node }
  private let names: [String]
  private let drifted: Bool

  init(_ url: URL, device: dev_t? = nil, forReview: Bool = false, maxEntries: Int = .max) throws {
    try Task.checkCancellation()
    self.url = url
    var initial = stat()
    guard url.isFileURL, lstat(url.path, &initial) == 0,
      device == nil || initial.st_dev == device
    else { throw Self.incomplete }
    identity = try Identity(initial)
    var rows = [String]()
    drifted = try Self.scan(url, expecting: identity, forReview: forReview) {
      guard rows.count < maxEntries else { throw Self.incomplete }
      rows.append($0)
    }
    names = rows
  }

  /// Do not depend on filesystem iteration order. Require the original
  /// spelling as well as unique, canonically distinct names on both passes.
  func verified() throws -> [String] {
    try Task.checkCancellation()
    guard !drifted else { throw Self.incomplete }
    var remaining = Set(names)
    guard remaining.count == names.count else { throw Self.incomplete }
    try Self.scan(url, expecting: identity) { name in
      guard let original = remaining.remove(name), original.utf8.elementsEqual(name.utf8) else {
        throw Self.incomplete
      }
    }
    guard remaining.isEmpty else { throw Self.incomplete }
    return names
  }

  /// A writable Mac volume can create or remove AppleDouble files while
  /// we enumerate it. A mismatch never authorizes using either listing.
  /// Require two new strict passes and compare all user names byte for byte
  /// against the original scan. Never retry I/O errors or a replaced folder.
  func verifiedForReview(ignoring auxiliary: (String) -> Bool) throws -> [String] {
    try Task.checkCancellation()
    var remaining = Set(names)
    guard remaining.count == names.count else { throw Self.incomplete }
    var changed = drifted
    let moved = try Self.scan(url, expecting: identity, forReview: true) { name in
      if let original = remaining.remove(name) {
        guard original.utf8.elementsEqual(name.utf8) else { throw Self.incomplete }
      } else {
        guard auxiliary(name) else { throw Self.incomplete }
        changed = true
      }
    }
    if !changed && !moved && remaining.isEmpty { return names }
    guard remaining.allSatisfy(auxiliary) else { throw Self.incomplete }
    let retry = try CheckedDirectory(url, device: identity.node.device)
    guard identity.sameDirectory(retry.identity) else { throw Self.incomplete }
    let stable = try retry.verified()
    remaining.removeAll(keepingCapacity: true)
    for name in names where !auxiliary(name) { remaining.insert(name) }
    for name in stable where !auxiliary(name) {
      guard let original = remaining.remove(name), original.utf8.elementsEqual(name.utf8)
      else { throw Self.incomplete }
    }
    guard remaining.isEmpty else { throw Self.incomplete }
    return stable
  }

  /// A third, independent stream can rule out unchanged files for display.
  /// Compare it with BOTH checked name passes. Do not trust a partial batch,
  /// a renamed directory, or even a change in a single byte of a name.
  func previewCandidates(
    among verified: [String],
    read: @escaping (Int32, (DirectoryBatch.Row) throws -> Void) throws -> Bool = DirectoryBatch
      .edit.read,
    unchanged: (String, off_t, timespec) throws -> Bool
  ) throws -> [String] {
    try Task.checkCancellation()
    var initial = stat()
    guard lstat(url.path, &initial) == 0, try identity.sameDirectory(Identity(initial))
    else { throw Self.incomplete }
    var remaining = Set(verified)
    guard remaining.count == verified.count else { throw Self.incomplete }
    var candidates = [String]()
    let complete = try Self.withDirectory(url, initial: initial) { fd in
      try read(fd) { row in
        guard let name = remaining.remove(row.name), name.utf8.elementsEqual(row.name.utf8),
          row.device == identity.node.device
        else { throw Self.incomplete }
        if row.type == VREG.rawValue, let bytes = row.bytes,
          try unchanged(name, bytes, row.time)
        {
          return
        }
        candidates.append(name)
      }
    }
    // Without bulk support every name goes through the original lstat path.
    guard complete else { return verified }
    guard remaining.isEmpty else { throw Self.incomplete }
    return candidates
  }

  /// Immutable disk images already have a manifest. Compare it directly
  /// without retaining a second copy of the directory. In normal physical
  /// order this has constant overhead, even with one million names.
  static func confirm(
    _ url: URL, device: dev_t, count: Int, memoryOnly: Bool = false,
    expected: (Int) throws -> String
  ) throws {
    try Task.checkCancellation()
    var state = stat()
    guard url.isFileURL, lstat(url.path, &state) == 0, state.st_dev == device else {
      throw incomplete
    }
    let identity = try Identity(state)
    var index = 0
    var unordered: CatalogNames?
    var privateNames: Set<String>?
    try scan(url, expecting: identity) { name in
      guard index < count else { throw incomplete }
      if unordered == nil, privateNames == nil, try expected(index) != name {
        // POSIX does not guarantee iteration order. Only materialize the
        // unmatched suffix. Crypt must never hand names to a temporary DB.
        if memoryOnly {
          privateNames = Set(minimumCapacity: count - index)
        } else {
          unordered = try CatalogNames()
        }
        for i in index..<count {
          if i.isMultiple(of: 256) { try Task.checkCancellation() }
          let original = try expected(i)
          if let unordered {
            try unordered.check(original, folder: url.lastPathComponent)
          } else {
            guard privateNames?.insert(original).inserted == true else { throw incomplete }
          }
        }
      }
      if privateNames != nil {
        guard privateNames?.remove(name) != nil else { throw incomplete }
      } else {
        try unordered?.consume(name)
      }
      index += 1
    }
    guard index == count else { throw incomplete }
  }

  private enum Match: Error { case found }

  /// A single unexpected entry forbids an action. Proving absence requires
  /// two complete passes over the same directory, as in verified().
  static func contains(
    _ url: URL, initial: stat, matching predicate: (String) throws -> Bool
  ) throws -> Bool {
    let identity = try Identity(initial)
    do {
      for _ in 0..<2 {
        try scan(url, expecting: identity) { name in
          if try predicate(name) { throw Match.found }
        }
      }
      return false
    } catch Match.found { return true }
  }

  /// A single pass for display-only counts. The observer may decline
  /// an entry without storing the entire list. This does not provide the
  /// two-pass proof of membership required by verified().
  static func count(
    _ url: URL, initial: stat, including: (String) -> Bool
  ) throws -> Int {
    var result = 0
    try scan(url, expecting: Identity(initial)) { if including($0) { result += 1 } }
    return result
  }

  @discardableResult private static func scan(
    _ url: URL, expecting identity: Identity, forReview: Bool = false,
    consume: (String) throws -> Void
  ) throws -> Bool {
    try scanEntries(url, expecting: identity, forReview: forReview) { _, name in
      try consume(name)
      return true
    }
  }

  /// Display-only traversal. Even a short prefix must end with the same
  /// directory at both the descriptor and the original path.
  static func preview(
    _ url: URL, initial: stat, visit: (String) throws -> Bool
  ) throws {
    try scanEntries(url, expecting: Identity(initial), forReview: false) { _, name in
      try visit(name)
    }
  }

  // Read through the already verified directory descriptor. Do not follow
  // links or construct URLs for thousands of rows that will never be shown.
  static func withDirectory<T>(
    _ url: URL, initial: stat, read: (Int32) throws -> T
  ) throws -> T {
    try Task.checkCancellation()
    let identity = try Identity(initial)
    let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw incomplete }
    defer { close(fd) }
    var state = stat()
    guard fstat(fd, &state) == 0, try Identity(state) == identity else { throw incomplete }
    let result = try read(fd)
    try Task.checkCancellation()
    guard fstat(fd, &state) == 0, try Identity(state) == identity,
      lstat(url.path, &state) == 0, try Identity(state) == identity
    else { throw incomplete }
    return result
  }

  static func details(
    _ url: URL, initial: stat, consume: (String, stat) throws -> Void
  ) throws {
    try scanEntries(url, expecting: Identity(initial), forReview: false) { fd, name in
      var item = stat()
      guard fstatat(fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { throw incomplete }
      try consume(name, item)
      return true
    }
  }

  @discardableResult private static func scanEntries(
    _ url: URL, expecting identity: Identity, forReview: Bool,
    consume: (Int32, String) throws -> Bool
  ) throws -> Bool {
    var changed = false
    func check(_ state: stat) throws {
      let observed = try Identity(state)
      if observed == identity { return }
      guard forReview, identity.sameDirectory(observed) else { throw incomplete }
      changed = true
    }
    let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw incomplete }
    guard let stream = fdopendir(descriptor) else {
      close(descriptor)
      throw incomplete
    }
    defer { closedir(stream) }
    var state = stat()
    guard fstat(descriptor, &state) == 0 else { throw incomplete }
    try check(state)
    try readNames(in: stream) { name, _ in
      try consume(descriptor, name)
    }
    guard fstat(descriptor, &state) == 0 else { throw incomplete }
    try check(state)
    guard lstat(url.path, &state) == 0 else { throw incomplete }
    try check(state)
    return changed
  }

  /// Decode one stream without taking ownership. The caller checks directory
  /// identity and decides whether a second pass is needed. d_type is a hint.
  static func readNames(
    in stream: UnsafeMutablePointer<DIR>, cancellable: Bool = true,
    visit: (String, UInt8) throws -> Bool
  ) throws {
    var count = 0
    while true {
      if cancellable && count.isMultiple(of: 256) { try Task.checkCancellation() }
      errno = 0
      guard let row = readdir(stream) else {
        guard errno == 0 else { throw incomplete }
        break
      }
      let length = Int(row.pointee.d_namlen)
      let decoded = withUnsafeBytes(of: &row.pointee.d_name) { bytes in
        String(validating: bytes.prefix(length), as: UTF8.self)
      }
      guard let name = decoded, !name.isEmpty, name.utf8.count == length,
        !name.utf8.contains(0), !name.utf8.contains(47)
      else { throw incomplete }
      if name == "." || name == ".." { continue }
      guard try visit(name, row.pointee.d_type) else { break }
      count += 1
    }
    if cancellable { try Task.checkCancellation() }
  }
}
