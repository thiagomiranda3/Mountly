#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  /// Only receives the throwaway root allocated by vault_collection.py.
  struct VaultCollectionLab {
    let root: URL
    let parent: LocalCopyFolder
    let archive: LocalVault.Collection
    var writer: LocalVault { archive.vault }
    private var fm: FileManager { .default }

    func noUnclaimedFiles() throws {
      let names = try fm.contentsOfDirectory(atPath: root.path)
      try #require(!names.contains { $0.hasSuffix(".vault.noindex") || $0.hasSuffix(".partial") })
    }

    func collisions(_ source: LocalVault.Selection) throws {
      for sealing in [false, true] {
        let target = root.appendingPathComponent(
          sealing ? "winner-seal" : "winner-restore", isDirectory: true)
        let sentinel = target.appendingPathComponent("winner.bin")
        let data = Data(UUID().uuidString.utf8)
        let compete: LocalVault.CollectionProgress = { phase, _, _ in
          guard phase == .publishing else { return }
          try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
          try? data.write(to: sentinel, options: .withoutOverwriting)
        }
        #expect(throws: Failure.self) {
          if sealing {
            try writer.seal(source, to: target, in: parent, progress: compete)
          } else {
            try archive.restore(to: target, in: parent, progress: compete)
          }
        }
        try #require(try fm.contentsOfDirectory(atPath: target.path) == ["winner.bin"])
        try #require(try Data(contentsOf: sentinel) == data)
        try noUnclaimedFiles()
      }
      print("PASS another writer won both destination races with its contents intact")
    }

    func cancellation(_ source: LocalVault.Selection) async throws {
      let target = root.appendingPathComponent("cancelled", isDirectory: true)
      for sealing in [false, true] {
        for atPublish in [false, true] {
          let task = Task.detached {
            let cancel: LocalVault.CollectionProgress = { phase, step, _ in
              let cancel =
                atPublish
                ? phase == .publishing
                : (phase == (sealing ? .encrypting : .restoring) && step == 4)
              if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            }
            if sealing {
              try writer.seal(source, to: target, in: parent, progress: cancel)
            } else {
              try archive.restore(to: target, in: parent, progress: cancel)
            }
          }
          await #expect(throws: CancellationError.self) { try await task.value }
          try #require(!fm.fileExists(atPath: target.path))
          try noUnclaimedFiles()
        }
      }
      print("PASS cancel during work and at publication in both directions, no private files left")
    }

    func foreignBytes() async throws {
      let target = root.appendingPathComponent("replaced", isDirectory: true)
      let data = Data("belongs to another writer".utf8)
      let name = "Relatório 1.bin"
      do {
        try archive.restore(to: target, in: parent) { phase, _, _ in
          guard phase == .publishing,
            let directory = try? FileManager.default.contentsOfDirectory(
              at: root, includingPropertiesForKeys: nil
            ).first(where: { $0.lastPathComponent.hasSuffix(".vault.noindex") })
          else { return }
          try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
        Issue.record("A changed workspace was published")
      } catch let leftover as LocalVault.Incomplete {
        try #require(leftover.folder.deletingLastPathComponent().path == root.path)
        try #require(leftover.folder.lastPathComponent.hasSuffix(".vault.noindex"))
        try #require(try fm.contentsOfDirectory(atPath: leftover.folder.path) == [name])
        let path = leftover.folder.appendingPathComponent(name)
        try #require(try Data(contentsOf: path) == data)
        try fm.removeItem(at: path)
        try #require(rmdir(leftover.folder.path) == 0)
      }
      try #require(!fm.fileExists(atPath: target.path))
      print("PASS a foreign workspace replacement survived cleanup and was reported privately")
    }

    func changedInput() async throws {
      let dir = root.appendingPathComponent("change", isDirectory: true)
      try fm.createDirectory(at: dir, withIntermediateDirectories: false)
      let path = dir.appendingPathComponent("item")
      let target = root.appendingPathComponent("changed-vault", isDirectory: true)
      let before = Data("before".utf8)
      let after = Data("second".utf8)
      try before.write(to: path, options: .withoutOverwriting)
      let date = try #require(
        try fm.attributesOfItem(atPath: path.path)[.modificationDate] as? Date)
      let selected = try await LocalVault.collect([dir])
      #expect(throws: Failure.self) {
        try writer.seal(selected, to: target, in: parent) { phase, _, _ in
          guard phase == .publishing, let handle = try? FileHandle(forWritingTo: path) else {
            return
          }
          try? handle.write(contentsOf: after)
          try? handle.close()
          try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
        }
      }
      try #require(try Data(contentsOf: path) == after)
      try #require(!fm.fileExists(atPath: target.path))
      try noUnclaimedFiles()
      print("PASS changed input retained after same-length in-place edit and timestamp reset")
    }
  }
#endif

#if DEBUG
  extension VaultCollectionLab {
    private func replica(_ name: String) async throws -> (URL, LocalCopyFolder) {
      let copy = root.appendingPathComponent(name, isDirectory: true)
      try fm.copyItem(at: archive.url, to: copy)
      return (copy, try await LocalCopyFolder.inspect(copy))
    }

    func references(_ original: VaultReference) async throws {
      let (copy, folder) = try await replica("relocated")
      let moved = try writer.inspectContents(copy, in: folder)
      let check = try await moved.verify(expecting: original)
      try #require(check.reference == original)
      let priorInput = root.appendingPathComponent("prior", isDirectory: true)
      try fm.createDirectory(at: priorInput, withIntermediateDirectories: false)
      let a = priorInput.appendingPathComponent("A")
      let b = priorInput.appendingPathComponent("B")
      try Data("before".utf8).write(to: a, options: .withoutOverwriting)
      try Data("second".utf8).write(to: b, options: .withoutOverwriting)
      let prior = root.appendingPathComponent("prior-vault", isDirectory: true)
      try writer.seal(try await LocalVault.collect([a, b]), to: prior, in: parent) { _, _, _ in }
      let older = try writer.inspectContents(prior, in: try await LocalCopyFolder.inspect(prior))
      let verified = try await older.verify(identify: true)
      try #require(verified.files == 2 && verified.reference != original)
      await #expect(throws: Failure.self) { try await older.verify(expecting: original) }
      let target = root.appendingPathComponent("mismatched", isDirectory: true)
      await #expect(throws: Failure.self) {
        try await older.restore(to: target, in: parent, expecting: original) { _, _, _ in }
      }
      try #require(!fm.fileExists(atPath: target.path))
      try noUnclaimedFiles()
      print(
        "PASS verified moved ciphertext, refused a different valid vault under the same password")
    }

    func damagedInput() async throws {
      let first = try #require(archive.index.paths["Café/.oculto"])
      let second = try #require(archive.index.paths["Café/Notas/Relatório 1.bin"])
      let target = root.appendingPathComponent("bad-output", isDirectory: true)
      let (swap, selected) = try await replica("swapped")
      let a = swap.appendingPathComponent(first)
      let b = swap.appendingPathComponent(second)
      try #require(try CopyStamp(at: a.path).modified.bytes == CopyStamp(at: b.path).modified.bytes)
      try #require(renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0)
      guard case .collection(let changed) = try writer.inspectContents(swap, in: selected) else {
        throw LocalVault.invalid
      }
      try #require(changed.index.catalog.items == archive.index.catalog.items)
      await #expect(throws: Failure.self) {
        try await LocalVault.Contents.collection(changed).verify()
      }
      #expect(throws: Failure.self) { try changed.restore(to: target, in: parent) { _, _, _ in } }
      try #require(!fm.fileExists(atPath: target.path))
      try noUnclaimedFiles()
      let (copy, folder) = try await replica("modified")
      guard case .collection(let stale) = try writer.inspectContents(copy, in: folder) else {
        throw LocalVault.invalid
      }
      let part = copy.appendingPathComponent(first)
      let new = copy.appendingPathComponent("unexpected")
      try Data("unexpected".utf8).write(to: new, options: .withoutOverwriting)
      #expect(throws: Failure.self) { try writer.inspectContents(copy, in: folder) }
      try fm.removeItem(at: new)
      let before = try Data(contentsOf: part)
      #expect(throws: Failure.self) {
        try stale.restore(to: target, in: parent) { phase, _, _ in
          if phase == .publishing { try? before.write(to: part, options: .atomic) }
        }
      }
      try #require(!fm.fileExists(atPath: target.path))
      try #require(try Data(contentsOf: part) == before)
      await #expect(throws: Failure.self) {
        try await LocalVault.Contents.collection(stale).verify()
      }
      try Data(before.dropLast(1)).write(to: part, options: .atomic)
      #expect(throws: Failure.self) { try writer.inspectContents(copy, in: folder) }
      try fm.removeItem(at: part)
      #expect(throws: Failure.self) { try writer.inspectContents(copy, in: folder) }
      try fm.createSymbolicLink(at: part, withDestinationURL: b)
      #expect(throws: Failure.self) { try writer.inspectContents(copy, in: folder) }
      try noUnclaimedFiles()
      print(
        "PASS equal-size swaps, replacement during restore, truncation, missing, extra and linked inputs"
      )
    }

    func emptyAndFlagged() async throws {
      let empty = root.appendingPathComponent("only-empty", isDirectory: true)
      try fm.createDirectory(at: empty, withIntermediateDirectories: false)
      let selection = try await LocalVault.collect([empty])
      try #require(selection.count == 1 && selection.files == 0)
      let vault = root.appendingPathComponent("empty-vault", isDirectory: true)
      let recovered = root.appendingPathComponent("empty-recovered", isDirectory: true)
      try writer.seal(selection, to: vault, in: parent) { _, _, _ in }
      let folder = try await LocalCopyFolder.inspect(vault)
      guard case .collection(let value) = try writer.inspectContents(vault, in: folder) else {
        throw LocalVault.invalid
      }
      try value.restore(to: recovered, in: parent) { _, _, _ in }
      try #require(
        try fm.contentsOfDirectory(atPath: recovered.appendingPathComponent("only-empty").path)
          .isEmpty)
      let (copy, selected) = try await replica("flagged")
      let nested = copy.appendingPathComponent(try #require(archive.index.paths["Café"]))
      let mark = Data("0081;6553f100;MountlyLab;;".utf8)
      try #require(
        mark.withUnsafeBytes {
          setxattr(
            nested.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0,
            XATTR_NOFOLLOW | XATTR_CREATE)
        } == 0)
      guard case .collection(let marked) = try writer.inspectContents(copy, in: selected) else {
        throw LocalVault.invalid
      }
      let output = root.appendingPathComponent("flagged-return", isDirectory: true)
      try marked.restore(to: output, in: parent) { _, _, _ in }
      for name in ["Café", "Café/Notas", "Café/Notas/Relatório 1.bin", "Café/.oculto"] {
        var bytes = Data(count: mark.count)
        let size = bytes.withUnsafeMutableBytes {
          getxattr(
            output.appendingPathComponent(name).path, "com.apple.quarantine", $0.baseAddress,
            $0.count, 0, XATTR_NOFOLLOW)
        }
        try #require(size == mark.count && bytes == mark)
      }
      try #require(
        getxattr(
          output.appendingPathComponent("vazio.bin").path, "com.apple.quarantine", nil, 0, 0,
          XATTR_NOFOLLOW) == -1 && errno == ENOATTR)
      print("PASS single empty directory and branch-specific inherited macOS quarantine")
    }
  }
#endif
