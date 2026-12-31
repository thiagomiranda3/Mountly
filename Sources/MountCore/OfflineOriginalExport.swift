import CryptoKit
import Foundation
import Synchronization

/// Export only the sealed initial bytes of an editable disk. No provider
/// calls are needed, even to resume a copy or to check a receipt.
struct OfflineOriginalExport: Sendable {
  let inventory: OfflineInventory
  let source: String
  let selection: Set<String>?
  let approved: EditSession.OfflinePlan

  typealias Progress = @Sendable (Int64, Int64) -> Void

  @concurrent func save(
    from storage: Storage, to destination: URL, approval: CopyApproval,
    control: DownloadControl, validate: @escaping @Sendable () async throws -> Void,
    progress: @escaping Progress
  ) async throws {
    try await OriginalFolderTransfer.save(
      for: storage.profile.id, to: destination, in: approval.folder, control: control,
      progress: progress
    ) {
      try approval.validate(storage, destination)
      try await validate()
      try approval.folder.requireOutside(inventory.archive)
      try approval.folder.requireOutside(EditSession.root)
      let plan = try inventory.originalPlan(
        for: selection, approved: approved, source: source, destination: destination)
      let current = try inventory.estimate(selection: selection)
      guard current.ready, current.storedCount == approved.storedCount,
        current.storedBytes == approved.storedBytes
      else { throw Failure(L("Prepare o disco para uso offline primeiro.")) }
      return OriginalFolderTransfer(
        archive: inventory.archive, plan: plan,
        check: { try approval.validate(storage, destination) },
        review: validate, expected: nil)
    }
  }
}

/// Source authority is renewed on every attempt, including after a pause.
/// Hold an ejected disk's read lease only while an attempt is running.
struct OriginalFolderTransfer: Sendable {
  typealias Progress = OfflineOriginalExport.Progress
  let archive: URL
  let plan: FolderSnapshot
  let check: @Sendable () throws -> Void
  let review: @Sendable () async throws -> Void
  let expected: (@Sendable (Int, String) throws -> CopyStamp)?
  // A received version also has an independent, sealed manifest.
  var expectedDigest: (@Sendable (Int) -> Data)? = nil

  @concurrent static func save(
    for profile: UUID, to destination: URL, in folder: LocalCopyFolder,
    control: DownloadControl, progress: @escaping Progress,
    prepare: @escaping @Sendable () async throws -> Self
  ) async throws {
    // A pause releases the recovery slot. Reopen the workspace and verify
    // each original again, including files with a complete local receipt.
    let published = Mutex(false)
    while true {
      try await control.checkpoint()
      do {
        try await DownloadControl.interruptibleRead(control) {
          try await RecoveryIO.transfer(for: profile) {
            let source = try await prepare()
            let plan = source.plan
            try source.check()
            try control.checkReading()
            let sequence = control.pauseSequence
            if try FolderCopy.info(FolderCopy.staging(destination)) == nil {
              try Storage.requireLocalSpace(
                in: destination.deletingLastPathComponent(), bytes: plan.bytes)
            }
            let batch = try FolderCopy(destination, plan: plan, selected: folder)
            let verification = CopyVerification(control: control, sequence: sequence)
            try source.stage(in: batch, verification: verification, progress: progress)

            let reviewed = try await batch.reviewTree(plan: plan, verification: verification) {
              try control.checkReading()
            }
            try await source.review()
            let done = try await batch.publish(destination, selected: folder) {
              let final = try await batch.reviewTree(plan: plan, verification: nil) {
                try control.checkReading()
              }
              guard final == reviewed else {
                throw FolderCopy.conflict(destination.lastPathComponent)
              }
            } ready: {
              try source.check()
              return try control.ready(since: sequence)
            }
            guard done else { throw DownloadPaused() }
            published.withLock { $0 = true }
          }
        }
        return
      } catch {
        // interruptibleRead joins the worker before reporting a late pause
        // or cancellation. Never retry an exclusive rename that succeeded.
        if published.withLock({ $0 }) { return }
        guard error is DownloadPaused else { throw error }
      }
    }
  }

  private func verifyOriginal(
    _ file: FolderSnapshot.File, index: Int, in descriptor: Int32, batch: FolderCopy,
    output: CopyStage?, progress: (Int64) -> Void
  ) throws -> Data {
    let path = file.relative
    let size = file.entry.size
    do {
      guard size > 0 else { return Data(SHA256.hash(data: Data())) }
      let saved = EditSession.savedFile(archive, path)
      var info = stat()
      guard fstatat(descriptor, saved.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
        info.st_size == size
      else { throw Failure(L("Cópia local incompleta.")) }
      if let expected, try expected(index, path) != CopyStamp(info) {
        throw CopyNode.changed
      }
      var bytes: Int64 = 0
      var savedBytes = output?.stamp.modified.bytes ?? 0
      return try OriginalIntegrity.verifiedBytes(saved, in: descriptor, observed: info) {
        block in
        if let output {
          // Verify the complete prefix, including a short final write,
          // before appending a byte. Never truncate an uncertain tail.
          let count = min(block.count, Int(savedBytes))
          if count > 0 {
            guard try output.file.readChunk(upToCount: count) == block.prefix(count) else {
              throw CopyNode.changed
            }
            savedBytes -= Int64(count)
          }
          if count < block.count {
            try output.append(block.dropFirst(count), contentIn: batch.rootDescriptor)
          }
        }
        bytes += Int64(block.count)
        if bytes < size { progress(bytes) }
      }
    } catch let error as Failure {
      throw Failure(error.message + "\n" + path, error.status)
    }
  }

  private func stage(
    in batch: FolderCopy, verification: CopyVerification, progress: Progress
  ) throws {
    var initial = stat()
    guard lstat(archive.path, &initial) == 0 else { throw CheckedDirectory.incomplete }
    var completed: Int64 = 0
    var nextSpaceCheck: Int64 = 0
    var sync = try OriginalDurability(batch: batch, files: plan.files.count)
    progress(0, plan.bytes)
    try CheckedDirectory.withDirectory(archive, initial: initial) { descriptor in
      for (index, file) in plan.files.enumerated() {
        try Task.checkCancellation()
        try autoreleasepool {
          let path = file.relative
          let target = try batch.target(path)
          let proof = try batch.proof(index)
          let existing = try target.current()
          let size = file.entry.size
          func read(into output: CopyStage?) throws -> Data {
            let digest = try verifyOriginal(
              file, index: index, in: descriptor, batch: batch, output: output
            ) {
              progress(completed + $0, plan.bytes)
            }
            if let expectedDigest, expectedDigest(index) != digest { throw CopyNode.changed }
            return digest
          }

          let digest: Data
          if let existing {
            guard existing.modified.bytes == size else { throw FolderCopy.conflict(path) }
            digest = try read(into: nil)
            guard proof == nil || proof == digest, try target.current() == existing,
              try target.digest(matching: existing, using: verification) == digest
            else { throw FolderCopy.conflict(path) }
          } else {
            guard proof == nil else { throw FolderCopy.conflict(path) }
            let output = try batch.originalStage(index, size: size)
            if completed >= nextSpaceCheck {
              var folder = batch.root
              folder.removeAllCachedResourceValues()
              try Storage.requireLocalSpace(
                in: folder, bytes: plan.bytes - completed - output.stamp.modified.bytes)
              nextSpaceCheck = completed + min(64 << 20, plan.bytes - completed)
            }
            digest = try read(into: output)
            try Task.checkCancellation()
            try sync.write(output.file.fileDescriptor)
            guard try output.digest(using: verification) == digest else {
              throw FolderCopy.conflict(path)
            }
            try Task.checkCancellation()
            try batch.validate()
            try output.publish(
              to: target.url, size: size, directory: batch.rootDescriptor, target: target)
          }
          if proof == nil {
            // Also covers interruption after a private rename but before
            // recording its receipt. The file was synced before the rename.
            try target.syncDirectory(using: sync)
            try batch.record(index, digest)
            try sync.recorded(bytes: size)
          }
          completed += size
          progress(completed, plan.bytes)
        }
      }
      try sync.finish()
    }
  }
}

extension EditSession {
  private func validateOriginalExport(
    root: URL, anchor: CopyNode, generation: UInt64
  ) throws {
    try Task.checkCancellation()
    guard sealed, !preparing, !comparing, !publishing, generation == reviewGeneration,
      try rootURL() == root, try CopyNode(info(root)) == anchor
    else { throw changed }
  }

  package func saveOfflineOriginals(
    selection: Set<String>?, plan: OfflinePlan, to destination: URL,
    approval: CopyApproval, control: DownloadControl,
    progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    try control.checkCancelled()
    let root = try rootURL()
    let anchor = CopyNode(try info(root))
    let generation = reviewGeneration
    try validateOriginalExport(root: root, anchor: anchor, generation: generation)
    let batch = OfflineOriginalExport(
      inventory: offlineInventory, source: target, selection: selection, approved: plan)
    try await batch.save(
      from: storage, to: destination, approval: approval, control: control,
      validate: {
        try await self.validateOriginalExport(root: root, anchor: anchor, generation: generation)
      }, progress: progress)
  }
}
