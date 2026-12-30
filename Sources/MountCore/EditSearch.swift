import Foundation

/// A display-only sample of the mounted filesystem. Results never authorize
/// a write or imply a missing file was removed. Only the visible page survives.
package struct EditSearchPage: Sendable {
  package static let limit = 60

  package struct Hit: Identifiable, Sendable {
    package let parent, name: String
    package let directory: Bool
    package var path: String { parent.appendingRemote(name) }
    package var id: Data { Data(path.utf8) }
    package var size: Int64 { version.stamp.bytes }

    fileprivate let location: EditSearchLocation
    fileprivate let version: Version

    fileprivate struct Version: Equatable, Sendable {
      let node: CopyNode
      let stamp: EditSession.Stamp
      let changed, nanos: Int

      init(_ value: stat) {
        node = CopyNode(value)
        stamp = EditSession.Stamp(value)
        changed = value.st_ctimespec.tv_sec
        nanos = value.st_ctimespec.tv_nsec
      }
    }
  }

  package let rows: [Hit]
  package let more: Bool
  package let checkedAt = Date()
}

extension EditSession {
  private func searchLocation() throws -> EditSearchLocation {
    let url = try rootURL()
    return try EditSearchLocation(root: url, owner: identity, device: device)
  }

  /// Return control to the edit session during the directory walk. A slow
  /// search must not occupy the actor needed by review or sync.
  private func searchRead<T: Sendable>(
    _ read: @Sendable (EditSearchLocation) throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    let location = try searchLocation()
    let result = try await RecoveryIO.read(for: identity) { try read(location) }
    try Task.checkCancellation()
    guard try searchLocation() == location else { throw CheckedDirectory.incomplete }
    return result
  }

  package func searchDisk(_ query: String, skip: Int = 0, filter: SearchFilter = .init())
    async throws -> EditSearchPage
  {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty || filter.active else { return EditSearchPage(rows: [], more: false) }
    return try await searchRead { try $0.search(term, skip: skip, filter: filter) }
  }

  package func localURL(for hit: EditSearchPage.Hit) async throws -> URL {
    try await searchRead { try $0.resolve(hit) }
  }
}

struct EditSearchLocation: Equatable, Sendable {
  let root: URL
  private let owner: UUID
  private let node: CopyNode

  init(root: URL, owner: UUID, device: dev_t?) throws {
    var state = stat()
    guard root.isFileURL, lstat(root.path, &state) == 0, state.st_dev == device,
      state.st_mode & S_IFMT == S_IFDIR
    else { throw CheckedDirectory.incomplete }
    self.root = root
    self.owner = owner
    node = CopyNode(state)
  }

  #if DEBUG
    @TaskLocal static var visiting: (@Sendable (String) throws -> Void)?
  #endif

  /// Keep only the active ancestors. Suspended readdir streams resume at the
  /// next entry as we leave each child. Deep trees don't grow the task stack.
  private final class Cursor {
    let path: String
    let fd: Int32
    let stream: UnsafeMutablePointer<DIR>
    private let parent: Int32
    private let name: String
    private let expected: CheckedDirectory.Identity

    init(parent: Int32, name: String, path: String, state: stat) throws {
      self.parent = parent
      self.name = name
      self.path = path
      expected = try CheckedDirectory.Identity(state)
      fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw CheckedDirectory.incomplete }
      guard let opened = fdopendir(fd) else {
        close(fd)
        throw CheckedDirectory.incomplete
      }
      stream = opened
      var check = stat()
      guard fstat(fd, &check) == 0, try CheckedDirectory.Identity(check) == expected else {
        throw CheckedDirectory.incomplete
      }
      #if DEBUG
        try EditSearchLocation.visiting?(path)
      #endif
    }

    deinit { closedir(stream) }

    func confirm() throws {
      var check = stat()
      guard fstat(fd, &check) == 0, try CheckedDirectory.Identity(check) == expected,
        fstatat(parent, name, &check, AT_SYMLINK_NOFOLLOW) == 0,
        try CheckedDirectory.Identity(check) == expected
      else { throw CheckedDirectory.incomplete }
    }
  }

  func search(_ term: String, skip: Int = 0, filter: SearchFilter = .init()) throws
    -> EditSearchPage
  {
    try Task.checkCancellation()
    let matcher = SearchMatcher(term, filter: filter, paths: true)
    var offset = max(0, skip)
    var rows = [EditSearchPage.Hit]()
    var more = false
    var start = stat()
    guard lstat(root.path, &start) == 0, CopyNode(start) == node else {
      throw CheckedDirectory.incomplete
    }
    var stack = [try Cursor(parent: AT_FDCWD, name: root.path, path: "", state: start)]
    while let folder = stack.last {
      if more {
        try folder.confirm()
        stack.removeLast()
        continue
      }
      var child: Cursor?
      try CheckedDirectory.readNames(in: folder.stream) { name, type in
        guard !EditSession.excluded(name) else { return true }
        let fileMatch = type == DT_REG && matcher.matches(name, directory: false, in: folder.path)
        // A name on an earlier page never drives an action. Avoid tens of
        // thousands of lookups when paging through a flat directory.
        if fileMatch && offset > 0 {
          offset -= 1
          return true
        }
        if !fileMatch && type != DT_DIR && type != DT_UNKNOWN { return true }
        var item = stat()
        guard fstatat(folder.fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
          throw CheckedDirectory.incomplete
        }
        let directory = item.st_mode & S_IFMT == S_IFDIR
        guard item.st_dev == node.device, directory || item.st_mode & S_IFMT == S_IFREG else {
          return true
        }
        guard stack.count <= 128, folder.path.appendingRemote(name).utf8.count <= 4096
        else { throw Failure(L("Caminho muito longo."), 400) }
        let matches =
          type == DT_REG && !directory
          ? fileMatch : matcher.matches(name, directory: directory, in: folder.path)
        if matches {
          if offset > 0 {
            offset -= 1
          } else if rows.count == EditSearchPage.limit {
            more = true
            return false
          } else {
            rows.append(
              .init(
                parent: folder.path, name: name, directory: directory, location: self,
                version: .init(item)))
          }
        }
        guard directory else { return true }
        child = try Cursor(
          parent: folder.fd, name: name, path: folder.path.appendingRemote(name), state: item)
        return false
      }
      if let child {
        stack.append(child)
      } else {
        try folder.confirm()
        stack.removeLast()
      }
    }
    guard Set(rows.map(\.id)).count == rows.count else { throw CheckedDirectory.incomplete }
    return EditSearchPage(rows: rows, more: more)
  }

  /// Resolve again on click. O_EVTONLY obtains file identity without opening
  /// the contents for reading. Never follow a replacement symlink in the path.
  func resolve(_ hit: EditSearchPage.Hit) throws -> URL {
    try Task.checkCancellation()
    let stale = Failure(L("O resultado mudou. Atualize a busca."), 412)
    guard hit.location == self else { throw stale }
    let rootFD = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard rootFD >= 0 else { throw stale }
    defer { close(rootFD) }
    var state = stat()
    guard fstat(rootFD, &state) == 0, CopyNode(state) == node else { throw stale }
    let fd = openat(rootFD, hit.path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw stale }
    defer { close(fd) }
    // A case-only rename of a parent can preserve the file's entire stat
    // record and still allow the old spelling to open on a Mac.
    func diskPath(_ file: Int32) throws -> String {
      var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
      guard fcntl(file, F_GETPATH, &buffer) == 0, let end = buffer.firstIndex(of: 0),
        let path = String(validating: buffer[..<end], as: UTF8.self)
      else { throw stale }
      return path
    }
    guard fstat(fd, &state) == 0, state.st_mode & S_IFMT == (hit.directory ? S_IFDIR : S_IFREG),
      EditSearchPage.Hit.Version(state) == hit.version,
      try diskPath(fd) == diskPath(rootFD).appendingRemote(hit.path)
    else { throw stale }
    return root.appendingPathComponent(hit.path, isDirectory: hit.directory)
  }
}
