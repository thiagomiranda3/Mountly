import CryptoKit
@preconcurrency import FSKit
import Foundation
import MountCore

@main struct Module: UnaryFileSystemExtension {
  let fileSystem = MountlyFS()
}
final class MountlyFS: FSUnaryFileSystem, FSUnaryFileSystemOperations {
  private func account(_ resource: FSResource) throws -> Account {
    guard let url = (resource as? FSGenericURLResource)?.url, url.scheme == "mountly",
      let host = url.host, let id = UUID(uuidString: host)
    else { throw POSIXError(.EINVAL) }
    if url.path == "/demo" {
      guard let name = url.query(percentEncoded: false), validComponent(name), !name.contains(":")
      else { throw POSIXError(.EINVAL) }
      var p = Profile()
      p.name = name
      p.id = id
      p.kind = .demo
      return Account(p)
    }
    return try Account.load(id)
  }
  func probeResource(resource: FSResource) async throws -> FSProbeResult {
    let p = try account(resource).profile
    return .usable(name: p.name, containerID: FSContainerIdentifier(uuid: p.id))
  }
  func loadResource(resource: FSResource, options: FSTaskOptions) async throws -> FSVolume {
    let account = try account(resource)
    guard account.profile.readOnly, !account.profile.kind.native, !account.profile.kind.cloud,
      account.profile.kind != .sftp
    else { throw POSIXError(.ENOTSUP) }
    let store = try Storage(account)
    _ = try await store.list("")
    containerStatus = .ready
    return Volume(store)
  }
  func unloadResource(resource: FSResource, options: FSTaskOptions) async throws {}
}
private func identifier(_ path: String) -> FSItem.Identifier {
  if path.isEmpty { return .rootDirectory }
  let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
  let number = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
  return FSItem.Identifier((number & 0x3fff_ffff_ffff_ffff) | 1 << 62)
}
final class Node: FSItem, @unchecked Sendable {
  let path: String
  init(_ path: String) {
    self.path = path
    super.init()
  }
  func attributes(_ e: Entry) -> FSItem.Attributes {
    let a = FSItem.Attributes()
    a.fileID = identifier(path)
    a.parentID =
      path.isEmpty
      ? .parentOfRoot : identifier(path.split(separator: "/").dropLast().joined(separator: "/"))
    a.uid = getuid()
    a.gid = getgid()
    a.type = e.directory ? .directory : .file
    a.linkCount = 1
    a.mode = e.directory ? 0o500 : 0o400
    a.size = UInt64(e.size)
    a.allocSize = a.size
    a.modifyTime = timespec(tv_sec: Int(e.modified.timeIntervalSince1970), tv_nsec: 0)
    a.birthTime = a.modifyTime
    a.changeTime = a.modifyTime
    a.accessTime = a.modifyTime
    return a
  }
}
final class Volume: FSVolume, FSVolume.Handler, FSVolume.ReadWriteHandler, FSVolume.DataCacheHandler
{
  let backend: Storage
  let root = Node("")
  init(_ store: Storage) {
    backend = store
    super.init(
      volumeID: FSVolume.Identifier(uuid: store.profile.id),
      volumeName: FSFileName(string: store.profile.name))
  }
  var requestedMountOptions: FSVolume.MountOptions { .readOnly }
  var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
    let c = FSVolume.SupportedCapabilities()
    c.caseFormat = .sensitive
    c.supports64BitObjectIDs = true
    c.supports2TBFiles = true
    c.doesNotSupportVolumeSizes = true
    c.supportsFastStatFS = true
    return c
  }
  var volumeStatistics: FSStatFSResult {
    let stats = FSStatFSResult(fileSystemTypeName: "mountly")
    stats.blockSize = 4096
    stats.ioSize = 256 << 10
    return stats
  }
  let maximumLinkCount = 1, maximumNameLength = 255
  let restrictsOwnershipChanges = true, truncatesLongNames = false
  func activateVolume(options: FSTaskOptions) async throws -> FSActivateResult {
    FSActivateResult(rootItem: root)!
  }
  func deactivateVolume(options: FSDeactivateOptions) async throws { backend.refresh() }
  func mount(options: FSTaskOptions) async throws {}
  func unmount() async { backend.refresh() }
  func synchronize(flags: FSSyncFlags) async throws {}
  func reclaimItem(_ item: FSItem) async throws {}
  func node(_ item: FSItem) throws -> Node {
    guard let n = item as? Node else { throw POSIXError(.EINVAL) }
    return n
  }
  func info(_ n: Node) async throws -> Entry {
    do { return try await backend.stat(n.path) } catch let e as Failure where e.status == 404 {
      throw POSIXError(.ENOENT)
    } catch { throw POSIXError(.EIO) }
  }
  func lookupItem(named name: FSFileName, in dir: FSItem, context: FSContext) async throws
    -> FSLookupItemResult
  {
    guard let part = name.string, validComponent(part) else { throw POSIXError(.EINVAL) }
    let n = try Node(node(dir).path.appendingRemote(part))
    let e = try await info(n)
    return FSLookupItemResult(
      foundItem: n, itemName: FSFileName(string: e.name), itemAttributes: n.attributes(e))!
  }
  func attributes(_ request: FSItem.GetAttributesRequest, of item: FSItem, context: FSContext)
    async throws -> FSGetAttributesResult
  {
    let n = try node(item)
    return try await FSGetAttributesResult(attributes: n.attributes(info(n)))!
  }
  func enumerateDirectory(
    _ dir: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
    attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker, context: FSContext
  ) async throws -> FSEnumerateDirectoryResult {
    let folder = try node(dir)
    let (items, version) = try await backend.snapshot(folder.path)
    let dots = attributes == nil ? 2 : 0
    let current = FSDirectoryVerifier(rawValue: version ^ UInt64(dots))
    guard cookie.rawValue <= items.count + dots, verifier == .initial || verifier == current else {
      throw POSIXError(.EINVAL)
    }
    for i in Int(cookie.rawValue)..<(items.count + dots) {
      let name: String
      let id: FSItem.Identifier
      let type: FSItem.ItemType
      let attrs: FSItem.Attributes?
      if i < dots {
        name = i == 0 ? "." : ".."
        id = identifier(
          i == 0 ? folder.path : folder.path.split(separator: "/").dropLast().joined(separator: "/")
        )
        type = .directory
        attrs = nil
      } else {
        let e = items[i - dots]
        let n = Node(folder.path.appendingRemote(e.name))
        name = e.name
        id = identifier(n.path)
        type = e.directory ? .directory : .file
        attrs = attributes == nil ? nil : n.attributes(e)
      }
      if !packer.packEntry(
        name: FSFileName(string: name), itemType: type, itemID: id,
        nextCookie: FSDirectoryCookie(rawValue: UInt64(i + 1)), attributes: attrs)
      {
        break
      }
    }
    return FSEnumerateDirectoryResult(verifier: current.rawValue)!
  }
  func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer)
    async throws -> FSReadFileResult
  {
    let n = try node(item)
    let e = try await info(n)
    let data = try await backend.read(n.path, entry: e, at: offset, count: min(length, 1 << 20))
    try buffer.withUnsafeMutableBytes { bytes in
      guard bytes.count >= data.count else { throw POSIXError(.EINVAL) }
      bytes.copyBytes(from: data)
    }
    return FSReadFileResult(bytesRead: data.count, itemAttributes: n.attributes(e))!
  }
  func open(
    _ item: FSItem, modes: FSVolume.OpenModes, cacheMode: FSVolume.DataCacheMode, context: FSContext
  ) async throws -> FSOpenItemResult {
    FSOpenItemResult(
      grantedCoherency: cacheMode != .none && backend.profile.kind == .demo ? .readCache : .noCache)
  }
  func close(_ item: FSItem, context: FSContext) async {}
  func upgrade(_ item: FSItem, cacheMode: FSVolume.DataCacheMode, context: FSContext) async throws
    -> FSUpgradeItemResult
  { FSUpgradeItemResult(grantedCoherency: .noCache) }
  func write(contents: Data, to item: FSItem, at offset: off_t) async throws -> FSWriteFileResult {
    throw POSIXError(.EROFS)
  }
  func createItem(
    named: FSFileName, type: FSItem.ItemType, in dir: FSItem,
    attributes: FSItem.SetAttributesRequest, context: FSContext
  ) async throws -> FSCreateItemResult { throw POSIXError(.EROFS) }
  func createSymbolicLink(
    named: FSFileName, in dir: FSItem, attributes: FSItem.SetAttributesRequest,
    linkContents: FSFileName, context: FSContext
  ) async throws -> FSCreateSymlinkResult { throw POSIXError(.EROFS) }
  func createLink(to: FSItem, named: FSFileName, in dir: FSItem, context: FSContext) async throws
    -> FSCreateLinkResult
  { throw POSIXError(.EROFS) }
  func renameItem(
    _ item: FSItem, inDirectory src: FSItem, named: FSFileName, to: FSFileName,
    inDirectory dst: FSItem, overItem: FSItem?, context: FSContext
  ) async throws -> FSRenameItemResult { throw POSIXError(.EROFS) }
  func removeItem(_ item: FSItem, named: FSFileName, from: FSItem, context: FSContext) async throws
    -> FSRemoveItemResult
  { throw POSIXError(.EROFS) }
  func setAttributes(_ attrs: FSItem.SetAttributesRequest, on item: FSItem, context: FSContext)
    async throws -> FSSetAttributesResult
  { throw POSIXError(.EROFS) }
  func readSymbolicLink(_ item: FSItem, context: FSContext) async throws -> FSReadSymlinkResult {
    throw POSIXError(.EINVAL)
  }
}
