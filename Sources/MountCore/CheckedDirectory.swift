import Foundation

/// Capture directory membership twice, using two independent streams. On a
/// cold exFAT directory the first high-level enumeration may silently omit a
/// contiguous range of names. A partial scan must not prove that a file is gone.
struct CheckedDirectory {
  private struct Identity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: time_t
    let modifiedNanos: Int
    let changed: time_t
    let changedNanos: Int

    init(_ value: stat) throws {
      guard value.st_mode & S_IFMT == S_IFDIR else { throw CheckedDirectory.incomplete }
      device = value.st_dev
      inode = value.st_ino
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
  private let names: [String]

  init(_ url: URL, device: dev_t? = nil) throws {
    try Task.checkCancellation()
    self.url = url
    var initial = stat()
    guard url.isFileURL, lstat(url.path, &initial) == 0,
      device == nil || initial.st_dev == device
    else { throw Self.incomplete }
    identity = try Identity(initial)
    var rows = [String]()
    try Self.scan(url, expecting: identity) { rows.append($0) }
    names = rows
  }

  /// Do not depend on filesystem iteration order. Require the original
  /// spelling as well as unique, canonically distinct names on both passes.
  func verified() throws -> [String] {
    try Task.checkCancellation()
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

  /// Immutable exFAT images already have a manifest. Compare it directly
  /// without retaining a second copy of the directory. In normal physical
  /// order this has constant overhead, even with one million names.
  static func confirm(
    _ url: URL, device: dev_t, count: Int, expected: (Int) throws -> String
  ) throws {
    try Task.checkCancellation()
    var state = stat()
    guard url.isFileURL, lstat(url.path, &state) == 0, state.st_dev == device else {
      throw incomplete
    }
    let identity = try Identity(state)
    var index = 0
    var unordered: CatalogNames?
    try scan(url, expecting: identity) { name in
      guard index < count else { throw incomplete }
      if unordered == nil, try expected(index) != name {
        // POSIX does not guarantee iteration order. Store the unmatched
        // suffix temporarily only if the filesystem has changed the order.
        let names = try CatalogNames()
        for i in index..<count {
          if i.isMultiple(of: 256) { try Task.checkCancellation() }
          try names.check(expected(i), folder: url.lastPathComponent)
        }
        unordered = names
      }
      try unordered?.consume(name)
      index += 1
    }
    guard index == count else { throw incomplete }
  }

  private static func scan(
    _ url: URL, expecting identity: Identity, consume: (String) throws -> Void
  ) throws {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw incomplete }
    guard let stream = fdopendir(descriptor) else {
      close(descriptor)
      throw incomplete
    }
    defer { closedir(stream) }
    var state = stat()
    guard fstat(descriptor, &state) == 0, try Identity(state) == identity else { throw incomplete }
    var count = 0
    while true {
      if count.isMultiple(of: 256) { try Task.checkCancellation() }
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
      try consume(name)
      count += 1
    }
    try Task.checkCancellation()
    guard fstat(descriptor, &state) == 0, try Identity(state) == identity,
      lstat(url.path, &state) == 0, try Identity(state) == identity
    else { throw incomplete }
  }
}
