import Foundation

/// User confirmation creates one new private folder. Preferences never
/// identify the target solely by its path or by a reusable device number.
package struct CacheLocation: Codable, Equatable, Sendable {
  private let parent: String
  private let id: UUID
  private let volume: UUID
  private let folder: CopyNode

  package var directory: URL {
    URL(filePath: parent, directoryHint: .isDirectory)
      .appendingPathComponent(Self.name(id), isDirectory: true)
  }
  private static func name(_ id: UUID) -> String {
    "Mountly Cache " + id.uuidString.prefix(8) + ".noindex"
  }

  private static var unavailable: Failure {
    Failure(L("Cache indisponível. Confira o disco e tente novamente."))
  }

  package struct Review: Sendable {
    package let parent: URL
    private let node: CopyNode
    private let volume: UUID

    /// Read-only. No directory is created until the user accepts this exact folder.
    package init(_ url: URL) throws {
      var info = stat()
      guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        let resolved = realpath(url.path, nil)
      else { throw CacheLocation.unavailable }
      defer { free(resolved) }
      parent = URL(
        fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
      node = CopyNode(info)
      guard let handle = CacheDirectory(parent, matching: node, strict: true, owned: false),
        let uuid = CopyVolume(at: parent, device: node.device).uuid, handle.volumeID == uuid
      else {
        throw Failure(L("Escolha uma pasta em um disco local com identificadores persistentes."))
      }
      volume = uuid
    }

    /// A writable Mountly disk image can report itself as local. Avoid
    /// placing the cache inside a volume that relies on this very cache.
    package func exclude(_ mounts: [URL]) throws {
      let selected = parent.standardizedFileURL.pathComponents
      for mount in mounts {
        if selected.starts(with: mount.standardizedFileURL.pathComponents) {
          throw Failure(L("Escolha uma pasta fora dos volumes do Mountly."))
        }
      }
    }

    package func create() throws -> CacheLocation {
      let id = UUID()
      let name = CacheLocation.name(id)
      guard let handle = CacheDirectory(parent, matching: node, strict: true, owned: false),
        handle.volumeID == volume, mkdirat(handle.fd, name, 0o700) == 0
      else { throw CacheLocation.unavailable }
      var info = stat()
      guard fstatat(handle.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == node.device,
        info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
      else { throw CacheLocation.unavailable }
      let result = CacheLocation(
        parent: parent.path, id: id, volume: volume, folder: CopyNode(info))
      guard result.available else { throw CacheLocation.unavailable }
      return result
    }
  }

  func openDirectory() -> CacheDirectory? {
    guard parent.hasPrefix("/"), !parent.utf8.contains(0),
      let handle = CacheDirectory(directory, strict: true),
      handle.volumeID == volume, handle.node.sameIdentity(as: folder)
    else { return nil }
    return handle
  }

  package var available: Bool { openDirectory() != nil }
}

extension CacheDirectory {
  /// Query the mounted volume of this descriptor, even if the old path
  /// vanished between open and fgetattrlist. No volume handle is retained.
  var volumeID: UUID? {
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
    return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buffer in
      guard fgetattrlist(fd, &attributes, buffer.baseAddress, buffer.count, 0) == 0 else {
        return nil
      }
      let raw = UnsafeRawBufferPointer(buffer)
      guard raw.loadUnaligned(as: UInt32.self) == buffer.count else { return nil }
      return UUID(uuid: raw.loadUnaligned(fromByteOffset: 4, as: uuid_t.self))
    }
  }
}
