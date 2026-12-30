import CryptoKit
import Foundation

/// A preference may refer to one exact, already saved list. A label
/// alone is ambiguous after deletion and recreation. Store no user paths,
/// names or file contents in preferences.
package struct OfflineSelectionReference: Codable, Equatable, Sendable {
  package let id: UUID
  fileprivate let key: Data
  fileprivate let seal: Data

  package var isValid: Bool { key.count == 32 && seal.count == 32 }

  fileprivate var filename: String? {
    guard isValid else { return nil }
    return lowerHex(key) + ".plist"
  }
}

/// This is a local shortcut into the original disk index. It is never
/// a transfer command, evidence of downloaded bytes or a recovery receipt.
package struct SavedOfflineSelection: Identifiable, Sendable {
  package let reference: OfflineSelectionReference
  package var id: UUID { reference.id }
  package let name: String
  package let files: Int
  package let folders: Int
  package var count: Int { files + folders }
  fileprivate let stamp: CopyStamp
}

package struct SavedOfflineSelections: Sendable {
  package let items: [SavedOfflineSelection]
  package let unreadable: Int
}

struct OfflineSelectionStore: Sendable {
  struct Header: Codable, Sendable, Equatable {
    let version: Int
    let profile: UUID
    let target: String
    let id: UUID
    let name: String
    let files: Int
    let folders: Int
  }
  private struct Summary: Decodable { let header: Header }
  struct Record: Codable {
    let header: Header
    // A single allocation per group, instead of a plist node per path.
    // A valid original path never contains NUL. Preserve its UTF-8 form.
    let files: Data
    let folders: Data

    func visit(_ body: (String, Bool) throws -> Void) throws {
      for (data, directory, count) in [
        (files, false, header.files), (folders, true, header.folders),
      ] {
        try data.withUnsafeBytes { bytes in
          let buffer = bytes.bindMemory(to: UInt8.self)
          var position = 0
          for _ in 0..<count {
            try Task.checkCancellation()
            guard position < buffer.count, let base = buffer.baseAddress,
              let end = memchr(base + position, 0, buffer.count - position)
            else { throw OfflineSelectionStore.changed }
            let stop = UnsafeRawPointer(base).distance(to: end)
            guard stop > position, stop - position <= 4096,
              let path = String(validating: buffer[position..<stop], as: UTF8.self)
            else { throw OfflineSelectionStore.changed }
            try body(path, directory)
            position = stop + 1
          }
          guard position == buffer.count else { throw OfflineSelectionStore.changed }
        }
      }
    }
  }

  let directory: URL
  let anchor: CopyNode
  let profile: UUID
  let target: String
  var mount: (url: URL, node: CopyNode)?
  static let folder = "OfflineSelections"
  static let byteLimit = 16 << 20
  private static let pathLimit = 200_000
  private static var unavailable: Failure {
    Failure(L("Não foi possível conferir as seleções salvas deste disco."), 412)
  }
  private static var changed: Failure {
    Failure(L("A seleção salva mudou. Abra a lista novamente."), 412)
  }
  private static var missing: Failure {
    Failure(
      L(
        "Um item da seleção não corresponde mais ao índice original do disco. Escolha os itens novamente."
      ), 412)
  }
  private static var large: Failure {
    Failure(
      L("A seleção é grande demais para salvar. Escolha as pastas que contêm os arquivos."), 413)
  }
  private static var duplicate: Failure {
    Failure(L("Já existe uma seleção com esse nome. Escolha outro nome."), 409)
  }

  private static func checkedName(_ name: String) throws -> String {
    let label = name.trimmingCharacters(in: .whitespaces)
    guard name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil,
      validComponent(label), label.count <= 80
    else {
      throw Failure(L("Use um nome de até 80 caracteres, sem barras nem quebras de linha."), 400)
    }
    return label
  }

  // No user text becomes a path component. An exclusive rename enforces
  // uniqueness across case and Unicode normalization, including races.
  private static func key(_ name: String) -> Data {
    Data(SHA256.hash(data: Data(TransferPreview.folded(name).utf8)))
  }
  static func filename(_ name: String) -> String {
    lowerHex(key(name)) + ".plist"
  }

  private struct Folder {
    let url: URL
    let fd: Int32
    let validate: () throws -> Void
  }

  // Recheck after any wait in the per-profile queue, and again just
  // before a write. Network resets alone must not disable offline use.
  private func checkMount() throws {
    try Task.checkCancellation()
    guard let mount else { return }
    var current = stat()
    guard lstat(mount.url.path, &current) == 0,
      current.st_mode & S_IFMT == S_IFDIR, CopyNode(current) == mount.node
    else { throw Self.unavailable }
  }

  private func withFolder<T>(create: Bool = false, _ body: (Folder) throws -> T) throws -> T? {
    try checkMount()
    let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw Self.unavailable }
    defer { close(parent) }
    var state = stat()
    guard fstat(parent, &state) == 0, CopyNode(state) == anchor, state.st_uid == geteuid()
    else { throw Self.unavailable }
    if create {
      if mkdirat(parent, Self.folder, 0o700) == 0 {
        try RecoverySync.commit(parent)
      } else if errno != EEXIST {
        throw Self.unavailable
      }
    }
    let fd = openat(parent, Self.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, !create, errno == ENOENT { return nil }
    guard fd >= 0 else { throw Self.unavailable }
    defer { close(fd) }
    guard fstat(fd, &state) == 0, state.st_dev == anchor.device, state.st_uid == geteuid(),
      state.st_mode & 0o077 == 0
    else { throw Self.unavailable }
    let node = CopyNode(state)
    func validate() throws {
      try checkMount()
      var current = stat()
      guard lstat(directory.path, &current) == 0, CopyNode(current) == anchor,
        fstatat(parent, Self.folder, &current, AT_SYMLINK_NOFOLLOW) == 0,
        current.st_mode & S_IFMT == S_IFDIR, current.st_mode & 0o077 == 0,
        current.st_uid == geteuid(), CopyNode(current) == node
      else { throw Self.unavailable }
    }
    try validate()
    let result = try body(
      Folder(url: directory.appending(path: Self.folder), fd: fd, validate: validate))
    try validate()
    return result
  }

  private func read<T: Decodable>(
    _ type: T.Type, name: String, folder: Folder, expected: CopyStamp? = nil
  ) throws -> (T, CopyStamp, Data) {
    let stamp = try CopyStamp(at: name, in: folder.fd)
    guard expected == nil || stamp == expected, stamp.node.device == anchor.device else {
      throw Self.changed
    }
    let (value, seal) = try DiskState.readWithSeal(
      type, from: folder.url.appending(path: name), maximumBytes: Self.byteLimit,
      relativeTo: folder.fd, allowLegacy: { _ in false })
    guard let seal, try CopyStamp(at: name, in: folder.fd) == stamp else { throw Self.changed }
    return (value, stamp, seal)
  }

  private func checked(_ header: Header, name: String, stamp: CopyStamp, seal: Data) throws
    -> SavedOfflineSelection
  {
    guard header.version == 1, header.profile == profile, header.target == target,
      (0...Self.pathLimit).contains(header.files),
      (0...(Self.pathLimit - header.files)).contains(header.folders),
      header.files + header.folders > 0,
      try Self.checkedName(header.name).utf8.elementsEqual(header.name.utf8)
    else { throw Self.unavailable }
    let reference = OfflineSelectionReference(id: header.id, key: Self.key(header.name), seal: seal)
    guard name == reference.filename else { throw Self.unavailable }
    return SavedOfflineSelection(
      reference: reference, name: header.name, files: header.files, folders: header.folders,
      stamp: stamp)
  }

  func list() throws -> SavedOfflineSelections {
    try withFolder { folder in
      let scan = try CheckedDirectory(folder.url, device: anchor.device, maxEntries: 4096)
      var items = [SavedOfflineSelection]()
      var seen = Set<UUID>()
      var unreadable = 0
      for name in try scan.verified() {
        try Task.checkCancellation()
        guard name.hasSuffix(".plist") else { continue }
        do {
          guard name.utf8.count == 70,
            name.utf8.prefix(64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
          else { throw Self.unavailable }
          // Decode only the summary until a selection is opened.
          let (summary, stamp, seal) = try read(Summary.self, name: name, folder: folder)
          let row = try checked(summary.header, name: name, stamp: stamp, seal: seal)
          guard seen.insert(row.id).inserted else { throw Self.unavailable }
          items.append(row)
        } catch is CancellationError { throw CancellationError() } catch { unreadable += 1 }
      }
      try Task.checkCancellation()
      items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      return SavedOfflineSelections(items: items, unreadable: unreadable)
    } ?? SavedOfflineSelections(items: [], unreadable: 0)
  }
}

extension OfflineSelectionStore {
  private static func indexed(_ path: String, in originals: [String: Entry]) throws -> (
    key: String, value: Entry
  ) {
    guard !path.isEmpty, let index = originals.index(forKey: path) else { throw missing }
    let row = originals[index]
    guard row.key.utf8.elementsEqual(path.utf8) else { throw missing }
    return row
  }

  func save(name: String, paths: Set<String>, originals: [String: Entry]) throws
    -> SavedOfflineSelection
  {
    try checkMount()
    let label = try Self.checkedName(name)
    guard !paths.isEmpty else { throw Self.missing }
    guard paths.count <= Self.pathLimit else { throw Self.large }
    var files = Data()
    var folders = Data()
    var directories = 0
    var room = Self.byteLimit
    for path in paths {
      try Task.checkCancellation()
      let size = path.utf8.count
      guard size < room else { throw Self.large }
      guard size <= 4096, !path.utf8.contains(0) else { throw Self.missing }
      room -= size + 1
      if try Self.indexed(path, in: originals).value.directory {
        folders.append(contentsOf: path.utf8)
        folders.append(0)
        directories += 1
      } else {
        files.append(contentsOf: path.utf8)
        files.append(0)
      }
    }
    let header = Header(
      version: 1, profile: profile, target: target, id: UUID(), name: label,
      files: paths.count - directories, folders: directories)
    let record = Record(header: header, files: files, folders: folders)
    let filename = Self.filename(label)
    let saved = try withFolder(create: true) { folder in
      let entries = try CheckedDirectory(folder.url, device: anchor.device, maxEntries: 4096)
        .verified()
      guard !entries.contains(filename) else { throw Self.duplicate }
      guard entries.count < 4096 else {
        throw Failure(L("Remova uma seleção salva antes de criar outra."))
      }
      do {
        try DiskState.create(
          record, at: folder.url.appending(path: filename), relativeTo: folder.fd,
          maximumBytes: Self.byteLimit, validate: folder.validate)
      } catch let error as POSIXError where error.code == .EEXIST { throw Self.duplicate } catch let
        error as POSIXError where error.code == .EFBIG
      { throw Self.large }
      let (summary, stamp, seal) = try read(Summary.self, name: filename, folder: folder)
      guard summary.header == header else { throw Self.changed }
      return try checked(header, name: filename, stamp: stamp, seal: seal)
    }
    guard let saved else { throw Self.unavailable }
    return saved
  }

  private func record(
    _ reference: OfflineSelectionReference, expected: CopyStamp?, in folder: Folder
  )
    throws -> (SavedOfflineSelection, Record)
  {
    guard let name = reference.filename else { throw Self.changed }
    do {
      let (record, stamp, seal) = try read(
        Record.self, name: name, folder: folder, expected: expected)
      let item = try checked(record.header, name: name, stamp: stamp, seal: seal)
      guard item.reference == reference else { throw Self.changed }
      return (item, record)
    } catch { throw Self.changed }
  }

  func open(_ item: SavedOfflineSelection, originals: [String: Entry]) throws -> Set<String> {
    try open(item.reference, expected: item.stamp, originals: originals).paths
  }

  /// Reopening across a remount cannot rely on the same inode. Read the
  /// one referenced plist, check its seal and resolve every path again.
  func open(
    _ reference: OfflineSelectionReference, expected: CopyStamp? = nil,
    originals: [String: Entry]
  ) throws -> (item: SavedOfflineSelection, paths: Set<String>) {
    let result = try withFolder { folder in
      let (item, record) = try record(reference, expected: expected, in: folder)
      var selected = Set<String>(minimumCapacity: item.count)
      try record.visit { path, directory in
        let row = try Self.indexed(path, in: originals)
        // Use the existing string storage even for a very large set.
        guard row.value.directory == directory, selected.insert(row.key).inserted else {
          throw Self.missing
        }
      }
      try Task.checkCancellation()
      guard try CopyStamp(at: Self.filename(item.name), in: folder.fd) == item.stamp else {
        throw Self.changed
      }
      return (item, selected)
    }
    guard let result else { throw Self.changed }
    return result
  }

  func requireCurrent(_ item: SavedOfflineSelection) throws {
    guard let name = item.reference.filename,
      let stamp = try withFolder({ folder in
        try CopyStamp(at: name, in: folder.fd)
      }), stamp == item.stamp
    else { throw Self.changed }
  }

  func remove(_ item: SavedOfflineSelection) throws {
    let removed: Void? = try withFolder { folder in
      let (_, current) = try record(item.reference, expected: item.stamp, in: folder)
      try current.visit { _, _ in }
      try Task.checkCancellation()
      try folder.validate()
      try item.stamp.remove(Self.filename(item.name), in: folder.fd)
      try RecoverySync.commit(folder.fd)
    }
    guard removed != nil else { throw Self.changed }
  }
}

extension EditSession {
  // Capture a reference to the original index without traversing it
  // on the actor. Other directory reads and sync remain available.
  private func withOfflineSelections<T: Sendable>(
    _ body: @escaping @Sendable (OfflineSelectionStore, [String: Entry]) throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    guard let anchor = selectionAnchor else { throw invalid }
    let root = try rootURL()
    let mounted = try CopyNode(info(root))
    let originals = originalEntries
    let lists = OfflineSelectionStore(
      directory: directory, anchor: anchor, profile: storage.profile.id, target: target,
      mount: (root, mounted))
    let result = try await RecoveryIO.perform(for: lists.profile) { try body(lists, originals) }
    try Task.checkCancellation()
    guard try rootURL() == root, try CopyNode(info(root)) == mounted else { throw changed }
    return result
  }

  package func savedOfflineSelections() async throws -> SavedOfflineSelections {
    try await withOfflineSelections { store, _ in try store.list() }
  }

  @discardableResult
  package func saveOfflineSelection(name: String, paths: Set<String>) async throws
    -> SavedOfflineSelection
  {
    try await withOfflineSelections { try $0.save(name: name, paths: paths, originals: $1) }
  }

  package func openOfflineSelection(_ item: SavedOfflineSelection) async throws -> Set<String> {
    try await withOfflineSelections { try $0.open(item, originals: $1) }
  }

  package func openOfflineSelection(_ reference: OfflineSelectionReference) async throws
    -> (item: SavedOfflineSelection, paths: Set<String>)
  {
    try await withOfflineSelections { try $0.open(reference, originals: $1) }
  }

  func requireCurrentSelection(_ item: SavedOfflineSelection) async throws {
    try await withOfflineSelections { store, _ in try store.requireCurrent(item) }
  }

  package func removeOfflineSelection(_ item: SavedOfflineSelection) async throws {
    try await withOfflineSelections { store, _ in try store.remove(item) }
  }
}
