import Foundation
import UniformTypeIdentifiers

// Read only the identified journals. A new save can use the same temporary
// path, and pending items need not all appear on the same page.
extension PendingUpload {
  private struct Draft {
    let record: PendingUpload
    let lease: ExclusiveLease
    let stamp: CopyStamp
    let name: String
    let invalid: Failure

    init(
      _ folder: URL, named outputName: String? = nil,
      invalid: Failure = FinderPackageReceipt.invalid
    ) throws {
      self.invalid = invalid
      try Journal.checkDirectory(folder)
      lease = try Journal.lease(folder)
      record = try PendingUpload(folder: folder)
      stamp = try CopyStamp(at: record.file.path)
      guard let name = outputName ?? record.path.remoteName, validComponent(name) else {
        throw invalid
      }
      self.name = name
      try check()
    }
    func check() throws {
      guard lease.holdsDirectory(at: record.id.path),
        try CopyStamp(at: record.file.path) == stamp,
        try PendingUpload(folder: record.id) == record
      else { throw invalid }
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
    try write(drafts, to: target, in: folder, invalid: FinderPackageReceipt.invalid)
  }

  /// Export visible, separate files in a new directory. No supplied
  /// metadata is applied to existing files, including other drafts.
  package func exportDocument(to target: URL, in folder: LocalCopyFolder) throws {
    try Task.checkCancellation()
    let invalid = FinderDocumentReceipt.invalid
    guard let receipt = FinderDocumentReceipt(self), let destination = pairedDocument,
      let name = destination.remoteName
    else { throw invalid }
    let ext = target.pathExtension
    let isPackage = !ext.isEmpty
      && UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) == true
    guard target.lastPathComponent.utf8.first != 46, !isPackage else {
      throw Failure(L("Escolha um nome para uma pasta visível, sem extensão de pacote."))
    }
    let directory = id.deletingLastPathComponent()
    try folder.requireOutside(directory.deletingLastPathComponent())
    try folder.requireParent(of: target)
    let names = Self.recoveredNames(for: name)
    let document = try Draft(id, named: names.document, invalid: invalid)
    let metadata = try Draft(
      directory.appendingPathComponent(receipt.attributes, isDirectory: true),
      named: names.attributes, invalid: invalid)
    guard document.record == self, metadata.record.state == state,
      try FinderDocumentReceipt(document: document.record, attributes: metadata.record).state
        == state
    else { throw invalid }
    try FinderDocumentReceipt.requireAppleDouble(metadata.record.file)
    // Verify the visible AppleDouble first. Restore only tags read
    // from this verified file, never an arbitrary sibling on disk.
    try write([metadata, document], to: target, in: folder, invalid: invalid)
  }

  private func write(
    _ drafts: [Draft], to target: URL, in folder: LocalCopyFolder, invalid: Failure
  ) throws {
    let tree: RecoveryTreeStage
    do {
      tree = try RecoveryTreeStage(target, in: folder, output: .document)
    } catch let error as Failure where error.message == LocalVault.invalid.message {
      throw invalid
    }
    do {
      let (directory, opened) = try tree.directory("")
      var tags: RecoveredFinderTags?
      for draft in drafts {
        try Task.checkCancellation()
        try draft.check()
        let record = draft.record
        let name = draft.name
        guard let digest = record.sealedUpload else { throw invalid }
        let path = directory.appendingPathComponent(name, isDirectory: false)
        var written: CopyStamp?
        try ExportFile(path, in: opened).copy(
          from: record.file, verifiedIdentity: { written = $0 }, digest: digest,
          restoring: tags, recheck: { try draft.check() })
        // Keep the output pinned through publication. A file added to the
        // workspace by another process must never become our attachment.
        let fd = opened.handle.fileDescriptor
        guard let written else { throw invalid }
        let stamp = try CopyStamp(at: name, in: fd)
        guard stamp.node == written.node, stamp.modified == written.modified else {
          throw invalid
        }
        let copy = try VaultInventory.open(name, in: opened.handle, folder: false)
        guard
          try fileDigest(
            descriptor: copy.fileDescriptor,
            accepting: {
              try CopyStamp($0) == stamp
            }) == digest, try CopyStamp(at: name, in: fd) == stamp
        else { throw invalid }
        try tags?.verify(copy.fileDescriptor)
        try tree.record(name, name: name, in: opened, expected: .file(stamp))
        tags =
          record.attributesOfDocument == nil
          ? nil : try RecoveredFinderTags.read(copy.fileDescriptor)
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
        throw invalid
      }
      throw failure
    }
  }
}
