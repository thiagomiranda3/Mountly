import Foundation

/// The open directory is the authority for creation, publication and cleanup.
/// A selection may also be on a network share for a settings backup.
struct SelectedDirectory: Sendable {
  private let selected: URL
  private let owned: Bool
  let handle: FileHandle
  let node: CopyNode

  static var changed: Failure {
    Failure(L("A pasta de destino mudou. Escolha a pasta novamente."), 412)
  }

  init(_ folder: URL, owned: Bool = false) throws {
    self.owned = owned
    guard folder.isFileURL, !folder.path.utf8.contains(0) else { throw Self.changed }
    // Finder can return a path through a symlink. Follow it once, then
    // require the open directory and the visible path to stay identical.
    // Internal staging and archives must be real user-owned directories,
    // even if a link exists before the first open.
    let flags = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | (owned ? O_NOFOLLOW : 0)
    let fd = Darwin.open(folder.path, flags)
    guard fd >= 0 else { throw Self.changed }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var state = stat()
    guard fstat(fd, &state) == 0, state.st_mode & S_IFMT == S_IFDIR,
      !owned || state.st_uid == geteuid()
    else { throw Self.changed }
    self.selected = folder
    self.handle = handle
    node = CopyNode(state)
  }

  func requireFree(_ name: String) throws {
    var state = stat()
    guard validComponent(name),
      fstatat(handle.fileDescriptor, name, &state, AT_SYMLINK_NOFOLLOW) != 0,
      errno == ENOENT
    else { throw Failure(L("Escolha um nome novo para a cópia.")) }
  }

  func validate() throws {
    var state = stat()
    guard fstat(handle.fileDescriptor, &state) == 0, CopyNode(state) == node,
      (owned ? lstat(selected.path, &state) : stat(selected.path, &state)) == 0,
      CopyNode(state) == node, !owned || state.st_uid == geteuid()
    else { throw Self.changed }
  }

  func requireParent(of child: URL) throws {
    guard child.isFileURL, validComponent(child.lastPathComponent),
      child.deletingLastPathComponent().path.utf8.elementsEqual(selected.path.utf8)
    else { throw Self.changed }
    try validate()
  }
}

/// Open the selected directory off the menu and hold it only while
/// the copy is being prepared or transferred. A matching path by itself
/// is insufficient after a panel, a network request or a disk remount.
package struct LocalCopyFolder: Sendable {
  let directory: SelectedDirectory
  var handle: FileHandle { directory.handle }
  var node: CopyNode { directory.node }
  package let volumePath: String

  #if DEBUG
    @TaskLocal package static var inspecting: (@Sendable () throws -> Void)?
  #endif

  // Foundation can shorten /private/var back to /var even after
  // resolvingSymlinksInPath. O_NOFOLLOW_ANY needs the actual directory.
  static func physicalDirectory(_ url: URL) -> URL? {
    guard url.isFileURL, let value = realpath(url.path, nil) else { return nil }
    defer { free(value) }
    return URL(fileURLWithFileSystemRepresentation: value, isDirectory: true, relativeTo: nil)
  }

  static var changed: Failure {
    SelectedDirectory.changed
  }

  fileprivate static let inspections = DispatchQueue(
    label: "Mountly.copy.destinations", qos: .userInitiated, attributes: .concurrent)

  // Install the executor preference while still on the caller's actor. If
  // this entry point itself were @concurrent, even getting to the file
  // queue could wait behind unrelated work in the cooperative pool.
  package static func inspect(
    _ folder: URL, freeName: String? = nil, isolation: isolated (any Actor)? = #isolation
  ) async throws -> Self {
    try await withTaskExecutorPreference(inspections, isolation: isolation) {
      try await openDirectory(folder, freeName: freeName)
    }
  }

  @concurrent private static func openDirectory(_ folder: URL, freeName: String?) async throws
    -> Self
  {
    try openOnFileQueue(folder, freeName: freeName)
  }

  // Synchronous so a thread-local no-download policy can cover the
  // entire inspection. Call only from a file executor.
  static func openOnFileQueue(_ folder: URL, freeName: String? = nil) throws -> Self {
    try Task.checkCancellation()
    let directory = try SelectedDirectory(folder)
    var state = stat()
    #if DEBUG
      try inspecting?()
    #endif
    try Task.checkCancellation()
    var resolved = folder.resolvingSymlinksInPath()
    resolved.removeAllCachedResourceValues()
    let props = try resolved.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLKey])
    guard props.volumeIsLocal == true, let volume = props.volume else {
      throw Failure(L("Escolha um disco local para a cópia."))
    }
    let result = Self(
      directory: directory,
      volumePath: volume.standardizedFileURL.path)
    try result.validate()
    guard stat(resolved.path, &state) == 0, CopyNode(state) == result.node else { throw changed }
    if let freeName { try directory.requireFree(freeName) }
    try Task.checkCancellation()
    return result
  }

  /// Keep working data private even if the panel returned a symlink
  /// or a differently spelled path to a directory inside it.
  func requireOutside(_ protected: URL) throws {
    var state = stat()
    guard stat(protected.path, &state) == 0 else {
      if errno == ENOENT { return }
      throw Self.changed
    }
    let blocked = CopyNode(state)
    guard blocked.device == node.device else { return }
    var current = node
    var child = handle
    for _ in 0..<Int(PATH_MAX) {
      try Task.checkCancellation()
      guard current != blocked else {
        throw Failure(L("Escolha uma pasta fora dos dados internos do Mountly."))
      }
      let parent = openat(
        child.fileDescriptor, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard parent >= 0 else { throw Self.changed }
      child = FileHandle(fileDescriptor: parent, closeOnDealloc: true)
      guard fstat(child.fileDescriptor, &state) == 0 else { throw Self.changed }
      let next = CopyNode(state)
      if current == next || next.device != blocked.device { return }
      current = next
    }
    throw Self.changed
  }

  func validate() throws { try directory.validate() }
  func requireParent(of child: URL) throws { try directory.requireParent(of: child) }

  /// Route the creation and opening of a resume directory through the
  /// same parent, even if another directory appears under the old path.
  enum WorkspacePolicy { case either, fresh, existing }

  /// Inspect only the selected hidden directory. Do not wait for a writer
  /// or hold the shared lock across a prompt or a remote listing.
  func inspectWorkspace<Value>(
    _ url: URL, missing: Value, read: (Int32, CopyNode) throws -> Value?
  ) throws -> Value? {
    try Task.checkCancellation()
    try requireParent(of: url)
    let root = handle.fileDescriptor
    let name = url.lastPathComponent
    var state = stat()
    guard fstatat(root, name, &state, AT_SYMLINK_NOFOLLOW) == 0 else {
      return errno == ENOENT ? missing : nil
    }
    let original = CopyNode(state)
    func owned(_ info: stat) -> Bool {
      info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
        && info.st_mode & 0o077 == 0 && info.st_dev == node.device && CopyNode(info) == original
    }
    guard owned(state) else { return nil }
    let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_DIRECTORY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return nil }
    defer { _ = flock(fd, LOCK_UN) }
    guard fstat(fd, &state) == 0, owned(state) else { return nil }
    let result: Value?
    do { result = try read(fd, original) } catch is CancellationError {
      throw CancellationError()
    } catch { return nil }
    try Task.checkCancellation()
    guard fstatat(root, name, &state, AT_SYMLINK_NOFOLLOW) == 0, owned(state) else { return nil }
    return result
  }

  static func workspace(
    _ url: URL, parent: Self?, policy: WorkspacePolicy = .either,
    failure: @autoclosure () -> Failure
  ) throws -> (
    Int32, Bool
  ) {
    try parent?.requireParent(of: url)
    return try withExtendedLifetime(parent) {
      let fd = parent?.handle.fileDescriptor ?? AT_FDCWD
      let name = parent == nil ? url.path : url.lastPathComponent
      let created = policy != .existing && mkdirat(fd, name, 0o700) == 0
      guard created || policy == .existing || (policy == .either && errno == EEXIST)
      else { throw failure() }
      let opened = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard opened >= 0 else { throw failure() }
      return (opened, created)
    }
  }

  static func install(
    _ name: String, from fd: Int32, to destination: URL, parent: Self?,
    failure: @autoclosure () -> Failure
  ) throws {
    try parent?.requireParent(of: destination)
    try withExtendedLifetime(parent) {
      let target = parent?.handle.fileDescriptor ?? AT_FDCWD
      let component = parent == nil ? destination.path : destination.lastPathComponent
      guard renameatx_np(fd, name, target, component, UInt32(RENAME_EXCL)) == 0 else {
        throw failure()
      }
    }
  }
}

/// One explicit download, including the source generation that was visible
/// when the destination was chosen. This is never written to a checkpoint.
package struct CopyApproval: Sendable {
  let folder: LocalCopyFolder
  private let destination: URL
  private let owner: Storage
  private let generation: UInt64
  private(set) var checkpoint: CopyCheckpoint.Choice?
  private(set) var batch: FolderCopy.Choice?

  package init(
    _ destination: URL, in folder: LocalCopyFolder, from owner: Storage, generation: UInt64
  ) {
    self.destination = destination
    self.folder = folder
    self.owner = owner
    self.generation = generation
  }

  package enum Review: Sendable {
    case fresh(CopyApproval)
    case partial(CopyApproval, saved: Int64, total: Int64, tail: Int64)
    case batch(CopyApproval, records: Int, incomplete: Bool)
    case unavailable
  }

  /// Inspect just the selected name. No directory scan or server request,
  /// and no lock held across the user's decision.
  package func reviewCheckpoint(
    for source: String, isFolder: Bool = false, isolation: isolated (any Actor)? = #isolation
  ) async throws -> Review {
    // Set the preferred executor before leaving the menu. A fresh copy
    // should not queue behind unrelated recovery scans or saturate the
    // cooperative pool to inspect one selected directory.
    try await withTaskExecutorPreference(LocalCopyFolder.inspections, isolation: isolation) {
      try await inspectCheckpoint(for: source, isFolder: isFolder)
    }
  }

  @concurrent private func inspectCheckpoint(
    for source: String, isFolder: Bool
  ) async throws -> Review {
    try self.validate(owner, destination)
    guard checkpoint == nil, batch == nil, isFolder || owner.profile.kind.web else {
      throw LocalCopyFolder.changed
    }
    try folder.directory.requireFree(destination.lastPathComponent)
    var approved = self
    if isFolder {
      approved.batch = try FolderCopy.inspect(destination, in: folder)
    } else {
      approved.checkpoint = try CopyCheckpoint.inspect(
        profile: owner.profile, path: source, destination: destination, parent: folder)
    }
    try self.validate(owner, destination)
    try folder.directory.requireFree(destination.lastPathComponent)
    if isFolder {
      switch approved.batch {
      case .fresh: return .fresh(approved)
      case .resume(let item):
        return .batch(approved, records: item.records, incomplete: item.incomplete)
      case nil: return .unavailable
      }
    }
    switch approved.checkpoint {
    case .fresh: return .fresh(approved)
    case .resume(let item):
      return .partial(
        approved, saved: item.offset, total: item.size,
        tail: item.content.modified.bytes - item.offset)
    case nil: return .unavailable
    }
  }

  func validate(_ storage: Storage, _ file: URL) throws {
    try Task.checkCancellation()
    guard storage === owner, file.path.utf8.elementsEqual(destination.path.utf8) else {
      throw LocalCopyFolder.changed
    }
    try storage.checkReadSession(generation)
    try folder.requireParent(of: file)
  }
}
