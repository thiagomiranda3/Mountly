import Foundation
import Synchronization

/// Only a real drop can request delivery. Give AppKit a new private folder,
/// never the destination, and bind each completed file during its read callback.
package final class PromiseInbox: Sendable {
  package static var incomplete: Failure {
    Failure(
      L(
        "Não foi possível receber todos os arquivos. Salve os anexos no Mac e selecione-os novamente."
      ))
  }
  package let folder: URL
  let directory: SelectedDirectory
  private let count: Int

  private struct State {
    var delivered = [Int: URL]()
    var files = [String: CopyStamp]()
    var failed = false
    var closed = false
  }
  private let state = Mutex(State())

  package init(count: Int) throws {
    guard (1...LocalTransferSelection.limit).contains(count),
      let base = LocalCopyFolder.physicalDirectory(FileManager.default.temporaryDirectory)
    else { throw Self.incomplete }
    let temp = base.appending(
      path: "Mountly-Drag-" + UUID().uuidString, directoryHint: .isDirectory)
    guard mkdir(temp.path, 0o700) == 0 else { throw Self.incomplete }
    do {
      let root = try SelectedDirectory(temp, owned: true)
      var info = stat()
      var volume = statfs()
      guard fstat(root.handle.fileDescriptor, &info) == 0, info.st_mode & 0o077 == 0,
        fstatfs(root.handle.fileDescriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
      else { throw Self.incomplete }
      self.folder = temp
      self.directory = root
      self.count = count
    } catch {
      _ = rmdir(temp.path)
      throw error
    }
  }

  /// AppKit can deliver /var for a destination created under /private/var.
  /// Only admit the system spelling of this exact directory. Check the
  /// open directory's identity and continue through the original parent.
  private func child(_ delivery: URL) throws -> URL {
    let parent = try LocalTransferSelection.parent(of: [delivery])
    if parent.path.utf8.elementsEqual(folder.path.utf8) { return delivery }
    var info = stat()
    guard
      MountTable.comparable(parent.path).utf8.elementsEqual(
        MountTable.comparable(folder.path).utf8),
      lstat(parent.path, &info) == 0, CopyNode(info) == directory.node
    else { throw Self.incomplete }
    return folder.appending(path: delivery.lastPathComponent, directoryHint: .notDirectory)
  }

  private func inspect(_ url: URL) throws -> CopyStamp {
    try directory.requireParent(of: url)
    let stamp = try CopyStamp(at: url.lastPathComponent, in: directory.handle.fileDescriptor)
    guard stamp.node.device == directory.node.device else { throw Self.incomplete }
    return stamp
  }

  /// Never adopt an outside URL, symlink, directory or multiply linked file.
  /// Ignore the URL on error as required by AppKit. A successful late
  /// callback can still identify an unchanged temporary file for cleanup.
  package func received(_ file: URL?, index: Int) throws {
    do {
      guard let file else { throw Self.incomplete }
      let url = try child(file)
      let stamp = try inspect(url)
      try state.withLock { state in
        let name = url.lastPathComponent
        guard state.files[name] == nil, state.files.count < LocalTransferSelection.limit else {
          throw Self.incomplete
        }
        state.files[name] = stamp
        guard !state.failed, !state.closed, (0..<count).contains(index),
          state.delivered[index] == nil
        else { throw Self.incomplete }
        state.delivered[index] = url
      }
      try MacMetadata.checkDocument(url, folder: false)
    } catch {
      state.withLock { $0.failed = true }
      throw Self.incomplete
    }
  }

  @concurrent package func finish(names: [String]) async throws -> PromisedSelection {
    try Task.checkCancellation()
    let urls = try state.withLock { state in
      guard !state.closed else { throw Self.incomplete }
      state.closed = true
      guard !state.failed, names.count == count, state.delivered.count == count
      else { throw Self.incomplete }
      return try names.enumerated().map { index, name -> URL in
        guard validComponent(name), let url = state.delivered[index], url.lastPathComponent == name
        else { throw Self.incomplete }
        return url
      }
    }
    _ = try LocalTransferSelection.parent(of: urls)
    let contents = try CheckedDirectory(
      folder, device: directory.node.device, maxEntries: count
    ).verified()
    guard contents.count == count, Set(contents) == Set(names) else { throw Self.incomplete }
    let delivery = PromisedSelection(urls: urls, inbox: self)
    try delivery.validate(urls)
    return delivery
  }

  fileprivate func validate(_ urls: [URL]) throws {
    let files = try state.withLock { state in
      guard state.closed, !state.failed, urls.count == count, state.files.count == count
      else { throw Self.incomplete }
      return state.files
    }
    for url in urls {
      try Task.checkCancellation()
      guard try inspect(url) == files[url.lastPathComponent] else { throw Self.incomplete }
    }
    try directory.validate()
  }

  /// Keep short, local retirements independent of pending exports to
  /// other filesystems. Dispatch creates no active worker while idle.
  static let retirements = DispatchQueue(label: "Mountly.attachments.cleanup", qos: .utility)

  deinit {
    let files = state.withLock { $0.files }
    let folder = folder
    let directory = directory
    Self.retirements.async {
      // No recursive removal. Preserve anything added, changed or replaced.
      guard (try? directory.validate()) != nil else { return }
      for (name, stamp) in files {
        try? stamp.remove(name, in: directory.handle.fileDescriptor)
      }
      if (try? directory.validate()) != nil { _ = rmdir(folder.path) }
    }
  }
}

/// The owner must live for the entire preview and transfer, including
/// authorization in a browser. A failed callback invalidates the whole batch.
package struct PromisedSelection: Sendable {
  package let urls: [URL]
  fileprivate let inbox: PromiseInbox

  func validate(_ files: [URL]) throws {
    guard files.count == urls.count,
      zip(files, urls).allSatisfy({ $0.path.utf8.elementsEqual($1.path.utf8) })
    else { throw PromiseInbox.incomplete }
    try inbox.validate(files)
  }
}
