import Foundation

/// One descriptor for the chosen root. Reopen descendants relative to
/// validated parents instead of holding a descriptor for every item.
struct VaultInventory: Equatable, Sendable {
  enum Version: Equatable, Sendable {
    case directory(CheckedDirectory.Identity)
    case file(CopyStamp)

    init(_ info: stat, device: dev_t) throws {
      guard info.st_dev == device, info.st_uid == geteuid() else { throw LocalVault.invalid }
      if info.st_mode & S_IFMT == S_IFDIR {
        self = .directory(try CheckedDirectory.Identity(info))
      } else {
        let stamp = try CopyStamp(info)
        guard stamp.modified.bytes >= 0 else { throw LocalVault.invalid }
        self = .file(stamp)
      }
    }
    var node: CopyNode {
      switch self {
      case .directory(let row): row.node
      case .file(let row): row.node
      }
    }
    var bytes: Int64? {
      if case .file(let row) = self { return row.modified.bytes }
      return nil
    }
    func check(_ fd: Int32) throws {
      var state = stat()
      guard fstat(fd, &state) == 0, try Self(state, device: node.device) == self else {
        throw LocalVault.invalid
      }
    }
  }

  struct Entry: Equatable, Sendable {
    let name: String
    let version: Version
    static func == (a: Self, b: Self) -> Bool {
      a.name.utf8.elementsEqual(b.name.utf8) && a.version == b.version
    }
  }
  enum Kind {
    case source([String])
    case encrypted, restored
  }
  let rows: [String: Entry]
  let root: CopyNode

  static func open(_ name: String, in directory: FileHandle, folder: Bool) throws -> FileHandle {
    guard validComponent(name) else { throw LocalVault.invalid }
    let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (folder ? O_DIRECTORY : 0)
    let fd = openat(directory.fileDescriptor, name, flags)
    guard fd >= 0 else { throw LocalVault.invalid }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  init(_ url: URL, at folder: FileHandle, root: CopyNode, kind: Kind, allowFinder: Bool) throws {
    self.root = root
    let encrypted: Bool
    let selected: [String]?
    switch kind {
    case .source(let names):
      selected = names
      encrypted = false
    case .encrypted:
      selected = nil
      encrypted = true
    case .restored:
      selected = nil
      encrypted = false
    }
    let limit = VaultCatalog.maxEntries + (encrypted ? 1 : 0)
    var items = [String: Entry]()
    func scan(
      _ location: URL, relative: String, directory: FileHandle, node: CopyNode,
      depth: Int, selection: [String]? = nil
    ) throws {
      try Task.checkCancellation()
      var state = stat()
      guard fstat(directory.fileDescriptor, &state) == 0, CopyNode(state) == node else {
        throw LocalVault.invalid
      }
      let names: [String]
      if let selection {
        names = selection
      } else {
        let listing = try CheckedDirectory(
          location, device: root.device, maxEntries: limit - items.count + (allowFinder ? 1 : 0))
        guard listing.node == node else { throw LocalVault.invalid }
        names = try listing.verified()
      }
      for name in names {
        try Task.checkCancellation()
        guard validComponent(name),
          fstatat(directory.fileDescriptor, name, &state, AT_SYMLINK_NOFOLLOW) == 0
        else { throw LocalVault.invalid }
        let version = try Version(state, device: root.device)
        if selection == nil && allowFinder && name == ".DS_Store" && version.bytes != nil {
          continue
        }
        guard items.count < limit, depth <= VaultCatalog.maxDepth else { throw VaultCatalog.limit }
        if encrypted {
          guard Self.encryptedName(name), version.bytes != 0 else { throw LocalVault.invalid }
        }
        let path = relative.appendingRemote(name.precomposedStringWithCanonicalMapping)
        guard path.utf8.count <= 1023, items[path] == nil else { throw LocalVault.invalid }
        let child = try Self.open(name, in: directory, folder: version.bytes == nil)
        try version.check(child.fileDescriptor)
        if case .source = kind {
          try Self.checkFork(child)
          try Self.checkDocument(
            location.appendingPathComponent(name, isDirectory: version.bytes == nil),
            folder: version.bytes == nil)
        }
        items[path] = Entry(name: name, version: version)
        if version.bytes == nil {
          try scan(
            location.appendingPathComponent(name, isDirectory: true),
            relative: path, directory: child, node: version.node, depth: depth + 1)
        }
        try version.check(child.fileDescriptor)
      }
    }
    try scan(url, relative: "", directory: folder, node: root, depth: 1, selection: selected)
    self.rows = items
  }

  static func encryptedName(_ name: String) -> Bool {
    (26...255).contains(name.utf8.count)
      && name.utf8.allSatisfy { (48...57).contains($0) || (97...118).contains($0) }
  }

  static func checkDocument(_ url: URL, folder: Bool) throws {
    var item = url
    item.removeAllCachedResourceValues()
    let flags = try item.resourceValues(forKeys: folder ? [.isPackageKey] : [.isAliasFileKey])
    guard
      folder
        ? flags.isPackage == false && !DiskEvents.packageName(url.lastPathComponent)
        : flags.isAliasFile == false
    else {
      throw Failure(
        L("Para guardar um pacote ou alias, comprima-o no Finder e selecione o arquivo ZIP."))
    }
  }

  private static func checkFork(_ file: FileHandle) throws {
    guard fgetxattr(file.fileDescriptor, "com.apple.ResourceFork", nil, 0, 0, 0) < 0,
      errno == ENOATTR
    else {
      throw Failure(
        L("Este arquivo contém recursos do Mac. Comprima-o no Finder e selecione o arquivo ZIP."))
    }
  }

  func open(_ path: String, from directory: FileHandle, visiting: (Int32) throws -> Void = { _ in })
    throws -> FileHandle
  {
    try Task.checkCancellation()
    var current = directory
    var prefix = ""
    var state = stat()
    guard fstat(directory.fileDescriptor, &state) == 0, CopyNode(state) == root else {
      throw LocalVault.invalid
    }
    for component in path.remoteParts {
      prefix = prefix.appendingRemote(component)
      guard let row = rows[prefix] else { throw LocalVault.invalid }
      let child = try Self.open(row.name, in: current, folder: row.version.bytes == nil)
      try row.version.check(child.fileDescriptor)
      try visiting(child.fileDescriptor)
      current = child
    }
    guard prefix.utf8.elementsEqual(path.utf8) else { throw LocalVault.invalid }
    return current
  }
}

extension LocalVault {
  package struct Selection: Sendable {
    let root: URL
    let directory: LocalCopyFolder
    let names: [String]
    let inventory: VaultInventory
    let catalog: VaultCatalog
    package var bytes: Int64 { catalog.bytes }
    package var count: Int { catalog.items.count }
    package var selectedCount: Int { names.count }
    package var files: Int { catalog.files }

    func check() throws {
      try directory.validate()
      let now = try VaultInventory(
        root, at: directory.handle, root: directory.node, kind: .source(names), allowFinder: true)
      guard now == inventory else { throw LocalTransferSelection.changed }
      try directory.validate()
    }
  }

  @concurrent package static func collect(_ urls: [URL]) async throws -> Selection {
    let root = try LocalTransferSelection.parent(of: urls)
    let directory = try await LocalCopyFolder.inspect(root)
    let names = urls.map(\.lastPathComponent)
    return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try directory.validate()
      let inventory = try VaultInventory(
        root, at: directory.handle, root: directory.node, kind: .source(names), allowFinder: true)
      let catalog = try VaultCatalog(
        inventory.rows.map {
          VaultCatalog.Item(path: $0.key, size: $0.value.version.bytes)
        })
      try directory.validate()
      return Selection(
        root: root, directory: directory, names: names, inventory: inventory, catalog: catalog)
    }
  }
}
