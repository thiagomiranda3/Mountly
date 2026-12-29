import Foundation

extension S3BatchRecord {
  package struct Summary: Sendable, Identifiable {
    package let id: URL
    package let date: Date
  }

  /// List metadata on explicit request. Do not open a single object or even
  /// decode the contents of a batch while displaying the list.
  @concurrent package static func list(
    _ id: UUID, base: URL = root
  ) async throws -> [Summary] {
    try Task.checkCancellation()
    let folders = try Journal.pending(id, base: base, includeDates: true)
    var records = [Summary]()
    for folder in folders {
      try Task.checkCancellation()
      let date = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate
      records.append(Summary(id: folder, date: date ?? .distantPast))
    }
    return records.sorted {
      $0.date == $1.date ? $0.id.path < $1.id.path : $0.date > $1.date
    }
  }

  private static func read<T: Decodable>(
    _ type: T.Type, _ name: String, in folder: URL, maximum: Int
  ) throws -> T {
    let url = folder.appendingPathComponent(name)
    guard let info = try FolderCopy.info(url), info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid(),
      let data = try? DiskState.read(
        type, from: url, maximumBytes: maximum, allowLegacy: { _ in false }),
      let end = try FolderCopy.info(url), CopyNode(info) == CopyNode(end),
      EditSession.Stamp(info) == EditSession.Stamp(end)
    else { throw damaged }
    return data
  }

  /// Only a valid, uninterrupted prefix of receipts counts. A process
  /// interrupted during append may leave a final short, unconfirmed record.
  private static func acknowledged(in folder: URL, header: Header) throws -> Int {
    let url = folder.appendingPathComponent(confirmations)
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { throw damaged }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, info.st_size >= 0,
      info.st_size <= Int64(header.count * 32),
      CopyNode(info).sameIdentity(as: header.ledger),
      try FolderCopy.info(url).map(CopyNode.init) == CopyNode(info)
    else { throw damaged }
    let count = Int(info.st_size) / 32
    var valid = 0
    let prefix = header.receiptPrefix
    while valid < count {
      try Task.checkCancellation()
      let n = min(pageSize, count - valid)
      guard let stamps = try handle.read(upToCount: n * 32), stamps.count == n * 32 else {
        throw damaged
      }
      try autoreleasepool {
        for i in 0..<n {
          guard stamps[(i * 32)..<((i + 1) * 32)] == Header.stamp(prefix, valid + 1) else {
            throw damaged
          }
          valid += 1
        }
      }
    }
    var end = stat()
    guard fstat(fd, &end) == 0, EditSession.Stamp(end) == EditSession.Stamp(info),
      try FolderCopy.info(url).map(CopyNode.init) == CopyNode(info)
    else { throw damaged }
    return valid
  }

  private static func validate(
    _ header: Header, folder: URL, profile: Profile, lock: ClaimWitness
  ) throws {
    let id = folder.lastPathComponent
    let witness = lock.identity
    guard header.format == 1, header.id.uuidString == id,
      header.profile == profile.id, header.started.timeIntervalSince1970.isFinite,
      (1...maximum).contains(header.count), header.bytes >= 0,
      header.local.hasPrefix("/"), header.local.utf8.count <= Int(MAXPATHLEN),
      header.witness.volume == witness.volume,
      header.witness.inode == witness.inode,
      header.witness.seconds == witness.seconds, header.witness.nanos == witness.nanos,
      try pathParts(header.prefix).joined(separator: "/").utf8.elementsEqual(header.prefix.utf8)
    else { throw damaged }
    guard profile.kind == .s3, header.target == profile.recoveryTarget(header.prefix)
    else { throw mismatched }
  }

  @concurrent package static func load(
    _ selected: URL, profile: Profile, base: URL = root
  ) async throws -> S3BatchRecord {
    try Task.checkCancellation()
    let parent = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
    // Directory enumeration can expand /var to /private/var. Always open
    // the configured location and require the same live directory identity.
    let name = selected.lastPathComponent
    guard selected.isFileURL, UUID(uuidString: name)?.uuidString == name else { throw damaged }
    let folder = parent.appendingPathComponent(name, isDirectory: true)
    try Journal.checkDirectory(folder)
    try Journal.checkDirectory(selected)
    guard let actual = try FolderCopy.info(folder),
      try FolderCopy.info(selected).map(CopyNode.init) == CopyNode(actual)
    else { throw damaged }
    let lock = try ClaimWitness(folder: folder, create: false)
    defer { lock.finishReview() }
    let header = try read(Header.self, headerFile, in: folder, maximum: 32 << 10)
    try validate(header, folder: folder, profile: profile, lock: lock)
    let confirmed = try acknowledged(in: folder, header: header)
    var items = [Item]()
    items.reserveCapacity(header.count)
    var seen = Set<String>()
    seen.reserveCapacity(header.count)
    let rootSize = try pathParts(profile.root).joined(separator: "/").utf8.count
    let overhead = rootSize == 0 ? 0 : rootSize + 1
    let parentKey = header.prefix.isEmpty ? "" : header.prefix + "/"
    var bytes: Int64 = 0
    while items.count < header.count {
      try Task.checkCancellation()
      try autoreleasepool {
        let name = pageFile(items.count / pageSize)
        let page = try read([Item].self, name, in: folder, maximum: 2 << 20)
        guard page.count == min(pageSize, header.count - items.count) else { throw damaged }
        for item in page {
          let key = item.key
          guard item.bytes >= 0, item.bytes <= header.bytes - bytes,
            item.marker ? item.bytes == 0 : item.digest?.count == 32,
            !key.isEmpty, key.utf8.starts(with: parentKey.utf8),
            try pathParts(key).joined(separator: "/").utf8.elementsEqual(key.utf8),
            overhead + key.utf8.count + (item.marker ? 1 : 0) <= 1024,
            seen.insert(TransferPreview.folded(key)).inserted
          else { throw damaged }
          bytes += item.bytes
          items.append(item)
        }
      }
    }
    try Task.checkCancellation()
    guard bytes == header.bytes, try FolderCopy.info(folder).map(CopyNode.init) == CopyNode(actual),
      ClaimWitness.stillOwns(folder, identity: lock.identity)
    else {
      throw damaged
    }
    return S3BatchRecord(
      header: header, folder: folder, node: CopyNode(actual),
      items: items, confirmed: confirmed)
  }

  /// An explicit request to move this local record to Trash. Never follow
  /// the original source path or remove a folder containing other files.
  @concurrent package func trash() async throws {
    try moveRecord { url in
      try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
  }

  func moveRecord(_ move: (URL) throws -> Void) throws {
    try Task.checkCancellation()
    try Journal.checkDirectory(folder)
    guard try FolderCopy.info(folder).map(CopyNode.init) == node else { throw Self.damaged }
    let lock = try ClaimWitness(folder: folder, create: false)
    defer { lock.finishReview() }
    let saved = try Self.read(Header.self, Self.headerFile, in: folder, maximum: 32 << 10)
    guard saved.id == header.id, saved.profile == header.profile, saved.target == header.target,
      saved.witness == header.witness, saved.ledger == header.ledger,
      saved.started == header.started,
      saved.count == count, saved.bytes == bytes,
      saved.prefix.utf8.elementsEqual(prefix.utf8), saved.local.utf8.elementsEqual(source.utf8),
      saved.format == header.format, lock.identity.volume == header.witness.volume,
      lock.identity.inode == header.witness.inode, lock.identity.seconds == header.witness.seconds,
      lock.identity.nanos == header.witness.nanos,
      try Self.acknowledged(in: folder, header: saved) == confirmed
    else { throw Self.damaged }
    var names = Set([Self.headerFile, Self.confirmations, "writer.lock"])
    for start in stride(from: 0, to: count, by: Self.pageSize) {
      try Task.checkCancellation()
      let name = Self.pageFile(start / Self.pageSize)
      let current = try Self.read([Item].self, name, in: folder, maximum: 2 << 20)
      let expected = items[start..<min(start + Self.pageSize, count)]
      guard
        expected.elementsEqual(
          current,
          by: {
            $0.key.utf8.elementsEqual($1.key.utf8) && $0.bytes == $1.bytes && $0.digest == $1.digest
          })
      else { throw Self.damaged }
      names.insert(name)
    }
    let children = try CheckedDirectory(folder, device: node.device).verified()
    guard Set(children) == names, ClaimWitness.stillOwns(folder, identity: lock.identity),
      try FolderCopy.info(folder).map(CopyNode.init) == node
    else { throw Self.damaged }
    try Task.checkCancellation()
    try move(folder)
  }
}
