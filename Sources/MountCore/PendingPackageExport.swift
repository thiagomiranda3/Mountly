import Foundation

// Read only the identified journals. A new save can use the same temporary
// path, and pending items need not all appear on the same page.
extension PendingUpload {
  private struct Draft {
    let record: PendingUpload
    let lease: ExclusiveLease
    let stamp: CopyStamp

    init(_ folder: URL) throws {
      try Journal.checkDirectory(folder)
      lease = try Journal.lease(folder)
      record = try PendingUpload(folder: folder)
      stamp = try CopyStamp(at: record.file.path)
      try check()
    }
    func check() throws {
      guard lease.holdsDirectory(at: record.id.path),
        try CopyStamp(at: record.file.path) == stamp,
        try PendingUpload(folder: record.id) == record
      else { throw FinderPackageReceipt.invalid }
    }
  }

  /// Verify the whole receipt under local leases before publishing a
  /// single visible package. Originals remain available for manual review.
  package func exportPackage(to target: URL, in folder: LocalCopyFolder) throws {
    try Task.checkCancellation()
    guard let receipt = FinderPackageReceipt(self) else { throw FinderPackageReceipt.invalid }
    guard target.pathExtension.lowercased() == "rtfd",
      !target.deletingPathExtension().lastPathComponent.isEmpty
    else {
      throw Failure(L("Escolha um nome novo com a extensão .rtfd."))
    }
    let directory = id.deletingLastPathComponent()
    try folder.requireOutside(directory.deletingLastPathComponent())
    try folder.requireParent(of: target)
    let drafts = try receipt.identifiers.map { key in
      try Task.checkCancellation()
      return try Draft(
        key == id.lastPathComponent ? id : directory.appendingPathComponent(key, isDirectory: true))
    }
    guard drafts.contains(where: { $0.record == self }),
      try FinderPackageReceipt(members: drafts.map(\.record)).state == state
    else { throw FinderPackageReceipt.invalid }
    try write(drafts, to: target, in: folder)
  }

  private func write(_ drafts: [Draft], to target: URL, in folder: LocalCopyFolder) throws {
    let tree: RecoveryTreeStage
    do {
      tree = try RecoveryTreeStage(target, in: folder, output: .document)
    } catch let error as Failure where error.message == LocalVault.invalid.message {
      throw FinderPackageReceipt.invalid
    }
    do {
      let (directory, opened) = try tree.directory("")
      for draft in drafts {
        try Task.checkCancellation()
        try draft.check()
        let record = draft.record
        guard let name = record.path.remoteName, validComponent(name),
          let digest = record.sealedUpload
        else { throw FinderPackageReceipt.invalid }
        let path = directory.appendingPathComponent(name, isDirectory: false)
        var written: CopyStamp?
        try ExportFile(path, in: opened).copy(
          from: record.file, verifiedIdentity: { written = $0 }, digest: digest,
          recheck: { try draft.check() })
        // Keep the output pinned through publication. A file added to the
        // workspace by another process must never become our attachment.
        let fd = opened.handle.fileDescriptor
        guard let written else { throw FinderPackageReceipt.invalid }
        let stamp = try CopyStamp(at: name, in: fd)
        guard stamp.node == written.node, stamp.modified == written.modified else {
          throw FinderPackageReceipt.invalid
        }
        let copy = try VaultInventory.open(name, in: opened.handle, folder: false)
        guard
          try fileDigest(
            descriptor: copy.fileDescriptor,
            accepting: {
              try CopyStamp($0) == stamp
            }) == digest, try CopyStamp(at: name, in: fd) == stamp
        else { throw FinderPackageReceipt.invalid }
        try tree.record(name, name: name, in: opened, expected: .file(stamp))
      }
      let snapshot = try tree.inventory()
      try tree.finish(snapshot) {
        for draft in drafts {
          try Task.checkCancellation()
          try draft.check()
        }
      }
    } catch {
      let failure = tree.failure(error)
      if let leftover = failure as? LocalVault.Incomplete {
        throw Failure(
          L("A cópia foi interrompida. Confira a pasta temporária antes de removê-la.") + " "
            + leftover.folder.path)
      }
      if (failure as? Failure)?.message == LocalVault.invalid.message {
        throw FinderPackageReceipt.invalid
      }
      throw failure
    }
  }
}
