import Foundation

extension S3BatchRecord {
  private static func acknowledged(in folder: URL, header: Header) throws -> Int {
    try BatchReceipts.acknowledged(
      in: folder, file: confirmations, limit: header.count, node: header.ledger,
      prefix: header.receiptPrefix)
  }

  private static func validate(
    _ header: Header, folder: URL, profile: Profile, lock: ClaimWitness
  ) throws {
    let id = folder.lastPathComponent
    let witness = lock.identity
    if header.vault {
      guard header.local.isEmpty, header.prefix.hasPrefix("Mountly-"),
        let token = UUID(uuidString: String(header.prefix.dropFirst(8))),
        header.prefix == "Mountly-" + token.uuidString.lowercased(),
        (2...(VaultCatalog.maxEntries + 1)).contains(header.count), header.bytes > 0
      else { throw damaged }
    } else {
      guard header.format == 1, header.local.hasPrefix("/"),
        header.local.utf8.count <= Int(MAXPATHLEN)
      else { throw damaged }
    }
    guard header.id.uuidString == id,
      header.profile == profile.id, header.started.timeIntervalSince1970.isFinite,
      (1...maximum).contains(header.count), header.bytes >= 0,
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
    let header = try BatchReceipts.read(Header.self, headerFile, in: folder, maximum: 32 << 10)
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
        let page = try BatchReceipts.read([Item].self, name, in: folder, maximum: 2 << 20)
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
          if header.vault {
            let relative = key.remoteParts.dropFirst()
            guard !relative.isEmpty, relative.allSatisfy(VaultInventory.encryptedName),
              item.marker || item.bytes > 0
            else { throw damaged }
          }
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
    let saved = try BatchReceipts.read(Header.self, Self.headerFile, in: folder, maximum: 32 << 10)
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
      let current = try BatchReceipts.read([Item].self, name, in: folder, maximum: 2 << 20)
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
    let children = try CheckedDirectory(folder, device: node.device, maxEntries: names.count)
      .verified()
    guard Set(children) == names, ClaimWitness.stillOwns(folder, identity: lock.identity),
      try FolderCopy.info(folder).map(CopyNode.init) == node
    else { throw Self.damaged }
    try Task.checkCancellation()
    try move(folder)
  }
}
