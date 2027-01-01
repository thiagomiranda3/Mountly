import Foundation

/// The Finder selection is a set of exact local names and file identities.
/// Never widen it to the containing directory, including on refresh or retry.
package struct LocalTransferSelection: Sendable {
  package static let limit = 256
  package let folder: URL
  let root: CopyNode
  private let entries: [String: Entry]
  private let folded: Set<String>
  private let promises: PromisedSelection?
  package var count: Int { entries.count }
  package var receivedAttachments: Bool { promises != nil }

  package static var invalid: Failure {
    Failure(L("Escolha até 256 arquivos ou pastas do mesmo diretório local, sem links."), 400)
  }
  static var changed: Failure {
    Failure(L("A seleção local mudou. Confira os originais e selecione novamente."), 412)
  }

  /// Pure URL checks only. The drop handler must not read the filesystem.
  package static func parent(of urls: [URL]) throws -> URL {
    guard (1...limit).contains(urls.count), let first = urls.first else { throw invalid }
    let parent = first.deletingLastPathComponent()
    var seen = Set<String>()
    for url in urls {
      let encoded = url.path(percentEncoded: true)
      guard url.isFileURL, url.baseURL == nil, url.query == nil, url.fragment == nil,
        url.user == nil, url.password == nil, url.port == nil,
        url.host == nil || url.host == "" || url.host == "localhost",
        encoded.hasPrefix("/"), let path = encoded.removingPercentEncoding,
        !path.utf8.contains(0), !encoded.lowercased().contains("%2f"),
        !url.pathComponents.contains(where: { $0 == "." || $0 == ".." }),
        validComponent(url.lastPathComponent),
        parent.path.utf8.elementsEqual(url.deletingLastPathComponent().path.utf8),
        seen.insert(TransferPreview.folded(url.lastPathComponent)).inserted
      else { throw invalid }
    }
    return parent
  }

  @concurrent package static func capture(
    _ urls: [URL], in directory: LocalCopyFolder, promises: PromisedSelection? = nil
  ) async throws -> Self {
    let parent = try parent(of: urls)
    try promises?.validate(urls)
    for file in urls { try directory.requireParent(of: file) }
    let folder = try await ComparisonFolder.local(parent).pinned()
    guard case .local(let local) = folder else { throw invalid }
    let names = Set(urls.map(\.lastPathComponent))
    let entries = try read(names, in: local, root: directory.node)
    try directory.validate()
    try promises?.validate(urls)
    return Self(
      folder: local, root: directory.node, entries: entries,
      folded: Set(entries.keys.map(TransferPreview.folded)), promises: promises)
  }

  /// A direct stat on a case-insensitive volume might resolve a different
  /// spelling. Read names until all selected entries have been found. A
  /// missing selection is an error, never a request to scan siblings.
  private static func read(
    _ expected: Set<String>, in folder: URL, root: CopyNode
  ) throws -> [String: Entry] {
    try Task.checkCancellation()
    let fd = Darwin.open(
      folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw changed }
    guard let stream = fdopendir(fd) else {
      close(fd)
      throw changed
    }
    defer { closedir(stream) }
    let handle = dirfd(stream)
    var state = stat()
    guard fstat(handle, &state) == 0, CopyNode(state) == root else { throw changed }
    let initial = try CheckedDirectory.Identity(state)
    var result = [String: Entry]()
    try CheckedDirectory.readNames(in: stream) { name, _ in
      guard expected.contains(name) else { return true }
      var item = stat()
      guard result[name] == nil, fstatat(handle, name, &item, AT_SYMLINK_NOFOLLOW) == 0,
        item.st_dev == root.device
      else { throw changed }
      let entry = ComparisonFolder.localEntry(name, item)
      guard entry.etag != "unsupported" else { throw invalid }
      result[name] = entry
      return result.count < expected.count
    }
    guard result.count == expected.count,
      fstat(handle, &state) == 0, try CheckedDirectory.Identity(state) == initial,
      lstat(folder.path, &state) == 0, CopyNode(state) == root
    else { throw changed }
    return result
  }

  func current(in url: URL) throws -> [Entry] {
    guard folder.path.utf8.elementsEqual(url.path.utf8) else { throw Self.changed }
    if let promises { try promises.validate(promises.urls) }
    let checked = try Self.read(Set(entries.keys), in: folder, root: root)
    guard checked == entries else { throw Self.changed }
    return Array(checked.values)
  }

  /// The remote list and the final progress callback may suspend for a
  /// long time. Recheck the selected names before exposing the plan,
  /// without walking the entire parent a second time.
  func checkAfterListing() throws {
    if let promises { try promises.validate(promises.urls) }
    let fd = Darwin.open(
      folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw Self.changed }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, CopyNode(info) == root else { throw Self.changed }
    for (name, entry) in entries {
      try Task.checkCancellation()
      guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
        ComparisonFolder.localEntry(name, info) == entry
      else { throw Self.changed }
    }
    guard lstat(folder.path, &info) == 0, CopyNode(info) == root else { throw Self.changed }
  }

  func counterparts(_ all: [Entry]) throws -> [Entry] {
    // Evaluate all destination names so an equivalent spelling remains a conflict.
    try all.filter { item in
      try Task.checkCancellation()
      return folded.contains(TransferPreview.folded(item.name))
    }
  }
}
